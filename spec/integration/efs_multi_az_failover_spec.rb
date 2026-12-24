# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'veltrunode/aws/efs_failover_simulator'

RSpec.describe 'Multi-AZ EFS mount target resilience and failover integration test', :integration do
  let(:fixture_dir) { File.expand_path('../fixtures/integration/with_multi_az_efs', __dir__) }
  let(:test_app_name) { IntegrationHelper.generate_app_name('efs-maz') }
  let(:configured_subnets) do
    ENV.fetch('VELTRUNODE_TEST_SUBNET_IDS', '').split(',').map(&:strip).reject(&:empty?)
  end

  before do
    unless IntegrationHelper.efs_configured? && configured_subnets.size >= 2
      skip 'Multi-AZ EFS integration environment is not configured ' \
           '(requires VELTRUNODE_TEST_EFS_ACCESS_POINT, VELTRUNODE_TEST_SECURITY_GROUP_IDS, ' \
           'and >= 2 comma-separated subnets across distinct AZs in VELTRUNODE_TEST_SUBNET_IDS)'
    end
  end

  it 'verifies Multi-AZ mount target topology and resilient Lambda EFS I/O with retry' do
    Dir.mktmpdir('veltrunode-multi-az-efs-test-') do |tmpdir|
      FileUtils.cp_r("#{fixture_dir}/.", tmpdir)

      ENV['VELTRUNODE_TEST_APP_NAME'] = test_app_name
      IntegrationHelper.register_stack(test_app_name)

      application = Veltrunode::SettingsLoader.load(file_path: File.join(tmpdir, 'Veltrunodefile'))

      begin
        # 1. デプロイ前マルチ AZ トポロジ健全性検証 (EfsInspector + EfsFailoverSimulator)
        topology = Veltrunode::AWS::EfsFailoverSimulator.verify_aws_topology(
          application,
          target_name: 'shared_data'
        )
        expect(topology.healthy?).to be(true), "EFS topology check failed: #{topology.diagnostics.map(&:summary)}"
        expect(topology.multi_az?).to be(true),
                                      "Expected >= 2 AZs with available mount targets, got: #{topology.covered_azs}"

        # 2. マルチ AZ Lambda 関数のデプロイ
        deploy_result = Veltrunode::Deploy::Pipeline.execute(
          application,
          source_dir: tmpdir,
          options: {
            'auto_approve' => true,
            'quiet' => false,
            'artifact_bucket' => ENV.fetch('VELTRUNODE_TEST_ARTIFACT_BUCKET', nil)
          }
        )
        expect(deploy_result.success?).to be(true)

        # 3. リトライ機構付き Lambda 呼び出しによる EFS 原子読み書き検証
        function_name = "#{test_app_name}-EfsFailoverWorkerFunction"
        probe_content = "Multi-AZ resilience verification at #{Time.now.utc.iso8601}"
        retry_policy = Veltrunode::AWS::EfsFailoverSimulator::RetryPolicy.new(
          max_attempts: 4,
          base_delay: 0.5,
          max_delay: 4.0,
          jitter: :full
        )
        retry_runner = Veltrunode::AWS::EfsFailoverSimulator::ConnectionRetry.new(policy: retry_policy)

        invoke_result = retry_runner.retry_operation do
          IntegrationHelper.invoke_lambda(
            function_name,
            { 'content' => probe_content, 'max_attempts' => 4 }
          )
        end

        expect(invoke_result.succeeded?).to be(true)
        response = invoke_result.value
        expect(response[:status_code]).to eq(200)
        expect(response[:payload]['statusCode']).to eq(200)

        body = JSON.parse(response[:payload]['body'])
        expect(body['written']).to eq(probe_content)
        expect(body['read']).to eq(probe_content)
        expect(body['matched']).to be(true)
      ensure
        IntegrationHelper.cleanup_stack(application, source_dir: tmpdir)
      end
    end
  ensure
    ENV.delete('VELTRUNODE_TEST_APP_NAME')
  end
end
