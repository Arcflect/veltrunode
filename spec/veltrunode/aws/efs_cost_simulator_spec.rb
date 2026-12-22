# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'stringio'
require 'veltrunode'

RSpec.describe Veltrunode::AWS::EfsCostSimulator do
  describe '.simulate (offline / what-if mode)' do
    it 'simulates Standard vs IA vs Archive monthly costs and recommends AFTER_14_DAYS for balanced access' do
      report = described_class.simulate(
        size_gb: 500,
        access_pattern: 'balanced',
        aws_region: 'ap-northeast-1'
      )

      expect(report.success?).to be(true)
      expect(report.total_gb).to eq(500.0)
      expect(report.region).to eq('ap-northeast-1')
      expect(report.storage_class).to eq('standard')

      # Standard Only baseline: 500 GB * $0.36/GB = $180.00/mo
      std = report.standard_only_scenario
      expect(std.total_monthly_usd).to eq(180.0)
      expect(std.monthly_savings_usd).to eq(0.0)

      # Optimal transition_to_ia days for balanced workload is 14 days
      ia = report.recommended_ia_scenario
      expect(report.recommended_transition_to_ia_days).to eq(14)
      expect(report.recommended_transition_to_ia_policy).to eq('AFTER_14_DAYS')
      expect(ia.total_monthly_usd).to be < std.total_monthly_usd
      expect(ia.monthly_savings_usd).to be > 100.0
      expect(ia.savings_pct).to be > 55.0

      # Adding Archive further reduces total monthly cost
      arc = report.recommended_archive_scenario
      expect(arc.transition_to_archive_policy).to eq('AFTER_90_DAYS')
      expect(arc.archive_gb).to be > 0.0
      expect(arc.total_monthly_usd).to be < ia.total_monthly_usd
      expect(arc.annual_savings_usd).to eq((arc.monthly_savings_usd * 12.0).round(2))

      # All 6 candidate transition_to_ia thresholds are simulated
      expect(report.ia_day_scenarios.map(&:transition_to_ia_days)).to eq([1, 7, 14, 30, 60, 90])

      # Veltrunodefile DSL snippet is generated
      expect(report.dsl_snippet).to include("transition_to_ia 'AFTER_14_DAYS'")
      expect(report.dsl_snippet).to include("transition_to_archive 'AFTER_90_DAYS'")
    end

    it 'adapts recommended transition_to_ia days to access pattern (7d cold, 14d balanced, 30d hot)' do
      cold = described_class.simulate(size_gb: 500, access_pattern: 'cold', aws_region: 'ap-northeast-1')
      balanced = described_class.simulate(size_gb: 500, access_pattern: 'balanced', aws_region: 'ap-northeast-1')
      hot = described_class.simulate(size_gb: 500, access_pattern: 'hot', aws_region: 'ap-northeast-1')

      expect(cold.recommended_transition_to_ia_days).to eq(7)
      expect(cold.recommended_transition_to_ia_policy).to eq('AFTER_7_DAYS')
      expect(balanced.recommended_transition_to_ia_days).to eq(14)
      expect(hot.recommended_transition_to_ia_days).to eq(30)
      expect(hot.recommended_transition_to_ia_policy).to eq('AFTER_30_DAYS')

      # Cold workload achieves higher percentage savings than hot workload
      expect(cold.recommended_ia_scenario.savings_pct).to be > balanced.recommended_ia_scenario.savings_pct
      expect(balanced.recommended_ia_scenario.savings_pct).to be > hot.recommended_ia_scenario.savings_pct
    end

    it 'supports One Zone storage class and region-specific pricing (us-east-1)' do
      multi_az = described_class.simulate(size_gb: 1000, aws_region: 'us-east-1', storage_class: 'standard')
      one_zone = described_class.simulate(size_gb: 1000, aws_region: 'us-east-1', storage_class: 'one-zone')

      expect(multi_az.standard_only_scenario.total_monthly_usd).to eq(300.0)
      expect(one_zone.standard_only_scenario.total_monthly_usd).to eq(160.0)
      expect(one_zone.recommended_archive_scenario.total_monthly_usd).to(
        be < multi_az.recommended_archive_scenario.total_monthly_usd
      )
    end

    it 'warns when extremely high monthly read volume makes IA more expensive than Standard' do
      report = described_class.simulate(
        size_gb: 100,
        access_pattern: 'hot',
        hot_ratio_pct: 80,
        monthly_read_gb: 20_000,
        aws_region: 'us-east-1'
      )

      expect(report.success?).to be(true)
      expect(report.diagnostics.map(&:code)).to include('VLT-EFS-COST-HOT')
    end
  end

  describe '.simulate (AWS EfsQuotaInspector integration)' do
    it 'reads current file system size from EfsQuotaInspector and simulates lifecycle savings' do
      fs_usage = Veltrunode::AWS::Inspectors::EfsQuotaInspector::FileSystemUsage.new(
        file_system_id: 'fs-0123456789abcdef0',
        name: 'shared-data',
        mount_name: 'shared_storage',
        total_bytes: 200 * 1_073_741_824,
        standard_bytes: 180 * 1_073_741_824,
        ia_bytes: 20 * 1_073_741_824,
        archive_bytes: 0
      )
      quota_report = Veltrunode::AWS::Inspectors::EfsQuotaInspector::Report.new(
        region: 'ap-northeast-1',
        file_systems: [fs_usage],
        quotas: {},
        diagnostics: []
      )

      report = described_class.simulate(
        target_name: 'shared_storage',
        quota_report: quota_report,
        aws_region: 'ap-northeast-1'
      )

      expect(report.success?).to be(true)
      expect(report.file_system_id).to eq('fs-0123456789abcdef0')
      expect(report.data_source).to eq('aws (fs-0123456789abcdef0)')
      expect(report.total_gb).to eq(200.0)
      expect(report.current_standard_gb).to eq(180.0)
      expect(report.current_ia_gb).to eq(20.0)
      expect(report.standard_only_scenario.total_monthly_usd).to eq(72.0)
      expect(report.recommended_archive_scenario.monthly_savings_usd).to be > 40.0
    end
  end

  describe 'input validation' do
    it 'raises ArgumentError for invalid pattern, storage class, archive days, or size' do
      expect { described_class.simulate(size_gb: -10) }
        .to raise_error(ArgumentError, /--size-gb/)
      expect { described_class.simulate(size_gb: 100, access_pattern: 'frozen') }
        .to raise_error(ArgumentError, /--access-pattern/)
      expect { described_class.simulate(size_gb: 100, storage_class: 'glacier') }
        .to raise_error(ArgumentError, /--storage-class/)
      expect { described_class.simulate(size_gb: 100, archive_days: 45) }
        .to raise_error(ArgumentError, /--archive-days/)
      expect { described_class.simulate(size_gb: 100, hot_ratio_pct: 120) }
        .to raise_error(ArgumentError, /--hot-ratio/)
    end
  end

  describe 'CLI integration (veltrunode efs cost)' do
    let(:stdout) { StringIO.new }
    let(:stderr) { StringIO.new }

    before do
      allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
      allow($stdout).to receive(:print) { |val| stdout.print(val) }
      allow($stdout).to receive(:flush)
      allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
    end

    def run_cli(args)
      stdout.truncate(0)
      stdout.rewind
      stderr.truncate(0)
      stderr.rewind
      Veltrunode::CLI::Router.run(args)
    end

    it 'renders Standard vs IA vs Archive simulation report and DSL recommendation to terminal' do
      code = run_cli(%w[
                       efs cost shared_storage
                       --size-gb 500
                       --access-pattern balanced
                       --region ap-northeast-1
                     ])
      expect(code).to eq(0)
      expect(stdout.string).to include('Veltrunode EFS Lifecycle Cost Simulation Report (shared_storage)')
      expect(stdout.string).to include('1. Monthly Cost Comparison (Standard vs IA vs Archive):')
      expect(stdout.string).to include('Standard Only (No Lifecycle)')
      expect(stdout.string).to include('Standard + IA (14 days)')
      expect(stdout.string).to include('Standard + IA (14d) + Archive (90d)')
      expect(stdout.string).to include('2. transition_to_ia Days Simulation:')
      expect(stdout.string).to include('AFTER_14_DAYS')
      expect(stdout.string).to include('[RECOMMENDED]')
      expect(stdout.string).to include("transition_to_ia 'AFTER_14_DAYS'")
    end

    it 'outputs structured JSON conforming to common CLI JSON schema' do
      code = run_cli(%w[
                       efs cost
                       --size-gb 1000
                       --access-pattern cold
                       --region us-east-1
                       --archive-days 180
                       --format json
                     ])
      expect(code).to eq(0)
      parsed = JSON.parse(stdout.string)
      expect(parsed.keys).to contain_exactly('command', 'status', 'diagnostics', 'data')
      expect(parsed['command']).to eq('efs cost')
      expect(parsed['status']).to eq('success')
      expect(parsed['data']['total_gb']).to eq(1000.0)
      expect(parsed['data']['recommended_transition_to_ia_policy']).to eq('AFTER_7_DAYS')
      expect(parsed['data']['recommended_transition_to_archive_policy']).to eq('AFTER_180_DAYS')
      expect(parsed['data']['class_comparison'].size).to eq(3)
      expect(parsed['data']['ia_day_scenarios'].size).to eq(6)
    end

    it 'returns exit code 2 for invalid options and lists efs cost in help' do
      expect(run_cli(%w[efs cost --size-gb abc])).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
      expect(stderr.string).to include('--size-gb')

      expect(run_cli(['--help'])).to eq(0)
      expect(stdout.string).to include('efs cost [NAME]')

      expect(run_cli(%w[--help --format json])).to eq(0)
      names = JSON.parse(stdout.string)['data']['commands'].map { |c| c['name'] }
      expect(names).to include('efs cost [NAME]')
    end
  end
end
