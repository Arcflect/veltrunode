# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'veltrunode/dsl'
require 'veltrunode/aws/efs_failover_simulator'
require 'veltrunode/aws/inspectors/efs_inspector'
require 'veltrunode/diagnostics/error_code_registry'

RSpec.describe Veltrunode::AWS::EfsFailoverSimulator do
  let(:three_az_endpoints) do
    [
      described_class::MountTargetEndpoint.new(
        mount_target_id: 'fsmt-1a001',
        subnet_id: 'subnet-1a001',
        availability_zone: 'ap-northeast-1a',
        vpc_id: 'vpc-main',
        life_cycle_state: 'available',
        ip_address: '10.0.1.10',
        security_groups: ['sg-efs']
      ),
      described_class::MountTargetEndpoint.new(
        mount_target_id: 'fsmt-1c002',
        subnet_id: 'subnet-1c002',
        availability_zone: 'ap-northeast-1c',
        vpc_id: 'vpc-main',
        life_cycle_state: 'available',
        ip_address: '10.0.2.10',
        security_groups: ['sg-efs']
      ),
      described_class::MountTargetEndpoint.new(
        mount_target_id: 'fsmt-1d003',
        subnet_id: 'subnet-1d003',
        availability_zone: 'ap-northeast-1d',
        vpc_id: 'vpc-main',
        life_cycle_state: 'available',
        ip_address: '10.0.3.10',
        security_groups: ['sg-efs']
      )
    ]
  end

  describe '1. 複数 AZ サブネットへのマウントターゲット展開検証' do
    it '3 AZ サブネットの managed_file_system で全 AZ に AWS::EFS::MountTarget と Lambda 配線が展開されること' do
      app = Veltrunode.application 'multi-az-efs-app' do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :prod

        managed_file_system :shared_storage do
          vpc_id 'vpc-0123456789abcdef0'
          subnet_ids %w[subnet-1a001 subnet-1c002 subnet-1d003]
          local_path '/mnt/shared'
          posix_user uid: 1000, gid: 1000
          throughput_mode :elastic
          encrypted true
        end

        function :worker do
          handler 'worker.handler'
          runtime 'ruby3.3'
          timeout 60
          mount :shared_storage
        end
      end

      subnet_az_map = {
        'subnet-1a001' => 'ap-northeast-1a',
        'subnet-1c002' => 'ap-northeast-1c',
        'subnet-1d003' => 'ap-northeast-1d'
      }

      report = described_class.verify_template_multi_az(app, subnet_az_map: subnet_az_map)

      expect(report.healthy?).to be(true)
      expect(report.warnings?).to be(false)
      expect(report.multi_az?).to be(true)
      expect(report.all_lambda_azs_covered?).to be(true)
      expect(report.redundancy_level).to eq(:multi_az_3plus)
      expect(report.covered_azs).to eq(%w[ap-northeast-1a ap-northeast-1c ap-northeast-1d])
      expect(report.missing_azs).to be_empty
      expect(report.lambda_subnets).to contain_exactly('subnet-1a001', 'subnet-1c002', 'subnet-1d003')
      expect(report.lambda_depends_on_mount_targets).to be(true)
      expect(report.mount_targets.size).to eq(3)

      # CloudFormation テンプレート実体の直接検証
      tpl = Veltrunode::Compiler::CloudFormation.compile(app)
      resources = tpl['Resources']
      mt_ids = resources.select { |_k, v| v['Type'] == 'AWS::EFS::MountTarget' }.keys

      expect(mt_ids).to contain_exactly(
        'SharedStorageSubnet1a001MountTarget',
        'SharedStorageSubnet1c002MountTarget',
        'SharedStorageSubnet1d003MountTarget'
      )
      mt_ids.each do |mt_id|
        expect(resources[mt_id]['Properties']['FileSystemId']).to eq('Ref' => 'SharedStorageFileSystem')
        expect(resources[mt_id]['Properties']['SecurityGroups']).to eq([{ 'Ref' => 'SharedStorageEfsSecurityGroup' }])
      end

      worker = resources['WorkerFunction']
      expect(worker['DependsOn']).to include(
        'SharedStorageAccessPoint',
        'SharedStorageSubnet1a001MountTarget',
        'SharedStorageSubnet1c002MountTarget',
        'SharedStorageSubnet1d003MountTarget'
      )
      expect(worker['Properties']['VpcConfig']['SubnetIds']).to contain_exactly(
        'subnet-1a001', 'subnet-1c002', 'subnet-1d003'
      )
    end

    it '2 AZ 構成では multi_az_dual として正常判定され、単一 AZ 構成では VLT-EFS-SINGLE-AZ 警告が出ること' do
      app_two_az = Veltrunode.application 'two-az-efs' do
        aws region: 'ap-northeast-1'
        managed_file_system :data do
          vpc_id 'vpc-0123456789abcdef0'
          subnet_ids %w[subnet-a subnet-c]
          local_path '/mnt/data'
        end
        function :api do
          handler 'api.handler'
          mount :data
        end
      end

      two_az_report = described_class.verify_template_multi_az(
        app_two_az,
        subnet_az_map: { 'subnet-a' => 'ap-northeast-1a', 'subnet-c' => 'ap-northeast-1c' }
      )
      expect(two_az_report.multi_az?).to be(true)
      expect(two_az_report.redundancy_level).to eq(:multi_az_dual)
      expect(two_az_report.warnings?).to be(false)

      # 複数サブネットがあっても同一 AZ に偏っている場合は単一 AZ リスクを検知する
      same_az_report = described_class.verify_template_multi_az(
        app_two_az,
        subnet_az_map: { 'subnet-a' => 'ap-northeast-1a', 'subnet-c' => 'ap-northeast-1a' }
      )
      expect(same_az_report.multi_az?).to be(false)
      expect(same_az_report.redundancy_level).to eq(:single_az)
      warn = same_az_report.diagnostics.find { |d| d.code == 'VLT-EFS-SINGLE-AZ' }
      expect(warn).not_to be_nil
      expect(Veltrunode::Diagnostics::ErrorCodeRegistry.valid?(warn.code)).to be(true)
      expect(warn.severity).to eq(:warning)
    end

    it 'AWS トポロジ検証で 3 AZ 正常・1 AZ 障害縮退・単一 AZ・全 AZ 停止を正確に診断すること' do
      ap_arn = 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-1234567890abcdef0'
      efs_mount = Veltrunode::Model::EfsMount.new(
        symbolic_name: 'shared_data',
        access_point_source: ap_arn,
        local_path: '/mnt/shared',
        posix_expectations: { uid: 1000, gid: 1000 }
      )
      fn = Veltrunode::Model::Function.new(
        :processor,
        handler: 'app.handler',
        vpc_reference: {
          security_group_ids: ['sg-lambda'],
          subnet_ids: %w[subnet-1a subnet-1c subnet-1d]
        },
        mounts: ['shared_data']
      )
      app = Veltrunode::Model::Application.new(
        name: 'multi-az-aws-test',
        region: 'ap-northeast-1',
        stage: 'prod',
        mounts: [efs_mount],
        functions: [fn]
      )

      mock_efs = double('Aws::EFS::Client')
      mock_ec2 = double('Aws::EC2::Client')
      mock_iam = double('Aws::IAM::Client')

      allow(mock_efs).to receive(:describe_access_points).and_return(
        double(
          access_points: [
            double(
              access_point_id: 'fsap-1234567890abcdef0',
              life_cycle_state: 'available',
              file_system_id: 'fs-12345678',
              posix_user: double(uid: 1000, gid: 1000, secondary_gids: []),
              root_directory: double(path: '/shared')
            )
          ]
        )
      )
      allow(mock_efs).to receive(:describe_file_systems).and_return(
        double(
          file_systems: [
            double(
              file_system_id: 'fs-12345678',
              life_cycle_state: 'available',
              encrypted: true,
              number_of_mount_targets: 3
            )
          ]
        )
      )
      allow(mock_efs).to receive(:describe_mount_target_security_groups).and_return(
        double(security_groups: ['sg-efs'])
      )
      allow(mock_efs).to receive(:describe_backup_policy).and_return(
        double(backup_policy: double(status: 'ENABLED'))
      )
      allow(mock_ec2).to receive(:describe_subnets).and_return(
        double(
          subnets: [
            double(subnet_id: 'subnet-1a', vpc_id: 'vpc-main', availability_zone: 'ap-northeast-1a',
                   availability_zone_name: nil, state: 'available', cidr_block: '10.0.1.0/24'),
            double(subnet_id: 'subnet-1c', vpc_id: 'vpc-main', availability_zone: 'ap-northeast-1c',
                   availability_zone_name: nil, state: 'available', cidr_block: '10.0.2.0/24'),
            double(subnet_id: 'subnet-1d', vpc_id: 'vpc-main', availability_zone: 'ap-northeast-1d',
                   availability_zone_name: nil, state: 'available', cidr_block: '10.0.3.0/24')
          ]
        )
      )
      allow(mock_ec2).to receive(:describe_security_groups).with(group_ids: ['sg-lambda']).and_return(
        double(
          security_groups: [
            double(
              group_id: 'sg-lambda',
              ip_permissions_egress: [double(ip_protocol: '-1', from_port: nil, to_port: nil)]
            )
          ]
        )
      )
      allow(mock_ec2).to receive(:describe_security_groups).with(group_ids: ['sg-efs']).and_return(
        double(
          security_groups: [
            double(
              group_id: 'sg-efs',
              ip_permissions: [
                double(
                  ip_protocol: 'tcp',
                  from_port: 2049,
                  to_port: 2049,
                  user_id_group_pairs: [double(group_id: 'sg-lambda')],
                  ip_ranges: []
                )
              ]
            )
          ]
        )
      )
      allow(mock_ec2).to receive(:describe_route_tables).and_return(
        double(
          route_tables: [
            double(
              route_table_id: 'rtb-1',
              routes: [double(gateway_id: 'local', target_id: nil, destination_cidr_block: '10.0.0.0/16',
                              state: 'active')]
            )
          ]
        )
      )

      # シナリオ A: 3 AZ すべて available
      allow(mock_efs).to receive(:describe_mount_targets).and_return(
        double(
          mount_targets: [
            double(mount_target_id: 'fsmt-1a', file_system_id: 'fs-12345678', subnet_id: 'subnet-1a',
                   vpc_id: 'vpc-main', availability_zone_name: 'ap-northeast-1a', availability_zone_id: nil,
                   life_cycle_state: 'available', ip_address: '10.0.1.10'),
            double(mount_target_id: 'fsmt-1c', file_system_id: 'fs-12345678', subnet_id: 'subnet-1c',
                   vpc_id: 'vpc-main', availability_zone_name: 'ap-northeast-1c', availability_zone_id: nil,
                   life_cycle_state: 'available', ip_address: '10.0.2.10'),
            double(mount_target_id: 'fsmt-1d', file_system_id: 'fs-12345678', subnet_id: 'subnet-1d',
                   vpc_id: 'vpc-main', availability_zone_name: 'ap-northeast-1d', availability_zone_id: nil,
                   life_cycle_state: 'available', ip_address: '10.0.3.10')
          ]
        )
      )

      healthy_topo = described_class.verify_aws_topology(
        app,
        target_name: 'shared_data',
        efs_client: mock_efs,
        ec2_client: mock_ec2,
        iam_client: mock_iam
      )
      expect(healthy_topo.healthy?).to be(true)
      expect(healthy_topo.warnings?).to be(false)
      expect(healthy_topo.multi_az?).to be(true)
      expect(healthy_topo.redundancy_level).to eq(:multi_az_3plus)
      expect(healthy_topo.covered_azs).to eq(%w[ap-northeast-1a ap-northeast-1c ap-northeast-1d])

      # シナリオ B: ap-northeast-1a のマウントターゲットが障害 (error) になり 1c / 1d へ縮退
      allow(mock_efs).to receive(:describe_mount_targets).and_return(
        double(
          mount_targets: [
            double(mount_target_id: 'fsmt-1a', file_system_id: 'fs-12345678', subnet_id: 'subnet-1a',
                   vpc_id: 'vpc-main', availability_zone_name: 'ap-northeast-1a', availability_zone_id: nil,
                   life_cycle_state: 'error', ip_address: '10.0.1.10'),
            double(mount_target_id: 'fsmt-1c', file_system_id: 'fs-12345678', subnet_id: 'subnet-1c',
                   vpc_id: 'vpc-main', availability_zone_name: 'ap-northeast-1c', availability_zone_id: nil,
                   life_cycle_state: 'available', ip_address: '10.0.2.10'),
            double(mount_target_id: 'fsmt-1d', file_system_id: 'fs-12345678', subnet_id: 'subnet-1d',
                   vpc_id: 'vpc-main', availability_zone_name: 'ap-northeast-1d', availability_zone_id: nil,
                   life_cycle_state: 'available', ip_address: '10.0.3.10')
          ]
        )
      )

      degraded_topo = described_class.verify_aws_topology(
        app,
        target_name: 'shared_data',
        efs_client: mock_efs,
        ec2_client: mock_ec2,
        iam_client: mock_iam
      )
      expect(degraded_topo.healthy?).to be(true)
      expect(degraded_topo.multi_az?).to be(true)
      expect(degraded_topo.covered_azs).to eq(%w[ap-northeast-1c ap-northeast-1d])
      expect(degraded_topo.missing_azs).to eq(['ap-northeast-1a'])
      expect(degraded_topo.unavailable_mount_targets.map(&:mount_target_id)).to eq(['fsmt-1a'])

      degraded_diag = degraded_topo.diagnostics.find { |d| d.code == 'VLT-EFS-AZ-DEGRADED' }
      expect(degraded_diag).not_to be_nil
      expect(Veltrunode::Diagnostics::ErrorCodeRegistry.valid?(degraded_diag.code)).to be(true)
      expect(degraded_diag.severity).to eq(:warning)
      expect(degraded_diag.evidence['surviving_azs']).to eq(%w[ap-northeast-1c ap-northeast-1d])

      # シナリオ C: 全 AZ のマウントターゲットが利用不可 (outage)
      allow(mock_efs).to receive(:describe_mount_targets).and_return(
        double(
          mount_targets: [
            double(mount_target_id: 'fsmt-1a', file_system_id: 'fs-12345678', subnet_id: 'subnet-1a',
                   vpc_id: 'vpc-main', availability_zone_name: 'ap-northeast-1a', availability_zone_id: nil,
                   life_cycle_state: 'error', ip_address: '10.0.1.10'),
            double(mount_target_id: 'fsmt-1c', file_system_id: 'fs-12345678', subnet_id: 'subnet-1c',
                   vpc_id: 'vpc-main', availability_zone_name: 'ap-northeast-1c', availability_zone_id: nil,
                   life_cycle_state: 'deleting', ip_address: '10.0.2.10'),
            double(mount_target_id: 'fsmt-1d', file_system_id: 'fs-12345678', subnet_id: 'subnet-1d',
                   vpc_id: 'vpc-main', availability_zone_name: 'ap-northeast-1d', availability_zone_id: nil,
                   life_cycle_state: 'error', ip_address: '10.0.3.10')
          ]
        )
      )

      outage_topo = described_class.verify_aws_topology(
        app,
        target_name: 'shared_data',
        efs_client: mock_efs,
        ec2_client: mock_ec2,
        iam_client: mock_iam
      )
      expect(outage_topo.healthy?).to be(false)
      expect(outage_topo.covered_azs).to be_empty
      expect(outage_topo.redundancy_level).to eq(:none)
      outage_diag = outage_topo.diagnostics.find { |d| d.code == 'VLT-EFS-AZ-OUTAGE' }
      expect(outage_diag).not_to be_nil
      expect(Veltrunode::Diagnostics::ErrorCodeRegistry.valid?(outage_diag.code)).to be(true)
      expect(outage_diag.severity).to eq(:error)
    end

    it 'EfsInspector が単一 AZ のみの EFS 構成に対して VLT-EFS-SINGLE-AZ 警告を報告すること' do
      ap_arn = 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-1234567890abcdef0'
      efs_mount = Veltrunode::Model::EfsMount.new(
        symbolic_name: 'single_az_data',
        access_point_source: ap_arn,
        local_path: '/mnt/shared',
        posix_expectations: { uid: 1000, gid: 1000 }
      )
      fn = Veltrunode::Model::Function.new(
        :worker,
        handler: 'app.handler',
        vpc_reference: { security_group_ids: ['sg-lambda'], subnet_ids: ['subnet-1a'] },
        mounts: ['single_az_data']
      )
      app = Veltrunode::Model::Application.new(
        name: 'single-az-app',
        region: 'ap-northeast-1',
        stage: 'dev',
        mounts: [efs_mount],
        functions: [fn]
      )

      mock_efs = double('Aws::EFS::Client')
      mock_ec2 = double('Aws::EC2::Client')
      mock_iam = double('Aws::IAM::Client')

      allow(mock_efs).to receive(:describe_access_points).and_return(
        double(access_points: [double(access_point_id: 'fsap-1234567890abcdef0', life_cycle_state: 'available',
                                      file_system_id: 'fs-single',
                                      posix_user: double(uid: 1000, gid: 1000, secondary_gids: []),
                                      root_directory: double(path: '/shared'))])
      )
      allow(mock_efs).to receive(:describe_file_systems).and_return(
        double(file_systems: [double(file_system_id: 'fs-single', life_cycle_state: 'available',
                                     encrypted: true, number_of_mount_targets: 1)])
      )
      allow(mock_efs).to receive(:describe_mount_targets).and_return(
        double(mount_targets: [double(mount_target_id: 'fsmt-1a', file_system_id: 'fs-single',
                                      subnet_id: 'subnet-1a', vpc_id: 'vpc-main',
                                      availability_zone_name: 'ap-northeast-1a', availability_zone_id: nil,
                                      life_cycle_state: 'available')])
      )
      allow(mock_efs).to receive(:describe_mount_target_security_groups).and_return(
        double(security_groups: ['sg-efs'])
      )
      allow(mock_efs).to receive(:describe_backup_policy).and_return(
        double(backup_policy: double(status: 'ENABLED'))
      )
      allow(mock_ec2).to receive(:describe_subnets).and_return(
        double(subnets: [double(subnet_id: 'subnet-1a', vpc_id: 'vpc-main', availability_zone: 'ap-northeast-1a',
                                availability_zone_name: nil, state: 'available', cidr_block: '10.0.1.0/24')])
      )
      allow(mock_ec2).to receive(:describe_security_groups).with(group_ids: ['sg-lambda']).and_return(
        double(security_groups: [double(group_id: 'sg-lambda',
                                        ip_permissions_egress: [double(ip_protocol: '-1', from_port: nil,
                                                                       to_port: nil)])])
      )
      allow(mock_ec2).to receive(:describe_security_groups).with(group_ids: ['sg-efs']).and_return(
        double(security_groups: [double(group_id: 'sg-efs',
                                        ip_permissions: [double(ip_protocol: 'tcp', from_port: 2049, to_port: 2049,
                                                                user_id_group_pairs: [double(group_id: 'sg-lambda')],
                                                                ip_ranges: [])])])
      )
      allow(mock_ec2).to receive(:describe_route_tables).and_return(
        double(route_tables: [double(route_table_id: 'rtb-1',
                                     routes: [double(gateway_id: 'local', target_id: nil,
                                                     destination_cidr_block: '10.0.0.0/16', state: 'active')])])
      )

      report = Veltrunode::AWS::Inspectors::EfsInspector.inspect(
        app,
        target_name: 'single_az_data',
        efs_client: mock_efs,
        ec2_client: mock_ec2,
        iam_client: mock_iam
      )

      expect(report.success?).to be(true)
      expect(report.warnings?).to be(true)
      single_az_diag = report.diagnostics.find { |d| d.code == 'VLT-EFS-SINGLE-AZ' }
      expect(single_az_diag).not_to be_nil
      expect(single_az_diag.severity).to eq(:warning)
      expect(single_az_diag.summary).to include('ap-northeast-1a')
    end
  end

  describe '2. AZ 障害発生時の接続再試行（リトライ）ロジックの動作検証' do
    describe 'RetryPolicy のエラー分類と指数バックオフ＋ジッター計算' do
      it '一時的な NFS/EFS/Lambda マウント障害をリトライ対象、恒久エラーを非リトライ対象として正しく分類すること' do
        policy = described_class::RetryPolicy.new

        retryable_errors = [
          Errno::ESTALE.new('Stale file handle'),
          Errno::ETIMEDOUT.new('Connection timed out'),
          Errno::EIO.new('Input/output error'),
          Errno::EHOSTUNREACH.new('No route to host'),
          Errno::ECONNRESET.new('Connection reset by peer'),
          Errno::ENOTCONN.new('Transport endpoint is not connected'),
          Timeout::Error.new('execution expired'),
          RuntimeError.new('EFSMountConnectivityException: unable to connect to mount target'),
          RuntimeError.new('EFSMountTimeoutException: mount timed out'),
          RuntimeError.new('EFSIOException: transient NFS error')
        ]
        retryable_errors.each do |err|
          expect(policy.retryable?(err)).to be(true), "Expected #{err.inspect} to be retryable"
        end

        non_retryable_errors = [
          Errno::EACCES.new('Permission denied'),
          Errno::EPERM.new('Operation not permitted'),
          Errno::ENOENT.new('No such file or directory'),
          Errno::ENOSPC.new('No space left on device'),
          ArgumentError.new('invalid argument')
        ]
        non_retryable_errors.each do |err|
          expect(policy.retryable?(err)).to be(false), "Expected #{err.inspect} NOT to be retryable"
        end
      end

      it '指数バックオフ・max_delay 上限・各種ジッター（none / equal / full）を正しく計算すること' do
        no_jitter = described_class::RetryPolicy.new(
          base_delay: 0.2,
          backoff_multiplier: 2.0,
          max_delay: 0.5,
          jitter: :none
        )
        expect(no_jitter.delay_for_attempt(1)).to be_within(0.0001).of(0.2)
        expect(no_jitter.delay_for_attempt(2)).to be_within(0.0001).of(0.4)
        expect(no_jitter.delay_for_attempt(3)).to be_within(0.0001).of(0.5) # capped

        equal_jitter = described_class::RetryPolicy.new(
          base_delay: 1.0,
          backoff_multiplier: 2.0,
          max_delay: 10.0,
          jitter: :equal,
          random_source: -> { 0.5 }
        )
        # attempt 1: capped=1.0 -> half(0.5) + 0.5*0.5 = 0.75
        expect(equal_jitter.delay_for_attempt(1)).to be_within(0.0001).of(0.75)

        full_jitter = described_class::RetryPolicy.new(
          base_delay: 1.0,
          backoff_multiplier: 2.0,
          max_delay: 10.0,
          jitter: :full,
          random_source: -> { 0.25 }
        )
        # attempt 2: capped=2.0 -> 0.25 * 2.0 = 0.5
        expect(full_jitter.delay_for_attempt(2)).to be_within(0.0001).of(0.5)
      end
    end

    describe '単一 AZ / 連鎖 AZ / 全 AZ 障害シミュレーション' do
      it '単一 AZ 障害（ap-northeast-1a 停止）時にリトライして健全 AZ（ap-northeast-1c）へ自動フェイルオーバーし処理を継続できること' do
        recorded_sleeps = []
        policy = described_class::RetryPolicy.new(
          max_attempts: 4,
          base_delay: 0.1,
          backoff_multiplier: 2.0,
          max_delay: 1.0,
          jitter: :none
        )

        report = described_class.simulate_az_outage(
          mount_targets: three_az_endpoints,
          impaired_azs: ['ap-northeast-1a'],
          initial_az: 'ap-northeast-1a',
          retry_policy: policy,
          sleeper: ->(sec) { recorded_sleeps << sec }
        )

        expect(report.failover_capable?).to be(true)
        expect(report.failover_succeeded?).to be(true)
        expect(report.data_integrity_verified?).to be(true)
        expect(report.surviving_azs).to eq(%w[ap-northeast-1c ap-northeast-1d])
        expect(report.retry_result.failover_occurred?).to be(true)
        expect(report.retry_result.retry_count).to eq(1)
        expect(report.retry_result.failed_azs).to eq(['ap-northeast-1a'])
        expect(report.retry_result.recovered_az).to eq('ap-northeast-1c')
        expect(recorded_sleeps).to eq([0.1])

        degraded_diag = report.diagnostics.find { |d| d.code == 'VLT-EFS-AZ-DEGRADED' }
        expect(degraded_diag).not_to be_nil
        expect(degraded_diag.severity).to eq(:warning)
        expect(report.recovery_recommendations).not_to be_empty
      end

      it 'AZ 障害を跨いでも別 AZ マウントターゲット経由で同一リージョナル EFS 上の既存ファイル読み出し・原子書き込みが継続できること' do
        Dir.mktmpdir('veltrunode-regional-efs-') do |regional_efs_dir|
          # 障害前に ap-northeast-1a 経由でファイルを書き込んだ状態を再現
          existing_file = File.join(regional_efs_dir, 'order_state.json')
          File.write(existing_file, '{"order_id":"ORD-100","status":"processing"}')

          policy = described_class::RetryPolicy.new(max_attempts: 3, base_delay: 0.05, jitter: :none)
          sleeps = []

          report = described_class.simulate_az_outage(
            mount_targets: three_az_endpoints,
            impaired_azs: ['ap-northeast-1a'],
            initial_az: 'ap-northeast-1a',
            retry_policy: policy,
            sleeper: ->(sec) { sleeps << sec }
          ) do |target, _attempt, is_impaired|
            if is_impaired
              raise Errno::ETIMEDOUT,
                    "EFSMountTimeoutException: mount target #{target.mount_target_id} timed out"
            end

            # 健全 AZ 経由で既存データを読み出し、一時ファイル＋rename で原子的に更新
            prior = File.read(existing_file)
            tmp_path = File.join(regional_efs_dir, ".order_state.#{target.availability_zone}.tmp")
            updated_payload = '{"order_id":"ORD-100","status":"completed"}'
            File.write(tmp_path, updated_payload)
            File.rename(tmp_path, existing_file)

            {
              az: target.availability_zone,
              prior_content: prior,
              current_content: File.read(existing_file),
              integrity_verified: prior.include?('ORD-100') && File.read(existing_file) == updated_payload
            }
          end

          expect(report.failover_succeeded?).to be(true)
          expect(report.data_integrity_verified?).to be(true)
          expect(report.retry_result.recovered_az).to eq('ap-northeast-1c')
          expect(report.retry_result.value[:prior_content]).to include('processing')
          expect(report.retry_result.value[:current_content]).to include('completed')
          expect(sleeps).to eq([0.05])
        end
      end

      it '3 AZ 構成で 2 AZ 連続障害（1a・1c 停止）が発生しても指数バックオフで第 3 AZ（1d）へフェイルオーバー成功すること' do
        sleeps = []
        policy = described_class::RetryPolicy.new(
          max_attempts: 4,
          base_delay: 0.1,
          backoff_multiplier: 2.0,
          max_delay: 2.0,
          jitter: :none
        )

        report = described_class.simulate_az_outage(
          mount_targets: three_az_endpoints,
          impaired_azs: %w[ap-northeast-1a ap-northeast-1c],
          initial_az: 'ap-northeast-1a',
          retry_policy: policy,
          sleeper: ->(sec) { sleeps << sec }
        )

        expect(report.failover_succeeded?).to be(true)
        expect(report.surviving_azs).to eq(['ap-northeast-1d'])
        expect(report.retry_result.retry_count).to eq(2)
        expect(report.retry_result.failed_azs).to eq(%w[ap-northeast-1a ap-northeast-1c])
        expect(report.retry_result.recovered_az).to eq('ap-northeast-1d')
        expect(sleeps).to eq([0.1, 0.2])
        expect(report.retry_result.attempts.map(&:status)).to eq(%i[failed failed succeeded])
      end

      it '全 AZ 障害時にはリトライ上限で終了し、VLT-EFS-AZ-OUTAGE エラーと DR 推奨アクションを返すこと' do
        sleeps = []
        policy = described_class::RetryPolicy.new(
          max_attempts: 3,
          base_delay: 0.1,
          backoff_multiplier: 2.0,
          jitter: :none
        )

        report = described_class.simulate_az_outage(
          mount_targets: three_az_endpoints,
          impaired_azs: %w[ap-northeast-1a ap-northeast-1c ap-northeast-1d],
          initial_az: 'ap-northeast-1a',
          retry_policy: policy,
          sleeper: ->(sec) { sleeps << sec }
        )

        expect(report.failover_capable?).to be(false)
        expect(report.failover_succeeded?).to be(false)
        expect(report.surviving_azs).to be_empty
        expect(report.retry_result.attempts.size).to eq(3)
        expect(report.retry_result.retry_count).to eq(2)
        expect(report.retry_result.exhausted_reason).to eq(:max_attempts)
        expect(sleeps).to eq([0.1, 0.2])

        outage_diag = report.diagnostics.find { |d| d.code == 'VLT-EFS-AZ-OUTAGE' }
        expect(outage_diag).not_to be_nil
        expect(outage_diag.severity).to eq(:error)
        expect(report.recovery_recommendations.any? { |r| r.include?('cross-region EFS replication') }).to be(true)
      end

      it '非リトライ対象エラー（Errno::EACCES）発生時は再試行せず 1 回目で即時失敗すること' do
        sleeps = []
        policy = described_class::RetryPolicy.new(max_attempts: 4, base_delay: 0.2, jitter: :none)

        report = described_class.simulate_az_outage(
          mount_targets: three_az_endpoints,
          impaired_azs: ['ap-northeast-1a'],
          initial_az: 'ap-northeast-1a',
          retry_policy: policy,
          sleeper: ->(sec) { sleeps << sec }
        ) do |_target, _attempt, _is_impaired|
          raise Errno::EACCES, 'Permission denied on /mnt/shared/secret.dat'
        end

        expect(report.failover_succeeded?).to be(false)
        expect(report.retry_result.attempts.size).to eq(1)
        expect(report.retry_result.retry_count).to eq(0)
        expect(report.retry_result.exhausted_reason).to eq(:non_retryable)
        expect(report.retry_result.attempts.first.retryable).to be(false)
        expect(sleeps).to be_empty
        expect(report.recovery_recommendations.any? { |r| r.include?('POSIX permissions') }).to be(true)
      end

      it 'Lambda タイムアウト予算（max_elapsed_time）を超える待機が発生する場合は即座に中断すること' do
        fake_now = 100.0
        clock = -> { fake_now }
        sleeps = []
        sleeper = lambda do |sec|
          sleeps << sec
          fake_now += sec
        end

        policy = described_class::RetryPolicy.new(
          max_attempts: 5,
          base_delay: 1.0,
          backoff_multiplier: 2.0,
          max_delay: 10.0,
          jitter: :none,
          max_elapsed_time: 2.5
        )

        report = described_class.simulate_az_outage(
          mount_targets: three_az_endpoints,
          impaired_azs: %w[ap-northeast-1a ap-northeast-1c ap-northeast-1d],
          retry_policy: policy,
          sleeper: sleeper,
          clock: clock
        )

        # attempt 1 失敗 -> delay 1.0 (elapsed 1.0 <= 2.5 -> sleep)
        # attempt 2 失敗 -> candidate delay 2.0 (1.0 + 2.0 = 3.0 > 2.5 -> timeout_budget で中断)
        expect(report.failover_succeeded?).to be(false)
        expect(report.retry_result.exhausted_reason).to eq(:timeout_budget)
        expect(report.retry_result.attempts.size).to eq(2)
        expect(sleeps).to eq([1.0])
        expect(report.recovery_recommendations.any? { |r| r.include?('Lambda timeout') }).to be(true)
      end

      it '単一 AZ 構成で AZ 障害が発生した場合、VLT-EFS-SINGLE-AZ 警告と VLT-EFS-AZ-OUTAGE エラーの両方を報告すること' do
        single_az = [three_az_endpoints.first]
        policy = described_class::RetryPolicy.new(max_attempts: 2, base_delay: 0.05, jitter: :none)

        report = described_class.simulate_az_outage(
          mount_targets: single_az,
          impaired_azs: ['ap-northeast-1a'],
          retry_policy: policy
        )

        expect(report.failover_capable?).to be(false)
        expect(report.failover_succeeded?).to be(false)
        expect(report.diagnostics.map(&:code)).to include('VLT-EFS-SINGLE-AZ', 'VLT-EFS-AZ-OUTAGE')
      end

      it '障害 AZ が復旧した後はリトライ 0 回・1 回目の試行で正常処理へフォールバックすること' do
        policy = described_class::RetryPolicy.new(max_attempts: 3, base_delay: 0.1, jitter: :none)
        sleeps = []

        recovered_report = described_class.simulate_az_outage(
          mount_targets: three_az_endpoints,
          impaired_azs: [],
          initial_az: 'ap-northeast-1a',
          retry_policy: policy,
          sleeper: ->(sec) { sleeps << sec }
        )

        expect(recovered_report.failover_succeeded?).to be(true)
        expect(recovered_report.retry_result.retry_count).to eq(0)
        expect(recovered_report.retry_result.recovered_az).to eq('ap-northeast-1a')
        expect(recovered_report.diagnostics).to be_empty
        expect(sleeps).to be_empty
      end
    end
  end
end
