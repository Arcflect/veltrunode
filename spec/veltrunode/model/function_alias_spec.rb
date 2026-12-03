# frozen_string_literal: true

require 'spec_helper'
require 'veltrunode/model/function_alias'
require 'veltrunode/dsl'

RSpec.describe Veltrunode::Model::FunctionAlias do
  describe '.from and RoutingConfig generation' do
    it 'supports canary traffic shifting with base_version and canary_percent (e.g. 10% to new version)' do
      fa = described_class.from(
        name: :live,
        base_version: '1',
        canary_percent: 10
      )

      expect(fa.name).to eq('live')
      expect(fa.canary_weight).to eq(0.1)
      expect(fa.routing_config?).to be(true)

      new_ver_ref = { 'Fn::GetAtt' => %w[ApiFunctionVersionA1b2c3d4 Version] }
      expect(fa.resolve_function_version(new_ver_ref)).to eq('1')
      expect(fa.to_routing_config(new_version_ref: new_ver_ref)).to eq(
        'AdditionalVersionWeights' => [
          {
            'FunctionVersion' => new_ver_ref,
            'FunctionWeight' => 0.1
          }
        ]
      )
    end

    it 'supports explicit additional_version_weights hash mapping' do
      fa = described_class.from(
        name: :current,
        additional_version_weights: { '3' => 0.25 }
      )

      new_ver_ref = { 'Fn::GetAtt' => %w[ApiFunctionVersion12345678 Version] }
      expect(fa.resolve_function_version(new_ver_ref)).to eq(new_ver_ref)
      expect(fa.to_routing_config(new_version_ref: new_ver_ref)).to eq(
        'AdditionalVersionWeights' => [
          {
            'FunctionVersion' => '3',
            'FunctionWeight' => 0.25
          }
        ]
      )
    end

    it 'raises ValidationError when FunctionWeight is out of range or total exceeds 1.0' do
      expect do
        described_class.new(name: :live, additional_version_weights: { '1' => 1.5 })
      end.to raise_error(Veltrunode::ValidationError, /must be between 0\.0 and 1\.0/)

      expect do
        described_class.new(name: :live, additional_version_weights: { '1' => 0.6, '2' => 0.5 })
      end.to raise_error(Veltrunode::ValidationError, /cannot exceed 1\.0/)
    end
  end

  describe 'DSL support' do
    it 'supports lambda_alias, auto_publish_alias, versioning, and block syntax in Veltrunodefile' do
      app = Veltrunode.application 'alias-app' do
        aws region: 'ap-northeast-1'
        stage :prod
        runtime ruby: '3.3'

        function :api, auto_publish_alias: :current do
          handler 'api.handler'
          lambda_alias :live do
            description 'Production live alias with 10% canary'
            base_version '4'
            canary_weight 0.1
            provisioned_concurrency 2
          end
        end

        function :worker do
          handler 'worker.handler'
          versioning true
        end
      end

      api = app.functions[:api]
      expect(api.aliases?).to be(true)
      expect(api.versioning?).to be(true)
      expect(api.aliases.map(&:name)).to eq(%w[current live])

      live = api.aliases.find { |a| a.name == 'live' }
      expect(live.base_version).to eq('4')
      expect(live.canary_weight).to eq(0.1)
      expect(live.provisioned_concurrency).to eq(2)

      worker = app.functions[:worker]
      expect(worker.versioning?).to be(true)
      expect(worker.aliases?).to be(false)
    end
  end
end
