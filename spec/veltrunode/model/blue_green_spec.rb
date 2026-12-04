# frozen_string_literal: true

require 'spec_helper'
require 'veltrunode/dsl'
require 'veltrunode/model/blue_green'
require 'veltrunode/validation/engine'
require 'veltrunode/compiler/manifest'

RSpec.describe Veltrunode::Model::BlueGreen do
  describe 'initialization and defaults' do
    it 'creates immutable configuration with default stages and settings' do
      bg = described_class.new

      expect(bg).to be_frozen
      expect(bg.enabled?).to be true
      expect(bg.blue_stage).to eq('blue')
      expect(bg.green_stage).to eq('green')
      expect(bg.active_stage).to be_nil
      expect(bg.auto_prune?).to be true
      expect(bg.retain_previous_stack?).to be false
      expect(bg.prune_delay_seconds).to eq(0.0)
      expect(bg.traffic_switch.strategy).to eq('alias')
      expect(bg.traffic_switch.target_alias).to eq('live')
      expect(bg.health_checks).to eq([])
    end

    it 'derives blue_stage and green_stage from base_stage when not explicitly specified' do
      bg = described_class.new(base_stage: :prod)

      expect(bg.blue_stage).to eq('prod-blue')
      expect(bg.green_stage).to eq('prod-green')
      expect(bg.stage_name_for(:blue)).to eq('prod-blue')
      expect(bg.stage_name_for(:green)).to eq('prod-green')
      expect(bg.stack_name_for('billing-api', :green)).to eq('billing-api-prod-green')
    end

    it 'normalizes active_stage from color or explicit stage name' do
      bg1 = described_class.new(base_stage: :prod, active_stage: :blue)
      expect(bg1.active_stage).to eq('blue')
      expect(bg1.resolve_target_color).to eq('green')

      bg2 = described_class.new(blue_stage: 'prod-a', green_stage: 'prod-b', active_stage: 'prod-b')
      expect(bg2.active_stage).to eq('green')
      expect(bg2.resolve_target_color).to eq('blue')
    end

    it 'resolves target color to blue on initial deploy when active_stage is nil' do
      bg = described_class.new(base_stage: :prod)
      expect(bg.resolve_target_color).to eq('blue')
      expect(bg.resolve_target_color(:blue)).to eq('green')
      expect(bg.resolve_target_color(:green)).to eq('blue')
    end

    it 'raises ValidationError when blue_stage and green_stage are identical' do
      expect do
        described_class.new(blue_stage: 'prod', green_stage: 'prod')
      end.to raise_error(Veltrunode::ValidationError, /must be distinct/)
    end

    it 'raises ValidationError on invalid active_stage' do
      expect do
        described_class.new(active_stage: :yellow)
      end.to raise_error(Veltrunode::ValidationError, /Invalid active_stage/)
    end

    it 'raises ValidationError on negative prune_delay_seconds' do
      expect do
        described_class.new(prune_delay_seconds: -5)
      end.to raise_error(Veltrunode::ValidationError, /prune_delay_seconds/)
    end
  end

  describe Veltrunode::Model::BlueGreen::HealthCheck do
    it 'supports http, lambda, command, and proc health checks' do
      http_hc = described_class.new(type: :http, endpoint: '/health', expect_status: 200, retries: 3, interval: 2)
      lambda_hc = described_class.new(type: :invoke, function: :health, payload: { ping: true }, expect_status: 200)
      cmd_hc = described_class.new(type: :shell, command: 'bundle exec rspec spec/smoke')
      proc_hc = described_class.new(type: :verify, name: 'db_check', callable: ->(_ctx) { true })

      expect(http_hc).to be_http
      expect(http_hc.method).to eq('GET')
      expect(http_hc.retries).to eq(3)
      expect(http_hc.interval).to eq(2.0)

      expect(lambda_hc).to be_lambda
      expect(lambda_hc.function).to eq('health')
      expect(lambda_hc.payload).to eq({ 'ping' => true })

      expect(cmd_hc).to be_command
      expect(cmd_hc.command).to eq('bundle exec rspec spec/smoke')

      expect(proc_hc).to be_proc
      expect(proc_hc.name).to eq('db_check')
      expect(proc_hc.to_h['callable']).to eq('<Proc>')
    end

    it 'validates required fields and timing constraints' do
      expect do
        described_class.new(type: :invalid)
      end.to raise_error(Veltrunode::ValidationError, /Invalid health_check type/)

      expect do
        described_class.new(type: :http)
      end.to raise_error(Veltrunode::ValidationError, /endpoint/)

      expect do
        described_class.new(type: :lambda)
      end.to raise_error(Veltrunode::ValidationError, /function/)

      expect do
        described_class.new(type: :command)
      end.to raise_error(Veltrunode::ValidationError, /command/)

      expect do
        described_class.new(type: :proc)
      end.to raise_error(Veltrunode::ValidationError, /callable/)

      expect do
        described_class.new(type: :http, endpoint: '/health', retries: -1)
      end.to raise_error(Veltrunode::ValidationError, /retries/)
    end
  end

  describe Veltrunode::Model::BlueGreen::TrafficSwitch do
    it 'supports alias, route53, api_gateway, and custom strategies' do
      alias_sw = described_class.new(strategy: :alias, target_alias: :live)
      r53_sw = described_class.new(strategy: :route53, hosted_zone_id: 'Z123456', record_name: 'api.example.com')
      apigw_sw = described_class.new(strategy: :api_gateway, api_gateway_stage: 'prod')
      custom_sw = described_class.new(strategy: :custom, callable: ->(_ctx) { { ok: true } })

      expect(alias_sw).to be_alias
      expect(r53_sw).to be_route53
      expect(apigw_sw).to be_api_gateway
      expect(custom_sw).to be_custom
    end

    it 'raises ValidationError when route53 is missing hosted_zone_id or record_name' do
      expect do
        described_class.new(strategy: :route53, hosted_zone_id: 'Z123')
      end.to raise_error(Veltrunode::ValidationError, /hosted_zone_id and record_name/)
    end
  end

  describe 'DSL integration via Veltrunode::DSL.application' do
    it 'parses full blue_green block syntax with health_check block, traffic_switch, and auto_prune' do
      app = Veltrunode::DSL.application('billing-api') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :prod

        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
        end

        function :health do
          handler 'health.handler'
          runtime 'ruby3.3'
        end

        blue_green do
          blue_stage 'prod-blue'
          green_stage 'prod-green'
          active_stage :blue

          health_check do
            http '/health', expect_status: 200, retries: 3, interval: 2, timeout: 10
            invoke :health, payload: { check: 'db' }, expect_status: 200
            command 'bundle exec rspec spec/smoke'
            verify :custom_smoke do |ctx|
              !ctx[:outputs].nil?
            end
          end

          traffic_switch strategy: :alias, target_alias: :live
          auto_prune true
          prune_delay_seconds 15
        end
      end

      expect(app.blue_green?).to be true
      bg = app.blue_green
      expect(bg.blue_stage).to eq('prod-blue')
      expect(bg.green_stage).to eq('prod-green')
      expect(bg.active_stage).to eq('blue')
      expect(bg.auto_prune?).to be true
      expect(bg.prune_delay_seconds).to eq(15.0)
      expect(bg.traffic_switch.strategy).to eq('alias')
      expect(bg.traffic_switch.target_alias).to eq('live')
      expect(bg.health_checks.size).to eq(4)
      expect(bg.health_checks.map(&:type)).to eq(%w[http lambda command proc])
    end

    it 'derives stages automatically from application stage even if stage is declared after blue_green' do
      app = Veltrunode::DSL.application('orders-api') do
        blue_green do
          smoke_test :http, '/ping', expect_status: 200
          retain_previous_stack true
        end

        stage :production
      end

      expect(app.blue_green.blue_stage).to eq('production-blue')
      expect(app.blue_green.green_stage).to eq('production-green')
      expect(app.blue_green.auto_prune?).to be false
      expect(app.blue_green.health_checks.first.endpoint).to eq('/ping')
    end

    it 'supports shorthand blue_green true, false, and hash syntax' do
      app_enabled = Veltrunode::DSL.application('shorthand-app') do
        stage :staging
        blue_green true
      end
      expect(app_enabled.blue_green?).to be true
      expect(app_enabled.blue_green.blue_stage).to eq('staging-blue')
      expect(app_enabled.blue_green.green_stage).to eq('staging-green')

      app_disabled = Veltrunode::DSL.application('disabled-app') do
        blue_green true
        blue_green false
      end
      expect(app_disabled.blue_green?).to be false

      app_hash = Veltrunode::DSL.application('hash-app') do
        blue_green blue_stage: 'v1', green_stage: 'v2', auto_prune: false
      end
      expect(app_hash.blue_green.blue_stage).to eq('v1')
      expect(app_hash.blue_green.green_stage).to eq('v2')
      expect(app_hash.blue_green.auto_prune?).to be false
    end

    it 'creates stage-scoped immutable clones via Application#with_stage' do
      app = Veltrunode::DSL.application('billing-api') do
        stage :prod
        blue_green true
        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
        end
      end

      green_app = app.with_stage('prod-green', extra_tags: { 'veltrunode:blue_green:color' => 'green' })

      expect(app.stage).to eq('prod')
      expect(green_app.stage).to eq('prod-green')
      expect(green_app.tags['veltrunode:blue_green:color']).to eq('green')
      expect(green_app.functions.size).to eq(1)
      expect(green_app.blue_green).to eq(app.blue_green)
    end

    it 'validates unknown lambda health_check function references and warns when health_checks is empty' do
      app_bad_fn = Veltrunode::DSL.application('bad-bg-app') do
        stage :dev
        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
        end
        blue_green do
          health_check :invoke, :nonexistent_health_fn
        end
      end

      diags = Veltrunode::Validation::Engine.run(app_bad_fn)
      expect(diags.map(&:code)).to include('VLT-REF-BG-FUNCTION')
      expect(diags.find { |d| d.code == 'VLT-REF-BG-FUNCTION' }.severity).to eq(:error)

      app_no_hc = Veltrunode::DSL.application('warn-bg-app') do
        stage :dev
        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
        end
        blue_green true
      end

      warn_diags = Veltrunode::Validation::Engine.run(app_no_hc)
      expect(warn_diags.map(&:code)).to include('VLT-DSL-BG-NO-HEALTHCHECK')
      expect(warn_diags.find { |d| d.code == 'VLT-DSL-BG-NO-HEALTHCHECK' }.severity).to eq(:warning)
    end

    it 'includes blue_green metadata in compiled manifest only when enabled' do
      app_with_bg = Veltrunode::DSL.application('bg-manifest-app') do
        stage :prod
        blue_green do
          health_check :http, '/health'
        end
      end

      manifest = Veltrunode::Compiler::Manifest.to_h(application: app_with_bg)
      expect(manifest['blue_green']).to include(
        'enabled' => true,
        'blue_stage' => 'prod-blue',
        'green_stage' => 'prod-green',
        'auto_prune' => true
      )

      app_without_bg = Veltrunode::DSL.application('plain-manifest-app') do
        stage :dev
      end
      plain_manifest = Veltrunode::Compiler::Manifest.to_h(application: app_without_bg)
      expect(plain_manifest).not_to have_key('blue_green')
    end
  end
end
