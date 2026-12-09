# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'veltrunode/cli'
require 'veltrunode/dsl'

RSpec.describe 'veltrunode drift detect CLI command' do
  let(:stdout) { StringIO.new }
  let(:stderr) { StringIO.new }
  let(:application) do
    Veltrunode::DSL.application('billing-api') do
      aws region: 'ap-northeast-1'
      stage :prod
    end
  end

  let(:drifted_report) do
    Veltrunode::AWS::DriftReport.new(
      stack_name: 'billing-api-prod',
      stack_drift_detection_id: 'drift-12345',
      stack_drift_status: 'DRIFTED',
      detection_status: 'DETECTION_COMPLETE',
      drifted_stack_resource_count: 2,
      resource_drifts: [
        Veltrunode::AWS::ResourceDrift.new(
          logical_resource_id: 'ApiFunction',
          physical_resource_id: 'billing-api-prod-api',
          resource_type: 'AWS::Lambda::Function',
          stack_resource_drift_status: 'MODIFIED',
          property_differences: [
            Veltrunode::AWS::PropertyDifference.new(
              property_path: '/MemorySize',
              expected_value: '256',
              actual_value: '512',
              difference_type: 'NOT_EQUAL'
            ),
            Veltrunode::AWS::PropertyDifference.new(
              property_path: '/Environment/Variables/DEBUG',
              expected_value: nil,
              actual_value: '"true"',
              difference_type: 'ADD'
            )
          ]
        ),
        Veltrunode::AWS::ResourceDrift.new(
          logical_resource_id: 'WorkerQueue',
          physical_resource_id: 'worker-dlq',
          resource_type: 'AWS::SQS::Queue',
          stack_resource_drift_status: 'DELETED'
        ),
        Veltrunode::AWS::ResourceDrift.new(
          logical_resource_id: 'ApiRole',
          physical_resource_id: 'billing-api-prod-ApiRole',
          resource_type: 'AWS::IAM::Role',
          stack_resource_drift_status: 'IN_SYNC'
        )
      ],
      diagnostics: [
        Veltrunode::Diagnostics::Diagnostic.new(
          code: 'VLT-CFN-DRIFT-DETECTED',
          severity: :warning,
          summary: "Drift detected on stack 'billing-api-prod'.",
          suggested_action: 'Run veltrunode deploy.'
        )
      ]
    )
  end

  let(:in_sync_report) do
    Veltrunode::AWS::DriftReport.new(
      stack_name: 'billing-api-prod',
      stack_drift_detection_id: 'drift-99999',
      stack_drift_status: 'IN_SYNC',
      detection_status: 'DETECTION_COMPLETE',
      drifted_stack_resource_count: 0,
      resource_drifts: [
        Veltrunode::AWS::ResourceDrift.new(
          logical_resource_id: 'ApiFunction',
          physical_resource_id: 'billing-api-prod-api',
          resource_type: 'AWS::Lambda::Function',
          stack_resource_drift_status: 'IN_SYNC'
        )
      ]
    )
  end

  before do
    allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
    allow($stdout).to receive(:print) { |val| stdout.print(val) }
    allow($stdout).to receive(:flush)
    allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
    allow(Veltrunode::SettingsLoader).to receive(:load).and_return(application)
  end

  def run_cli(args)
    stdout.truncate(0)
    stdout.rewind
    stderr.truncate(0)
    stderr.rewind
    Veltrunode::CLI::Router.run(args)
  end

  it 'displays detailed resource and property differences and exits 0 without --fail-on-drift' do
    expect(Veltrunode::AWS::DriftDetector).to receive(:detect)
      .with(application: application, stack_name: 'billing-api-prod', region: 'ap-northeast-1')
      .and_return(drifted_report)

    code = run_cli(%w[drift detect])

    expect(code).to eq(0)
    expect(stdout.string).to include('Veltrunode CloudFormation Drift Detection Report')
    expect(stdout.string).to include('Stack Drift Status:   DRIFTED')
    expect(stdout.string).to include('[MODIFIED] ApiFunction (AWS::Lambda::Function)')
    expect(stdout.string).to include('[~] /MemorySize (NOT_EQUAL)')
    expect(stdout.string).to include('- Expected: 256')
    expect(stdout.string).to include('+ Actual:   512')
    expect(stdout.string).to include('[+] /Environment/Variables/DEBUG (ADD)')
    expect(stdout.string).to include('[DELETED] WorkerQueue (AWS::SQS::Queue)')
  end

  it 'exits with code 1 when drift is detected and --fail-on-drift is passed' do
    allow(Veltrunode::AWS::DriftDetector).to receive(:detect).and_return(drifted_report)

    code = run_cli(%w[drift detect --fail-on-drift])

    expect(code).to eq(1)
    expect(stdout.string).to include('--fail-on-drift is enabled')
  end

  it 'exits with code 0 even with --fail-on-drift when stack is IN_SYNC' do
    allow(Veltrunode::AWS::DriftDetector).to receive(:detect).and_return(in_sync_report)

    code = run_cli(%w[drift detect --fail-on-drift])

    expect(code).to eq(0)
    expect(stdout.string).to include('No drift detected. All resources are IN_SYNC.')
  end

  it 'outputs structured JSON with exit code 1 when --format json and --fail-on-drift detect drift' do
    allow(Veltrunode::AWS::DriftDetector).to receive(:detect).and_return(drifted_report)

    code = run_cli(%w[drift detect --fail-on-drift --format json])

    expect(code).to eq(1)
    parsed = JSON.parse(stdout.string)
    expect(parsed['command']).to eq('drift detect')
    expect(parsed['status']).to eq('error')
    expect(parsed['data']['drifted']).to be true
    expect(parsed['data']['exit_code']).to eq(1)
    expect(parsed['data']['drifted_resources'].size).to eq(2)
    expect(parsed['diagnostics'].map { |d| d['code'] }).to include('VLT-CFN-DRIFT-DETECTED')
  end

  it 'supports multi-stack applications and inspects all stacks in deploy order' do
    multi_app = Veltrunode::DSL.application('enterprise-app') do
      aws region: 'ap-northeast-1'
      stage :prod

      stack :network do
        export :vpc_id, value: 'vpc-123'
      end

      stack :app, depends_on: :network do
        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
        end
      end
    end
    allow(Veltrunode::SettingsLoader).to receive(:load).and_return(multi_app)

    checked_stacks = []
    allow(Veltrunode::AWS::DriftDetector).to receive(:detect) do |stack_name:, **_rest|
      checked_stacks << stack_name
      stack_name.end_with?('app') ? drifted_report : in_sync_report
    end

    code = run_cli(%w[drift detect --fail-on-drift --format json])

    expect(code).to eq(1)
    expect(checked_stacks).to eq(%w[enterprise-app-prod-network enterprise-app-prod-app])
    parsed = JSON.parse(stdout.string)
    expect(parsed['data']['stacks_count']).to eq(2)
    expect(parsed['data']['drifted_stacks_count']).to eq(1)
  end

  it 'returns error exit code when DriftDetectionError is raised' do
    allow(Veltrunode::AWS::DriftDetector).to receive(:detect).and_raise(
      Veltrunode::AWS::DriftDetectionError.new("Stack 'billing-api-prod' does not exist", exit_code: 4)
    )

    code = run_cli(%w[drift detect])

    expect(code).to eq(4)
    expect(stderr.string).to include('does not exist')
  end
end
