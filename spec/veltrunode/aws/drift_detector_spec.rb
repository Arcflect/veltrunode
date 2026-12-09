# frozen_string_literal: true

require 'spec_helper'
require 'veltrunode/aws/drift_detector'
require 'veltrunode/model/application'

RSpec.describe Veltrunode::AWS::DriftDetector do
  let(:application) do
    Veltrunode::Model::Application.new(
      name: 'billing-api',
      region: 'ap-northeast-1',
      stage: 'prod'
    )
  end

  let(:cfn_client) { double('CloudFormationClient') }

  describe '.detect' do
    it 'calls DetectStackDrift, polls until DETECTION_COMPLETE, and parses paginated resource/property diffs' do
      slept = []
      polled_statuses = []

      expect(cfn_client).to receive(:detect_stack_drift)
        .with(stack_name: 'billing-api-prod')
        .and_return(double(stack_drift_detection_id: 'drift-id-001'))

      expect(cfn_client).to receive(:describe_stack_drift_detection_status)
        .with(stack_drift_detection_id: 'drift-id-001')
        .and_return(
          double(
            detection_status: 'DETECTION_IN_PROGRESS',
            stack_drift_status: 'NOT_CHECKED',
            detection_status_reason: nil,
            drifted_stack_resource_count: 0,
            timestamp: Time.utc(2026, 12, 9, 12, 0, 0)
          ),
          double(
            detection_status: 'DETECTION_COMPLETE',
            stack_drift_status: 'DRIFTED',
            detection_status_reason: nil,
            drifted_stack_resource_count: 2,
            timestamp: Time.utc(2026, 12, 9, 12, 0, 5)
          )
        )

      page1_drifts = [
        double(
          logical_resource_id: 'ApiFunction',
          physical_resource_id: 'billing-api-prod-api',
          resource_type: 'AWS::Lambda::Function',
          stack_resource_drift_status: 'MODIFIED',
          expected_properties: '{"MemorySize":256}',
          actual_properties: '{"MemorySize":512,"Environment":{"Variables":{"DEBUG":"true"}}}',
          timestamp: Time.utc(2026, 12, 9, 12, 0, 4),
          property_differences: [
            double(
              property_path: '/MemorySize',
              expected_value: '256',
              actual_value: '512',
              difference_type: 'NOT_EQUAL'
            ),
            double(
              property_path: '/Environment/Variables/DEBUG',
              expected_value: nil,
              actual_value: '"true"',
              difference_type: 'ADD'
            )
          ]
        )
      ]

      page2_drifts = [
        double(
          logical_resource_id: 'WorkerQueue',
          physical_resource_id: 'https://sqs.ap-northeast-1.amazonaws.com/123456789012/worker-dlq',
          resource_type: 'AWS::SQS::Queue',
          stack_resource_drift_status: 'DELETED',
          expected_properties: '{}',
          actual_properties: nil,
          timestamp: Time.utc(2026, 12, 9, 12, 0, 4),
          property_differences: []
        ),
        double(
          logical_resource_id: 'ApiFunctionRole',
          physical_resource_id: 'billing-api-prod-ApiFunctionRole',
          resource_type: 'AWS::IAM::Role',
          stack_resource_drift_status: 'IN_SYNC',
          expected_properties: '{}',
          actual_properties: '{}',
          timestamp: Time.utc(2026, 12, 9, 12, 0, 4),
          property_differences: []
        )
      ]

      expect(cfn_client).to receive(:describe_stack_resource_drifts)
        .with(stack_name: 'billing-api-prod')
        .and_return(double(stack_resource_drifts: page1_drifts, next_token: 'page-2-token'))

      expect(cfn_client).to receive(:describe_stack_resource_drifts)
        .with(stack_name: 'billing-api-prod', next_token: 'page-2-token')
        .and_return(double(stack_resource_drifts: page2_drifts, next_token: nil))

      report = described_class.detect(
        application: application,
        cfn_client: cfn_client,
        poll_interval: 1,
        max_polls: 5,
        sleeper: ->(s) { slept << s },
        on_poll: ->(resp) { polled_statuses << resp.detection_status }
      )

      expect(slept).to eq([1.0])
      expect(polled_statuses).to eq(%w[DETECTION_IN_PROGRESS DETECTION_COMPLETE])
      expect(report.stack_name).to eq('billing-api-prod')
      expect(report.stack_drift_detection_id).to eq('drift-id-001')
      expect(report.stack_drift_status).to eq('DRIFTED')
      expect(report.drifted?).to be true
      expect(report.in_sync?).to be false
      expect(report.drifted_stack_resource_count).to eq(2)
      expect(report.resource_drifts.size).to eq(3)
      expect(report.drifted_resources.map(&:logical_resource_id)).to eq(%w[ApiFunction WorkerQueue])

      api_drift = report.drifted_resources.first
      expect(api_drift.property_differences.size).to eq(2)
      expect(api_drift.property_differences.first.property_path).to eq('/MemorySize')
      expect(api_drift.property_differences.first.expected_value).to eq('256')
      expect(api_drift.property_differences.first.actual_value).to eq('512')
      expect(api_drift.property_differences.first.symbol_tag).to eq('~')
      expect(api_drift.property_differences.last.symbol_tag).to eq('+')

      expect(report.diagnostics.map(&:code)).to include('VLT-CFN-DRIFT-DETECTED')
    end

    it 'returns an IN_SYNC report with no warnings when no drift is detected' do
      allow(cfn_client).to receive(:detect_stack_drift).and_return(double(stack_drift_detection_id: 'drift-id-002'))
      allow(cfn_client).to receive(:describe_stack_drift_detection_status).and_return(
        double(
          detection_status: 'DETECTION_COMPLETE',
          stack_drift_status: 'IN_SYNC',
          detection_status_reason: nil,
          drifted_stack_resource_count: 0,
          timestamp: Time.utc(2026, 12, 9, 12, 0, 0)
        )
      )
      allow(cfn_client).to receive(:describe_stack_resource_drifts).and_return(
        double(
          stack_resource_drifts: [
            double(
              logical_resource_id: 'ApiFunction',
              physical_resource_id: 'billing-api-prod-api',
              resource_type: 'AWS::Lambda::Function',
              stack_resource_drift_status: 'IN_SYNC',
              expected_properties: '{}',
              actual_properties: '{}',
              timestamp: Time.utc(2026, 12, 9, 12, 0, 0),
              property_differences: []
            )
          ],
          next_token: nil
        )
      )

      report = described_class.detect(application: application, cfn_client: cfn_client, sleeper: ->(_) {})

      expect(report.in_sync?).to be true
      expect(report.drifted?).to be false
      expect(report.drifted_resources).to be_empty
      expect(report.diagnostics).to be_empty
    end

    it 'handles partial DETECTION_FAILED with checked drift results and emits VLT-CFN-DRIFT-PARTIAL warning' do
      allow(cfn_client).to receive(:detect_stack_drift).and_return(double(stack_drift_detection_id: 'drift-id-003'))
      allow(cfn_client).to receive(:describe_stack_drift_detection_status).and_return(
        double(
          detection_status: 'DETECTION_FAILED',
          stack_drift_status: 'DRIFTED',
          detection_status_reason: 'Unsupported resource type AWS::Scheduler::Schedule',
          drifted_stack_resource_count: 1,
          timestamp: Time.utc(2026, 12, 9, 12, 0, 0)
        )
      )
      allow(cfn_client).to receive(:describe_stack_resource_drifts).and_return(
        double(
          stack_resource_drifts: [
            double(
              logical_resource_id: 'ApiFunction',
              physical_resource_id: 'billing-api-prod-api',
              resource_type: 'AWS::Lambda::Function',
              stack_resource_drift_status: 'MODIFIED',
              expected_properties: '{}',
              actual_properties: '{}',
              timestamp: Time.utc(2026, 12, 9, 12, 0, 0),
              property_differences: []
            )
          ],
          next_token: nil
        )
      )

      report = described_class.detect(application: application, cfn_client: cfn_client, sleeper: ->(_) {})

      expect(report.detection_failed?).to be true
      expect(report.drifted?).to be true
      expect(report.diagnostics.map(&:code)).to include('VLT-CFN-DRIFT-DETECTED', 'VLT-CFN-DRIFT-PARTIAL')
    end

    it 'raises DriftDetectionError when polling times out' do
      allow(cfn_client).to receive(:detect_stack_drift).and_return(double(stack_drift_detection_id: 'drift-timeout'))
      allow(cfn_client).to receive(:describe_stack_drift_detection_status).and_return(
        double(
          detection_status: 'DETECTION_IN_PROGRESS',
          stack_drift_status: 'NOT_CHECKED',
          detection_status_reason: nil,
          drifted_stack_resource_count: 0,
          timestamp: Time.utc(2026, 12, 9, 12, 0, 0)
        )
      )

      expect do
        described_class.detect(
          application: application,
          cfn_client: cfn_client,
          poll_interval: 1,
          max_polls: 2,
          sleeper: ->(_) {}
        )
      end.to raise_error(Veltrunode::AWS::DriftDetectionError, /Timed out waiting for drift detection/)
    end

    it 'raises DriftDetectionError when DetectStackDrift fails completely' do
      allow(cfn_client).to receive(:detect_stack_drift).and_raise(StandardError, 'Stack does not exist')

      expect do
        described_class.detect(application: application, cfn_client: cfn_client)
      end.to raise_error(Veltrunode::AWS::DriftDetectionError, /Failed to start drift detection/)
    end
  end
end
