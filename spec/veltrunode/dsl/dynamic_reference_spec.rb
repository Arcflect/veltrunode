# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'veltrunode'

RSpec.describe Veltrunode::Model::DynamicReference do
  describe 'CloudFormation dynamic reference token expansion' do
    it 'expands secret(...) into {{resolve:secretsmanager:...}} tokens' do
      simple = described_class.secret('/app/db/password')
      expect(simple.to_cfn_string).to eq('{{resolve:secretsmanager:/app/db/password}}')
      expect(simple.secrets_manager?).to be true
      expect(simple.ssm?).to be false
      expect(simple.dynamic_reference?).to be true

      with_key = described_class.secret('/app/db/credentials', key: 'password')
      expect(with_key.to_cfn_string).to eq('{{resolve:secretsmanager:/app/db/credentials:SecretString:password}}')

      with_stage = described_class.secret('/app/db/credentials', key: 'password', version_stage: 'AWSCURRENT')
      expect(with_stage.to_cfn_string)
        .to eq('{{resolve:secretsmanager:/app/db/credentials:SecretString:password:AWSCURRENT}}')

      with_ver_id = described_class.secret('/app/db/credentials', version_id: 'ver-123')
      expect(with_ver_id.to_cfn_string)
        .to eq('{{resolve:secretsmanager:/app/db/credentials:SecretString:::ver-123}}')
    end

    it 'expands parameter(...) and secure_parameter(...) into {{resolve:ssm:...}} / {{resolve:ssm-secure:...}}' do
      plain = described_class.parameter('/app/api/endpoint')
      expect(plain.to_cfn_string).to eq('{{resolve:ssm:/app/api/endpoint}}')
      expect(plain.ssm?).to be true
      expect(plain.ssm_secure?).to be false

      versioned = described_class.parameter('/app/api/endpoint', version: 2)
      expect(versioned.to_cfn_string).to eq('{{resolve:ssm:/app/api/endpoint:2}}')

      secure = described_class.parameter('/app/api/token', secure: true)
      expect(secure.to_cfn_string).to eq('{{resolve:ssm-secure:/app/api/token}}')
      expect(secure.ssm_secure?).to be true

      secure_ver = described_class.secure_parameter('/app/api/token', version: 5)
      expect(secure_ver.to_cfn_string).to eq('{{resolve:ssm-secure:/app/api/token:5}}')
    end

    it 'validates non-empty names, positive integer versions, and rejects raw resolve braces' do
      expect { described_class.secret('') }.to raise_error(Veltrunode::ValidationError, /secret\(\) requires/)
      expect { described_class.parameter('  ') }.to raise_error(Veltrunode::ValidationError, /parameter\(\) requires/)
      expect { described_class.parameter('/app/x', version: 0) }
        .to raise_error(Veltrunode::ValidationError, /positive integer/)
      expect { described_class.secret('{{resolve:secretsmanager:foo}}') }
        .to raise_error(Veltrunode::ValidationError, /resolve braces/)
    end
  end

  describe 'DSL, FunctionCompiler, RoleCompiler, and Manifest integration' do
    it 'supports env: { DB_PASS: secret(...), API_URL: parameter(...) } on function and block forms' do
      app = Veltrunode::DSL.application('secrets-demo') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :prod

        defaults do
          logs retention_days: 30
          env SHARED_ENDPOINT: parameter('/app/shared/endpoint')
        end

        function :api, env: {
          DB_PASS: secret('/app/db/password'),
          DB_USER: secret('/app/db/creds', key: 'username'),
          API_KEY: parameter('/app/api/key', secure: true, version: 1, kms_key: 'alias/app-secrets')
        } do
          handler 'functions/api.handler'
          runtime 'ruby3.3'
          env EXTRA_PARAM: parameter('/app/extra/flag')
        end
      end

      # Production policy pack passes cleanly (no wildcard actions or resources)
      diags = Veltrunode::Validation::Engine.run(app)
      expect(diags.select { |d| d.severity == :error }).to be_empty

      template = Veltrunode::Compiler::CloudFormation.compile(app)

      # 1. Function Environment.Variables contains expanded CloudFormation dynamic references
      fn_env = template.dig('Resources', 'ApiFunction', 'Properties', 'Environment', 'Variables')
      expect(fn_env).to eq(
        'SHARED_ENDPOINT' => '{{resolve:ssm:/app/shared/endpoint}}',
        'DB_PASS' => '{{resolve:secretsmanager:/app/db/password}}',
        'DB_USER' => '{{resolve:secretsmanager:/app/db/creds:SecretString:username}}',
        'API_KEY' => '{{resolve:ssm-secure:/app/api/key:1}}',
        'EXTRA_PARAM' => '{{resolve:ssm:/app/extra/flag}}'
      )

      # 2. Execution Role receives minimal least-privilege GetSecretValue, GetParameter, and kms:Decrypt
      statements = template.dig('Resources', 'ApiFunctionRole', 'Properties', 'Policies', 0, 'PolicyDocument',
                                'Statement')

      sm_stmt = statements.find { |s| s['Action'] == ['secretsmanager:GetSecretValue'] }
      expect(sm_stmt).not_to be_nil
      expect(sm_stmt['Effect']).to eq('Allow')
      sm_prefix = 'arn:${AWS::Partition}:secretsmanager:${AWS::Region}:${AWS::AccountId}:secret:'
      expect(sm_stmt['Resource']).to contain_exactly(
        { 'Fn::Sub' => "#{sm_prefix}/app/db/password-??????" },
        { 'Fn::Sub' => "#{sm_prefix}/app/db/creds-??????" }
      )

      ssm_stmt = statements.find { |s| s['Action'] == ['ssm:GetParameter'] }
      expect(ssm_stmt).not_to be_nil
      expect(ssm_stmt['Effect']).to eq('Allow')
      expect(ssm_stmt['Resource']).to contain_exactly(
        { 'Fn::Sub' => 'arn:${AWS::Partition}:ssm:${AWS::Region}:${AWS::AccountId}:parameter/app/shared/endpoint' },
        { 'Fn::Sub' => 'arn:${AWS::Partition}:ssm:${AWS::Region}:${AWS::AccountId}:parameter/app/api/key' },
        { 'Fn::Sub' => 'arn:${AWS::Partition}:ssm:${AWS::Region}:${AWS::AccountId}:parameter/app/extra/flag' }
      )

      kms_stmt = statements.find { |s| s['Action'] == ['kms:Decrypt'] }
      expect(kms_stmt).not_to be_nil
      expect(kms_stmt['Resource']).to eq(
        [{ 'Fn::Sub' => 'arn:${AWS::Partition}:kms:${AWS::Region}:${AWS::AccountId}:alias/app-secrets' }]
      )

      # 3. Manifest exposes dynamic reference tokens safely without redacting them as raw SecretValue
      manifest = Veltrunode::Compiler::Manifest.to_h(application: app)
      manifest_env = manifest.dig('functions', 'api', 'environment')
      expect(manifest_env['DB_PASS']).to eq('{{resolve:secretsmanager:/app/db/password}}')
      expect(manifest_env['SHARED_ENDPOINT']).to eq('{{resolve:ssm:/app/shared/endpoint}}')
      dyn_refs = manifest.dig('functions', 'api', 'dynamic_references')
      expect(dyn_refs.size).to eq(5)
    end

    it 'uses explicit secret/parameter ARNs verbatim in IAM Role Resource when full ARNs are given' do
      secret_arn = 'arn:aws:secretsmanager:ap-northeast-1:123456789012:secret:prod/db-AbCdEf'
      param_arn = 'arn:aws:ssm:ap-northeast-1:123456789012:parameter/prod/endpoint'

      app = Veltrunode::DSL.application('arn-refs') do
        aws region: 'ap-northeast-1'
        function :worker, env: {
          DB_SECRET: secret(secret_arn),
          ENDPOINT: parameter(param_arn)
        } do
          handler 'worker.call'
          runtime 'ruby3.3'
        end
      end

      template = Veltrunode::Compiler::CloudFormation.compile(app)
      statements = template.dig('Resources', 'WorkerFunctionRole', 'Properties', 'Policies', 0, 'PolicyDocument',
                                'Statement')

      sm_stmt = statements.find { |s| s['Action'] == ['secretsmanager:GetSecretValue'] }
      ssm_stmt = statements.find { |s| s['Action'] == ['ssm:GetParameter'] }
      expect(sm_stmt['Resource']).to eq([secret_arn])
      expect(ssm_stmt['Resource']).to eq([param_arn])
    end

    it 'preserves backward compatibility for host ENV reading env("VAR") and SecretValue blocking' do
      orig = ENV.fetch('VELTRUNODE_TEST_HOST_VAR', nil)
      ENV['VELTRUNODE_TEST_HOST_VAR'] = 'host-value'
      begin
        app = Veltrunode::DSL.application('compat-env') do
          aws region: 'ap-northeast-1'
          function :fn do
            handler 'fn.call'
            runtime 'ruby3.3'
            environment HOST_VAL: env('VELTRUNODE_TEST_HOST_VAR'),
                        DB_PASS: secret('/app/db/pass')
          end
        end

        template = Veltrunode::Compiler::CloudFormation.compile(app)
        fn_env = template.dig('Resources', 'FnFunction', 'Properties', 'Environment', 'Variables')
        expect(fn_env).to eq(
          'HOST_VAL' => 'host-value',
          'DB_PASS' => '{{resolve:secretsmanager:/app/db/pass}}'
        )
      ensure
        if orig.nil?
          ENV.delete('VELTRUNODE_TEST_HOST_VAR')
        else
          ENV['VELTRUNODE_TEST_HOST_VAR'] = orig
        end
      end
    end

    it 'does not trigger false VLT-IAM-EXCESSIVE-ACTION warnings when function only reads ENV vars' do
      Dir.mktmpdir('veltrunode_dynref_inferrer_') do |dir|
        FileUtils.mkdir_p(File.join(dir, 'functions'))
        File.write(File.join(dir, 'functions', 'api.rb'), <<~RUBY)
          def handler(event:, context:)
            { has_pass: !ENV['DB_PASS'].nil? }
          end
        RUBY

        app = Veltrunode::DSL.application('dynref-clean-audit') do
          aws region: 'ap-northeast-1'
          stage :dev
          function :api, env: { DB_PASS: secret('/app/db/password') } do
            handler 'functions/api.handler'
            runtime 'ruby3.3'
          end
        end

        diags = Veltrunode::Validation::Engine.run(app, source_dir: dir)
        expect(diags.map(&:code)).not_to include('VLT-IAM-EXCESSIVE-ACTION', 'VLT-IAM-MISSING-ACTION')
      end
    end
  end
end
