# frozen_string_literal: true

require 'spec_helper'
require 'veltrunode/dsl'
require 'veltrunode/model/rollback_notification'
require 'veltrunode/aws/rollback_diagnoser'
require 'veltrunode/aws/change_set_manager'
require 'veltrunode/compiler/manifest'

RSpec.describe Veltrunode::Model::RollbackNotification do
  describe 'DSL parsing via Veltrunode::DSL.application' do
    it 'parses on_rollback block with webhook, slack, discord, sns, command, and callback targets' do
      app = Veltrunode::DSL.application('billing-api') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :prod

        on_rollback do
          webhook 'https://hooks.slack.com/services/T000/B000/XXXX?token=secret', name: :ops_slack
          webhook 'https://alerts.example.com/hook', headers: { 'X-Token' => 'abc' }, timeout: 15
          discord 'https://discord.com/api/webhooks/123/xyz'
          sns 'arn:aws:sns:ap-northeast-1:123456789012:deploy-alerts', subject: 'Prod Rollback'
          command './scripts/page_oncall.sh'
          notify :custom_cb, stages: [:prod] do |report, _payload|
            report.stack_name
          end
        end
      end

      expect(app.rollback_notification?).to be true
      targets = app.rollback_notification.targets
      expect(targets.size).to eq(6)
      expect(targets.map(&:type)).to eq(%w[webhook webhook webhook sns command callback])

      # Slack URL auto-detects :slack format and sanitizes query params in to_h
      expect(targets[0].format).to eq('slack')
      expect(targets[0].to_h['url']).to eq('https://hooks.slack.com/services/T000/B000/XXXX?[FILTERED]')

      expect(targets[1].format).to eq('generic')
      expect(targets[1].timeout).to eq(15.0)
      expect(targets[1].to_h['header_keys']).to eq(['X-Token'])
      expect(targets[2].format).to eq('discord')
      expect(targets[3].topic_arn).to eq('arn:aws:sns:ap-northeast-1:123456789012:deploy-alerts')
      expect(targets[5].applies_to_stage?('prod')).to be true
      expect(targets[5].applies_to_stage?('dev')).to be false
    end

    it 'supports shorthand on_rollback with direct callback, webhook URL, SNS ARN, or false' do
      app = Veltrunode::DSL.application('shorthand-rollback') do
        on_rollback 'https://hooks.slack.com/services/A/B/C'
        on_rollback 'arn:aws:sns:ap-northeast-1:123456789012:alerts'
        on_rollback do |report, _payload|
          report.summary
        end
      end

      expect(app.rollback_notification.targets.map(&:type)).to eq(%w[webhook sns callback])

      app_disabled = Veltrunode::DSL.application('disabled-rollback') do
        on_rollback 'https://alerts.example.com/hook'
        on_rollback false
      end
      expect(app_disabled.rollback_notification?).to be false
    end

    it 'validates invalid webhook URL, format, and timeout' do
      expect do
        Veltrunode::Model::RollbackNotification::Target.new(type: :webhook, url: 'ftp://invalid.example.com')
      end.to raise_error(Veltrunode::ValidationError, %r{http:// or https://})

      expect do
        Veltrunode::Model::RollbackNotification::Target.new(type: :sns)
      end.to raise_error(Veltrunode::ValidationError, /topic_arn/)

      expect do
        Veltrunode::Model::RollbackNotification::Target.new(type: :webhook, url: 'https://ok.example.com', timeout: 0)
      end.to raise_error(Veltrunode::ValidationError, /timeout/)
    end

    it 'includes rollback_notification in manifest only when configured' do
      app_with = Veltrunode::DSL.application('manifest-rb') do
        on_rollback sns: 'arn:aws:sns:ap-northeast-1:123456789012:alerts'
      end
      manifest = Veltrunode::Compiler::Manifest.to_h(application: app_with)
      expect(manifest['rollback_notification']['enabled']).to be true

      app_plain = Veltrunode::DSL.application('plain-rb')
      plain_manifest = Veltrunode::Compiler::Manifest.to_h(application: app_plain)
      expect(plain_manifest).not_to have_key('rollback_notification')
    end
  end

  describe 'Veltrunode::AWS::RollbackDiagnoser.analyze and notification payload generation' do
    let(:application) do
      Veltrunode::DSL.application('billing-api') do
        aws region: 'ap-northeast-1'
        stage :prod
      end
    end

    let(:events) do
      [
        Veltrunode::AWS::StackEvent.new(
          event_id: 'ev-1',
          logical_resource_id: 'ApiFunction',
          physical_resource_id: 'billing-api-prod-api',
          resource_type: 'AWS::Lambda::Function',
          resource_status: 'UPDATE_FAILED',
          resource_status_reason: 'User is not authorized to perform: iam:PassRole ' \
                                  'on resource: arn:aws:iam::123:role/x',
          timestamp: Time.utc(2026, 12, 11, 14, 0, 0)
        ),
        Veltrunode::AWS::StackEvent.new(
          event_id: 'ev-2',
          logical_resource_id: 'LogGroup',
          resource_type: 'AWS::Logs::LogGroup',
          resource_status: 'UPDATE_FAILED',
          resource_status_reason: 'Resource update cancelled',
          timestamp: Time.utc(2026, 12, 11, 14, 0, 2)
        ),
        Veltrunode::AWS::StackEvent.new(
          event_id: 'ev-3',
          logical_resource_id: 'billing-api-prod',
          resource_type: 'AWS::CloudFormation::Stack',
          resource_status: 'UPDATE_ROLLBACK_COMPLETE',
          timestamp: Time.utc(2026, 12, 11, 14, 0, 10)
        )
      ]
    end

    it 'extracts root cause resource & error message and generates generic, slack, discord, and sns payloads' do
      report = Veltrunode::AWS::RollbackDiagnoser.analyze(
        stack_name: 'billing-api-prod',
        events: events,
        application: application,
        change_set_name: 'veltrunode-plan-123'
      )

      expect(report).to be_a(Veltrunode::AWS::RollbackReport)
      expect(report.root_causes.size).to eq(1)
      expect(report.primary_cause.logical_resource_id).to eq('ApiFunction')
      expect(report.primary_cause.code).to eq('VLT-CFN-ROLLBACK-IAM')
      expect(report.primary_cause.category).to eq('iam_permission_denied')
      expect(report.primary_cause.error_message).to include('iam:PassRole')

      # Generic JSON payload
      generic = JSON.parse(report.to_notification_json(format: :generic))
      expect(generic['event']).to eq('veltrunode.deploy.rollback')
      expect(generic['stack_name']).to eq('billing-api-prod')
      expect(generic['change_set_name']).to eq('veltrunode-plan-123')
      expect(generic['root_cause']['logical_resource_id']).to eq('ApiFunction')
      expect(generic['root_cause']['code']).to eq('VLT-CFN-ROLLBACK-IAM')

      # Slack payload
      slack = report.to_notification_payload(format: :slack)
      expect(slack['text']).to include('billing-api-prod')
      expect(slack['attachments'].first['color']).to eq('danger')
      field_titles = slack['attachments'].first['fields'].map { |f| f['title'] }
      expect(field_titles).to include('Root Cause Resource', 'Error Code', 'Error Message', 'Suggested Action')

      # Discord payload
      discord = report.to_notification_payload(format: :discord)
      expect(discord['embeds'].first['title']).to include('billing-api-prod')

      # SNS payload
      sns = report.to_notification_payload(format: :sns)
      expect(sns['subject']).to include('billing-api-prod')
      expect(sns['subject'].length).to be <= 100
      expect(JSON.parse(sns['message'])['root_cause']['logical_resource_id']).to eq('ApiFunction')
      expect(sns['message_attributes']['error_code'][:string_value]).to eq('VLT-CFN-ROLLBACK-IAM')
    end
  end
end
