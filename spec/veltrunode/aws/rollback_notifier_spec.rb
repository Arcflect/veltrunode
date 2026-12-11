# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'stringio'
require 'tmpdir'
require 'veltrunode/cli'
require 'veltrunode/dsl'
require 'veltrunode/aws/rollback_notifier'
require 'veltrunode/deploy/pipeline'

RSpec.describe Veltrunode::AWS::RollbackNotifier do
  let(:application) do
    Veltrunode::DSL.application('billing-api') do
      aws region: 'ap-northeast-1', account: '123456789012'
      stage :prod

      function :api do
        handler 'api.handler'
        runtime 'ruby3.3'
      end

      on_rollback do
        webhook 'https://hooks.slack.com/services/T000/B000/XXXX', name: :slack_ops
        webhook 'https://alerts.example.com/hook', name: :generic_hook, headers: { 'X-Api-Key' => 'secret-123' }
        sns 'arn:aws:sns:ap-northeast-1:123456789012:deploy-alerts', name: :ops_sns
        command './scripts/alert.sh', name: :alert_cmd
      end
    end
  end

  let(:failed_events) do
    [
      Veltrunode::AWS::StackEvent.new(
        event_id: 'ev-1',
        logical_resource_id: 'ApiFunction',
        physical_resource_id: 'billing-api-prod-api',
        resource_type: 'AWS::Lambda::Function',
        resource_status: 'UPDATE_FAILED',
        resource_status_reason: 'User is not authorized to perform: lambda:UpdateFunctionCode on resource: *',
        timestamp: Time.utc(2026, 12, 11, 14, 0, 0)
      ),
      Veltrunode::AWS::StackEvent.new(
        event_id: 'ev-2',
        logical_resource_id: 'billing-api-prod',
        resource_type: 'AWS::CloudFormation::Stack',
        resource_status: 'UPDATE_ROLLBACK_COMPLETE',
        timestamp: Time.utc(2026, 12, 11, 14, 0, 10)
      )
    ]
  end

  let(:report) do
    Veltrunode::AWS::RollbackDiagnoser.analyze(
      stack_name: 'billing-api-prod',
      events: failed_events,
      application: application,
      change_set_name: 'veltrunode-plan-999'
    )
  end

  describe '.notify' do
    it 'dispatches formatted payloads to Webhook (Slack & generic), SNS, command, and on_rollback callback' do
      http_calls = []
      sns_calls = []
      cmd_calls = []
      cb_received = nil

      http_client = lambda do |url:, headers:, body:, payload:, **_rest|
        http_calls << { url: url, headers: headers, body: body, payload: payload }
        { status: 200, body: 'ok' }
      end

      sns_client = double('SnsClient')
      allow(sns_client).to receive(:publish) do |**kwargs|
        sns_calls << kwargs
        double(message_id: 'sns-msg-001')
      end

      cmd_runner = lambda do |command:, env:, **_rest|
        cmd_calls << { command: command, env: env }
        { stdout: 'alerted', stderr: '', exit_status: 0 }
      end

      on_rollback_cb = lambda do |rep, payload|
        cb_received = { stack: rep.stack_name, code: payload['root_cause']['code'] }
      end

      outcome = described_class.notify(
        report: report,
        notification: application.rollback_notification,
        on_rollback: on_rollback_cb,
        stage: 'prod',
        options: {
          http_client: http_client,
          sns_client: sns_client,
          command_runner: cmd_runner
        }
      )

      expect(outcome.all_succeeded?).to be true
      expect(outcome.diagnostics).to be_empty
      expect(outcome.results.size).to eq(5)

      # Slack webhook received Slack attachment payload
      slack_call = http_calls.find { |c| c[:url].include?('hooks.slack.com') }
      expect(slack_call[:payload]['attachments'].first['color']).to eq('danger')

      # Generic webhook received custom header and generic JSON payload
      generic_call = http_calls.find { |c| c[:url].include?('alerts.example.com') }
      expect(generic_call[:headers]['X-Api-Key']).to eq('secret-123')
      expect(generic_call[:payload]['root_cause']['logical_resource_id']).to eq('ApiFunction')

      # SNS publish received structured message & message attributes
      expect(sns_calls.size).to eq(1)
      expect(sns_calls.first[:topic_arn]).to eq('arn:aws:sns:ap-northeast-1:123456789012:deploy-alerts')
      expect(sns_calls.first[:subject]).to include('billing-api-prod')
      expect(JSON.parse(sns_calls.first[:message])['root_cause']['code']).to eq('VLT-CFN-ROLLBACK-IAM')

      # Command received rollback env variables
      expect(cmd_calls.first[:env]['VELTRUNODE_ROLLBACK_ROOT_CAUSE_RESOURCE']).to eq('ApiFunction')
      expect(cmd_calls.first[:env]['VELTRUNODE_ROLLBACK_ERROR_CODE']).to eq('VLT-CFN-ROLLBACK-IAM')

      # Callback received report and payload
      expect(cb_received).to eq({ stack: 'billing-api-prod', code: 'VLT-CFN-ROLLBACK-IAM' })
    end

    it 'emits VLT-CFN-ROLLBACK-NOTIFY-FAILED warning without aborting remaining targets when one target fails' do
      sns_client = double('SnsClient')
      expect(sns_client).to receive(:publish).and_return(double(message_id: 'sns-ok-1'))

      outcome = described_class.notify(
        report: report,
        notification: application.rollback_notification,
        stage: 'prod',
        options: {
          http_client: ->(**_) { { status: 500, body: 'Webhook Down' } },
          sns_client: sns_client,
          command_runner: ->(**_) { { stdout: '', stderr: '', exit_status: 0 } }
        }
      )

      expect(outcome.any_failed?).to be true
      expect(outcome.results.count(&:success?)).to eq(2)
      expect(outcome.results.count(&:failed?)).to eq(2)
      expect(outcome.diagnostics.map(&:code)).to all(eq('VLT-CFN-ROLLBACK-NOTIFY-FAILED'))
      expect(outcome.diagnostics.map(&:severity)).to all(eq(:warning))
    end
  end

  describe 'Deploy::Pipeline rollback diagnosis and automatic notification' do
    let(:mock_build_result) do
      instance_double(
        'Veltrunode::Build::BuildResult',
        template_path: '/tmp/build/template.yml',
        manifest_path: '/tmp/build/manifest.json',
        function_results: [],
        layer_results: []
      )
    end

    let(:mock_cs_result) do
      Veltrunode::AWS::ChangeSetResult.new(
        stack_name: 'billing-api-prod',
        change_set_name: 'veltrunode-plan-999',
        changes: [
          Veltrunode::AWS::ResourceChange.new(
            logical_resource_id: 'ApiFunction',
            resource_type: 'AWS::Lambda::Function',
            action: 'Modify'
          )
        ]
      )
    end

    let(:mock_cs_manager) { instance_double(Veltrunode::AWS::ChangeSetManager) }

    before do
      allow(Veltrunode::Validation::Engine).to receive(:run).and_return([])
      allow(Veltrunode::Build::Pipeline).to receive(:execute).and_return(mock_build_result)
      allow(Veltrunode::AWS::AccountRegionGuard).to receive(:check).and_return([])
      allow(mock_cs_manager).to receive(:create_and_describe_change_set).and_return(mock_cs_result)
      allow(mock_cs_manager).to receive(:execute_change_set)
    end

    it 'automatically analyzes CloudFormation rollback and triggers Webhook, SNS, and on_rollback callback' do
      webhook_urls = []
      callback_report = nil
      sns_client = double('SnsClient')
      expect(sns_client).to receive(:publish).and_return(double(message_id: 'sns-msg-999'))

      allow(mock_cs_manager).to receive(:wait_for_stack_completion).and_raise(
        Veltrunode::AWS::ChangeSetError.new(
          'UPDATE_ROLLBACK_COMPLETE',
          stack_name: 'billing-api-prod',
          events: failed_events
        )
      )

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: {
          yes: true,
          change_set_manager: mock_cs_manager,
          http_client: lambda do |url:, **_rest|
            webhook_urls << url
            { status: 200, body: 'ok' }
          end,
          sns_client: sns_client,
          command_runner: ->(**_) { { stdout: '', stderr: '', exit_status: 0 } }
        },
        on_rollback: ->(rep, _payload) { callback_report = rep }
      )

      expect(result).not_to be_success
      expect(result.rollback_performed?).to be true
      expect(result.rollback_report).to be_a(Veltrunode::AWS::RollbackReport)
      expect(result.rollback_report.primary_cause.logical_resource_id).to eq('ApiFunction')
      expect(result.rollback_notifications.size).to eq(5)
      expect(result.rollback_notifications).to all(be_success)
      expect(webhook_urls.size).to eq(2)
      expect(callback_report.stack_name).to eq('billing-api-prod')
      expect(result.diagnostics.map(&:code)).to include('VLT-CFN-ROLLBACK-IAM')
    end

    it 'also triggers on_rollback notification when post_deploy hook failure triggers stack rollback' do
      app_with_post_hook = Veltrunode::DSL.application('hook-rb-app') do
        aws region: 'ap-northeast-1'
        stage :prod

        hooks do
          post_deploy './scripts/smoke.sh', name: :smoke_test
        end
      end

      allow(mock_cs_manager).to receive(:fetch_stack_template).and_return("AWSTemplateFormatVersion: '2010-09-09'\n")
      allow(mock_cs_manager).to receive(:wait_for_stack_completion).and_return([])
      allow(mock_cs_manager).to receive(:rollback_stack)
        .and_return({ 'strategy' => 'restore_previous_template', 'stack_name' => 'billing-api-prod' })

      received_trigger = nil
      received_logs = nil

      result = Veltrunode::Deploy::Pipeline.execute(
        app_with_post_hook,
        options: {
          yes: true,
          change_set_manager: mock_cs_manager,
          hook_command_runner: ->(**_) { { stdout: '', stderr: 'HTTP 500 on /health', exit_status: 1 } }
        },
        on_rollback: lambda do |rep, _payload|
          received_trigger = rep.trigger
          received_logs = rep.logs_excerpt
        end
      )

      expect(result).not_to be_success
      expect(result.rollback_performed?).to be true
      expect(received_trigger).to eq('post_deploy_hook_rollback')
      expect(received_logs).to eq('HTTP 500 on /health')
      expect(result.rollback_report.primary_cause.logical_resource_id).to eq('smoke_test')
    end
  end

  describe 'CLI integration (--rollback-webhook, --rollback-sns, text/JSON rollback output)' do
    let(:tmp_dir) { Dir.mktmpdir('veltrunode_rollback_cli_spec') }
    let(:veltrunodefile_path) { File.join(tmp_dir, 'Veltrunodefile') }

    before do
      File.write(veltrunodefile_path, <<~RUBY)
        Veltrunode.application('billing-api') do
          aws region: 'ap-northeast-1'
          stage :prod
          function :api do
            handler 'app.call'
            runtime 'ruby3.3'
          end
        end
      RUBY
    end

    after do
      FileUtils.rm_rf(tmp_dir)
    end

    def build_failed_deploy_result
      report = Veltrunode::AWS::RollbackDiagnoser.analyze(
        stack_name: 'billing-api-prod',
        events: failed_events,
        application: application,
        trigger: 'UPDATE_ROLLBACK_COMPLETE'
      )
      delivery_results = [
        Veltrunode::AWS::NotificationDeliveryResult.new(
          target_type: 'webhook',
          target_name: 'cli:webhook',
          success: true,
          status_code: 200,
          message: 'Webhook delivered (HTTP 200)',
          duration_ms: 42
        ),
        Veltrunode::AWS::NotificationDeliveryResult.new(
          target_type: 'sns',
          target_name: 'cli:sns',
          success: false,
          message: 'SNS authorization error',
          duration_ms: 15
        )
      ]
      Veltrunode::Deploy::DeployResult.new(
        status: :failed,
        exit_code: Veltrunode::CLI::EXIT_DEPLOY_FAILED,
        stack_name: 'billing-api-prod',
        diagnostics: report.diagnostics,
        message: 'Stack deployment rolled back.',
        rollback_performed: true,
        rollback_report: report,
        rollback_notifications: delivery_results
      )
    end

    it 'passes --rollback-webhook and --rollback-sns options and prints rollback diagnosis & notifications' do
      captured_options = nil
      allow(Veltrunode::Deploy::Pipeline).to receive(:execute) do |_app, **kwargs|
        captured_options = kwargs[:options]
        build_failed_deploy_result
      end

      stdout = StringIO.new
      stderr = StringIO.new
      orig_stdout = $stdout
      orig_stderr = $stderr
      exit_code = nil

      begin
        $stdout = stdout
        $stderr = stderr
        exit_code = Veltrunode::CLI::Router.run([
                                                  'deploy',
                                                  '--file', veltrunodefile_path,
                                                  '--yes',
                                                  '--rollback-webhook', 'https://hooks.slack.com/services/T1/B1/X1',
                                                  '--rollback-sns=arn:aws:sns:ap-northeast-1:123456789012:alerts'
                                                ])
      ensure
        $stdout = orig_stdout
        $stderr = orig_stderr
      end

      expect(exit_code).to eq(Veltrunode::CLI::EXIT_DEPLOY_FAILED)
      expect(captured_options[:rollback_webhook]).to eq('https://hooks.slack.com/services/T1/B1/X1')
      expect(captured_options[:rollback_sns]).to eq('arn:aws:sns:ap-northeast-1:123456789012:alerts')

      out = stdout.string
      expect(out).to include('Rollback Diagnosis Summary:')
      expect(out).to include('ApiFunction [AWS::Lambda::Function] (VLT-CFN-ROLLBACK-IAM)')
      expect(out).to include('Rollback Notifications:')
      expect(out).to include('[OK] [webhook] cli:webhook (42ms): Webhook delivered (HTTP 200)')
      expect(out).to include('[FAIL] [sns] cli:sns (15ms): SNS authorization error')
    end

    it 'includes rollback_report and rollback_notifications in JSON error output' do
      allow(Veltrunode::Deploy::Pipeline).to receive(:execute).and_return(build_failed_deploy_result)

      stdout = StringIO.new
      stderr = StringIO.new
      orig_stdout = $stdout
      orig_stderr = $stderr
      exit_code = nil

      begin
        $stdout = stdout
        $stderr = stderr
        exit_code = Veltrunode::CLI::Router.run([
                                                  'deploy',
                                                  '--file', veltrunodefile_path,
                                                  '--yes',
                                                  '--format', 'json'
                                                ])
      ensure
        $stdout = orig_stdout
        $stderr = orig_stderr
      end

      expect(exit_code).to eq(Veltrunode::CLI::EXIT_DEPLOY_FAILED)
      parsed = JSON.parse(stderr.string)
      expect(parsed['status']).to eq('error')
      expect(parsed.dig('data', 'rollback_performed')).to be true
      expect(parsed.dig('data', 'rollback_report', 'root_cause', 'logical_resource_id')).to eq('ApiFunction')
      expect(parsed.dig('data', 'rollback_report', 'root_cause', 'code')).to eq('VLT-CFN-ROLLBACK-IAM')
      notifications = parsed.dig('data', 'rollback_notifications')
      expect(notifications.size).to eq(2)
      expect(notifications.first['target_type']).to eq('webhook')
      expect(notifications.first['success']).to be true
      expect(notifications.last['target_type']).to eq('sns')
      expect(notifications.last['success']).to be false
    end

    it 'documents --rollback-webhook and --rollback-sns in CLI help' do
      stdout = StringIO.new
      orig_stdout = $stdout
      begin
        $stdout = stdout
        Veltrunode::CLI::Router.run(['--help'])
      ensure
        $stdout = orig_stdout
      end

      expect(stdout.string).to include('--rollback-webhook <url>')
      expect(stdout.string).to include('--rollback-sns <arn>')
    end
  end
end
