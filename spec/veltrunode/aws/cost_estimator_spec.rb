# frozen_string_literal: true

require 'json'
require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'yaml'
require 'veltrunode/dsl'
require 'veltrunode/cli'
require 'veltrunode/aws/pricing_catalog'
require 'veltrunode/aws/cost_estimator'
require 'veltrunode/aws/cost_markdown_reporter'
require 'veltrunode/diagnostics/error_code_registry'

RSpec.describe Veltrunode::AWS::CostEstimator do
  def build_price_item(attributes:, usd_price:)
    JSON.generate(
      'product' => { 'attributes' => attributes },
      'terms' => {
        'OnDemand' => {
          'OFFER1' => {
            'priceDimensions' => {
              'DIM1' => { 'pricePerUnit' => { 'USD' => usd_price.to_s } }
            }
          }
        }
      }
    )
  end

  def capture_cli(argv)
    stdout = StringIO.new
    stderr = StringIO.new
    orig_out = $stdout
    orig_err = $stderr
    $stdout = stdout
    $stderr = stderr
    exit_code = Veltrunode::CLI::Router.run(argv)
    [exit_code, stdout.string, stderr.string]
  ensure
    $stdout = orig_out
    $stderr = orig_err
  end

  describe Veltrunode::AWS::PricingCatalog do
    it 'returns regional static rates for us-east-1, ap-northeast-1, and sa-east-1' do
      us = described_class.resolve(region: 'us-east-1', pricing_source: 'static')
      jp = described_class.resolve(region: 'ap-northeast-1', pricing_source: 'static')
      sa = described_class.resolve(region: 'sa-east-1', pricing_source: 'static')

      expect(us.source).to eq('static_catalog')
      expect(us[:efs_standard_gb_month]).to eq(0.30)
      expect(jp[:efs_standard_gb_month]).to eq(0.36)
      expect(jp[:efs_ia_gb_month]).to eq(0.025)
      expect(sa[:lambda_request]).to eq(0.00000024)
      expect(sa[:lambda_gb_second_arm64]).to be < sa[:lambda_gb_second_x86]
    end

    it 'queries AWS Pricing API and overrides Lambda and EFS rates when available' do
      mock_client = double('Aws::Pricing::Client')
      lambda_items = [
        build_price_item(
          attributes: { 'group' => 'AWS-Lambda-Duration', 'usagetype' => 'APN1-Lambda-GB-Second' },
          usd_price: '0.0000180000'
        ),
        build_price_item(
          attributes: { 'group' => 'AWS-Lambda-Duration-ARM', 'usagetype' => 'APN1-Lambda-GB-Second-ARM' },
          usd_price: '0.0000140000'
        ),
        build_price_item(
          attributes: { 'group' => 'AWS-Lambda-Requests', 'usagetype' => 'APN1-Request' },
          usd_price: '0.00000025'
        )
      ]
      efs_items = [
        build_price_item(
          attributes: { 'storageClass' => 'General Purpose', 'usagetype' => 'APN1-TimedStorage-ByteHrs' },
          usd_price: '0.39'
        ),
        build_price_item(
          attributes: { 'storageClass' => 'Infrequent Access', 'usagetype' => 'APN1-IATimedStorage-ByteHrs' },
          usd_price: '0.028'
        ),
        build_price_item(
          attributes: { 'storageClass' => 'Archive', 'usagetype' => 'APN1-ArchiveTimedStorage-ByteHrs' },
          usd_price: '0.015'
        )
      ]

      allow(mock_client).to receive(:get_products)
        .with(hash_including(service_code: 'AWSLambda'))
        .and_return(double('Resp', price_list: lambda_items))
      allow(mock_client).to receive(:get_products)
        .with(hash_including(service_code: 'AmazonEFS'))
        .and_return(double('Resp', price_list: efs_items))

      res = described_class.resolve(
        region: 'ap-northeast-1',
        pricing_source: 'api',
        pricing_client: mock_client
      )

      expect(res.source).to eq('aws_pricing_api')
      expect(res[:lambda_gb_second_x86]).to eq(0.000018)
      expect(res[:lambda_gb_second_arm64]).to eq(0.000014)
      expect(res[:lambda_request]).to eq(0.00000025)
      expect(res[:efs_standard_gb_month]).to eq(0.39)
      expect(res[:efs_ia_gb_month]).to eq(0.028)
      expect(res[:efs_archive_gb_month]).to eq(0.015)
      expect(res.api_fetched_keys).to include('lambda_gb_second_x86', 'efs_standard_gb_month')
      expect(res.warnings).to be_empty
    end

    it 'falls back safely to static catalog with warnings when Pricing API fails' do
      failing_client = double('Aws::Pricing::Client')
      allow(failing_client).to receive(:get_products).and_raise(StandardError, 'AccessDeniedException')

      res = described_class.resolve(
        region: 'ap-northeast-1',
        pricing_source: 'api',
        pricing_client: failing_client
      )

      expect(res.source).to eq('static_catalog')
      expect(res[:efs_standard_gb_month]).to eq(0.36)
      expect(res.warnings.size).to eq(2)
      expect(res.warnings.first).to include('AccessDeniedException')
    end

    it 'rejects unsupported --pricing-source values' do
      expect do
        described_class.resolve(region: 'ap-northeast-1', pricing_source: 'invalid')
      end.to raise_error(ArgumentError, /--pricing-source/)
    end
  end

  describe 'Lambda, EFS, API Gateway, Alarms, and multi-stack cost estimation' do
    it 'calculates Lambda x86_64 vs arm64, ephemeral storage >512MB, and Provisioned Concurrency costs' do
      app = Veltrunode.application 'finops-demo' do
        aws region: 'ap-northeast-1'
        stage :prod
        runtime ruby: '3.3'

        function :api_x86 do
          handler 'api.handler'
          architecture :x86_64
          memory 1024
          ephemeral_storage 2048
          function_alias :live, provisioned_concurrency: 2
        end

        function :worker_arm do
          handler 'worker.handler'
          architecture :arm64
          memory 1024
        end
      end

      report = described_class.estimate(
        app,
        monthly_invocations: '10M',
        avg_duration_ms: 200
      )

      expect(report).to be_success
      expect(report.region).to eq('ap-northeast-1')
      expect(report.pricing_source).to eq('static_catalog')

      x86_res = report.resources.find { |r| r.resource_name == 'api_x86' }
      arm_res = report.resources.find { |r| r.resource_name == 'worker_arm' }

      # 10M requests ($2.00) + 2,000,000 GB-sec * $0.0000166667 ($33.3334)
      # + 1.5GB extra ephemeral * 0.2s * 10M * $0.0000000309 ($0.0927)
      # + 2 PC * 1GB * 730h * 3600s * $0.0000041667 ($21.9002)
      expect(x86_res.breakdown['requests_usd']).to be_within(0.01).of(2.0)
      expect(x86_res.breakdown['compute_usd']).to be_within(0.01).of(33.33)
      expect(x86_res.breakdown['ephemeral_storage_usd']).to be_within(0.01).of(0.09)
      expect(x86_res.breakdown['provisioned_concurrency_usd']).to be_within(0.02).of(21.90)
      expect(x86_res.details).to include('PC=2')

      # arm64 compute is ~20% cheaper than x86_64
      expect(arm_res.breakdown['compute_usd']).to be_within(0.01).of(26.67)
      expect(arm_res.monthly_cost_usd).to be < x86_res.monthly_cost_usd
      expect(report.recommendations.join("\n")).to include('Graviton (arm64)')
      expect(report.recommendations.join("\n")).to include('api_x86')
    end

    it 'applies AWS Lambda Always-Free Tier credit when include_free_tier is true' do
      app = Veltrunode.application 'free-tier-app' do
        aws region: 'us-east-1'
        runtime ruby: '3.3', architecture: :arm64

        function :ping do
          handler 'ping.handler'
          memory 256
        end
      end

      without_ft = described_class.estimate(app, monthly_invocations: '500K', avg_duration_ms: 100)
      with_ft = described_class.estimate(app, monthly_invocations: '500K', avg_duration_ms: 100,
                                              include_free_tier: true)

      expect(without_ft.total_monthly_usd).to be > 0.0
      expect(with_ft.include_free_tier).to be(true)
      expect(with_ft.free_tier_discount_usd).to be > 0.0
      expect(with_ft.total_monthly_usd).to eq(0.0)
      expect(with_ft.resources.map(&:resource_name)).to include('Always-Free Tier Credit')
    end

    it 'estimates EFS storage with lifecycle classes (Standard / IA / Archive) and Provisioned Throughput' do
      app = Veltrunode.application 'efs-cost-app' do
        aws region: 'ap-northeast-1'
        runtime ruby: '3.3', architecture: :arm64

        efs_mount :standard_only,
                  local_path: '/mnt/std',
                  arn: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-0123456789abcdef0'

        efs_mount :tiered_provisioned,
                  local_path: '/mnt/tiered',
                  arn: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-0123456789abcdef1',
                  transition_to_ia: 'AFTER_30_DAYS',
                  transition_to_archive: 'AFTER_90_DAYS',
                  throughput_mode: :provisioned,
                  provisioned_throughput_in_mibps: 10

        function :worker do
          handler 'worker.handler'
          memory 512
        end
      end

      report = described_class.estimate(app, monthly_invocations: '1M', avg_duration_ms: 100, efs_storage_gb: 100)
      std_res = report.resources.find { |r| r.resource_name == 'standard_only' }
      tiered_res = report.resources.find { |r| r.resource_name == 'tiered_provisioned' }

      # Tokyo Standard: 100 GB * $0.36 = $36.00
      expect(std_res.monthly_cost_usd).to be_within(0.01).of(36.0)

      # Tokyo Tiered (20% Std, 35% IA, 45% Archive):
      # Storage: 20*0.36 ($7.20) + 35*0.025 ($0.875) + 45*0.0125 ($0.5625) = $8.6375
      # Provisioned throughput: 10 MiB/s * $7.20 = $72.00 -> Total = $80.6375
      expect(tiered_res.breakdown['storage_usd']).to be_within(0.01).of(8.64)
      expect(tiered_res.breakdown['provisioned_throughput_usd']).to be_within(0.01).of(72.0)
      expect(tiered_res.monthly_cost_usd).to be_within(0.02).of(80.64)
      expect(report.recommendations.join("\n")).to include('standard_only')
      expect(report.recommendations.join("\n")).not_to include('tiered_provisioned')
    end

    it 'aggregates HTTP API, CloudWatch Alarms, EventBridge Scheduler, and multi-stack resources' do
      app = Veltrunode.application 'platform' do
        aws region: 'ap-northeast-1'
        stage :prod
        runtime ruby: '3.3', architecture: :arm64

        http_api :public_api do
          get '/items', to: :list_items
        end

        stack :storage do
          efs_mount :shared,
                    local_path: '/mnt/shared',
                    arn: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-0123456789abcdef2',
                    alarms: true
        end

        stack :app, depends_on: :storage do
          function :list_items do
            handler 'items.handler'
            memory 512
            alarms errors: 1
          end

          schedule :nightly_cleanup do
            target :list_items
            cron '0 3 * * ? *'
          end
        end
      end

      report = described_class.estimate(app, monthly_invocations: '2M', avg_duration_ms: 100, efs_storage_gb: 20)
      services = report.service_totals.keys

      expect(services).to include(
        'AWS Lambda',
        'Amazon EFS',
        'Amazon CloudWatch',
        'Amazon API Gateway',
        'Amazon EventBridge Scheduler'
      )
      alarm_res = report.resources.find { |r| r.service == 'Amazon CloudWatch' }
      expect(alarm_res.breakdown['total_alarms']).to eq(3) # 1 Lambda alarm + 2 EFS alarms
      expect(alarm_res.monthly_cost_usd).to be_within(0.001).of(0.30)

      api_res = report.resources.find { |r| r.service == 'Amazon API Gateway' }
      # 2M * $1.29 / 1M (Tokyo HTTP API) = $2.58
      expect(api_res.monthly_cost_usd).to be_within(0.01).of(2.58)
    end

    it 'loads per-resource usage overrides from a YAML usage file' do
      app = Veltrunode.application 'usage-override-app' do
        aws region: 'ap-northeast-1'
        runtime ruby: '3.3', architecture: :arm64

        efs_mount :assets,
                  local_path: '/mnt/assets',
                  arn: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-0123456789abcdef3'

        function :heavy do
          handler 'heavy.handler'
          memory 1024
        end

        function :light do
          handler 'light.handler'
          memory 256
        end
      end

      Dir.mktmpdir do |dir|
        usage_path = File.join(dir, 'usage.yml')
        usage_data = {
          'functions' => {
            'heavy' => { 'monthly_invocations' => '20M', 'avg_duration_ms' => 500 },
            'light' => { 'monthly_invocations' => '100K', 'avg_duration_ms' => 50 }
          },
          'efs' => {
            'assets' => { 'storage_gb' => 500, 'ia_ratio' => 0.8, 'archive_ratio' => 0.0 }
          }
        }
        File.write(usage_path, YAML.dump(usage_data))

        report = described_class.estimate(app, usage_file: usage_path)
        heavy = report.resources.find { |r| r.resource_name == 'heavy' }
        light = report.resources.find { |r| r.resource_name == 'light' }
        efs = report.resources.find { |r| r.resource_name == 'assets' }

        expect(heavy.breakdown['monthly_invocations']).to eq(20_000_000)
        expect(heavy.breakdown['avg_duration_ms']).to eq(500.0)
        expect(light.breakdown['monthly_invocations']).to eq(100_000)
        expect(efs.breakdown['standard_gb']).to eq(100.0)
        expect(efs.breakdown['ia_gb']).to eq(400.0)
        # 100 * 0.36 ($36) + 400 * 0.025 ($10) = $46.00
        expect(efs.monthly_cost_usd).to be_within(0.01).of(46.0)
      end
    end
  end

  describe 'baseline cost diff and PR Markdown report generation' do
    let(:base_dsl) do
      <<~RUBY
        Veltrunode.application 'billing-api' do
          aws region: 'ap-northeast-1'
          stage :prod
          runtime ruby: '3.3', architecture: :x86_64

          function :api do
            handler 'api.handler'
            memory 512
          end

          function :legacy_batch do
            handler 'legacy.handler'
            memory 512
          end
        end
      RUBY
    end

    let(:proposed_dsl) do
      <<~RUBY
        Veltrunode.application 'billing-api' do
          aws region: 'ap-northeast-1'
          stage :prod
          runtime ruby: '3.3', architecture: :arm64

          function :api do
            handler 'api.handler'
            memory 1024
          end

          function :search do
            handler 'search.handler'
            memory 512
          end
        end
      RUBY
    end

    it 'computes added, removed, and changed resource diffs against a baseline Veltrunodefile and JSON snapshot' do
      Dir.mktmpdir do |dir|
        base_vf = File.join(dir, 'Veltrunodefile.base')
        File.write(base_vf, base_dsl)

        base_app = Veltrunode.parse(base_dsl, 'Veltrunodefile.base')
        proposed_app = Veltrunode.parse(proposed_dsl, 'Veltrunodefile')

        # 1. Compare directly against baseline Veltrunodefile
        diff_report = described_class.estimate(
          proposed_app,
          monthly_invocations: '10M',
          avg_duration_ms: 200,
          baseline: base_vf
        )

        expect(diff_report).to be_diff
        status_map = diff_report.resource_diffs.to_h { |d| [d.resource_name, d.status] }
        expect(status_map).to eq(
          'api' => :changed,
          'legacy_batch' => :removed,
          'search' => :added
        )

        # 2. Compare against saved JSON snapshot and render PR Markdown report
        base_report = described_class.estimate(base_app, monthly_invocations: '10M', avg_duration_ms: 200)
        snapshot_path = File.join(dir, 'baseline.json')
        File.write(snapshot_path, JSON.pretty_generate(base_report.to_h))

        snap_diff = described_class.estimate(
          proposed_app,
          monthly_invocations: '10M',
          avg_duration_ms: 200,
          baseline: snapshot_path
        )

        expected_delta = (snap_diff.total_monthly_usd - base_report.total_monthly_usd).round(2)
        expect(snap_diff.baseline_monthly_usd).to eq(base_report.total_monthly_usd)
        expect(snap_diff.delta_monthly_usd).to eq(expected_delta)

        md = Veltrunode::AWS::CostMarkdownReporter.render(snap_diff)
        expect(md).to include('<!-- veltrunode-cost-estimate -->')
        expect(md).to include('### Cost Diff by Resource')
        expect(md).to include('`+ Added`')
        expect(md).to include('`- Removed`')
        expect(md).to include('`~ Changed`')
        expect(md).to include('`search`')
        expect(md).to include('`legacy_batch`')
        expect(md).to include('<details>')

        out_md = File.join(dir, 'reports', 'pr-cost.md')
        Veltrunode::AWS::CostMarkdownReporter.write(snap_diff, out_md)
        expect(File.read(out_md)).to eq(md)
      end
    end

    it 'loads baseline from git --base-ref and warns gracefully when git show fails' do
      proposed_app = Veltrunode.parse(proposed_dsl, 'Veltrunodefile')

      ok_status = double('Process::Status', success?: true)
      allow(Open3).to receive(:capture3)
        .with('git', 'show', 'origin/main:Veltrunodefile')
        .and_return([base_dsl, '', ok_status])

      git_diff = described_class.estimate(
        proposed_app,
        monthly_invocations: '5M',
        avg_duration_ms: 150,
        base_ref: 'origin/main'
      )

      expect(git_diff).to be_diff
      expect(git_diff.baseline_label).to eq('origin/main:Veltrunodefile')
      expect(git_diff.diagnostics).to be_empty

      fail_status = double('Process::Status', success?: false)
      allow(Open3).to receive(:capture3)
        .with('git', 'show', 'nonexistent:Veltrunodefile')
        .and_return(['', 'fatal: invalid object name', fail_status])

      fallback_report = described_class.estimate(
        proposed_app,
        monthly_invocations: '5M',
        avg_duration_ms: 150,
        base_ref: 'nonexistent'
      )

      expect(fallback_report).not_to be_diff
      expect(fallback_report.diagnostics.size).to eq(1)
      diag = fallback_report.diagnostics.first
      expect(diag.code).to eq('VLT-AWS-COST-BASELINE')
      expect(Veltrunode::Diagnostics::ErrorCodeRegistry.valid?(diag.code)).to be(true)
      expect(Veltrunode::Diagnostics::ErrorCodeRegistry.valid?('VLT-AWS-COST-PRICING')).to be(true)
    end
  end

  describe 'CLI integration (veltrunode cost estimate)' do
    let(:vf_path) { File.expand_path('../../fixtures/golden/with_efs/Veltrunodefile', __dir__) }

    it 'prints terminal cost report and writes PR Markdown / JSON files with --output' do
      Dir.mktmpdir do |dir|
        md_out = File.join(dir, 'cost-diff.md')
        json_out = File.join(dir, 'baseline.json')

        # 1. Export baseline JSON snapshot
        code1, _out1, err1 = capture_cli([
                                           'cost', 'estimate',
                                           '--file', vf_path,
                                           '--monthly-invocations', '2M',
                                           '--avg-duration-ms', '100',
                                           '--efs-gb', '50',
                                           '--output', json_out
                                         ])
        expect(code1).to eq(0)
        expect(err1).to be_empty
        expect(File.file?(json_out)).to be(true)
        baseline_json = JSON.parse(File.read(json_out))
        expect(baseline_json['total_monthly_usd']).to be > 0.0

        # 2. Run cost estimate with higher traffic + baseline diff + Markdown file export
        code2, out2, err2 = capture_cli([
                                          'cost', 'estimate',
                                          '--file', vf_path,
                                          '--monthly-invocations', '10M',
                                          '--avg-duration-ms', '200',
                                          '--efs-gb', '100',
                                          '--baseline', json_out,
                                          '--output', md_out
                                        ])
        expect(code2).to eq(0)
        expect(err2).to be_empty
        expect(out2).to include('Veltrunode FinOps Monthly Cost Estimate')
        expect(out2).to include('Baseline Diff:')
        expect(out2).to include('1. Cost Diff by Resource:')
        expect(out2).to include("Cost report written to: #{md_out}")

        md_body = File.read(md_out)
        expect(md_body).to include('<!-- veltrunode-cost-estimate -->')
        expect(md_body).to include('Cost Impact:')
        expect(md_body).to include('increased by +$')
      end
    end

    it 'outputs raw PR Markdown with --markdown and common JSON schema with --format json' do
      code_md, out_md, err_md = capture_cli([
                                              'cost', 'estimate',
                                              '--file', vf_path,
                                              '--monthly-invocations', '5M',
                                              '--avg-duration-ms', '150',
                                              '--efs-gb', '25',
                                              '--markdown'
                                            ])
      expect(code_md).to eq(0)
      expect(err_md).to be_empty
      expect(out_md).to start_with('<!-- veltrunode-cost-estimate -->')
      expect(out_md).to include('### Estimated Cost by Resource')

      code_json, out_json, err_json = capture_cli([
                                                    'cost', 'estimate',
                                                    '--file', vf_path,
                                                    '--monthly-invocations', '5M',
                                                    '--efs-gb', '25',
                                                    '--format', 'json'
                                                  ])
      expect(code_json).to eq(0)
      expect(err_json).to be_empty
      parsed = JSON.parse(out_json)
      expect(parsed['status']).to eq('success')
      expect(parsed['command']).to eq('cost estimate')
      expect(parsed.dig('data', 'total_monthly_usd')).to be > 0.0
      expect(parsed.dig('data', 'markdown')).to include('<!-- veltrunode-cost-estimate -->')
    end

    it 'returns exit code 2 on invalid options and registers cost estimate in --help' do
      code_err, _out_err, err_msg = capture_cli([
                                                  'cost', 'estimate',
                                                  '--file', vf_path,
                                                  '--pricing-source', 'unknown'
                                                ])
      expect(code_err).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
      expect(err_msg).to include('--pricing-source')

      code_help, out_help, = capture_cli(['--help'])
      expect(code_help).to eq(0)
      expect(out_help).to include('cost estimate')
      expect(out_help).to include('--baseline')
      expect(out_help).to include('--markdown')
    end
  end
end
