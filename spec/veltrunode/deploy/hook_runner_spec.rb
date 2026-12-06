# frozen_string_literal: true

require 'spec_helper'
require 'rbconfig'
require 'stringio'
require 'veltrunode/dsl'
require 'veltrunode/cli'
require 'veltrunode/deploy/pipeline'
require 'veltrunode/deploy/hook_runner'

RSpec.describe Veltrunode::Deploy::HookRunner do
  let(:application) do
    Veltrunode::DSL.application('billing-api') do
      aws region: 'ap-northeast-1', account: '123456789012'
      stage :prod

      function :api do
        handler 'api.handler'
        runtime 'ruby3.3'
      end

      hooks do
        pre_deploy 'bundle exec rails db:migrate', name: :db_migrate, env: { 'MIGRATE_MODE' => 'safe' }
        post_deploy './scripts/clear_cache.sh', name: :clear_cache
        on_failure './scripts/notify_failure.sh', name: :notify_failure
      end
    end
  end

  let(:mock_build_result) do
    instance_double(
      'Veltrunode::Build::BuildResult',
      template_path: '/tmp/build/template.yml',
      manifest_path: '/tmp/build/manifest.json',
      function_results: [],
      layer_results: []
    )
  end

  let(:mock_change) do
    Veltrunode::AWS::ResourceChange.new(
      logical_resource_id: 'ApiFunction',
      resource_type: 'AWS::Lambda::Function',
      action: 'Modify'
    )
  end

  let(:mock_cs_result) do
    Veltrunode::AWS::ChangeSetResult.new(
      stack_name: 'billing-api-prod',
      change_set_name: 'veltrunode-plan-12345',
      changes: [mock_change]
    )
  end

  let(:mock_stack_event) do
    Veltrunode::AWS::StackEvent.new(
      event_id: 'ev-1',
      logical_resource_id: 'ApiFunction',
      resource_type: 'AWS::Lambda::Function',
      resource_status: 'UPDATE_COMPLETE',
      timestamp: Time.now
    )
  end

  describe 'environment variable injection and subprocess execution' do
    it 'passes stack name, change set name, outputs, and custom env to real subprocesses' do
      script = <<~RUBY
        puts [
          ENV['VELTRUNODE_APP'],
          ENV['VELTRUNODE_STAGE'],
          ENV['VELTRUNODE_REGION'],
          ENV['VELTRUNODE_ACCOUNT'],
          ENV['VELTRUNODE_STACK_NAME'],
          ENV['VELTRUNODE_CHANGE_SET_NAME'],
          ENV['VELTRUNODE_HOOK_EVENT'],
          ENV['VELTRUNODE_HOOK_NAME'],
          ENV['VELTRUNODE_DEPLOY_STATUS'],
          ENV['CUSTOM_FLAG']
        ].join('|')
      RUBY

      hook = Veltrunode::Model::DeployHook.new(
        event: :post_deploy,
        name: :env_check,
        command: [RbConfig.ruby, '-e', script],
        env: { 'CUSTOM_FLAG' => 'enabled' }
      )

      outcome = described_class.run_event(
        :post_deploy,
        hooks: [hook],
        application: application,
        context: {
          stack_name: 'billing-api-prod',
          change_set_name: 'cs-999',
          outputs: { 'ApiEndpoint' => 'https://api.example.com' },
          deploy_status: 'succeeded'
        }
      )

      expect(outcome).to be_success
      result = outcome.results.first
      expect(result.stdout.strip).to eq(
        'billing-api|prod|ap-northeast-1|123456789012|billing-api-prod|cs-999|post_deploy|env_check|succeeded|enabled'
      )
      expect(result.env_keys).to include('VELTRUNODE_STACK_OUTPUTS_JSON', 'VELTRUNODE_STACK_NAME',
                                         'VELTRUNODE_CHANGE_SET_NAME')
    end

    it 'terminates shell hook when timeout is exceeded' do
      hook = Veltrunode::Model::DeployHook.new(
        event: :pre_deploy,
        name: :slow_hook,
        command: [RbConfig.ruby, '-e', 'sleep 5'],
        timeout: 0.1
      )

      outcome = described_class.run_event(:pre_deploy, hooks: [hook], application: application)

      expect(outcome).to be_failed
      expect(outcome.failed_result.timed_out?).to be true
      expect(outcome.failed_result.message).to include('timed out')
      expect(outcome.diagnostics.map(&:code)).to include('VLT-CFN-HOOK-FAILED')
    end
  end

  describe 'Deploy::Pipeline lifecycle integration' do
    let(:mock_cs_manager) { instance_double(Veltrunode::AWS::ChangeSetManager) }

    before do
      allow(Veltrunode::Validation::Engine).to receive(:run).and_return([])
      allow(Veltrunode::Build::Pipeline).to receive(:execute).and_return(mock_build_result)
      allow(Veltrunode::AWS::AccountRegionGuard).to receive(:check).and_return([])
      allow(mock_cs_manager).to receive(:create_and_describe_change_set).and_return(mock_cs_result)
      allow(mock_cs_manager).to receive(:execute_change_set)
      allow(mock_cs_manager).to receive(:wait_for_stack_completion)
        .and_yield(mock_stack_event).and_return([mock_stack_event])
      allow(mock_cs_manager).to receive(:fetch_stack_template).and_return("AWSTemplateFormatVersion: '2010-09-09'\n")
      allow(mock_cs_manager).to receive(:delete_change_set)
      allow(mock_cs_manager).to receive(:rollback_stack)
        .and_return({ 'strategy' => 'restore_previous_template', 'stack_name' => 'billing-api-prod' })
    end

    it 'runs pre_deploy before Change Set execution and post_deploy after completion with full env' do
      call_order = []
      captured_envs = {}

      allow(mock_cs_manager).to receive(:execute_change_set) do
        call_order << :execute_change_set
      end

      command_runner = lambda do |hook:, env:, **_rest|
        call_order << hook.event.to_sym
        captured_envs[hook.event] = env
        { stdout: "#{hook.name} ok", stderr: '', exit_status: 0 }
      end

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: {
          yes: true,
          change_set_manager: mock_cs_manager,
          hook_command_runner: command_runner
        }
      )

      expect(result).to be_success
      expect(call_order).to eq(%i[pre_deploy execute_change_set post_deploy])
      expect(result.hook_results.map(&:event)).to eq(%w[pre_deploy post_deploy])
      expect(result.rollback_performed?).to be false

      expect(captured_envs['pre_deploy']['VELTRUNODE_STACK_NAME']).to eq('billing-api-prod')
      expect(captured_envs['pre_deploy']['VELTRUNODE_CHANGE_SET_NAME']).to eq('veltrunode-plan-12345')
      expect(captured_envs['pre_deploy']['MIGRATE_MODE']).to eq('safe')
      expect(captured_envs['post_deploy']['VELTRUNODE_STACK_NAME']).to eq('billing-api-prod')
      expect(captured_envs['post_deploy']['VELTRUNODE_DEPLOY_STATUS']).to eq('succeeded')
    end

    it 'aborts deploy, deletes unused Change Set, and runs on_failure when pre_deploy fails' do
      executed_events = []
      on_failure_env = nil

      expect(mock_cs_manager).not_to receive(:execute_change_set)
      expect(mock_cs_manager).to receive(:delete_change_set).with(
        stack_name: 'billing-api-prod',
        change_set_name: 'veltrunode-plan-12345'
      )

      command_runner = lambda do |hook:, env:, **_rest|
        executed_events << hook.event
        if hook.event == 'pre_deploy'
          { stdout: '', stderr: 'DB migration failed: lock timeout', exit_status: 1 }
        else
          on_failure_env = env
          { stdout: 'notified', stderr: '', exit_status: 0 }
        end
      end

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: {
          yes: true,
          change_set_manager: mock_cs_manager,
          hook_command_runner: command_runner
        }
      )

      expect(result).not_to be_success
      expect(result.exit_code).to eq(Veltrunode::Deploy::Pipeline::EXIT_DEPLOY_FAILED)
      expect(executed_events).to eq(%w[pre_deploy on_failure])
      expect(result.rollback_performed?).to be false
      expect(result.diagnostics.map(&:code)).to include('VLT-CFN-HOOK-FAILED')
      expect(result.message).to include('pre_deploy hook')
      expect(on_failure_env['VELTRUNODE_FAILED_STEP']).to eq('pre_deploy')
      expect(on_failure_env['VELTRUNODE_STACK_NAME']).to eq('billing-api-prod')
      expect(on_failure_env['VELTRUNODE_CHANGE_SET_NAME']).to eq('veltrunode-plan-12345')
      expect(on_failure_env['VELTRUNODE_FAILURE_REASON']).to include('db_migrate')
    end

    it 'triggers automatic stack rollback and runs on_failure when post_deploy fails' do
      executed_events = []
      on_failure_env = nil

      expect(mock_cs_manager).to receive(:fetch_stack_template).with('billing-api-prod')
      expect(mock_cs_manager).to receive(:rollback_stack).with(
        stack_name: 'billing-api-prod',
        previous_template: "AWSTemplateFormatVersion: '2010-09-09'\n"
      ).and_return({ 'strategy' => 'restore_previous_template', 'stack_name' => 'billing-api-prod' })

      command_runner = lambda do |hook:, env:, **_rest|
        executed_events << hook.event
        case hook.event
        when 'pre_deploy'
          { stdout: 'migrated', stderr: '', exit_status: 0 }
        when 'post_deploy'
          { stdout: '', stderr: 'Smoke test 500 error', exit_status: 2 }
        when 'on_failure'
          on_failure_env = env
          { stdout: 'alert sent', stderr: '', exit_status: 0 }
        end
      end

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: {
          yes: true,
          change_set_manager: mock_cs_manager,
          hook_command_runner: command_runner
        }
      )

      expect(result).not_to be_success
      expect(result.exit_code).to eq(Veltrunode::Deploy::Pipeline::EXIT_DEPLOY_FAILED)
      expect(executed_events).to eq(%w[pre_deploy post_deploy on_failure])
      expect(result.rollback_performed?).to be true
      expect(result.rollback_details['strategy']).to eq('restore_previous_template')
      expect(result.message).to include('rolled back')
      expect(result.diagnostics.map(&:code)).to include('VLT-CFN-HOOK-FAILED')
      expect(on_failure_env['VELTRUNODE_FAILED_STEP']).to eq('post_deploy')
      expect(on_failure_env['VELTRUNODE_ROLLBACK_PERFORMED']).to eq('true')
    end

    it 'skips rollback when --no-rollback option is set on post_deploy failure' do
      expect(mock_cs_manager).not_to receive(:rollback_stack)

      command_runner = lambda do |hook:, **_rest|
        if hook.event == 'post_deploy'
          { stdout: '', stderr: 'cache clear failed', exit_status: 1 }
        else
          { stdout: 'ok', stderr: '', exit_status: 0 }
        end
      end

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: {
          yes: true,
          no_rollback: true,
          change_set_manager: mock_cs_manager,
          hook_command_runner: command_runner
        }
      )

      expect(result).not_to be_success
      expect(result.rollback_performed?).to be false
    end

    it 'continues with warning when continue_on_error: true hook fails' do
      app_soft = Veltrunode::DSL.application('soft-hook-app') do
        stage :dev
        hooks do
          post_deploy './scripts/optional_warmup.sh', name: :warmup, continue_on_error: true
        end
      end

      expect(mock_cs_manager).not_to receive(:rollback_stack)

      result = Veltrunode::Deploy::Pipeline.execute(
        app_soft,
        options: {
          change_set_manager: mock_cs_manager,
          hook_command_runner: ->(**_) { { stdout: '', stderr: 'non-fatal warning', exit_status: 1 } }
        }
      )

      expect(result).to be_success
      expect(result.diagnostics.map(&:code)).to include('VLT-CFN-HOOK-WARN')
      expect(result.diagnostics.first.severity).to eq(:warning)
    end

    it 'runs on_failure hook when CloudFormation stack wait fails' do
      on_failure_called_step = nil

      allow(mock_cs_manager).to receive(:wait_for_stack_completion).and_raise(
        Veltrunode::AWS::ChangeSetError.new('UPDATE_ROLLBACK_COMPLETE', stack_name: 'billing-api-prod')
      )
      allow(mock_cs_manager).to receive(:fetch_all_stack_events).and_return([])

      command_runner = lambda do |hook:, env:, **_rest|
        on_failure_called_step = env['VELTRUNODE_FAILED_STEP'] if hook.event == 'on_failure'
        { stdout: 'ok', stderr: '', exit_status: 0 }
      end

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: {
          yes: true,
          change_set_manager: mock_cs_manager,
          hook_command_runner: command_runner
        }
      )

      expect(result).not_to be_success
      expect(on_failure_called_step).to eq('wait_stack')
      expect(result.hook_results.map(&:event)).to eq(%w[pre_deploy on_failure])
    end

    it 'skips all hooks when --skip-hooks option is passed' do
      runner_called = false

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: {
          yes: true,
          skip_hooks: true,
          change_set_manager: mock_cs_manager,
          hook_command_runner: lambda do |**_|
            runner_called = true
            { stdout: '', stderr: '', exit_status: 0 }
          end
        }
      )

      expect(result).to be_success
      expect(runner_called).to be false
      expect(result.hook_results).to be_empty
    end
  end

  describe Veltrunode::AWS::ChangeSetManager do
    let(:cfn_client) { double('CloudFormationClient') }
    let(:manager) { described_class.new(application: application, cfn_client: cfn_client, poll_interval: 0) }

    it 'restores previous template on rollback_stack for updated stacks' do
      prev_tpl = "AWSTemplateFormatVersion: '2010-09-09'\nResources: {}\n"

      expect(cfn_client).to receive(:update_stack).with(
        hash_including(stack_name: 'billing-api-prod', template_body: prev_tpl)
      )
      allow(cfn_client).to receive(:describe_stack_events).and_return(double(stack_events: []))
      allow(cfn_client).to receive(:describe_stacks).and_return(
        double(stacks: [double(stack_status: 'UPDATE_COMPLETE')])
      )

      details = manager.rollback_stack(stack_name: 'billing-api-prod', previous_template: prev_tpl)
      expect(details['strategy']).to eq('restore_previous_template')
      expect(details['stack_name']).to eq('billing-api-prod')
    end

    it 'deletes newly created stack on rollback_stack when previous_template is nil' do
      expect(cfn_client).to receive(:delete_stack).with(stack_name: 'billing-api-prod')
      allow(cfn_client).to receive(:describe_stack_events).and_return(double(stack_events: []))
      allow(cfn_client).to receive(:describe_stacks).and_return(
        double(stacks: [double(stack_status: 'DELETE_COMPLETE')])
      )

      details = manager.rollback_stack(stack_name: 'billing-api-prod', previous_template: nil)
      expect(details['strategy']).to eq('delete_created_stack')
      expect(details['stack_name']).to eq('billing-api-prod')
    end
  end

  describe 'CLI deploy hooks integration' do
    let(:stdout) { StringIO.new }
    let(:stderr) { StringIO.new }

    before do
      allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
      allow($stdout).to receive(:print) { |val| stdout.print(val) }
      allow($stdout).to receive(:flush)
      allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
      allow(Veltrunode::SettingsLoader).to receive(:load).and_return(application)
    end

    it 'passes --skip-hooks and --no-rollback flags and renders hook summary and rollback status' do
      hook_res = Veltrunode::Deploy::HookExecutionResult.new(
        event: 'post_deploy',
        name: 'smoke_test',
        success: false,
        exit_status: 1,
        duration_ms: 45,
        message: 'Smoke test failed'
      )
      failed_result = Veltrunode::Deploy::DeployResult.new(
        status: :error,
        exit_code: Veltrunode::Deploy::Pipeline::EXIT_DEPLOY_FAILED,
        message: "Deployment failed: post_deploy hook 'smoke_test' failed.",
        stack_name: 'billing-api-prod',
        change_set_name: 'cs-123',
        hook_results: [hook_res],
        rollback_performed: true,
        rollback_details: { 'strategy' => 'restore_previous_template', 'stack_name' => 'billing-api-prod' }
      )

      captured_opts = nil
      allow(Veltrunode::Deploy::Pipeline).to receive(:execute) do |_app, **kwargs|
        captured_opts = kwargs[:options]
        failed_result
      end

      code_text = Veltrunode::CLI::Router.run(['deploy', '--skip-hooks', '--no-rollback'])
      expect(code_text).to eq(7)
      expect(captured_opts[:skip_hooks]).to be true
      expect(captured_opts[:no_rollback]).to be true
      expect(stdout.string).to include('Deploy Hooks Summary:')
      expect(stdout.string).to include('[FAIL] [post_deploy] smoke_test')
      expect(stdout.string).to include('Rollback Performed: yes (restore_previous_template)')

      stdout.truncate(0)
      stdout.rewind
      stderr.truncate(0)
      stderr.rewind
      code_json = Veltrunode::CLI::Router.run(['deploy', '--format', 'json'])
      expect(code_json).to eq(7)
      parsed = JSON.parse(stderr.string)
      expect(parsed['status']).to eq('error')
      expect(parsed['data']['rollback_performed']).to be true
      expect(parsed['data']['hook_results'].first['name']).to eq('smoke_test')
    end
  end
end
