# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'yaml'
require_relative '../version'

module Veltrunode
  module IAM
    # CI/CD (GitHub Actions / GitLab CI) から一時クレデンシャルで AWS へデプロイするための
    # OIDC ID プロバイダおよび最小権限 IAM Role の CloudFormation テンプレート生成器。
    class OidcSetup
      TEMPLATE_FORMAT_VERSION = '2010-09-09'
      DEFAULT_BRANCH = 'main'
      DEFAULT_REGION = 'ap-northeast-1'
      DEFAULT_MAX_SESSION_DURATION = 3600
      MIN_SESSION_DURATION = 3600
      MAX_SESSION_DURATION = 43_200

      GITHUB_OIDC_HOST = 'token.actions.githubusercontent.com'
      GITHUB_DEFAULT_AUDIENCE = 'sts.amazonaws.com'
      # GitHub Actions OIDC 公式ルート CA サムプリント (DigiCert / GlobalSign)
      GITHUB_DEFAULT_THUMBPRINTS = %w[
        6938fd4d98bab03faadb97b34396831e3780aea1
        1c58a3a8518e8759bf075b76b750d4f2df264fcd
      ].freeze

      GITLAB_DEFAULT_HOST = 'gitlab.com'
      # GitLab.com OIDC ルート CA サムプリント (Google Trust Services)
      GITLAB_DEFAULT_THUMBPRINTS = %w[
        b3dd7606d2b5a8b4a13771dbecc9ee1cecafa38a
      ].freeze

      PROVIDER_ALIASES = {
        'github' => 'github',
        'github-actions' => 'github',
        'github_actions' => 'github',
        'gha' => 'github',
        'gitlab' => 'gitlab',
        'gitlab-ci' => 'gitlab',
        'gitlab_ci' => 'gitlab'
      }.freeze

      SUPPORTED_PROVIDERS = %w[github gitlab].freeze
      SUPPORTED_POLICY_MODES = %w[deploy readonly].freeze

      PASSED_TO_SERVICES = %w[
        lambda.amazonaws.com
        scheduler.amazonaws.com
        codedeploy.amazonaws.com
        backup.amazonaws.com
      ].freeze

      # OIDC セットアップ設定を表す不変オブジェクト
      class Config
        attr_reader :provider, :repo, :branches, :environments, :tags,
                    :allow_pull_requests, :role_name, :stack_prefix, :bucket,
                    :region, :create_provider, :existing_provider_arn,
                    :gitlab_host, :audience, :thumbprints,
                    :max_session_duration, :policy_mode

        def initialize(
          provider:,
          repo:,
          branches: [],
          environments: [],
          tags: [],
          allow_pull_requests: false,
          role_name: nil,
          stack_prefix: nil,
          bucket: nil,
          region: nil,
          create_provider: true,
          existing_provider_arn: nil,
          gitlab_host: nil,
          audience: nil,
          thumbprints: nil,
          max_session_duration: DEFAULT_MAX_SESSION_DURATION,
          policy_mode: 'deploy'
        )
          @provider = normalize_provider(provider)
          @repo = normalize_repo(repo, @provider)
          @environments = normalize_list(environments)
          @tags = normalize_list(tags)
          @allow_pull_requests = allow_pull_requests ? true : false
          @branches = resolve_branches(branches)
          @gitlab_host = normalize_host(gitlab_host || GITLAB_DEFAULT_HOST)
          @audience = resolve_audience(audience)
          @thumbprints = resolve_thumbprints(thumbprints)
          @existing_provider_arn = normalize_optional_string(existing_provider_arn)
          validate_existing_provider_arn!(@existing_provider_arn) if @existing_provider_arn
          @create_provider = !@existing_provider_arn && !create_provider.nil? && create_provider != false
          @stack_prefix = resolve_stack_prefix(stack_prefix)
          @policy_mode = normalize_policy_mode(policy_mode)
          @role_name = resolve_role_name(role_name)
          @bucket = normalize_optional_string(bucket)
          @region = normalize_optional_string(region) || DEFAULT_REGION
          @max_session_duration = resolve_session_duration(max_session_duration)
          freeze
        end

        def github?
          @provider == 'github'
        end

        def gitlab?
          @provider == 'gitlab'
        end

        def readonly?
          @policy_mode == 'readonly'
        end

        def create_provider?
          @create_provider
        end

        def provider_host
          github? ? GITHUB_OIDC_HOST : @gitlab_host
        end

        def provider_url
          "https://#{provider_host}"
        end

        def provider_label
          github? ? 'GitHub Actions' : "GitLab CI (#{@gitlab_host})"
        end

        def to_h
          {
            'provider' => @provider,
            'provider_url' => provider_url,
            'repo' => @repo,
            'branches' => @branches,
            'environments' => @environments,
            'tags' => @tags,
            'allow_pull_requests' => @allow_pull_requests,
            'role_name' => @role_name,
            'stack_prefix' => @stack_prefix,
            'bucket' => @bucket,
            'region' => @region,
            'create_provider' => @create_provider,
            'existing_provider_arn' => @existing_provider_arn,
            'audience' => @audience,
            'max_session_duration' => @max_session_duration,
            'policy_mode' => @policy_mode
          }
        end

        private

        def normalize_provider(value)
          raw = value.to_s.strip.downcase
          if raw.empty?
            raise ArgumentError,
                  'Missing required option: --provider (supported: github, gitlab).'
          end

          normalized = PROVIDER_ALIASES[raw]
          return normalized if normalized

          raise ArgumentError,
                "Unsupported OIDC provider '#{value}'. Supported providers: #{SUPPORTED_PROVIDERS.join(', ')}."
        end

        def normalize_repo(value, provider)
          raw = value.to_s.strip.sub(%r{\A/+}, '').sub(%r{/+\z}, '')
          if raw.empty?
            raise ArgumentError,
                  'Missing required option: --repo (e.g. owner/repo for GitHub, group/project for GitLab).'
          end

          if raw.include?('*') || raw.include?('?')
            raise ArgumentError,
                  "Wildcard repository '#{raw}' is not allowed in OIDC trust policy for least-privilege security."
          end

          segments = raw.split('/')
          valid_segment = /\A[A-Za-z0-9._-]+\z/
          if provider == 'github'
            if segments.size != 2 || segments.any? { |s| !valid_segment.match?(s) }
              raise ArgumentError,
                    "Invalid GitHub repository '#{raw}'. Expected format: owner/repo."
            end
          elsif segments.size < 2 || segments.any? { |s| !valid_segment.match?(s) }
            raise ArgumentError,
                  "Invalid GitLab project path '#{raw}'. Expected format: group/project (or group/subgroup/project)."
          end

          raw.freeze
        end

        def normalize_list(values)
          Array(values)
            .flat_map { |v| v.to_s.split(',') }
            .map(&:strip)
            .reject(&:empty?)
            .uniq
            .freeze
        end

        def resolve_branches(values)
          list = normalize_list(values)
          return list unless list.empty?
          return [].freeze if !@environments.empty? || !@tags.empty? || @allow_pull_requests

          [DEFAULT_BRANCH].freeze
        end

        def normalize_host(value)
          host = value.to_s.strip.sub(%r{\Ahttps?://}i, '').sub(%r{/+\z}, '')
          raise ArgumentError, 'Invalid --gitlab-host: host must not be empty.' if host.empty?

          raise ArgumentError, "Invalid --gitlab-host '#{value}'." unless /\A[A-Za-z0-9.-]+(?::\d+)?\z/.match?(host)

          host.freeze
        end

        def resolve_audience(value)
          custom = normalize_optional_string(value)
          return custom if custom

          github? ? GITHUB_DEFAULT_AUDIENCE : "https://#{@gitlab_host}"
        end

        def resolve_thumbprints(values)
          custom = normalize_list(values).map(&:downcase)
          unless custom.empty?
            invalid = custom.grep_v(/\A[0-9a-f]{40}\z/)
            unless invalid.empty?
              raise ArgumentError,
                    "Invalid OIDC thumbprint(s): #{invalid.join(', ')}. Expected 40-character hex SHA-1."
            end
            return custom.freeze
          end

          github? ? GITHUB_DEFAULT_THUMBPRINTS : GITLAB_DEFAULT_THUMBPRINTS
        end

        def validate_existing_provider_arn!(arn)
          return if %r{\Aarn:aws(?:-[a-z]+)?:iam::\d{12}:oidc-provider/.+\z}.match?(arn)

          raise ArgumentError,
                "Invalid --existing-provider-arn '#{arn}'. Expected arn:aws:iam::<account-id>:oidc-provider/<url>."
        end

        def resolve_stack_prefix(value)
          custom = normalize_optional_string(value)
          base = custom || @repo.split('/').last
          sanitized = sanitize_identifier(base)
          sanitized.empty? ? 'veltrunode' : sanitized
        end

        def resolve_role_name(value)
          custom = normalize_optional_string(value)
          if custom
            unless /\A[\w+=,.@-]{1,64}\z/.match?(custom)
              raise ArgumentError,
                    "Invalid IAM role name '#{custom}'. Allowed characters: alphanumeric and +=,.@- (max 64 chars)."
            end
            return custom
          end

          suffix = readonly? ? 'ci-readonly-role' : 'ci-deploy-role'
          "#{@stack_prefix}-#{suffix}"[0, 64]
        end

        def resolve_session_duration(value)
          sec = Integer(value)
          unless sec.between?(MIN_SESSION_DURATION, MAX_SESSION_DURATION)
            raise ArgumentError,
                  "Invalid --max-session-duration #{sec}. Must be between #{MIN_SESSION_DURATION} and " \
                  "#{MAX_SESSION_DURATION} seconds."
          end
          sec
        rescue TypeError, ArgumentError => e
          raise e if e.message.include?('Invalid --max-session-duration')

          raise ArgumentError, "Invalid --max-session-duration '#{value}'. Expected integer seconds."
        end

        def normalize_policy_mode(value)
          mode = value.to_s.strip.downcase
          mode = 'deploy' if mode.empty?
          return mode.freeze if SUPPORTED_POLICY_MODES.include?(mode)

          raise ArgumentError,
                "Unsupported policy mode '#{value}'. Supported modes: #{SUPPORTED_POLICY_MODES.join(', ')}."
        end

        def normalize_optional_string(value)
          return nil if value.nil?

          str = value.to_s.strip
          str.empty? ? nil : str.freeze
        end

        def sanitize_identifier(str)
          str.to_s.downcase.gsub(/[^a-z0-9-]+/, '-').gsub(/\A-+|-+\z/, '')
        end
      end

      # 生成結果を表す不変オブジェクト
      class Result
        attr_reader :config, :template, :template_yaml, :trust_policy,
                    :deployment_policy, :subject_claims, :ci_snippet, :output_path

        def initialize(
          config:,
          template:,
          template_yaml:,
          trust_policy:,
          deployment_policy:,
          subject_claims:,
          ci_snippet:,
          output_path: nil
        )
          @config = config
          @template = template
          @template_yaml = template_yaml.freeze
          @trust_policy = trust_policy
          @deployment_policy = deployment_policy
          @subject_claims = subject_claims.freeze
          @ci_snippet = ci_snippet.freeze
          @output_path = output_path&.freeze
          freeze
        end

        def to_h
          data = {
            'provider' => @config.provider,
            'provider_url' => @config.provider_url,
            'repo' => @config.repo,
            'branches' => @config.branches,
            'environments' => @config.environments,
            'tags' => @config.tags,
            'role_name' => @config.role_name,
            'stack_prefix' => @config.stack_prefix,
            'bucket' => @config.bucket,
            'policy_mode' => @config.policy_mode,
            'create_provider' => @config.create_provider?,
            'subject_claims' => @subject_claims,
            'trust_policy' => @trust_policy,
            'deployment_policy' => @deployment_policy,
            'template' => @template,
            'template_yaml' => @template_yaml,
            'ci_snippet' => @ci_snippet
          }
          data['output_path'] = @output_path if @output_path
          data
        end
      end

      class << self
        def generate(**options)
          output_path = options.delete(:output_path)
          config = Config.new(**options)
          new(config).generate(output_path: output_path)
        end
      end

      attr_reader :config

      def initialize(config)
        @config = config
      end

      def generate(output_path: nil)
        subject_claims = build_subject_claims
        trust_policy = build_trust_policy(subject_claims)
        deployment_policy = build_deployment_policy
        template = build_template(trust_policy, deployment_policy)
        template_yaml = YAML.dump(deep_copy_for_yaml(template))
        ci_snippet = build_ci_snippet

        written_path = nil
        if output_path && !output_path.to_s.strip.empty?
          written_path = File.expand_path(output_path)
          FileUtils.mkdir_p(File.dirname(written_path))
          File.write(written_path, template_yaml)
        end

        Result.new(
          config: @config,
          template: template,
          template_yaml: template_yaml,
          trust_policy: trust_policy,
          deployment_policy: deployment_policy,
          subject_claims: subject_claims,
          ci_snippet: ci_snippet,
          output_path: written_path
        )
      end

      private

      def build_subject_claims
        claims = []
        if @config.github?
          @config.branches.each do |branch|
            claims << "repo:#{@config.repo}:ref:refs/heads/#{branch}"
          end
          @config.environments.each do |env_name|
            claims << "repo:#{@config.repo}:environment:#{env_name}"
          end
          @config.tags.each do |tag|
            claims << "repo:#{@config.repo}:ref:refs/tags/#{tag}"
          end
          claims << "repo:#{@config.repo}:pull_request" if @config.allow_pull_requests
        else
          @config.branches.each do |branch|
            claims << "project_path:#{@config.repo}:ref_type:branch:ref:#{branch}"
          end
          @config.tags.each do |tag|
            claims << "project_path:#{@config.repo}:ref_type:tag:ref:#{tag}"
          end
          # GitLab CI で environment 指定のみの場合は保護ブランチではなく任意ブランチ/環境向けクレームを補助生成
          if @config.branches.empty? && @config.tags.empty?
            claims << "project_path:#{@config.repo}:ref_type:branch:ref:#{DEFAULT_BRANCH}"
          end
        end
        claims.uniq
      end

      def build_trust_policy(subject_claims)
        host = @config.provider_host
        aud_key = "#{host}:aud"
        sub_key = "#{host}:sub"
        sub_value = subject_claims.size == 1 ? subject_claims.first : subject_claims
        uses_wildcard = subject_claims.any? { |c| c.include?('*') || c.include?('?') }

        condition = if uses_wildcard
                      {
                        'StringEquals' => { aud_key => @config.audience },
                        'StringLike' => { sub_key => sub_value }
                      }
                    else
                      {
                        'StringEquals' => {
                          aud_key => @config.audience,
                          sub_key => sub_value
                        }
                      }
                    end

        if @config.gitlab? && !@config.environments.empty?
          env_value = @config.environments.size == 1 ? @config.environments.first : @config.environments
          condition['StringEquals']["#{host}:environment"] = env_value
        end

        {
          'Version' => '2012-10-17',
          'Statement' => [
            {
              'Sid' => 'AllowCiOidcAssumeRole',
              'Effect' => 'Allow',
              'Principal' => {
                'Federated' => federated_principal_reference
              },
              'Action' => 'sts:AssumeRoleWithWebIdentity',
              'Condition' => condition
            }
          ]
        }
      end

      def federated_principal_reference
        if @config.existing_provider_arn
          @config.existing_provider_arn
        elsif @config.create_provider?
          {
            'Fn::If' => [
              'ShouldCreateOidcProvider',
              { 'Ref' => 'OidcIdentityProvider' },
              {
                'Fn::If' => [
                  'HasCustomExistingProviderArn',
                  { 'Ref' => 'ExistingOidcProviderArn' },
                  {
                    'Fn::Sub' => "arn:${AWS::Partition}:iam::${AWS::AccountId}:oidc-provider/#{@config.provider_host}"
                  }
                ]
              }
            ]
          }
        else
          { 'Fn::Sub' => "arn:${AWS::Partition}:iam::${AWS::AccountId}:oidc-provider/#{@config.provider_host}" }
        end
      end

      def build_deployment_policy
        statements = @config.readonly? ? build_readonly_policy_statements : build_deploy_policy_statements
        {
          'Version' => '2012-10-17',
          'Statement' => statements
        }
      end

      def build_readonly_policy_statements
        [
          sts_identity_statement,
          {
            'Sid' => 'CloudFormationReadOnlyInspection',
            'Effect' => 'Allow',
            'Action' => %w[
              cloudformation:DescribeStacks
              cloudformation:DescribeStackEvents
              cloudformation:DescribeStackResources
              cloudformation:GetTemplate
              cloudformation:DescribeChangeSet
              cloudformation:ListChangeSets
              cloudformation:DetectStackDrift
              cloudformation:DescribeStackDriftDetectionStatus
              cloudformation:DescribeStackResourceDrifts
            ],
            'Resource' => {
              'Fn::Sub' => 'arn:${AWS::Partition}:cloudformation:${AWS::Region}:${AWS::AccountId}:' \
                           'stack/${StackNamePrefix}*/*'
            }
          },
          {
            'Sid' => 'CloudFormationTemplateValidation',
            'Effect' => 'Allow',
            'Action' => ['cloudformation:ValidateTemplate'],
            'Resource' => '*'
          },
          {
            'Sid' => 'LambdaReadOnlyInspection',
            'Effect' => 'Allow',
            'Action' => %w[
              lambda:GetFunction
              lambda:GetFunctionConfiguration
              lambda:ListVersionsByFunction
              lambda:GetAlias
              lambda:GetLayerVersion
              lambda:ListLayerVersions
            ],
            'Resource' => [
              { 'Fn::Sub' => 'arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:' \
                             'function:${StackNamePrefix}*' },
              { 'Fn::Sub' => 'arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:' \
                             'layer:${StackNamePrefix}*' },
              { 'Fn::Sub' => 'arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:' \
                             'layer:${StackNamePrefix}*:*' }
            ]
          }
        ]
      end

      def build_deploy_policy_statements
        [
          sts_identity_statement,
          artifact_bucket_statement,
          cloudformation_stack_statement,
          cloudformation_validate_statement,
          lambda_management_statement,
          iam_role_management_statement,
          iam_pass_role_statement,
          observability_and_scheduling_statement
        ]
      end

      def sts_identity_statement
        {
          'Sid' => 'StsCallerIdentityGuard',
          'Effect' => 'Allow',
          'Action' => ['sts:GetCallerIdentity'],
          'Resource' => '*'
        }
      end

      def artifact_bucket_statement
        {
          'Sid' => 'ArtifactBucketAccess',
          'Effect' => 'Allow',
          'Action' => %w[
            s3:GetObject
            s3:PutObject
            s3:DeleteObject
            s3:ListBucket
            s3:GetBucketLocation
          ],
          'Resource' => [
            { 'Fn::Sub' => 'arn:${AWS::Partition}:s3:::${ArtifactBucket}' },
            { 'Fn::Sub' => 'arn:${AWS::Partition}:s3:::${ArtifactBucket}/*' }
          ]
        }
      end

      def cloudformation_stack_statement
        {
          'Sid' => 'CloudFormationStackDeployment',
          'Effect' => 'Allow',
          'Action' => %w[
            cloudformation:CreateStack
            cloudformation:UpdateStack
            cloudformation:DeleteStack
            cloudformation:DescribeStacks
            cloudformation:DescribeStackEvents
            cloudformation:DescribeStackResources
            cloudformation:GetTemplate
            cloudformation:CreateChangeSet
            cloudformation:DescribeChangeSet
            cloudformation:ExecuteChangeSet
            cloudformation:DeleteChangeSet
            cloudformation:ListChangeSets
            cloudformation:DetectStackDrift
            cloudformation:DescribeStackDriftDetectionStatus
            cloudformation:DescribeStackResourceDrifts
          ],
          'Resource' => {
            'Fn::Sub' => 'arn:${AWS::Partition}:cloudformation:${AWS::Region}:${AWS::AccountId}:' \
                         'stack/${StackNamePrefix}*/*'
          }
        }
      end

      def cloudformation_validate_statement
        {
          'Sid' => 'CloudFormationTemplateValidation',
          'Effect' => 'Allow',
          'Action' => ['cloudformation:ValidateTemplate'],
          'Resource' => '*'
        }
      end

      def lambda_management_statement
        {
          'Sid' => 'LambdaFunctionAndLayerManagement',
          'Effect' => 'Allow',
          'Action' => %w[
            lambda:CreateFunction
            lambda:UpdateFunctionCode
            lambda:UpdateFunctionConfiguration
            lambda:DeleteFunction
            lambda:GetFunction
            lambda:GetFunctionConfiguration
            lambda:PublishVersion
            lambda:ListVersionsByFunction
            lambda:CreateAlias
            lambda:UpdateAlias
            lambda:DeleteAlias
            lambda:GetAlias
            lambda:PublishLayerVersion
            lambda:DeleteLayerVersion
            lambda:GetLayerVersion
            lambda:ListLayerVersions
            lambda:AddPermission
            lambda:RemovePermission
            lambda:GetPolicy
            lambda:PutFunctionEventInvokeConfig
            lambda:UpdateFunctionEventInvokeConfig
            lambda:DeleteFunctionEventInvokeConfig
            lambda:CreateFunctionUrlConfig
            lambda:UpdateFunctionUrlConfig
            lambda:DeleteFunctionUrlConfig
            lambda:GetFunctionUrlConfig
            lambda:TagResource
            lambda:UntagResource
          ],
          'Resource' => [
            { 'Fn::Sub' => 'arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:' \
                           'function:${StackNamePrefix}*' },
            { 'Fn::Sub' => 'arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:' \
                           'layer:${StackNamePrefix}*' },
            { 'Fn::Sub' => 'arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:' \
                           'layer:${StackNamePrefix}*:*' }
          ]
        }
      end

      def iam_role_management_statement
        {
          'Sid' => 'IamExecutionRoleManagement',
          'Effect' => 'Allow',
          'Action' => %w[
            iam:CreateRole
            iam:DeleteRole
            iam:GetRole
            iam:UpdateAssumeRolePolicy
            iam:PutRolePolicy
            iam:DeleteRolePolicy
            iam:GetRolePolicy
            iam:AttachRolePolicy
            iam:DetachRolePolicy
            iam:TagRole
            iam:UntagRole
          ],
          'Resource' => {
            'Fn::Sub' => 'arn:${AWS::Partition}:iam::${AWS::AccountId}:role/${StackNamePrefix}*'
          }
        }
      end

      def iam_pass_role_statement
        {
          'Sid' => 'IamPassRoleScopedToServices',
          'Effect' => 'Allow',
          'Action' => ['iam:PassRole'],
          'Resource' => {
            'Fn::Sub' => 'arn:${AWS::Partition}:iam::${AWS::AccountId}:role/${StackNamePrefix}*'
          },
          'Condition' => {
            'StringEquals' => {
              'iam:PassedToService' => PASSED_TO_SERVICES
            }
          }
        }
      end

      def observability_and_scheduling_statement
        {
          'Sid' => 'ObservabilityAndSchedulingResources',
          'Effect' => 'Allow',
          'Action' => %w[
            logs:CreateLogGroup
            logs:DeleteLogGroup
            logs:PutRetentionPolicy
            logs:DeleteRetentionPolicy
            logs:DescribeLogGroups
            logs:TagResource
            scheduler:CreateSchedule
            scheduler:UpdateSchedule
            scheduler:DeleteSchedule
            scheduler:GetSchedule
            cloudwatch:PutMetricAlarm
            cloudwatch:DeleteAlarms
            cloudwatch:DescribeAlarms
            sqs:CreateQueue
            sqs:DeleteQueue
            sqs:GetQueueAttributes
            sqs:SetQueueAttributes
            sqs:TagQueue
          ],
          'Resource' => [
            { 'Fn::Sub' => 'arn:${AWS::Partition}:logs:${AWS::Region}:${AWS::AccountId}:' \
                           'log-group:/aws/lambda/${StackNamePrefix}*' },
            { 'Fn::Sub' => 'arn:${AWS::Partition}:scheduler:${AWS::Region}:${AWS::AccountId}:' \
                           'schedule/default/${StackNamePrefix}*' },
            { 'Fn::Sub' => 'arn:${AWS::Partition}:cloudwatch:${AWS::Region}:${AWS::AccountId}:' \
                           'alarm:${StackNamePrefix}*' },
            { 'Fn::Sub' => 'arn:${AWS::Partition}:sqs:${AWS::Region}:${AWS::AccountId}:${StackNamePrefix}*' }
          ]
        }
      end

      def build_template(trust_policy, deployment_policy)
        template = {
          'AWSTemplateFormatVersion' => TEMPLATE_FORMAT_VERSION,
          'Description' => "CI/CD OIDC IAM Role for #{@config.provider_label} repository #{@config.repo} " \
                           "(generated by Veltrunode v#{Veltrunode::VERSION})",
          'Parameters' => build_parameters
        }

        if @config.create_provider?
          template['Conditions'] = {
            'ShouldCreateOidcProvider' => {
              'Fn::Equals' => [{ 'Ref' => 'CreateOidcProvider' }, 'true']
            },
            'HasCustomExistingProviderArn' => {
              'Fn::Not' => [{ 'Fn::Equals' => [{ 'Ref' => 'ExistingOidcProviderArn' }, ''] }]
            }
          }
        end

        template['Resources'] = build_resources(trust_policy, deployment_policy)
        template['Outputs'] = build_outputs
        template
      end

      def build_parameters
        params = {
          'StackNamePrefix' => {
            'Type' => 'String',
            'Default' => @config.stack_prefix,
            'Description' => 'Prefix for CloudFormation stacks and AWS resources managed by this CI role'
          },
          'RoleName' => {
            'Type' => 'String',
            'Default' => @config.role_name,
            'Description' => 'Name of the IAM Role assumed by CI via OIDC'
          }
        }

        unless @config.readonly?
          bucket_param = {
            'Type' => 'String',
            'Description' => 'S3 bucket name used for Veltrunode deployment artifacts'
          }
          bucket_param['Default'] = @config.bucket if @config.bucket
          params['ArtifactBucket'] = bucket_param
        end

        if @config.create_provider?
          params['CreateOidcProvider'] = {
            'Type' => 'String',
            'Default' => 'true',
            'AllowedValues' => %w[true false],
            'Description' => "Set to 'false' if the #{@config.provider_label} OIDC provider " \
                             'already exists in this account'
          }
          params['ExistingOidcProviderArn'] = {
            'Type' => 'String',
            'Default' => '',
            'Description' => 'Optional ARN of an existing OIDC provider (used when CreateOidcProvider is false)'
          }
        end

        params
      end

      def build_resources(trust_policy, deployment_policy)
        resources = {}

        if @config.create_provider?
          resources['OidcIdentityProvider'] = {
            'Type' => 'AWS::IAM::OIDCProvider',
            'Condition' => 'ShouldCreateOidcProvider',
            'Properties' => {
              'Url' => @config.provider_url,
              'ClientIdList' => [@config.audience],
              'ThumbprintList' => @config.thumbprints.dup,
              'Tags' => build_common_tags
            }
          }
        end

        policy_name = @config.readonly? ? 'VeltrunodeReadOnlyInspectPolicy' : 'VeltrunodeLeastPrivilegeDeployPolicy'
        resources['CiDeployRole'] = {
          'Type' => 'AWS::IAM::Role',
          'Properties' => {
            'RoleName' => { 'Ref' => 'RoleName' },
            'Description' => "Least-privilege #{@config.provider_label} OIDC role for #{@config.repo}",
            'MaxSessionDuration' => @config.max_session_duration,
            'AssumeRolePolicyDocument' => trust_policy,
            'Policies' => [
              {
                'PolicyName' => policy_name,
                'PolicyDocument' => deployment_policy
              }
            ],
            'Tags' => build_common_tags
          }
        }

        resources
      end

      def build_common_tags
        [
          { 'Key' => 'ManagedBy', 'Value' => 'Veltrunode' },
          { 'Key' => 'OidcProvider', 'Value' => @config.provider },
          { 'Key' => 'Repository', 'Value' => @config.repo }
        ]
      end

      # CloudFormation は YAML アンカー/エイリアス (&1 / *1) をサポートしないため、
      # 共有オブジェクト参照を解消した独立ツリーへ変換してから YAML 化する。
      def deep_copy_for_yaml(obj)
        case obj
        when Hash
          obj.each_with_object({}) { |(k, v), memo| memo[k.dup] = deep_copy_for_yaml(v) }
        when Array
          obj.map { |item| deep_copy_for_yaml(item) }
        when String
          obj.dup
        else
          obj
        end
      end

      def build_outputs
        {
          'DeployRoleArn' => {
            'Description' => "ARN of the #{@config.provider_label} OIDC IAM Role",
            'Value' => { 'Fn::GetAtt' => %w[CiDeployRole Arn] }
          },
          'DeployRoleName' => {
            'Description' => "Name of the #{@config.provider_label} OIDC IAM Role",
            'Value' => { 'Ref' => 'CiDeployRole' }
          },
          'OidcProviderArn' => {
            'Description' => "ARN of the #{@config.provider_label} OIDC Identity Provider",
            'Value' => federated_principal_reference
          }
        }
      end

      def build_ci_snippet
        @config.github? ? build_github_actions_snippet : build_gitlab_ci_snippet
      end

      def build_github_actions_snippet
        branch_line = @config.branches.empty? ? DEFAULT_BRANCH : @config.branches.first
        cmd = @config.readonly? ? 'bundle exec veltrunode plan' : 'bundle exec veltrunode deploy --yes'

        lines = [
          'name: Veltrunode Deploy',
          '',
          'on:',
          '  push:',
          '    branches:',
          "      - #{branch_line}",
          '',
          'permissions:',
          '  id-token: write',
          '  contents: read',
          '',
          'jobs:',
          '  deploy:',
          '    runs-on: ubuntu-24.04'
        ]
        lines << "    environment: #{@config.environments.first}" unless @config.environments.empty?
        lines.push(
          '    steps:',
          '      - uses: actions/checkout@v4',
          '      - uses: ruby/setup-ruby@v1',
          '        with:',
          "          ruby-version: '3.3'",
          '          bundler-cache: true',
          '      - name: Configure AWS Credentials (OIDC)',
          '        uses: aws-actions/configure-aws-credentials@v4',
          '        with:',
          '          role-to-assume: ${{ secrets.AWS_DEPLOY_ROLE_ARN }}',
          "          aws-region: #{@config.region}",
          '      - name: Run Veltrunode',
          "        run: #{cmd}"
        )
        "#{lines.join("\n")}\n"
      end

      def build_gitlab_ci_snippet
        cmd = @config.readonly? ? 'bundle exec veltrunode plan' : 'bundle exec veltrunode deploy --yes'

        lines = [
          'veltrunode_deploy:',
          '  image: ruby:3.3'
        ]
        unless @config.environments.empty?
          lines << '  environment:'
          lines << "    name: #{@config.environments.first}"
        end
        lines.push(
          '  id_tokens:',
          '    GITLAB_OIDC_TOKEN:',
          "      aud: #{@config.audience}",
          '  variables:',
          "    AWS_DEFAULT_REGION: #{@config.region}",
          '  script:',
          '    - |',
          '      CREDS=$(aws sts assume-role-with-web-identity \\',
          '        --role-arn "${AWS_DEPLOY_ROLE_ARN}" \\',
          '        --role-session-name "gitlab-${CI_PROJECT_ID}-${CI_PIPELINE_ID}" \\',
          '        --web-identity-token "${GITLAB_OIDC_TOKEN}" \\',
          "        --duration-seconds #{@config.max_session_duration} \\",
          "        --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \\",
          '        --output text)',
          "      export AWS_ACCESS_KEY_ID=$(echo \"${CREDS}\" | awk '{print $1}')",
          "      export AWS_SECRET_ACCESS_KEY=$(echo \"${CREDS}\" | awk '{print $2}')",
          "      export AWS_SESSION_TOKEN=$(echo \"${CREDS}\" | awk '{print $3}')",
          '    - bundle install',
          "    - #{cmd}"
        )
        "#{lines.join("\n")}\n"
      end
    end
  end
end
