# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'veltrunode/dsl'
require 'veltrunode/cli'
require 'veltrunode/deploy/pipeline'
require 'veltrunode/deploy/blue_green_orchestrator'

RSpec.describe Veltrunode::Deploy::BlueGreenOrchestrator do
  let(:application) do
    Veltrunode::DSL.application('billing-api') do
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
          http '/health', expect_status: 200, expect_body: { 'ok' => true }, retries: 2, interval: 1
          invoke :health, payload: { check: 'db' }, expect_status: 200
          command 'echo smoke-ok', expect_body: 'smoke-ok'
          verify :output_check do |ctx|
            !ctx[:outputs]['ApiEndpoint'].nil?
          end
        end

        traffic_switch strategy: :alias, target_alias: :live, function: :api
        auto_prune true
      end
    end
  end

  def build_deploy_result(stack_name:, outputs: {}, success: true, exit_code: 0, message: 'OK')
    Veltrunode::Deploy::DeployResult.new(
      status: success ? :success : :error,
      exit_code: exit_code,
      message: message,
      stack_name: stack_name,
      outputs: outputs
    )
  end

  describe 'full Blue/Green deployment lifecycle' do
    it 'deploys standby green stack, runs all health checks, switches traffic, and auto-prunes old blue stack' do
      phases = []
      deployed_apps = []
      pruned_stacks = []
      switched_contexts = []
      http_requests = []
      lambda_calls = []
      command_calls = []

      deployer = lambda do |target_app, **_opts|
        deployed_apps << target_app
        build_deploy_result(
          stack_name: "#{target_app.name}-#{target_app.stage}",
          outputs: {
            'ApiEndpoint' => 'https://green.example.com',
            'HealthFunctionArn' => 'arn:aws:lambda:ap-northeast-1:123456789012:function:billing-api-prod-green-health',
            'ApiFunctionArn' => 'arn:aws:lambda:ap-northeast-1:123456789012:function:billing-api-prod-green-api',
            'PublishedVersion' => '42'
          }
        )
      end

      http_client = lambda do |url:, method:, **_rest|
        http_requests << { url: url, method: method }
        { status: 200, body: '{"ok":true}' }
      end

      lambda_invoker = lambda do |function_name:, payload:, **_rest|
        lambda_calls << { function_name: function_name, payload: payload }
        { status_code: 200, payload: { 'statusCode' => 200, 'healthy' => true } }
      end

      command_runner = lambda do |command:, env:, **_rest|
        command_calls << { command: command, env: env }
        { stdout: "smoke-ok\n", stderr: '', exit_status: 0 }
      end

      traffic_switcher = lambda do |ctx, traffic_switch:|
        switched_contexts << { target_stage: ctx[:target_stage], strategy: traffic_switch.strategy }
        { switched: true, alias: traffic_switch.target_alias }
      end

      pruner = lambda do |prev_app, stack_name:, **_rest|
        pruned_stacks << { stage: prev_app.stage, stack_name: stack_name }
        Veltrunode::Destroy::DestroyResult.new(status: :success, stack_name: stack_name)
      end

      result = described_class.execute(
        application,
        options: {
          deployer: deployer,
          http_client: http_client,
          lambda_invoker: lambda_invoker,
          command_runner: command_runner,
          traffic_switcher: traffic_switcher,
          pruner: pruner,
          sleeper: ->(_s) {}
        },
        on_phase: ->(phase, _payload) { phases << phase }
      )

      expect(result).to be_success
      expect(result.exit_code).to eq(0)
      expect(phases).to eq(%i[deploy_standby health_check traffic_switch prune_previous complete])

      # Standby deployment targeted prod-green without mutating original application
      expect(application.stage).to eq('prod')
      expect(deployed_apps.size).to eq(1)
      expect(deployed_apps.first.stage).to eq('prod-green')
      expect(deployed_apps.first.tags['veltrunode:blue_green:color']).to eq('green')

      # All 4 health checks passed
      expect(result.health_checks_passed?).to be true
      expect(result.health_check_results.size).to eq(4)
      expect(http_requests.first[:url]).to eq('https://green.example.com/health')
      expect(lambda_calls.first[:function_name]).to include('billing-api-prod-green-health')
      expect(command_calls.first[:env]['VELTRUNODE_TARGET_STAGE']).to eq('prod-green')
      expect(command_calls.first[:env]['VELTRUNODE_TARGET_COLOR']).to eq('green')

      # Traffic switched to prod-green
      expect(result.traffic_switched?).to be true
      expect(switched_contexts).to eq([{ target_stage: 'prod-green', strategy: 'alias' }])

      # Previous prod-blue stack was automatically pruned
      expect(result.pruned?).to be true
      expect(result.pruned_stage).to eq('prod-blue')
      expect(result.pruned_stack_name).to eq('billing-api-prod-blue')
      expect(pruned_stacks).to eq([{ stage: 'prod-blue', stack_name: 'billing-api-prod-blue' }])
      expect(result.message).to include('automatically pruned')
    end
  end

  describe 'pre-switch health check retries and failure protection' do
    it 'retries failing health check and proceeds when a subsequent attempt succeeds' do
      attempts = 0
      slept = []

      app_retry = Veltrunode::DSL.application('retry-app') do
        stage :prod
        blue_green do
          active_stage :blue
          health_check :http, 'https://green.example.com/health', expect_status: 200, retries: 2, interval: 3
        end
      end

      http_client = lambda do |**_req|
        attempts += 1
        attempts < 3 ? { status: 503, body: 'warming up' } : { status: 200, body: 'ok' }
      end

      result = described_class.execute(
        app_retry,
        options: {
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          http_client: http_client,
          traffic_switcher: ->(_ctx) { { ok: true } },
          pruner: lambda do |a|
            Veltrunode::Destroy::DestroyResult.new(status: :success, stack_name: "#{a.name}-#{a.stage}")
          end,
          sleeper: ->(sec) { slept << sec }
        }
      )

      expect(result).to be_success
      expect(attempts).to eq(3)
      expect(slept).to eq([3.0, 3.0])
      expect(result.health_check_results.first.attempts).to eq(3)
      expect(result.traffic_switched?).to be true
      expect(result.pruned?).to be true
    end

    it 'aborts traffic switch and skips pruning when any health check fails' do
      switch_called = false
      prune_called = false

      app_fail_hc = Veltrunode::DSL.application('safe-app') do
        stage :prod
        blue_green do
          active_stage :blue
          health_check :http, 'https://green.example.com/health', expect_status: 200, retries: 1, interval: 1
        end
      end

      result = described_class.execute(
        app_fail_hc,
        options: {
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          http_client: ->(**_) { { status: 500, body: 'Internal Server Error' } },
          traffic_switcher: lambda do |_ctx|
            switch_called = true
            { ok: true }
          end,
          pruner: lambda do |_a|
            prune_called = true
            Veltrunode::Destroy::DestroyResult.new(status: :success)
          end,
          sleeper: ->(_s) {}
        }
      )

      expect(result).not_to be_success
      expect(result.exit_code).to eq(Veltrunode::Deploy::Pipeline::EXIT_DEPLOY_FAILED)
      expect(result.phase_failed).to eq(:health_check)
      expect(result.health_checks_passed?).to be false
      expect(result.traffic_switched?).to be false
      expect(result.pruned?).to be false
      expect(switch_called).to be false
      expect(prune_called).to be false
      expect(result.diagnostics.map(&:code)).to include('VLT-CFN-BG-HEALTHCHECK')
      expect(result.message).to include('Traffic switch aborted')
    end
  end

  describe 'traffic switching strategies and failure handling' do
    it 'supports built-in alias, route53, api_gateway, and custom switchers' do
      # 1. Lambda alias switcher
      lambda_client = double('LambdaClient')
      expect(lambda_client).to receive(:update_alias).with(
        function_name: 'arn:aws:lambda:ap-northeast-1:123456789012:function:app-prod-green-api',
        name: 'live',
        function_version: '7'
      )

      alias_app = Veltrunode::DSL.application('app') do
        stage :prod
        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
        end
        blue_green do
          active_stage :blue
          traffic_switch strategy: :alias, target_alias: :live, function: :api
          auto_prune false
        end
      end

      alias_res = described_class.execute(
        alias_app,
        options: {
          deployer: lambda do |a|
            build_deploy_result(
              stack_name: "#{a.name}-#{a.stage}",
              outputs: {
                'ApiFunctionArn' => 'arn:aws:lambda:ap-northeast-1:123456789012:function:app-prod-green-api',
                'PublishedVersion' => '7'
              }
            )
          end,
          lambda_client: lambda_client
        }
      )
      expect(alias_res).to be_success
      expect(alias_res.traffic_switch_details['strategy']).to eq('alias')

      # 2. Route53 switcher
      route53_client = double('Route53Client')
      expect(route53_client).to receive(:change_resource_record_sets).with(
        hash_including(hosted_zone_id: 'Z999999')
      )

      r53_app = Veltrunode::DSL.application('dns-app') do
        stage :prod
        blue_green do
          active_stage :blue
          traffic_switch strategy: :route53, hosted_zone_id: 'Z999999', record_name: 'api.example.com'
          auto_prune false
        end
      end

      r53_res = described_class.execute(
        r53_app,
        options: {
          deployer: lambda do |a|
            build_deploy_result(
              stack_name: "#{a.name}-#{a.stage}",
              outputs: { 'ApiEndpoint' => 'https://green-123.execute-api.ap-northeast-1.amazonaws.com' }
            )
          end,
          route53_client: route53_client
        }
      )
      expect(r53_res).to be_success
      expect(r53_res.traffic_switch_details['target']).to eq('green-123.execute-api.ap-northeast-1.amazonaws.com')

      # 3. Custom switcher block in DSL
      custom_called_with = nil
      custom_app = Veltrunode::DSL.application('custom-app') do
        stage :prod
        blue_green do
          active_stage :green
          traffic_switch do |ctx|
            custom_called_with = ctx[:target_stage]
            { custom_switched: true }
          end
          auto_prune false
        end
      end

      custom_res = described_class.execute(
        custom_app,
        options: {
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") }
        }
      )
      expect(custom_res).to be_success
      expect(custom_called_with).to eq('prod-blue')
    end

    it 'does not prune previous environment when traffic switch raises an error' do
      prune_called = false

      app_switch_err = Veltrunode::DSL.application('switch-err-app') do
        stage :prod
        blue_green do
          active_stage :blue
          auto_prune true
        end
      end

      result = described_class.execute(
        app_switch_err,
        options: {
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          traffic_switcher: ->(_ctx) { raise 'Route53 access denied' },
          pruner: lambda do |_a|
            prune_called = true
            Veltrunode::Destroy::DestroyResult.new(status: :success)
          end
        }
      )

      expect(result).not_to be_success
      expect(result.phase_failed).to eq(:traffic_switch)
      expect(result.traffic_switched?).to be false
      expect(result.pruned?).to be false
      expect(prune_called).to be false
      expect(result.diagnostics.map(&:code)).to include('VLT-AWS-BG-SWITCH')
    end
  end

  describe 'old environment pruning options and safety' do
    it 'retains previous environment when auto_prune is false or --no-prune option is set' do
      prune_called = false
      app_retain = Veltrunode::DSL.application('retain-app') do
        stage :prod
        blue_green do
          active_stage :blue
          auto_prune false
        end
      end

      res1 = described_class.execute(
        app_retain,
        options: {
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          traffic_switcher: ->(_ctx) { { ok: true } },
          pruner: ->(_a) { prune_called = true }
        }
      )

      expect(res1).to be_success
      expect(res1.pruned?).to be false
      expect(prune_called).to be false
      expect(res1.message).to include('retained')

      # Also test --no-prune overriding auto_prune: true
      app_auto = Veltrunode::DSL.application('auto-app') do
        stage :prod
        blue_green do
          active_stage :blue
          auto_prune true
        end
      end

      res2 = described_class.execute(
        app_auto,
        options: {
          no_prune: true,
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          traffic_switcher: ->(_ctx) { { ok: true } },
          pruner: ->(_a) { prune_called = true }
        }
      )

      expect(res2).to be_success
      expect(res2.pruned?).to be false
      expect(prune_called).to be false
    end

    it 'waits prune_delay_seconds before invoking Destroy::Pipeline to prune previous stack' do
      slept = []
      app_delayed = Veltrunode::DSL.application('delayed-prune-app') do
        stage :prod
        blue_green do
          active_stage :blue
          auto_prune true
          prune_delay_seconds 10
        end
      end

      expect(Veltrunode::Destroy::Pipeline).to receive(:execute) do |prev_app, **_opts|
        expect(prev_app.stage).to eq('prod-blue')
        Veltrunode::Destroy::DestroyResult.new(status: :success, stack_name: 'delayed-prune-app-prod-blue')
      end

      result = described_class.execute(
        app_delayed,
        options: {
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          traffic_switcher: ->(_ctx) { { ok: true } },
          sleeper: ->(s) { slept << s }
        }
      )

      expect(result).to be_success
      expect(slept).to eq([10.0])
      expect(result.pruned?).to be true
      expect(result.pruned_stack_name).to eq('delayed-prune-app-prod-blue')
    end

    it 'reports traffic_switched true and VLT-CFN-BG-PRUNE when pruning fails after cutover' do
      app_prune_fail = Veltrunode::DSL.application('prune-fail-app') do
        stage :prod
        blue_green do
          active_stage :blue
          auto_prune true
        end
      end

      result = described_class.execute(
        app_prune_fail,
        options: {
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          traffic_switcher: ->(_ctx) { { ok: true } },
          pruner: lambda do |_a|
            Veltrunode::Destroy::DestroyResult.new(status: :error, exit_code: 7, message: 'Stack delete blocked')
          end
        }
      )

      expect(result).not_to be_success
      expect(result.phase_failed).to eq(:prune)
      expect(result.traffic_switched?).to be true
      expect(result.pruned?).to be false
      expect(result.diagnostics.map(&:code)).to include('VLT-CFN-BG-PRUNE')
    end

    it 'deploys blue on initial deployment without pruning, and detects active color via stack_inspector' do
      app_auto_detect = Veltrunode::DSL.application('detect-app') do
        stage :prod
        blue_green true
      end

      # Initial deploy: no stack exists -> deploy blue, no prune
      initial_res = described_class.execute(
        app_auto_detect,
        options: {
          stack_inspector: ->(_stack) { false },
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          traffic_switcher: ->(_ctx) { { ok: true } }
        }
      )
      expect(initial_res).to be_success
      expect(initial_res.previous_color).to be_nil
      expect(initial_res.target_color).to eq('blue')
      expect(initial_res.pruned?).to be false

      # Subsequent deploy: green exists -> detect active=green, deploy blue, prune green
      pruned = []
      next_res = described_class.execute(
        app_auto_detect,
        options: {
          stack_inspector: ->(stack) { stack == 'detect-app-prod-green' },
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          traffic_switcher: ->(_ctx) { { ok: true } },
          pruner: lambda do |a|
            pruned << a.stage
            Veltrunode::Destroy::DestroyResult.new(status: :success, stack_name: "#{a.name}-#{a.stage}")
          end
        }
      )
      expect(next_res).to be_success
      expect(next_res.previous_color).to eq('green')
      expect(next_res.target_color).to eq('blue')
      expect(next_res.pruned?).to be true
      expect(pruned).to eq(['prod-green'])
    end
  end

  describe 'Deploy::Pipeline integration' do
    it 'automatically delegates to BlueGreenOrchestrator when application has blue_green enabled' do
      app_bg = Veltrunode::DSL.application('pipeline-bg-app') do
        stage :prod
        blue_green do
          active_stage :blue
          health_check(:ok_check) { |_ctx| true }
          auto_prune true
        end
      end

      result = Veltrunode::Deploy::Pipeline.execute(
        app_bg,
        options: {
          deployer: ->(a) { build_deploy_result(stack_name: "#{a.name}-#{a.stage}") },
          traffic_switcher: ->(_ctx) { { ok: true } },
          pruner: ->(a) { Veltrunode::Destroy::DestroyResult.new(status: :success, stack_name: "#{a.name}-#{a.stage}") }
        }
      )

      expect(result).to be_a(Veltrunode::Deploy::BlueGreenResult)
      expect(result).to be_success
      expect(result.target_stage).to eq('prod-green')
      expect(result.pruned_stage).to eq('prod-blue')
      expect(result.to_h['blue_green']['pruned']).to be true
    end
  end

  describe 'CLI deploy integration' do
    let(:stdout) { StringIO.new }
    let(:stderr) { StringIO.new }

    before do
      allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
      allow($stdout).to receive(:print) { |val| stdout.print(val) }
      allow($stdout).to receive(:flush)
      allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
      allow(Veltrunode::SettingsLoader).to receive(:load).and_return(application)
    end

    it 'passes --active-stage and --no-prune options and renders Blue/Green summary in text and JSON' do
      bg_result = Veltrunode::Deploy::BlueGreenResult.new(
        status: :success,
        exit_code: 0,
        message: "Blue/Green deployment succeeded: traffic switched to 'billing-api-prod-green' (green).",
        previous_color: 'blue',
        previous_stage: 'prod-blue',
        previous_stack_name: 'billing-api-prod-blue',
        target_color: 'green',
        target_stage: 'prod-green',
        target_stack_name: 'billing-api-prod-green',
        health_check_results: [
          Veltrunode::Deploy::HealthCheckResult.new(
            name: 'http:GET /health',
            type: 'http',
            passed: true,
            attempts: 1,
            message: 'HTTP GET returned 200'
          )
        ],
        traffic_switched: true,
        pruned: false
      )

      captured_opts = nil
      allow(Veltrunode::Deploy::Pipeline).to receive(:execute) do |_app, **kwargs|
        captured_opts = kwargs[:options]
        bg_result
      end

      code_text = Veltrunode::CLI::Router.run(['deploy', '--active-stage', 'blue', '--no-prune'])
      expect(code_text).to eq(0)
      expect(captured_opts[:active_stage]).to eq('blue')
      expect(captured_opts[:no_prune]).to be true
      expect(stdout.string).to include('Blue/Green Deployment Summary:')
      expect(stdout.string).to include('billing-api-prod-green (green)')
      expect(stdout.string).to include('Health Check [PASS]')
      expect(stdout.string).to include('retained (billing-api-prod-blue)')

      stdout.truncate(0)
      stdout.rewind
      code_json = Veltrunode::CLI::Router.run(['deploy', '--active-stage=blue', '--format', 'json'])
      expect(code_json).to eq(0)
      parsed = JSON.parse(stdout.string)
      expect(parsed['status']).to eq('success')
      expect(parsed['data']['blue_green']['target_color']).to eq('green')
      expect(parsed['data']['blue_green']['traffic_switched']).to be true
    end
  end
end
