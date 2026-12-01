# frozen_string_literal: true

require 'spec_helper'
require 'veltrunode/model/deployment_preference'
require 'veltrunode/dsl'

RSpec.describe Veltrunode::Model::DeploymentPreference do
  describe '.from and attribute normalization' do
    it 'normalizes Canary and Linear preset names to CodeDeploy Lambda deployment config names' do
      pref = described_class.from(
        type: 'Canary10Percent5Minutes',
        alarms: %i[errors duration]
      )

      expect(pref.type).to eq('Canary10Percent5Minutes')
      expect(pref.deployment_config_name).to eq('CodeDeployDefault.LambdaCanary10Percent5Minutes')
      expect(pref.alias_name).to eq('live')
      expect(pref.canary?).to be(true)
      expect(pref.linear?).to be(false)
      expect(pref.auto_rollback?).to be(true)
      expect(pref.effective_rollback_events).to eq(
        %w[DEPLOYMENT_FAILURE DEPLOYMENT_STOP_ON_ALARM DEPLOYMENT_STOP_ON_REQUEST]
      )

      linear = described_class.from(type: :linear_10_percent_every_1_minute)
      expect(linear.type).to eq('Linear10PercentEvery1Minute')
      expect(linear.deployment_config_name).to eq('CodeDeployDefault.LambdaLinear10PercentEvery1Minute')
      expect(linear.linear?).to be(true)
      expect(linear.effective_rollback_events).to eq(
        %w[DEPLOYMENT_FAILURE DEPLOYMENT_STOP_ON_REQUEST]
      )
    end

    it 'returns nil when disabled via false or enabled: false' do
      expect(described_class.from(false)).to be_nil
      expect(described_class.from(type: 'Canary10Percent5Minutes', enabled: false)).to be_nil
    end

    it 'raises ValidationError for invalid rollback events or blank type' do
      expect do
        described_class.new(type: '  ')
      end.to raise_error(Veltrunode::ValidationError, /type is required/)

      expect do
        described_class.new(type: 'Canary10Percent5Minutes', rollback_events: ['INVALID_EVENT'])
      end.to raise_error(Veltrunode::ValidationError, /Invalid rollback event/)
    end
  end

  describe 'DSL support' do
    it 'supports deployment_preference via function keyword argument, method call, block syntax, and defaults' do
      app = Veltrunode.application 'canary-app' do
        aws region: 'ap-northeast-1'
        stage :prod
        runtime ruby: '3.3'

        defaults do
          deployment_preference type: 'Linear10PercentEvery2Minutes', alarms: [:errors]
        end

        function :api, deployment_preference: {
          type: 'Canary10Percent5Minutes',
          alarms: %i[errors duration],
          hooks: { pre_traffic: :pre_check, post_traffic: :post_check }
        } do
          handler 'api.handler'
        end

        function :worker do
          handler 'worker.handler'
          deployment_preference do
            type 'Canary10Percent15Minutes'
            alias_name 'prod'
            alarms :errors, 'ExternalErrorAlarm'
            pre_traffic :smoke_test
            auto_rollback true
          end
        end

        function :inherited_fn do
          handler 'inherited.handler'
        end

        function :opt_out_fn do
          handler 'opt_out.handler'
          deployment_preference false
        end
      end

      api = app.functions[:api]
      expect(api.deployment_preference?).to be(true)
      expect(api.deployment_preference.type).to eq('Canary10Percent5Minutes')
      expect(api.deployment_preference.alarms).to eq(%i[errors duration])
      expect(api.deployment_preference.pre_traffic_hook).to eq(:pre_check)
      expect(api.deployment_preference.post_traffic_hook).to eq(:post_check)

      worker = app.functions[:worker]
      expect(worker.deployment_preference?).to be(true)
      expect(worker.deployment_preference.type).to eq('Canary10Percent15Minutes')
      expect(worker.deployment_preference.alias_name).to eq('prod')
      expect(worker.deployment_preference.alarms).to eq([:errors, 'ExternalErrorAlarm'])
      expect(worker.deployment_preference.pre_traffic_hook).to eq(:smoke_test)

      inherited = app.functions[:inherited_fn]
      expect(inherited.deployment_preference?).to be(true)
      expect(inherited.deployment_preference.type).to eq('Linear10PercentEvery2Minutes')

      opt_out = app.functions[:opt_out_fn]
      expect(opt_out.deployment_preference?).to be(false)
    end
  end
end
