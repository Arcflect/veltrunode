# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'yaml'
require 'tmpdir'
require 'stringio'
require 'veltrunode/iam/oidc_setup'
require 'veltrunode/cli'

RSpec.describe Veltrunode::IAM::OidcSetup do
  describe '.generate for GitHub Actions' do
    let(:result) do
      described_class.generate(
        provider: 'github',
        repo: 'acme-corp/billing-service',
        branches: ['main'],
        bucket: 'acme-veltrunode-artifacts',
        region: 'ap-northeast-1'
      )
    end

    it 'generates a valid CloudFormation template with OIDC provider and IAM role' do
      parsed = YAML.safe_load(result.template_yaml)

      expect(parsed['AWSTemplateFormatVersion']).to eq('2010-09-09')
      expect(parsed['Description']).to include('GitHub Actions')
      expect(parsed['Description']).to include('acme-corp/billing-service')
      expect(parsed['Parameters']['ArtifactBucket']['Default']).to eq('acme-veltrunode-artifacts')
      expect(parsed['Parameters']['StackNamePrefix']['Default']).to eq('billing-service')
      expect(parsed['Parameters']['RoleName']['Default']).to eq('billing-service-ci-deploy-role')
      expect(parsed['Parameters']['CreateOidcProvider']['Default']).to eq('true')

      provider_res = parsed['Resources']['OidcIdentityProvider']
      expect(provider_res['Type']).to eq('AWS::IAM::OIDCProvider')
      expect(provider_res['Condition']).to eq('ShouldCreateOidcProvider')
      expect(provider_res['Properties']['Url']).to eq('https://token.actions.githubusercontent.com')
      expect(provider_res['Properties']['ClientIdList']).to eq(['sts.amazonaws.com'])
      expect(provider_res['Properties']['ThumbprintList']).to eq(described_class::GITHUB_DEFAULT_THUMBPRINTS)

      role_res = parsed['Resources']['CiDeployRole']
      expect(role_res['Type']).to eq('AWS::IAM::Role')
      expect(role_res['Properties']['MaxSessionDuration']).to eq(3600)

      expect(parsed['Outputs'].keys).to contain_exactly('DeployRoleArn', 'DeployRoleName', 'OidcProviderArn')
    end

    it 'creates a strict StringEquals trust policy scoped to repository and branch' do
      stmt = result.trust_policy['Statement'].first

      expect(stmt['Effect']).to eq('Allow')
      expect(stmt['Action']).to eq('sts:AssumeRoleWithWebIdentity')
      expect(stmt['Condition']).to eq(
        'StringEquals' => {
          'token.actions.githubusercontent.com:aud' => 'sts.amazonaws.com',
          'token.actions.githubusercontent.com:sub' => 'repo:acme-corp/billing-service:ref:refs/heads/main'
        }
      )
      expect(result.subject_claims).to eq(['repo:acme-corp/billing-service:ref:refs/heads/main'])
    end

    it 'generates a least-privilege deployment policy without wildcard actions' do
      statements = result.deployment_policy['Statement']
      all_actions = statements.flat_map { |s| Array(s['Action']) }

      expect(all_actions).not_to be_empty
      expect(all_actions).not_to include('*')
      expect(all_actions.none? { |a| a.include?('*') }).to be(true)

      # Ensure iam:PassRole is strictly restricted via iam:PassedToService
      pass_role_stmt = statements.find { |s| Array(s['Action']).include?('iam:PassRole') }
      expect(pass_role_stmt).not_to be_nil
      expect(pass_role_stmt.dig('Condition', 'StringEquals', 'iam:PassedToService')).to include(
        'lambda.amazonaws.com',
        'scheduler.amazonaws.com'
      )
      expect(pass_role_stmt['Resource']).to eq(
        'Fn::Sub' => 'arn:${AWS::Partition}:iam::${AWS::AccountId}:role/${StackNamePrefix}*'
      )

      # Ensure S3 bucket access is scoped to ArtifactBucket parameter
      s3_stmt = statements.find { |s| s['Sid'] == 'ArtifactBucketAccess' }
      expect(s3_stmt['Action']).to include('s3:GetObject', 's3:PutObject')
      expect(s3_stmt['Resource']).to eq(
        [
          { 'Fn::Sub' => 'arn:${AWS::Partition}:s3:::${ArtifactBucket}' },
          { 'Fn::Sub' => 'arn:${AWS::Partition}:s3:::${ArtifactBucket}/*' }
        ]
      )

      # Ensure CloudFormation deployment is scoped to StackNamePrefix
      cfn_stmt = statements.find { |s| s['Sid'] == 'CloudFormationStackDeployment' }
      expect(cfn_stmt['Action']).to include('cloudformation:CreateChangeSet', 'cloudformation:ExecuteChangeSet')
      expect(cfn_stmt['Resource']).to eq(
        'Fn::Sub' => 'arn:${AWS::Partition}:cloudformation:${AWS::Region}:${AWS::AccountId}:' \
                     'stack/${StackNamePrefix}*/*'
      )
    end

    it 'generates a valid GitHub Actions workflow snippet' do
      snippet_yaml = YAML.safe_load(result.ci_snippet)

      expect(snippet_yaml['permissions']).to eq('id-token' => 'write', 'contents' => 'read')
      steps = snippet_yaml.dig('jobs', 'deploy', 'steps')
      aws_step = steps.find { |s| s['uses'] == 'aws-actions/configure-aws-credentials@v4' }
      expect(aws_step).not_to be_nil
      expect(aws_step.dig('with', 'aws-region')).to eq('ap-northeast-1')
      expect(aws_step.dig('with', 'role-to-assume')).to eq('${{ secrets.AWS_DEPLOY_ROLE_ARN }}')
    end

    it 'supports multiple branches, environments, tags, and pull requests' do
      multi = described_class.generate(
        provider: 'github',
        repo: 'acme-corp/billing-service',
        branches: %w[main staging],
        environments: ['production'],
        tags: ['v*'],
        allow_pull_requests: true
      )

      expect(multi.subject_claims).to contain_exactly(
        'repo:acme-corp/billing-service:ref:refs/heads/main',
        'repo:acme-corp/billing-service:ref:refs/heads/staging',
        'repo:acme-corp/billing-service:environment:production',
        'repo:acme-corp/billing-service:ref:refs/tags/v*',
        'repo:acme-corp/billing-service:pull_request'
      )

      condition = multi.trust_policy['Statement'].first['Condition']
      expect(condition['StringEquals']).to eq(
        'token.actions.githubusercontent.com:aud' => 'sts.amazonaws.com'
      )
      expect(condition['StringLike']['token.actions.githubusercontent.com:sub']).to eq(multi.subject_claims)

      snippet_yaml = YAML.safe_load(multi.ci_snippet)
      expect(snippet_yaml.dig('jobs', 'deploy', 'environment')).to eq('production')
    end

    it 'supports environment-only restriction without defaulting to main branch' do
      env_only = described_class.generate(
        provider: 'github',
        repo: 'acme-corp/billing-service',
        environments: ['production']
      )

      expect(env_only.subject_claims).to eq(['repo:acme-corp/billing-service:environment:production'])
      condition = env_only.trust_policy['Statement'].first['Condition']
      expect(condition['StringEquals']['token.actions.githubusercontent.com:sub']).to eq(
        'repo:acme-corp/billing-service:environment:production'
      )
    end
  end

  describe '.generate for GitLab CI' do
    it 'supports nested GitLab project paths and default gitlab.com host' do
      result = described_class.generate(
        provider: 'gitlab',
        repo: 'platform/payments/orders-lambda',
        branches: ['main']
      )

      provider_res = result.template['Resources']['OidcIdentityProvider']
      expect(provider_res['Properties']['Url']).to eq('https://gitlab.com')
      expect(provider_res['Properties']['ClientIdList']).to eq(['https://gitlab.com'])

      condition = result.trust_policy['Statement'].first['Condition']
      expect(condition['StringEquals']).to eq(
        'gitlab.com:aud' => 'https://gitlab.com',
        'gitlab.com:sub' => 'project_path:platform/payments/orders-lambda:ref_type:branch:ref:main'
      )

      snippet_yaml = YAML.safe_load(result.ci_snippet)
      expect(snippet_yaml.dig('veltrunode_deploy', 'id_tokens', 'GITLAB_OIDC_TOKEN', 'aud')).to eq(
        'https://gitlab.com'
      )
    end

    it 'supports self-hosted GitLab host, custom thumbprint, and environment condition' do
      custom_thumb = 'a' * 40
      result = described_class.generate(
        provider: 'gitlab-ci',
        repo: 'infra/veltrunode-app',
        gitlab_host: 'https://gitlab.internal.example.com/',
        branches: ['production'],
        environments: ['prod'],
        thumbprints: [custom_thumb]
      )

      provider_res = result.template['Resources']['OidcIdentityProvider']
      expect(provider_res['Properties']['Url']).to eq('https://gitlab.internal.example.com')
      expect(provider_res['Properties']['ClientIdList']).to eq(['https://gitlab.internal.example.com'])
      expect(provider_res['Properties']['ThumbprintList']).to eq([custom_thumb])

      condition = result.trust_policy['Statement'].first['Condition']
      expect(condition['StringEquals']).to eq(
        'gitlab.internal.example.com:aud' => 'https://gitlab.internal.example.com',
        'gitlab.internal.example.com:sub' => 'project_path:infra/veltrunode-app:ref_type:branch:ref:production',
        'gitlab.internal.example.com:environment' => 'prod'
      )

      snippet_yaml = YAML.safe_load(result.ci_snippet)
      expect(snippet_yaml.dig('veltrunode_deploy', 'environment', 'name')).to eq('prod')
    end
  end

  describe 'provider reuse and read-only policy modes' do
    it 'omits AWS::IAM::OIDCProvider when existing_provider_arn is specified' do
      arn = 'arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com'
      result = described_class.generate(
        provider: 'github',
        repo: 'owner/repo',
        existing_provider_arn: arn
      )

      expect(result.template['Resources']).not_to have_key('OidcIdentityProvider')
      expect(result.template).not_to have_key('Conditions')
      expect(result.trust_policy['Statement'].first['Principal']['Federated']).to eq(arn)
      expect(result.template['Outputs']['OidcProviderArn']['Value']).to eq(arn)
    end

    it 'omits AWS::IAM::OIDCProvider and uses account-scoped ARN when create_provider is false' do
      result = described_class.generate(
        provider: 'github',
        repo: 'owner/repo',
        create_provider: false
      )

      expect(result.template['Resources']).not_to have_key('OidcIdentityProvider')
      expect(result.trust_policy['Statement'].first['Principal']['Federated']).to eq(
        'Fn::Sub' => 'arn:${AWS::Partition}:iam::${AWS::AccountId}:oidc-provider/token.actions.githubusercontent.com'
      )
    end

    it 'generates a read-only inspection policy without mutating actions when policy_mode is readonly' do
      result = described_class.generate(
        provider: 'github',
        repo: 'owner/repo',
        policy_mode: 'readonly'
      )

      expect(result.config.role_name).to eq('repo-ci-readonly-role')
      expect(result.template['Parameters']).not_to have_key('ArtifactBucket')

      policy_entry = result.template['Resources']['CiDeployRole']['Properties']['Policies'].first
      expect(policy_entry['PolicyName']).to eq('VeltrunodeReadOnlyInspectPolicy')

      actions = result.deployment_policy['Statement'].flat_map { |s| Array(s['Action']) }
      expect(actions).to include('cloudformation:DescribeStacks', 'cloudformation:DetectStackDrift',
                                 'sts:GetCallerIdentity')
      expect(actions).not_to include('cloudformation:CreateStack', 'cloudformation:DeleteStack',
                                     'iam:CreateRole', 'iam:PassRole', 's3:PutObject')
    end
  end

  describe 'input validation' do
    it 'raises ArgumentError when provider is missing or unsupported' do
      expect { described_class.generate(provider: nil, repo: 'owner/repo') }
        .to raise_error(ArgumentError, /--provider/)
      expect { described_class.generate(provider: 'bitbucket', repo: 'owner/repo') }
        .to raise_error(ArgumentError, /Unsupported OIDC provider/)
    end

    it 'raises ArgumentError for missing, malformed, or wildcard repositories' do
      expect { described_class.generate(provider: 'github', repo: nil) }
        .to raise_error(ArgumentError, /--repo/)
      expect { described_class.generate(provider: 'github', repo: 'only-one-segment') }
        .to raise_error(ArgumentError, %r{owner/repo})
      expect { described_class.generate(provider: 'github', repo: '*/*') }
        .to raise_error(ArgumentError, /Wildcard repository/)
      expect { described_class.generate(provider: 'github', repo: 'owner/*') }
        .to raise_error(ArgumentError, /Wildcard repository/)
    end

    it 'raises ArgumentError for invalid existing_provider_arn, session duration, or thumbprint' do
      expect do
        described_class.generate(provider: 'github', repo: 'owner/repo', existing_provider_arn: 'invalid-arn')
      end.to raise_error(ArgumentError, /--existing-provider-arn/)

      expect do
        described_class.generate(provider: 'github', repo: 'owner/repo', max_session_duration: 600)
      end.to raise_error(ArgumentError, /--max-session-duration/)

      expect do
        described_class.generate(provider: 'github', repo: 'owner/repo', thumbprints: ['not-a-sha1'])
      end.to raise_error(ArgumentError, /thumbprint/i)
    end
  end

  describe 'CLI integration (veltrunode oidc setup)' do
    let(:stdout) { StringIO.new }
    let(:stderr) { StringIO.new }

    before do
      allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
      allow($stdout).to receive(:print) { |val| stdout.print(val) }
      allow($stdout).to receive(:flush)
      allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
    end

    def run_cli(args)
      stdout.truncate(0)
      stdout.rewind
      stderr.truncate(0)
      stderr.rewind
      Veltrunode::CLI::Router.run(args)
    end

    it 'outputs valid CloudFormation YAML to stdout without requiring a Veltrunodefile' do
      Dir.mktmpdir do |tmpdir|
        Dir.chdir(tmpdir) do
          code = run_cli(%w[oidc setup --provider github --repo acme/api-service])
          expect(code).to eq(0)

          parsed = YAML.safe_load(stdout.string)
          expect(parsed['AWSTemplateFormatVersion']).to eq('2010-09-09')
          expect(parsed['Resources']).to have_key('OidcIdentityProvider')
          expect(parsed['Resources']).to have_key('CiDeployRole')
          sub = parsed.dig('Resources', 'CiDeployRole', 'Properties', 'AssumeRolePolicyDocument',
                           'Statement', 0, 'Condition', 'StringEquals',
                           'token.actions.githubusercontent.com:sub')
          expect(sub).to eq('repo:acme/api-service:ref:refs/heads/main')
        end
      end
    end

    it 'writes template file and displays summary with CI snippet when --output is given' do
      Dir.mktmpdir do |tmpdir|
        out_path = File.join(tmpdir, 'infra', 'ci-oidc.yml')
        code = run_cli([
                         'oidc', 'setup',
                         '--provider', 'github',
                         '--repo', 'acme/api-service',
                         '--branch', 'main',
                         '--branch', 'release/*',
                         '--environment', 'production',
                         '--role-name', 'acme-prod-ci-role',
                         '--stack-prefix', 'acme-api',
                         '--bucket', 'acme-deploy-artifacts',
                         '--output', out_path
                       ])

        expect(code).to eq(0)
        expect(File.exist?(out_path)).to be(true)

        written = YAML.safe_load_file(out_path)
        expect(written['Parameters']['RoleName']['Default']).to eq('acme-prod-ci-role')
        expect(written['Parameters']['StackNamePrefix']['Default']).to eq('acme-api')
        expect(written['Parameters']['ArtifactBucket']['Default']).to eq('acme-deploy-artifacts')

        expect(stdout.string).to include('Veltrunode CI OIDC Role Setup (GitHub Actions)')
        expect(stdout.string).to include("Template Written:  #{File.expand_path(out_path)}")
        expect(stdout.string).to include('repo:acme/api-service:ref:refs/heads/main')
        expect(stdout.string).to include('repo:acme/api-service:ref:refs/heads/release/*')
        expect(stdout.string).to include('repo:acme/api-service:environment:production')
        expect(stdout.string).to include('aws-actions/configure-aws-credentials@v4')
      end
    end

    it 'outputs structured JSON conforming to the common CLI JSON schema' do
      Dir.mktmpdir do |tmpdir|
        Dir.chdir(tmpdir) do
          code = run_cli(%w[
                           oidc setup
                           --provider gitlab
                           --repo platform/core-worker
                           --gitlab-host gitlab.example.com
                           --branch main
                           --format json
                         ])

          expect(code).to eq(0)
          json = JSON.parse(stdout.string)
          expect(json.keys).to contain_exactly('command', 'status', 'diagnostics', 'data')
          expect(json['command']).to eq('oidc setup')
          expect(json['status']).to eq('success')
          expect(json['data']['provider']).to eq('gitlab')
          expect(json['data']['provider_url']).to eq('https://gitlab.example.com')
          expect(json['data']['subject_claims']).to eq(
            ['project_path:platform/core-worker:ref_type:branch:ref:main']
          )
          expect(YAML.safe_load(json['data']['template_yaml'])['Resources']).to have_key('CiDeployRole')
          expect(json['data']['ci_snippet']).to include('GITLAB_OIDC_TOKEN')
        end
      end
    end

    it 'outputs only the CI workflow snippet when --snippet is passed' do
      code = run_cli(%w[oidc setup --provider github --repo acme/api-service --region us-east-1 --snippet])
      expect(code).to eq(0)

      parsed = YAML.safe_load(stdout.string)
      expect(parsed['permissions']['id-token']).to eq('write')
      steps = parsed.dig('jobs', 'deploy', 'steps')
      aws_step = steps.find { |s| s['uses'] == 'aws-actions/configure-aws-credentials@v4' }
      expect(aws_step.dig('with', 'aws-region')).to eq('us-east-1')
    end

    it 'enriches defaults from Veltrunodefile when present in the working directory' do
      Dir.mktmpdir do |tmpdir|
        File.write(File.join(tmpdir, 'Veltrunodefile'), <<~RUBY)
          Veltrunode.application 'orders-platform' do
            aws region: 'ap-northeast-3', account: '123456789012', artifact_bucket: 'orders-artifacts-bucket'
            stage :prod
          end
        RUBY

        Dir.chdir(tmpdir) do
          code = run_cli(%w[oidc setup --provider github --repo acme/orders --format json])
          expect(code).to eq(0)

          data = JSON.parse(stdout.string)['data']
          expect(data['stack_prefix']).to eq('orders-platform')
          expect(data['role_name']).to eq('orders-platform-ci-deploy-role')
          expect(data['bucket']).to eq('orders-artifacts-bucket')
          expect(data['ci_snippet']).to include('aws-region: ap-northeast-3')
        end
      end
    end

    it 'returns exit code 2 when required options are missing or invalid' do
      code = run_cli(%w[oidc setup --provider github])
      expect(code).to eq(2)
      expect(stderr.string).to include('--repo')

      code_json = run_cli(%w[oidc setup --provider github --repo */* --format json])
      expect(code_json).to eq(2)
      err_json = JSON.parse(stderr.string)
      expect(err_json['status']).to eq('error')
      expect(err_json['data']['error_code']).to eq(2)
      expect(err_json['data']['message']).to include('Wildcard repository')
    end

    it 'supports --no-create-provider, --read-only, --pull-request, and equals-style options' do
      code = run_cli(%w[
                       oidc setup
                       --provider=github
                       --repo=acme/service
                       --branch=main,staging
                       --tag=v1.*
                       --pull-request
                       --no-create-provider
                       --read-only
                       --max-session-duration=7200
                       --format=json
                     ])
      expect(code).to eq(0)

      data = JSON.parse(stdout.string)['data']
      expect(data['create_provider']).to be(false)
      expect(data['policy_mode']).to eq('readonly')
      expect(data['template']['Resources']).not_to have_key('OidcIdentityProvider')
      expect(data['template']['Resources']['CiDeployRole']['Properties']['MaxSessionDuration']).to eq(7200)
      expect(data['subject_claims']).to include(
        'repo:acme/service:ref:refs/heads/main',
        'repo:acme/service:ref:refs/heads/staging',
        'repo:acme/service:ref:refs/tags/v1.*',
        'repo:acme/service:pull_request'
      )
    end

    it 'lists oidc setup in both text and json help output' do
      code_text = run_cli(['--help'])
      expect(code_text).to eq(0)
      expect(stdout.string).to include('oidc setup')
      expect(stdout.string).to include('--provider <name>')

      code_json = run_cli(%w[--help --format json])
      expect(code_json).to eq(0)
      commands = JSON.parse(stdout.string)['data']['commands']
      expect(commands.map { |c| c['name'] }).to include('oidc setup')
    end
  end
end
