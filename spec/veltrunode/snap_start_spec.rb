# frozen_string_literal: true

require 'base64'
require 'spec_helper'
require 'tmpdir'
require 'veltrunode/dsl'
require 'veltrunode/compiler/cloudformation'
require 'veltrunode/compiler/manifest'
require 'veltrunode/validation/engine'
require 'veltrunode/diagnostics/error_code_registry'
require 'veltrunode/build/pipeline'

RSpec.describe 'AWS Lambda SnapStart support (#305)' do
  describe 'DSL and Model configuration' do
    it 'supports snap_start: true via keyword argument, block syntax, and defaults with override' do
      app = Veltrunode.application 'snapstart-app' do
        aws region: 'ap-northeast-1', artifact_bucket: 'snap-artifacts'
        stage :prod

        defaults do
          snap_start true
        end

        function :py_api, runtime: 'python3.12', snap_start: true do
          handler 'api.handler'
        end

        function :java_api do
          runtime java: '21'
          handler 'com.example.App::handleRequest'
          snap_start
        end

        function :dotnet_api do
          runtime dotnet: '8'
          handler 'MyAssembly::MyNamespace.Function::Handler'
          snap_start apply_on: 'PublishedVersions'
        end

        function :inherited_fn do
          runtime python: '3.13'
          handler 'worker.handler'
        end

        function :disabled_fn do
          runtime 'ruby3.3'
          handler 'legacy.handler'
          snap_start false
        end

        function :explicit_none_fn do
          runtime 'java17'
          handler 'com.example.Legacy::handle'
          snap_start :none
        end
      end

      py_api = app.functions[:py_api]
      expect(py_api.snap_start_enabled?).to be(true)
      expect(py_api.snap_start?).to be(true)
      expect(py_api.snap_start_apply_on).to eq('PublishedVersions')
      expect(py_api.snap_start_publish?).to be(true)
      expect(py_api.snap_start).to eq('apply_on' => 'PublishedVersions', 'publish' => true)
      expect(py_api.versioning?).to be(true)
      expect(py_api.auto_publish_version?).to be(true)
      expect(py_api.snap_start_supported_runtime?).to be(true)

      java_api = app.functions[:java_api]
      expect(java_api.runtime).to eq('java21')
      expect(java_api.snap_start_enabled?).to be(true)
      expect(java_api.snap_start_supported_runtime?).to be(true)

      dotnet_api = app.functions[:dotnet_api]
      expect(dotnet_api.runtime).to eq('dotnet8')
      expect(dotnet_api.snap_start_enabled?).to be(true)
      expect(dotnet_api.snap_start_supported_runtime?).to be(true)

      inherited_fn = app.functions[:inherited_fn]
      expect(inherited_fn.snap_start_enabled?).to be(true)
      expect(inherited_fn.versioning?).to be(true)

      disabled_fn = app.functions[:disabled_fn]
      expect(disabled_fn.snap_start).to be_nil
      expect(disabled_fn.snap_start_enabled?).to be(false)
      expect(disabled_fn.snap_start_apply_on).to be_nil
      expect(disabled_fn.versioning?).to be(false)

      none_fn = app.functions[:explicit_none_fn]
      expect(none_fn.snap_start_enabled?).to be(false)
      expect(none_fn.snap_start_apply_on).to eq('None')
      expect(none_fn.snap_start_publish?).to be(false)
      expect(none_fn.versioning?).to be(false)
    end

    it 'supports app-level java and dotnet runtime defaults' do
      app = Veltrunode.application 'java-default-app' do
        runtime 'java21'

        function :api, snap_start: true do
          handler 'com.example.Api::handle'
        end
      end

      expect(app.functions[:api].runtime).to eq('java21')
      expect(app.functions[:api].snap_start_supported_runtime?).to be(true)
    end

    it 'enforces automatic version publishing (Publish: true) even with versioning: false or publish: false' do
      fn_ver_false = Veltrunode::Model::Function.new(
        :strict_api,
        runtime: 'python3.12',
        handler: 'api.handler',
        snap_start: true,
        versioning: false
      )
      expect(fn_ver_false.snap_start_enabled?).to be(true)
      expect(fn_ver_false.snap_start_publish?).to be(true)
      expect(fn_ver_false.snap_start['publish']).to be(true)
      expect(fn_ver_false.versioning?).to be(true)
      expect(fn_ver_false.auto_publish_version?).to be(true)

      fn_pub_false = Veltrunode::Model::Function.new(
        :strict_java,
        runtime: 'java21',
        handler: 'com.example.App::handle',
        snap_start: { apply_on: 'PublishedVersions', publish: false }
      )
      expect(fn_pub_false.snap_start).to eq('apply_on' => 'PublishedVersions', 'publish' => true)
      expect(fn_pub_false.snap_start_publish?).to be(true)
      expect(fn_pub_false.versioning?).to be(true)
    end

    it 'raises ValidationError for invalid snap_start apply_on values' do
      expect do
        Veltrunode::Model::Function.new(
          :bad_fn,
          runtime: 'python3.12',
          handler: 'api.handler',
          snap_start: 'InvalidMode'
        )
      end.to raise_error(Veltrunode::ValidationError, /Invalid snap_start apply_on/)
    end
  end

  describe 'CloudFormation compilation' do
    let(:sha256_hex) { 'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90' }

    it 'outputs SnapStart: { ApplyOn: PublishedVersions } and auto-publishes AWS::Lambda::Version' do
      app = Veltrunode.application 'snap-cfn-app' do
        aws region: 'ap-northeast-1', artifact_bucket: 'snap-artifacts'
        stage :prod

        function :api, runtime: 'python3.12', snap_start: true do
          handler 'api.handler'
        end

        function :plain, runtime: 'python3.12' do
          handler 'plain.handler'
        end
      end

      tpl = Veltrunode::Compiler::CloudFormation.compile(
        app,
        context: {
          function_code_hashes: {
            'api' => { content_hash: sha256_hex, sha256: sha256_hex }
          }
        }
      )

      resources = tpl['Resources']

      # 1. AWS::Lambda::Function includes SnapStart: { ApplyOn: 'PublishedVersions' }
      api_fn = resources['ApiFunction']
      expect(api_fn['Properties']['SnapStart']).to eq('ApplyOn' => 'PublishedVersions')

      # Non-SnapStart function omits SnapStart completely
      plain_fn = resources['PlainFunction']
      expect(plain_fn['Properties']).not_to have_key('SnapStart')
      expect(resources.keys.grep(/PlainFunctionVersion/)).to be_empty

      # 2. AWS::Lambda::Version is automatically emitted for SnapStart function
      ver_id = 'ApiFunctionVersionA1b2c3d4e5'
      ver_res = resources[ver_id]
      expect(ver_res).not_to be_nil
      expect(ver_res['Type']).to eq('AWS::Lambda::Version')
      expect(ver_res['DeletionPolicy']).to eq('Retain')
      expect(ver_res['Properties']['FunctionName']).to eq('Ref' => 'ApiFunction')
      expect(ver_res['Properties']['CodeSha256']).to eq(Base64.strict_encode64([sha256_hex].pack('H*')))
      expect(ver_res['Properties']['Description']).to include('SnapStart version published')

      # 3. Published version ARN & number are exported in Outputs
      expect(tpl['Outputs']['ApiFunctionVersionArn']['Value']).to eq('Ref' => ver_id)
      expect(tpl['Outputs']['ApiFunctionVersion']['Value']).to eq('Fn::GetAtt' => [ver_id, 'Version'])
      expect(tpl['Outputs']).not_to have_key('PlainFunctionVersionArn')
    end

    it 'still generates AWS::Lambda::Version when versioning: false is specified alongside snap_start: true' do
      app = Veltrunode.application 'snap-force-publish' do
        aws region: 'ap-northeast-1'
        stage :prod

        function :api, runtime: 'java21', snap_start: true, versioning: false do
          handler 'com.example.App::handle'
        end
      end

      tpl = Veltrunode::Compiler::CloudFormation.compile(app)
      resources = tpl['Resources']

      expect(resources['ApiFunction']['Properties']['SnapStart']).to eq('ApplyOn' => 'PublishedVersions')
      expect(resources['ApiFunctionVersion']).not_to be_nil
      expect(resources['ApiFunctionVersion']['Type']).to eq('AWS::Lambda::Version')
      expect(resources['ApiFunctionVersion']['Properties']['FunctionName']).to eq('Ref' => 'ApiFunction')
      expect(resources['ApiFunctionVersion']['Properties']['Description']).to eq(
        'SnapStart version published for api'
      )
    end

    it 'emits SnapStart: { ApplyOn: None } without forcing version publishing when apply_on is None' do
      app = Veltrunode.application 'snap-none-app' do
        aws region: 'ap-northeast-1'

        function :api, runtime: 'java21', snap_start: :none do
          handler 'com.example.App::handle'
        end
      end

      tpl = Veltrunode::Compiler::CloudFormation.compile(app)
      resources = tpl['Resources']

      expect(resources['ApiFunction']['Properties']['SnapStart']).to eq('ApplyOn' => 'None')
      expect(resources.keys.grep(/Version/)).to be_empty
    end

    it 'integrates cleanly with lambda_alias and CodeDeploy deployment_preference without duplicate versions' do
      app = Veltrunode.application 'snap-canary-app' do
        aws region: 'ap-northeast-1', artifact_bucket: 'snap-artifacts'
        stage :prod

        function :checkout, runtime: 'python3.12', snap_start: true do
          handler 'checkout.handler'
          lambda_alias :live
        end

        function :billing, runtime: 'java21', snap_start: true,
                           deployment_preference: { type: 'Canary10Percent5Minutes' } do
          handler 'com.example.Billing::handle'
        end
      end

      tpl = Veltrunode::Compiler::CloudFormation.compile(
        app,
        context: {
          function_code_hashes: {
            'checkout' => { content_hash: sha256_hex, sha256: sha256_hex },
            'billing' => { content_hash: sha256_hex, sha256: sha256_hex }
          }
        }
      )

      resources = tpl['Resources']
      expect(resources['CheckoutFunction']['Properties']['SnapStart']).to eq('ApplyOn' => 'PublishedVersions')
      expect(resources['CheckoutFunctionAliasLive']['Properties']['FunctionVersion']).to eq(
        'Fn::GetAtt' => %w[CheckoutFunctionVersionA1b2c3d4e5 Version]
      )

      # CodeDeploy function keeps single enriched AWS::Lambda::Version referenced by CodeDeploy alias
      billing_ver_id = 'BillingFunctionVersionA1b2c3d4e5'
      expect(resources['BillingFunction']['Properties']['SnapStart']).to eq('ApplyOn' => 'PublishedVersions')
      expect(resources[billing_ver_id]['Type']).to eq('AWS::Lambda::Version')
      expect(resources[billing_ver_id]['Properties']['CodeSha256']).to eq(
        Base64.strict_encode64([sha256_hex].pack('H*'))
      )
      expect(resources['BillingFunctionAliasLive']['Properties']['FunctionVersion']).to eq(
        'Fn::GetAtt' => [billing_ver_id, 'Version']
      )
      expect(resources['BillingFunctionDeploymentGroup']['Type']).to eq('AWS::CodeDeploy::DeploymentGroup')
    end

    it 'records snap_start metadata in Manifest and links Build::Pipeline code hashes' do
      app = Veltrunode.application 'snap-pipeline-app' do
        aws region: 'ap-northeast-1', artifact_bucket: 'snap-artifacts'
        stage :dev

        function :api, runtime: 'python3.12', snap_start: true do
          handler 'api.handler'
        end
      end

      Dir.mktmpdir do |tmpdir|
        out_dir = File.join(tmpdir, 'build')
        mock_fn_res = instance_double(
          Veltrunode::Build::PackageResult,
          function_name: 'api',
          zip_path: File.join(out_dir, 'artifacts', 'functions', 'api.zip'),
          sha256: sha256_hex,
          content_hash: sha256_hex,
          bytesize: 1024,
          cached?: false,
          diagnostics: []
        )
        allow(Veltrunode::Build::FunctionPackager).to receive(:package).and_return(mock_fn_res)

        build_res = Veltrunode::Build::Pipeline.execute(
          app,
          source_dir: tmpdir,
          output_dir: out_dir,
          skip_validation: true
        )

        expect(build_res.template_data['Resources']['ApiFunction']['Properties']['SnapStart']).to eq(
          'ApplyOn' => 'PublishedVersions'
        )
        expect(build_res.template_data['Resources']).to have_key('ApiFunctionVersionA1b2c3d4e5')
        expect(build_res.manifest_data['functions']['api']['snap_start']).to eq(
          'apply_on' => 'PublishedVersions',
          'publish' => true
        )
      end
    end
  end

  describe 'Validation warnings for unsupported runtimes and incompatible features' do
    it 'emits no SnapStart warnings for all supported runtimes' do
      %w[java11 java17 java21 java25 python3.12 python3.13 python3.14 dotnet8].each do |rt|
        app = Veltrunode.application 'supported-snap-app' do
          aws region: 'ap-northeast-1'
          stage :dev

          function :api, runtime: rt, snap_start: true do
            handler 'app.handler'
          end
        end

        diags = Veltrunode::Validation::Engine.run(app)
        snap_diags = diags.select { |d| d.code.start_with?('VLT-DSL-SNAPSTART') }
        expect(snap_diags).to be_empty, "Expected no SnapStart warnings for #{rt}, got: #{snap_diags.map(&:summary)}"
      end
    end

    it 'emits a VLT-DSL-SNAPSTART-RUNTIME warning for unsupported runtimes without blocking run!' do
      %w[ruby3.3 nodejs20.x python3.11 provided.al2023].each do |rt|
        app = Veltrunode.application 'unsupported-snap-app' do
          aws region: 'ap-northeast-1'
          stage :dev

          function :api, runtime: rt, snap_start: true do
            handler 'app.handler'
          end
        end

        diags = Veltrunode::Validation::Engine.run(app)
        warn = diags.find { |d| d.code == 'VLT-DSL-SNAPSTART-RUNTIME' }

        expect(warn).not_to be_nil, "Expected VLT-DSL-SNAPSTART-RUNTIME warning for #{rt}"
        expect(Veltrunode::Diagnostics::ErrorCodeRegistry.valid?(warn.code)).to be(true)
        expect(warn.severity).to eq(:warning)
        expect(warn.summary).to include('api').and include(rt)
        expect(warn.evidence['runtime']).to eq(rt)
        expect(warn.evidence['supported_runtimes']).to include('python3.12', 'java21', 'dotnet8')
        expect(warn.suggested_action).to include('python3.12')

        # Warnings should not raise ValidationError in run! or validate_invariants!
        expect { Veltrunode::Validation::Engine.run!(app) }.not_to raise_error
        expect { app.functions[:api].validate_invariants! }.not_to raise_error
      end
    end

    it 'emits a VLT-DSL-SNAPSTART-RUNTIME warning when snap_start: true is set on a container image function' do
      app = Veltrunode.application 'image-snap-app' do
        aws region: 'ap-northeast-1'
        stage :dev

        function :container_api, snap_start: true do
          image uri: '123456789012.dkr.ecr.ap-northeast-1.amazonaws.com/my-app:latest'
        end
      end

      diags = Veltrunode::Validation::Engine.run(app)
      warn = diags.find { |d| d.code == 'VLT-DSL-SNAPSTART-RUNTIME' }

      expect(warn).not_to be_nil
      expect(warn.severity).to eq(:warning)
      expect(warn.summary).to include('container image')
      expect(warn.evidence['package_type']).to eq('Image')
    end

    it 'emits VLT-DSL-SNAPSTART-INCOMPATIBLE warnings when combined with EFS mounts or ephemeral_storage > 512 MB' do
      app = Veltrunode.application 'incompatible-snap-app' do
        aws region: 'ap-northeast-1'
        stage :dev

        efs_mount :shared,
                  arn: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-0123456789abcdef0',
                  local_path: '/mnt/shared'

        function :api, runtime: 'python3.12', snap_start: true do
          handler 'api.handler'
          mount :shared
          ephemeral_storage 1024
        end
      end

      diags = Veltrunode::Validation::Engine.run(app)
      incompat = diags.select { |d| d.code == 'VLT-DSL-SNAPSTART-INCOMPATIBLE' }

      expect(incompat.size).to eq(2)
      expect(incompat.all? { |d| d.severity == :warning }).to be(true)
      expect(incompat.map { |d| d.evidence['incompatible_feature'] }).to contain_exactly(
        'efs_mounts', 'ephemeral_storage'
      )
    end

    it 'does not emit VLT-BUILD-HANDLER-NOT-FOUND for Java or .NET class handlers during source_dir validation' do
      app = Veltrunode.application 'java-source-validation' do
        aws region: 'ap-northeast-1'
        stage :dev

        function :java_api, runtime: 'java21', snap_start: true do
          handler 'com.example.OrderHandler::handleRequest'
        end
      end

      Dir.mktmpdir do |tmpdir|
        diags = Veltrunode::Validation::Engine.run(app, source_dir: tmpdir)
        expect(diags.select { |d| d.code == 'VLT-BUILD-HANDLER-NOT-FOUND' }).to be_empty
      end
    end
  end
end
