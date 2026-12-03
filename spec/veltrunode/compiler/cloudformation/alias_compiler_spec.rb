# frozen_string_literal: true

require 'base64'
require 'spec_helper'
require 'tmpdir'
require 'veltrunode/dsl'
require 'veltrunode/compiler/cloudformation'
require 'veltrunode/build/pipeline'

RSpec.describe Veltrunode::Compiler::CloudFormation::AliasCompiler do
  describe 'version auto-publishing by code hash and alias traffic shifting' do
    let(:sha256_v1) { 'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90' }
    let(:sha256_v2) { 'f0e1d2c3b4a5968778695a4b3c2d1e0ff0e1d2c3b4a5968778695a4b3c2d1e0f' }

    let(:app) do
      Veltrunode.application 'checkout-service' do
        aws region: 'ap-northeast-1', artifact_bucket: 'checkout-artifacts'
        stage :prod
        runtime ruby: '3.3'

        function :checkout do
          handler 'checkout.handler'

          # 常に最新バージョンへ自動更新されるエイリアス
          lambda_alias :current

          # 安定バージョン 4 に 90%、新バージョンに 10% を配分するカナリアエイリアス
          lambda_alias :live do
            description 'Production live alias with 10% canary'
            base_version '4'
            canary_percent 10
            provisioned_concurrency 3
          end
        end
      end
    end

    it 'publishes distinct AWS::Lambda::Version resources when code hash changes and updates aliases automatically' do
      tpl_v1 = Veltrunode::Compiler::CloudFormation.compile(
        app,
        context: {
          function_code_hashes: {
            'checkout' => { content_hash: sha256_v1, sha256: sha256_v1 }
          }
        }
      )
      tpl_v2 = Veltrunode::Compiler::CloudFormation.compile(
        app,
        context: {
          function_code_hashes: {
            'checkout' => { content_hash: sha256_v2, sha256: sha256_v2 }
          }
        }
      )

      v1_id = 'CheckoutFunctionVersionA1b2c3d4e5'
      v2_id = 'CheckoutFunctionVersionF0e1d2c3b4'

      expect(tpl_v1['Resources']).to have_key(v1_id)
      expect(tpl_v2['Resources']).to have_key(v2_id)
      expect(v1_id).not_to eq(v2_id)

      # Version resource verification (Retain policy + Base64 CodeSha256)
      ver_res = tpl_v1['Resources'][v1_id]
      expect(ver_res['Type']).to eq('AWS::Lambda::Version')
      expect(ver_res['DeletionPolicy']).to eq('Retain')
      expect(ver_res['Properties']['FunctionName']).to eq('Ref' => 'CheckoutFunction')
      expect(ver_res['Properties']['CodeSha256']).to eq(Base64.strict_encode64([sha256_v1].pack('H*')))
      expect(ver_res['Properties']['Description']).to include('a1b2c3d4e5f6')

      # Alias 'current' automatically points to newly published version
      current_v1 = tpl_v1['Resources']['CheckoutFunctionAliasCurrent']
      expect(current_v1['Type']).to eq('AWS::Lambda::Alias')
      expect(current_v1['Properties']).to eq(
        'FunctionName' => { 'Ref' => 'CheckoutFunction' },
        'FunctionVersion' => { 'Fn::GetAtt' => [v1_id, 'Version'] },
        'Name' => 'current'
      )

      current_v2 = tpl_v2['Resources']['CheckoutFunctionAliasCurrent']
      expect(current_v2['Properties']['FunctionVersion']).to eq(
        'Fn::GetAtt' => [v2_id, 'Version']
      )

      # Alias 'live' routes 10% traffic to the new version via RoutingConfig
      live_v2 = tpl_v2['Resources']['CheckoutFunctionAliasLive']
      expect(live_v2['Type']).to eq('AWS::Lambda::Alias')
      expect(live_v2['Properties']).to eq(
        'Description' => 'Production live alias with 10% canary',
        'FunctionName' => { 'Ref' => 'CheckoutFunction' },
        'FunctionVersion' => '4',
        'Name' => 'live',
        'ProvisionedConcurrencyConfig' => { 'ProvisionedConcurrentExecutions' => 3 },
        'RoutingConfig' => {
          'AdditionalVersionWeights' => [
            {
              'FunctionVersion' => { 'Fn::GetAtt' => [v2_id, 'Version'] },
              'FunctionWeight' => 0.1
            }
          ]
        }
      )

      # Outputs include both alias ARNs
      expect(tpl_v2['Outputs']).to have_key('CheckoutFunctionAliasCurrentArn')
      expect(tpl_v2['Outputs']).to have_key('CheckoutFunctionAliasLiveArn')
    end

    it 'integrates with Build::Pipeline to pass packaged function content_hash into CloudFormation template' do
      Dir.mktmpdir do |tmpdir|
        out_dir = File.join(tmpdir, 'build')
        mock_fn_res = instance_double(
          Veltrunode::Build::PackageResult,
          function_name: 'checkout',
          zip_path: File.join(out_dir, 'artifacts', 'functions', 'checkout.zip'),
          sha256: sha256_v1,
          content_hash: sha256_v1,
          bytesize: 2048,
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

        resources = build_res.template_data['Resources']
        expect(resources).to have_key('CheckoutFunctionVersionA1b2c3d4e5')
        expect(resources['CheckoutFunctionAliasCurrent']['Properties']['FunctionVersion']).to eq(
          'Fn::GetAtt' => %w[CheckoutFunctionVersionA1b2c3d4e5 Version]
        )
        expect(resources['CheckoutFunctionAliasLive']['Properties']['RoutingConfig']).to eq(
          'AdditionalVersionWeights' => [
            {
              'FunctionVersion' => { 'Fn::GetAtt' => %w[CheckoutFunctionVersionA1b2c3d4e5 Version] },
              'FunctionWeight' => 0.1
            }
          ]
        )
      end
    end
  end
end
