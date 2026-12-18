# frozen_string_literal: true

require 'json'
require 'time'
require 'yaml'
require_relative 'finding'
require_relative '../compiler/cloudformation'

module Veltrunode
  module Compliance
    # 生成された CloudFormation テンプレート（または外部テンプレートファイル）に対して
    # CIS AWS Foundations Benchmark v3.0 / PCI-DSS v4.0 のセキュリティ準拠チェックを実行する監査エンジン。
    class Auditor
      STANDARD_ALIASES = {
        'all' => 'all',
        'both' => 'all',
        'cis' => 'cis',
        'cis-aws' => 'cis',
        'cis-3.0' => 'cis',
        'pci' => 'pci-dss',
        'pci-dss' => 'pci-dss',
        'pcidss' => 'pci-dss',
        'pci_dss' => 'pci-dss'
      }.freeze

      FRAMEWORK_TITLES = {
        'cis' => 'CIS AWS Foundations Benchmark v3.0',
        'pci-dss' => 'PCI-DSS v4.0'
      }.freeze

      PCI_MIN_LOG_RETENTION_DAYS = 90

      SENSITIVE_ENV_KEY_PATTERN = /(?:PASSWORD|PASSWD|SECRET|API_?KEY|ACCESS_?KEY|PRIVATE_?KEY|AUTH_?TOKEN|TOKEN)/i
      DYNAMIC_REF_PATTERN = /\A\{\{resolve:(?:secretsmanager|ssm-secure):/

      PUBLIC_S3_ACLS = %w[PublicRead PublicReadWrite AuthenticatedRead AwsExecRead].freeze
      RESTRICTED_INGRESS_PORTS = [22, 3389, 2049, 3306, 5432, 6379, 27_017, 1433].freeze
      ADMIN_MANAGED_POLICIES = %w[
        AdministratorAccess
        PowerUserAccess
        IAMFullAccess
        SecurityAuditFullAccess
      ].freeze

      WRITE_ACTION_PREFIXES = %w[
        put create delete update remove attach detach pass set modify terminate destroy
      ].freeze

      class << self
        def normalize_standard(value)
          raw = value.to_s.strip.downcase
          raw = 'all' if raw.empty?
          normalized = STANDARD_ALIASES[raw]
          return normalized if normalized

          raise ArgumentError,
                "Unsupported compliance standard '#{value}'. Supported values: all, cis, pci-dss."
        end

        def audit_application(application, standard: 'all', audited_at: nil)
          compiled = compile_application_templates(application)
          app_name = application.respond_to?(:name) ? application.name.to_s : 'application'
          stage = application.respond_to?(:stage) ? application.stage.to_s : 'dev'
          region = application.respond_to?(:region) ? application.region.to_s : 'ap-northeast-1'

          audit_template(
            compiled,
            application_name: app_name,
            stage: stage,
            region: region,
            template_source: 'Veltrunodefile (compiled CloudFormation)',
            standard: standard,
            audited_at: audited_at
          )
        end

        def audit_template_file(path, standard: 'all', application_name: nil, stage: 'unknown',
                                region: 'unknown', audited_at: nil)
          abs_path = File.expand_path(path)
          raise ArgumentError, "CloudFormation template file not found: #{path}" unless File.file?(abs_path)

          raw = File.read(abs_path)
          template = parse_template(raw, path)
          inferred_name = application_name || File.basename(abs_path, File.extname(abs_path))

          audit_template(
            template,
            application_name: inferred_name,
            stage: stage,
            region: region,
            template_source: abs_path,
            standard: standard,
            audited_at: audited_at
          )
        end

        def audit_template(template, application_name: 'template', stage: 'unknown', region: 'unknown',
                           template_source: 'in-memory', standard: 'all', audited_at: nil)
          std = normalize_standard(standard)
          new(
            template: template,
            application_name: application_name,
            stage: stage,
            region: region,
            template_source: template_source,
            standard: std,
            audited_at: audited_at
          ).run
        end

        private

        def compile_application_templates(application)
          if application.respond_to?(:multi_stack?) && application.multi_stack?
            stacks = Compiler::CloudFormation.compile_stacks(application)
            merged_resources = {}
            stacks.each do |stack_name, tmpl|
              (tmpl['Resources'] || {}).each do |logical_id, res|
                key = merged_resources.key?(logical_id) ? "#{stack_name}::#{logical_id}" : logical_id
                merged_resources[key] = res
              end
            end
            { 'Resources' => merged_resources }
          else
            Compiler::CloudFormation.compile(application)
          end
        end

        def parse_template(raw, path)
          parsed = if path.to_s.downcase.end_with?('.json')
                     JSON.parse(raw)
                   else
                     YAML.safe_load(raw, aliases: true)
                   end
          unless parsed.is_a?(Hash)
            raise ArgumentError, "Invalid CloudFormation template in #{path}: expected a mapping."
          end

          parsed
        rescue Psych::SyntaxError, JSON::ParserError => e
          raise ArgumentError, "Failed to parse CloudFormation template '#{path}': #{e.message}"
        end
      end

      def initialize(template:, application_name:, stage:, region:, template_source:, standard:, audited_at: nil)
        @template = template.is_a?(Hash) ? template : {}
        @resources = (@template['Resources'].is_a?(Hash) ? @template['Resources'] : {})
        @application_name = application_name
        @stage = stage
        @region = region
        @template_source = template_source
        @standard = standard
        @audited_at = (audited_at || Time.now.utc.iso8601).to_s
        @findings = []
      end

      def run
        audit_encryption
        audit_logging
        audit_least_privilege
        audit_public_access

        filtered = filter_by_standard(@findings)
        frameworks = resolved_framework_titles

        Report.new(
          application_name: @application_name,
          stage: @stage,
          region: @region,
          template_source: @template_source,
          standard: @standard,
          frameworks: frameworks,
          audited_at: @audited_at,
          resources_count: @resources.size,
          findings: filtered
        )
      end

      private

      def resolved_framework_titles
        return [FRAMEWORK_TITLES['cis'], FRAMEWORK_TITLES['pci-dss']] if @standard == 'all'

        [FRAMEWORK_TITLES.fetch(@standard)]
      end

      def filter_by_standard(findings)
        return findings if @standard == 'all'

        findings.select { |f| f.frameworks.include?(@standard) }
      end

      # ------------------------------------------------------------------
      # 1. Encryption Checks (CIS 2.1.1, 2.2.1, 2.4 / PCI-DSS 3.5.1)
      # ------------------------------------------------------------------

      def audit_encryption
        each_resource('AWS::EFS::FileSystem') { |id, res| check_efs_encryption(id, res) }
        each_resource('AWS::S3::Bucket') { |id, res| check_s3_encryption(id, res) }
        each_resource('AWS::SQS::Queue') { |id, res| check_sqs_encryption(id, res) }
        each_resource('AWS::SNS::Topic') { |id, res| check_sns_encryption(id, res) }
        each_resource('AWS::Lambda::Function') { |id, res| check_lambda_env_encryption(id, res) }
      end

      def check_efs_encryption(id, res)
        props = properties_of(res)
        encrypted = props['Encrypted'] == true
        kms_key = present_value?(props['KmsKeyId'])

        if !encrypted
          add_finding(
            rule_id: 'COMP-ENC-001',
            diagnostic_code: 'VLT-IAM-COMP-ENC001',
            category: :encryption,
            standards: ['CIS 2.1.1', 'PCI-DSS 3.5.1'],
            frameworks: %w[cis pci-dss],
            severity: :high,
            status: :fail,
            resource_id: id,
            resource_type: 'AWS::EFS::FileSystem',
            title: 'EFS Encryption at Rest',
            message: 'EFS FileSystem does not have encryption at rest enabled (Encrypted != true).',
            remediation: "Set `encrypted: true` and `kms_key_id: 'arn:aws:kms:...'` in the EFS mount definition " \
                         'in Veltrunodefile (or set Properties.Encrypted: true in CloudFormation).'
          )
        elsif !kms_key
          add_finding(
            rule_id: 'COMP-ENC-001',
            diagnostic_code: 'VLT-IAM-COMP-ENC001',
            category: :encryption,
            standards: ['CIS 2.1.1', 'PCI-DSS 3.5.1'],
            frameworks: %w[cis pci-dss],
            severity: :medium,
            status: :warn,
            resource_id: id,
            resource_type: 'AWS::EFS::FileSystem',
            title: 'EFS Encryption at Rest (CMK Recommended)',
            message: 'EFS FileSystem is encrypted with AWS-managed key; no customer-managed KMS key (KmsKeyId) is set.',
            remediation: "Specify `kms_key_id: 'arn:aws:kms:<region>:<account>:key/<id>'` on the EFS mount " \
                         'for customer-managed key rotation and audit control.'
          )
        else
          add_finding(
            rule_id: 'COMP-ENC-001',
            diagnostic_code: 'VLT-IAM-COMP-ENC001',
            category: :encryption,
            standards: ['CIS 2.1.1', 'PCI-DSS 3.5.1'],
            frameworks: %w[cis pci-dss],
            severity: :high,
            status: :pass,
            resource_id: id,
            resource_type: 'AWS::EFS::FileSystem',
            title: 'EFS Encryption at Rest',
            message: 'EFS FileSystem encryption at rest is enabled with a customer-managed KMS key.',
            remediation: 'No action required.'
          )
        end
      end

      def check_s3_encryption(id, res)
        props = properties_of(res)
        rules = props.dig('BucketEncryption', 'ServerSideEncryptionConfiguration')
        has_sse = rules.is_a?(Array) && !rules.empty?

        add_finding(
          rule_id: 'COMP-ENC-002',
          diagnostic_code: 'VLT-IAM-COMP-ENC002',
          category: :encryption,
          standards: ['CIS 2.1.1', 'PCI-DSS 3.5.1'],
          frameworks: %w[cis pci-dss],
          severity: :high,
          status: has_sse ? :pass : :fail,
          resource_id: id,
          resource_type: 'AWS::S3::Bucket',
          title: 'S3 Bucket Server-Side Encryption',
          message: if has_sse
                     'S3 Bucket configures ServerSideEncryptionConfiguration for encryption at rest.'
                   else
                     'S3 Bucket lacks BucketEncryption.ServerSideEncryptionConfiguration.'
                   end,
          remediation: 'Configure BucketEncryption.ServerSideEncryptionConfiguration with SSEAlgorithm: aws:kms ' \
                       '(or AES256) on the AWS::S3::Bucket resource.'
        )
      end

      def check_sqs_encryption(id, res)
        props = properties_of(res)
        encrypted = present_value?(props['KmsMasterKeyId']) || props['SqsManagedSseEnabled'] == true

        add_finding(
          rule_id: 'COMP-ENC-003',
          diagnostic_code: 'VLT-IAM-COMP-ENC003',
          category: :encryption,
          standards: ['CIS 2.4', 'PCI-DSS 3.5.1'],
          frameworks: %w[cis pci-dss],
          severity: :medium,
          status: encrypted ? :pass : :fail,
          resource_id: id,
          resource_type: 'AWS::SQS::Queue',
          title: 'SQS Queue Encryption at Rest',
          message: if encrypted
                     'SQS Queue encryption at rest is explicitly configured.'
                   else
                     'SQS Queue does not specify KmsMasterKeyId or SqsManagedSseEnabled.'
                   end,
          remediation: "Set `kms_master_key_id: 'alias/aws/sqs'` (or a customer-managed KMS key ARN) on the queue " \
                       'definition to enforce server-side encryption.'
        )
      end

      def check_sns_encryption(id, res)
        props = properties_of(res)
        encrypted = present_value?(props['KmsMasterKeyId'])

        add_finding(
          rule_id: 'COMP-ENC-003',
          diagnostic_code: 'VLT-IAM-COMP-ENC003',
          category: :encryption,
          standards: ['CIS 2.4', 'PCI-DSS 3.5.1'],
          frameworks: %w[cis pci-dss],
          severity: :medium,
          status: encrypted ? :pass : :fail,
          resource_id: id,
          resource_type: 'AWS::SNS::Topic',
          title: 'SNS Topic Encryption at Rest',
          message: if encrypted
                     'SNS Topic encryption at rest is configured with KmsMasterKeyId.'
                   else
                     'SNS Topic does not specify KmsMasterKeyId for message encryption.'
                   end,
          remediation: "Configure Properties.KmsMasterKeyId with a KMS key ARN or alias on #{id}."
        )
      end

      def check_lambda_env_encryption(id, res)
        props = properties_of(res)
        variables = props.dig('Environment', 'Variables')
        return unless variables.is_a?(Hash) && !variables.empty?

        plaintext_secrets = []
        variables.each do |k, v|
          next unless SENSITIVE_ENV_KEY_PATTERN.match?(k.to_s)
          next unless v.is_a?(String)
          next if DYNAMIC_REF_PATTERN.match?(v)

          plaintext_secrets << k.to_s
        end

        if !plaintext_secrets.empty?
          add_finding(
            rule_id: 'COMP-ENC-004',
            diagnostic_code: 'VLT-IAM-COMP-ENC004',
            category: :encryption,
            standards: ['CIS 2.2.1', 'PCI-DSS 3.5.1'],
            frameworks: %w[cis pci-dss],
            severity: :critical,
            status: :fail,
            resource_id: id,
            resource_type: 'AWS::Lambda::Function',
            title: 'Lambda Environment Variable Secret Protection',
            message: 'Potential plaintext secret(s) detected in Lambda environment variables: ' \
                     "#{plaintext_secrets.join(', ')}.",
            remediation: "Replace plaintext values with `secret('/path/to/secret')` or " \
                         "`secure_parameter('/path/to/param')` in Veltrunodefile so CloudFormation resolves them " \
                         'dynamically from Secrets Manager / SSM Parameter Store.',
            evidence: { 'sensitive_keys' => plaintext_secrets }
          )
        elsif !present_value?(props['KmsKeyArn'])
          add_finding(
            rule_id: 'COMP-ENC-004',
            diagnostic_code: 'VLT-IAM-COMP-ENC004',
            category: :encryption,
            standards: ['PCI-DSS 3.5.1'],
            frameworks: %w[pci-dss],
            severity: :low,
            status: :warn,
            resource_id: id,
            resource_type: 'AWS::Lambda::Function',
            title: 'Lambda Environment Variable KMS Key',
            message: 'Lambda function defines environment variables without a customer-managed KmsKeyArn.',
            remediation: 'Configure a customer-managed KMS key via KmsKeyArn for Lambda environment ' \
                         'variable encryption.'
          )
        else
          add_finding(
            rule_id: 'COMP-ENC-004',
            diagnostic_code: 'VLT-IAM-COMP-ENC004',
            category: :encryption,
            standards: ['CIS 2.2.1', 'PCI-DSS 3.5.1'],
            frameworks: %w[cis pci-dss],
            severity: :high,
            status: :pass,
            resource_id: id,
            resource_type: 'AWS::Lambda::Function',
            title: 'Lambda Environment Variable Secret Protection',
            message: 'No plaintext secrets detected and customer-managed KMS key is configured.',
            remediation: 'No action required.'
          )
        end
      end

      # ------------------------------------------------------------------
      # 2. Logging & Audit Retention Checks (CIS 3.1-3.4 / PCI-DSS 10.x)
      # ------------------------------------------------------------------

      def audit_logging
        each_resource('AWS::Logs::LogGroup') do |id, res|
          check_log_group_retention(id, res)
          check_log_group_kms(id, res)
        end

        each_resource('AWS::Lambda::Function') { |id, res| check_lambda_has_log_group(id, res) }
        each_resource('AWS::ApiGateway::Stage') { |id, res| check_api_stage_logging(id, res, 'AWS::ApiGateway::Stage') }
        each_resource('AWS::ApiGatewayV2::Stage') do |id, res|
          check_api_stage_logging(id, res, 'AWS::ApiGatewayV2::Stage')
        end
      end

      def check_log_group_retention(id, res)
        props = properties_of(res)
        retention = props['RetentionInDays']

        if retention.nil? || retention.to_i <= 0
          add_finding(
            rule_id: 'COMP-LOG-001',
            diagnostic_code: 'VLT-IAM-COMP-LOG001',
            category: :logging,
            standards: ['CIS 3.1', 'PCI-DSS 10.5.1'],
            frameworks: %w[cis pci-dss],
            severity: :high,
            status: :fail,
            resource_id: id,
            resource_type: 'AWS::Logs::LogGroup',
            title: 'CloudWatch LogGroup Retention Policy',
            message: 'CloudWatch LogGroup does not define RetentionInDays (logs may expire or grow unbounded).',
            remediation: 'Configure `defaults { logs retention_days: 365 }` (minimum 90 days for PCI-DSS 10.5.1) ' \
                         'in Veltrunodefile.'
          )
        elsif retention.to_i < PCI_MIN_LOG_RETENTION_DAYS
          add_finding(
            rule_id: 'COMP-LOG-001',
            diagnostic_code: 'VLT-IAM-COMP-LOG001',
            category: :logging,
            standards: ['CIS 3.1', 'PCI-DSS 10.5.1'],
            frameworks: %w[cis pci-dss],
            severity: :medium,
            status: :warn,
            resource_id: id,
            resource_type: 'AWS::Logs::LogGroup',
            title: 'CloudWatch LogGroup Retention Period (>= 90 Days)',
            message: "CloudWatch LogGroup retention is #{retention} days, which is below the 90-day minimum " \
                     'recommended for PCI-DSS 10.5.1 (365 days preferred).',
            remediation: "Increase `logs retention_days: 90` or `365` in Veltrunodefile for #{id}.",
            evidence: { 'retention_in_days' => retention.to_i }
          )
        else
          add_finding(
            rule_id: 'COMP-LOG-001',
            diagnostic_code: 'VLT-IAM-COMP-LOG001',
            category: :logging,
            standards: ['CIS 3.1', 'PCI-DSS 10.5.1'],
            frameworks: %w[cis pci-dss],
            severity: :high,
            status: :pass,
            resource_id: id,
            resource_type: 'AWS::Logs::LogGroup',
            title: 'CloudWatch LogGroup Retention Policy',
            message: "CloudWatch LogGroup retention is configured to #{retention} days (>= 90 days).",
            remediation: 'No action required.'
          )
        end
      end

      def check_log_group_kms(id, res)
        props = properties_of(res)
        has_kms = present_value?(props['KmsKeyId'])

        add_finding(
          rule_id: 'COMP-LOG-003',
          diagnostic_code: 'VLT-IAM-COMP-LOG003',
          category: :logging,
          standards: ['CIS 3.1', 'PCI-DSS 10.5'],
          frameworks: %w[cis pci-dss],
          severity: :low,
          status: has_kms ? :pass : :warn,
          resource_id: id,
          resource_type: 'AWS::Logs::LogGroup',
          title: 'CloudWatch LogGroup KMS Encryption',
          message: if has_kms
                     'CloudWatch LogGroup is encrypted with a customer-managed KMS key.'
                   else
                     'CloudWatch LogGroup does not specify a customer-managed KmsKeyId.'
                   end,
          remediation: "Attach a customer-managed KMS key via Properties.KmsKeyId on #{id} for audit log protection."
        )
      end

      def check_lambda_has_log_group(id, res)
        props = properties_of(res)
        fn_name = props['FunctionName']
        expected_base = id.sub(/Function\z/, '')

        has_log_group = @resources.any? do |lg_id, lg_res|
          next false unless lg_res.is_a?(Hash) && lg_res['Type'] == 'AWS::Logs::LogGroup'

          lg_name = properties_of(lg_res)['LogGroupName'].to_s
          lg_id == "#{expected_base}LogGroup" ||
            (fn_name.is_a?(String) && lg_name == "/aws/lambda/#{fn_name}") ||
            lg_id.downcase.include?(expected_base.downcase)
        end

        add_finding(
          rule_id: 'COMP-LOG-002',
          diagnostic_code: 'VLT-IAM-COMP-LOG002',
          category: :logging,
          standards: ['CIS 3.2', 'PCI-DSS 10.2'],
          frameworks: %w[cis pci-dss],
          severity: :medium,
          status: has_log_group ? :pass : :fail,
          resource_id: id,
          resource_type: 'AWS::Lambda::Function',
          title: 'Lambda Managed CloudWatch LogGroup',
          message: if has_log_group
                     'Lambda function has a corresponding managed AWS::Logs::LogGroup resource.'
                   else
                     'Lambda function has no managed AWS::Logs::LogGroup resource defined in the template.'
                   end,
          remediation: 'Define an explicit AWS::Logs::LogGroup with RetentionInDays for every Lambda function ' \
                       '(Veltrunode generates this automatically when `logs retention_days:` is set).'
        )
      end

      def check_api_stage_logging(id, res, type)
        props = properties_of(res)
        access_logs = props['AccessLogSetting'] || props['AccessLogSettings']
        enabled = access_logs.is_a?(Hash) && present_value?(access_logs['DestinationArn'])

        add_finding(
          rule_id: 'COMP-LOG-004',
          diagnostic_code: 'VLT-IAM-COMP-LOG004',
          category: :logging,
          standards: ['CIS 3.4', 'PCI-DSS 10.2.1'],
          frameworks: %w[cis pci-dss],
          severity: :medium,
          status: enabled ? :pass : :fail,
          resource_id: id,
          resource_type: type,
          title: 'API Gateway Access Logging',
          message: if enabled
                     'API Gateway stage has access logging configured with a destination log group.'
                   else
                     'API Gateway stage does not configure AccessLogSetting(s) with a DestinationArn.'
                   end,
          remediation: "Enable access logging on #{id} by specifying AccessLogSettings.DestinationArn and Format."
        )
      end

      # ------------------------------------------------------------------
      # 3. Least Privilege IAM Checks (CIS 1.16 / PCI-DSS 7.2.x)
      # ------------------------------------------------------------------

      def audit_least_privilege
        each_resource('AWS::IAM::Role') do |id, res|
          check_iam_role_policies(id, res)
          check_iam_role_managed_policies(id, res)
          check_iam_role_trust_policy(id, res)
        end

        each_resource('AWS::IAM::Policy') { |id, res| check_standalone_iam_policy(id, res, 'AWS::IAM::Policy') }
        each_resource('AWS::IAM::ManagedPolicy') do |id, res|
          check_standalone_iam_policy(id, res, 'AWS::IAM::ManagedPolicy')
        end
      end

      def check_iam_role_policies(id, res)
        props = properties_of(res)
        inline_policies = Array(props['Policies'])
        statements = inline_policies.flat_map { |p| extract_statements(p.is_a?(Hash) ? p['PolicyDocument'] : nil) }
        evaluate_policy_statements(id, 'AWS::IAM::Role', statements)
      end

      def check_standalone_iam_policy(id, res, type)
        props = properties_of(res)
        statements = extract_statements(props['PolicyDocument'])
        evaluate_policy_statements(id, type, statements)
      end

      def evaluate_policy_statements(id, type, statements)
        wildcard_actions = []
        broad_pass_role = false
        broad_write_actions = []

        statements.each do |stmt|
          next unless stmt.is_a?(Hash) && stmt['Effect'].to_s.casecmp('Allow').zero?

          actions = Array(stmt['Action']).map(&:to_s)
          resources = Array(stmt['Resource'])
          has_wildcard_resource = resources.any? { |r| r == '*' }

          actions.each do |action|
            wildcard_actions << action if action == '*' || action.end_with?(':*')

            next unless has_wildcard_resource

            if action.casecmp('iam:PassRole').zero?
              broad_pass_role = true
            elsif write_action?(action)
              broad_write_actions << action
            end
          end
        end

        wildcard_actions.uniq!
        broad_write_actions.uniq!

        add_finding(
          rule_id: 'COMP-IAM-001',
          diagnostic_code: 'VLT-IAM-COMP-IAM001',
          category: :least_privilege,
          standards: ['CIS 1.16', 'PCI-DSS 7.2.2'],
          frameworks: %w[cis pci-dss],
          severity: :critical,
          status: wildcard_actions.empty? ? :pass : :fail,
          resource_id: id,
          resource_type: type,
          title: 'IAM Policy Wildcard Action Restriction',
          message: if wildcard_actions.empty?
                     'IAM policy defines explicit actions without wildcard (* or service:*) grants.'
                   else
                     "IAM policy grants wildcard action(s): #{wildcard_actions.join(', ')}."
                   end,
          remediation: 'Replace wildcard IAM actions with explicit minimum actions ' \
                       '(use `veltrunode iam infer` or `infer_permissions true` to derive least-privilege actions).',
          evidence: wildcard_actions.empty? ? {} : { 'wildcard_actions' => wildcard_actions }
        )

        if broad_pass_role
          add_finding(
            rule_id: 'COMP-IAM-004',
            diagnostic_code: 'VLT-IAM-COMP-IAM004',
            category: :least_privilege,
            standards: ['CIS 1.16', 'PCI-DSS 7.2.2'],
            frameworks: %w[cis pci-dss],
            severity: :critical,
            status: :fail,
            resource_id: id,
            resource_type: type,
            title: 'IAM Resource Scope for Privileged Actions',
            message: "IAM policy allows 'iam:PassRole' on Resource '*'.",
            remediation: "Scope iam:PassRole to specific role ARNs and add Condition `iam:PassedToService` on #{id}."
          )
        elsif !broad_write_actions.empty?
          add_finding(
            rule_id: 'COMP-IAM-004',
            diagnostic_code: 'VLT-IAM-COMP-IAM004',
            category: :least_privilege,
            standards: ['CIS 1.16', 'PCI-DSS 7.2.2'],
            frameworks: %w[cis pci-dss],
            severity: :medium,
            status: :warn,
            resource_id: id,
            resource_type: type,
            title: 'IAM Resource Scope for Mutating Actions',
            message: "Mutating IAM action(s) granted on Resource '*': #{broad_write_actions.first(5).join(', ')}.",
            remediation: "Restrict Resource ARNs for #{broad_write_actions.first(5).join(', ')} to specific " \
                         'target resources instead of `*`.',
            evidence: { 'broad_write_actions' => broad_write_actions }
          )
        else
          add_finding(
            rule_id: 'COMP-IAM-004',
            diagnostic_code: 'VLT-IAM-COMP-IAM004',
            category: :least_privilege,
            standards: ['CIS 1.16', 'PCI-DSS 7.2.2'],
            frameworks: %w[cis pci-dss],
            severity: :medium,
            status: :pass,
            resource_id: id,
            resource_type: type,
            title: 'IAM Resource Scope for Privileged Actions',
            message: 'No mutating or PassRole actions are granted on unrestricted Resource `*`.',
            remediation: 'No action required.'
          )
        end
      end

      def check_iam_role_managed_policies(id, res)
        props = properties_of(res)
        managed = Array(props['ManagedPolicyArns']).map(&:to_s)
        risky = managed.select { |arn| ADMIN_MANAGED_POLICIES.any? { |name| arn.end_with?("/#{name}") } }

        add_finding(
          rule_id: 'COMP-IAM-002',
          diagnostic_code: 'VLT-IAM-COMP-IAM002',
          category: :least_privilege,
          standards: ['CIS 1.16', 'PCI-DSS 7.2.1'],
          frameworks: %w[cis pci-dss],
          severity: :critical,
          status: risky.empty? ? :pass : :fail,
          resource_id: id,
          resource_type: 'AWS::IAM::Role',
          title: 'IAM Administrative Managed Policy Restriction',
          message: if risky.empty?
                     'IAM Role does not attach over-privileged administrative managed policies.'
                   else
                     "IAM Role attaches over-privileged managed policy: #{risky.join(', ')}."
                   end,
          remediation: 'Detach administrative managed policies (AdministratorAccess / PowerUserAccess / ' \
                       'IAMFullAccess) and replace them with task-scoped inline policies.',
          evidence: risky.empty? ? {} : { 'risky_managed_policies' => risky }
        )
      end

      def check_iam_role_trust_policy(id, res)
        props = properties_of(res)
        statements = extract_statements(props['AssumeRolePolicyDocument'])
        overly_permissive = statements.any? do |stmt|
          next false unless stmt.is_a?(Hash) && stmt['Effect'].to_s.casecmp('Allow').zero?

          principal = stmt['Principal']
          has_condition = stmt['Condition'].is_a?(Hash) && !stmt['Condition'].empty?
          wildcard_principal?(principal) && !has_condition
        end

        add_finding(
          rule_id: 'COMP-IAM-003',
          diagnostic_code: 'VLT-IAM-COMP-IAM003',
          category: :least_privilege,
          standards: ['CIS 1.16', 'PCI-DSS 7.2.2'],
          frameworks: %w[cis pci-dss],
          severity: :critical,
          status: overly_permissive ? :fail : :pass,
          resource_id: id,
          resource_type: 'AWS::IAM::Role',
          title: 'IAM Role Trust Policy Principal Restriction',
          message: if overly_permissive
                     'AssumeRolePolicyDocument allows wildcard Principal (`*`) without Condition constraints.'
                   else
                     'AssumeRolePolicyDocument scopes Principal cleanly without unrestricted wildcards.'
                   end,
          remediation: "Restrict AssumeRolePolicyDocument Principal on #{id} to explicit AWS services, accounts, " \
                       'or OIDC providers with strict `Condition` constraints.'
        )
      end

      # ------------------------------------------------------------------
      # 4. Public Access Blocking Checks (CIS 2.1.5, 5.x / PCI-DSS 1.x)
      # ------------------------------------------------------------------

      def audit_public_access
        each_resource('AWS::S3::Bucket') { |id, res| check_s3_public_access(id, res) }
        each_resource('AWS::EC2::SecurityGroup') { |id, res| check_security_group_ingress(id, res) }
        each_resource('AWS::EC2::SecurityGroupIngress') { |id, res| check_standalone_sg_ingress(id, res) }
        each_resource('AWS::Lambda::Url') { |id, res| check_lambda_url_public_access(id, res) }
        each_resource('AWS::Lambda::Permission') { |id, res| check_lambda_permission_public_access(id, res) }
        each_resource('AWS::SQS::QueuePolicy') { |id, res| check_resource_policy_public(id, res, 'AWS::SQS::QueuePolicy') }
        each_resource('AWS::SNS::TopicPolicy') { |id, res| check_resource_policy_public(id, res, 'AWS::SNS::TopicPolicy') }
      end

      def check_s3_public_access(id, res)
        props = properties_of(res)
        pab = props['PublicAccessBlockConfiguration']
        required_flags = %w[BlockPublicAcls BlockPublicPolicy IgnorePublicAcls RestrictPublicBuckets]
        pab_complete = pab.is_a?(Hash) && required_flags.all? { |flag| pab[flag] == true }
        public_acl = PUBLIC_S3_ACLS.include?(props['AccessControl'].to_s)

        if public_acl || !pab_complete
          reasons = []
          reasons << "AccessControl is public (#{props['AccessControl']})" if public_acl
          reasons << 'PublicAccessBlockConfiguration does not set all 4 block flags to true' unless pab_complete

          add_finding(
            rule_id: 'COMP-PUB-001',
            diagnostic_code: 'VLT-IAM-COMP-PUB001',
            category: :public_access,
            standards: ['CIS 2.1.5', 'PCI-DSS 1.3.1'],
            frameworks: %w[cis pci-dss],
            severity: :critical,
            status: :fail,
            resource_id: id,
            resource_type: 'AWS::S3::Bucket',
            title: 'S3 Bucket Public Access Block',
            message: "S3 Bucket public access is not fully blocked: #{reasons.join('; ')}.",
            remediation: 'Remove public AccessControl ACLs and set PublicAccessBlockConfiguration ' \
                         '(BlockPublicAcls, BlockPublicPolicy, IgnorePublicAcls, RestrictPublicBuckets) to true.'
          )
        else
          add_finding(
            rule_id: 'COMP-PUB-001',
            diagnostic_code: 'VLT-IAM-COMP-PUB001',
            category: :public_access,
            standards: ['CIS 2.1.5', 'PCI-DSS 1.3.1'],
            frameworks: %w[cis pci-dss],
            severity: :critical,
            status: :pass,
            resource_id: id,
            resource_type: 'AWS::S3::Bucket',
            title: 'S3 Bucket Public Access Block',
            message: 'S3 Bucket enables all PublicAccessBlockConfiguration protections with no public ACL.',
            remediation: 'No action required.'
          )
        end
      end

      def check_security_group_ingress(id, res)
        props = properties_of(res)
        rules = Array(props['SecurityGroupIngress'])
        evaluate_sg_ingress_rules(id, 'AWS::EC2::SecurityGroup', rules)
      end

      def check_standalone_sg_ingress(id, res)
        props = properties_of(res)
        evaluate_sg_ingress_rules(id, 'AWS::EC2::SecurityGroupIngress', [props])
      end

      def evaluate_sg_ingress_rules(id, type, rules)
        critical_open = []
        other_open = []

        rules.each do |rule|
          next unless rule.is_a?(Hash)

          cidr = rule['CidrIp'].to_s
          cidr6 = rule['CidrIpv6'].to_s
          next unless cidr == '0.0.0.0/0' || cidr6 == '::/0'

          from_port = rule['FromPort']&.to_i
          to_port = rule['ToPort']&.to_i
          proto = rule['IpProtocol'].to_s

          if proto == '-1' || covers_restricted_port?(from_port, to_port)
            critical_open << "#{proto}:#{from_port || 'all'}-#{to_port || 'all'} (#{cidr.empty? ? cidr6 : cidr})"
          else
            other_open << "#{proto}:#{from_port}-#{to_port} (#{cidr.empty? ? cidr6 : cidr})"
          end
        end

        if !critical_open.empty?
          add_finding(
            rule_id: 'COMP-PUB-002',
            diagnostic_code: 'VLT-IAM-COMP-PUB002',
            category: :public_access,
            standards: ['CIS 5.2', 'PCI-DSS 1.2.1'],
            frameworks: %w[cis pci-dss],
            severity: :critical,
            status: :fail,
            resource_id: id,
            resource_type: type,
            title: 'Security Group Unrestricted Public Ingress',
            message: 'Security group allows unrestricted public ingress to sensitive port(s): ' \
                     "#{critical_open.join(', ')}.",
            remediation: "Restrict ingress on #{id} to specific Security Group IDs (SourceSecurityGroupId) " \
                         'or private VPC CIDR ranges instead of 0.0.0.0/0 or ::/0.',
            evidence: { 'open_rules' => critical_open }
          )
        elsif !other_open.empty?
          add_finding(
            rule_id: 'COMP-PUB-002',
            diagnostic_code: 'VLT-IAM-COMP-PUB002',
            category: :public_access,
            standards: ['CIS 5.2', 'PCI-DSS 1.2.1'],
            frameworks: %w[cis pci-dss],
            severity: :medium,
            status: :warn,
            resource_id: id,
            resource_type: type,
            title: 'Security Group Public Ingress Review',
            message: "Security group permits public ingress from 0.0.0.0/0 or ::/0: #{other_open.join(', ')}.",
            remediation: "Verify whether public internet access is strictly required on #{id}; otherwise narrow " \
                         'CidrIp to trusted corporate or ALB/VPC CIDRs.',
            evidence: { 'open_rules' => other_open }
          )
        else
          add_finding(
            rule_id: 'COMP-PUB-002',
            diagnostic_code: 'VLT-IAM-COMP-PUB002',
            category: :public_access,
            standards: ['CIS 5.2', 'PCI-DSS 1.2.1'],
            frameworks: %w[cis pci-dss],
            severity: :high,
            status: :pass,
            resource_id: id,
            resource_type: type,
            title: 'Security Group Unrestricted Public Ingress',
            message: 'Security group does not expose unrestricted 0.0.0.0/0 or ::/0 ingress rules.',
            remediation: 'No action required.'
          )
        end
      end

      def check_lambda_url_public_access(id, res)
        props = properties_of(res)
        auth_type = props['AuthType'].to_s.upcase
        is_public = auth_type == 'NONE'

        add_finding(
          rule_id: 'COMP-PUB-003',
          diagnostic_code: 'VLT-IAM-COMP-PUB003',
          category: :public_access,
          standards: ['CIS 2.1.5', 'PCI-DSS 1.3.1'],
          frameworks: %w[cis pci-dss],
          severity: :high,
          status: is_public ? :fail : :pass,
          resource_id: id,
          resource_type: 'AWS::Lambda::Url',
          title: 'Lambda Function URL Authentication',
          message: if is_public
                     'Lambda Function URL is publicly exposed without authentication (AuthType: NONE).'
                   else
                     "Lambda Function URL enforces authentication (AuthType: #{auth_type})."
                   end,
          remediation: 'Change `function_url auth_type: :aws_iam` in Veltrunodefile (or front the function ' \
                       'with an authenticated API Gateway + AWS WAF).'
        )
      end

      def check_lambda_permission_public_access(id, res)
        props = properties_of(res)
        principal = props['Principal'].to_s
        scoped = present_value?(props['SourceAccount']) ||
                 present_value?(props['SourceArn']) ||
                 present_value?(props['PrincipalOrgID'])
        is_public = principal == '*' && !scoped

        add_finding(
          rule_id: 'COMP-PUB-003',
          diagnostic_code: 'VLT-IAM-COMP-PUB003',
          category: :public_access,
          standards: ['CIS 2.1.5', 'PCI-DSS 1.3.1'],
          frameworks: %w[cis pci-dss],
          severity: :high,
          status: is_public ? :fail : :pass,
          resource_id: id,
          resource_type: 'AWS::Lambda::Permission',
          title: 'Lambda Resource Policy Public Invocation',
          message: if is_public
                     "Lambda Permission grants unrestricted invocation to Principal '*' " \
                       'without SourceArn/SourceAccount.'
                   else
                     'Lambda Permission scopes Principal or SourceArn/SourceAccount appropriately.'
                   end,
          remediation: "Restrict Principal on #{id} to a specific AWS service/account or add SourceArn / " \
                       'PrincipalOrgID conditions.'
        )
      end

      def check_resource_policy_public(id, res, type)
        props = properties_of(res)
        statements = extract_statements(props['PolicyDocument'])
        public_allow = statements.any? do |stmt|
          next false unless stmt.is_a?(Hash) && stmt['Effect'].to_s.casecmp('Allow').zero?

          has_condition = stmt['Condition'].is_a?(Hash) && !stmt['Condition'].empty?
          wildcard_principal?(stmt['Principal']) && !has_condition
        end

        add_finding(
          rule_id: 'COMP-PUB-004',
          diagnostic_code: 'VLT-IAM-COMP-PUB004',
          category: :public_access,
          standards: ['CIS 5.1', 'PCI-DSS 1.3.2'],
          frameworks: %w[cis pci-dss],
          severity: :high,
          status: public_allow ? :fail : :pass,
          resource_id: id,
          resource_type: type,
          title: 'Messaging Resource Policy Public Access',
          message: if public_allow
                     "#{type} allows wildcard Principal (`*`) without Condition restrictions."
                   else
                     "#{type} does not allow unrestricted public access."
                   end,
          remediation: "Replace Principal `*` on #{id} with explicit AWS account/service principals or add " \
                       'strict `aws:SourceAccount` / `aws:SourceArn` conditions.'
        )
      end

      # ------------------------------------------------------------------
      # Helpers
      # ------------------------------------------------------------------

      def each_resource(type)
        @resources.keys.sort.each do |id|
          res = @resources[id]
          next unless res.is_a?(Hash) && res['Type'] == type

          yield id, res
        end
      end

      def properties_of(res)
        props = res['Properties']
        props.is_a?(Hash) ? props : {}
      end

      def present_value?(val)
        case val
        when nil then false
        when String then !val.strip.empty?
        when Hash, Array then !val.empty?
        else true
        end
      end

      def extract_statements(doc)
        return [] unless doc.is_a?(Hash)

        raw = doc['Statement']
        raw.is_a?(Array) ? raw : [raw].compact
      end

      def wildcard_principal?(principal)
        return true if principal == '*'
        return false unless principal.is_a?(Hash)

        principal.values.any? do |v|
          Array(v).any? { |entry| entry.to_s.strip == '*' }
        end
      end

      def write_action?(action)
        verb = action.to_s.split(':', 2)[1].to_s.downcase
        return false if verb.empty?

        WRITE_ACTION_PREFIXES.any? { |prefix| verb.start_with?(prefix) }
      end

      def covers_restricted_port?(from_port, to_port)
        return true if from_port.nil? || to_port.nil?

        low, high = from_port <= to_port ? [from_port, to_port] : [to_port, from_port]
        RESTRICTED_INGRESS_PORTS.any? { |port| port.between?(low, high) }
      end

      def add_finding(**)
        @findings << Finding.new(**)
      end
    end
  end
end
