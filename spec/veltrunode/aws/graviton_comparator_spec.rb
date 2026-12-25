# frozen_string_literal: true

require 'base64'
require 'json'
require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'veltrunode/dsl'
require 'veltrunode/cli'
require 'veltrunode/aws/graviton_comparator'
require 'veltrunode/diagnostics/error_code_registry'

RSpec.describe Veltrunode::AWS::GravitonComparator do
  def encode_report_log(duration_ms:, billed_ms:, memory_size: 512, max_mem_used: 96, init_ms: nil)
    parts = [
      'REPORT RequestId: 12345678-1234-1234-1234-1234567890ab',
      "Duration: #{duration_ms} ms",
      "Billed Duration: #{billed_ms} ms",
      "Memory Size: #{memory_size} MB",
      "Max Memory Used: #{max_mem_used} MB"
    ]
    parts << "Init Duration: #{init_ms} ms" if init_ms
    Base64.strict_encode64("#{parts.join("\t")}\n")
  end

  describe 'pricing & per-millisecond cost calculations' do
    it 'computes exact per-millisecond compute costs (~20% cheaper on arm64) and regional multipliers' do
      x86_ms = described_class.compute_cost_per_ms(memory_mb: 1024, architecture: 'x86_64', region: 'ap-northeast-1')
      arm_ms = described_class.compute_cost_per_ms(memory_mb: 1024, architecture: 'arm64', region: 'ap-northeast-1')

      expect(x86_ms).to be_within(1e-13).of(0.0000000166667)
      expect(arm_ms).to be_within(1e-13).of(0.0000000133334)
      savings_pct = ((x86_ms - arm_ms) / x86_ms) * 100.0
      expect(savings_pct).to be_within(0.05).of(20.0)

      # 512 MB is exactly half of 1024 MB compute rate
      x86_half_gb = described_class.compute_cost_per_ms(memory_mb: 512, architecture: 'x86_64',
                                                        region: 'ap-northeast-1')
      expect(x86_half_gb).to be_within(1e-13).of(x86_ms / 2.0)

      # South America region multiplier (1.18x)
      sa_x86 = described_class.compute_cost_per_ms(memory_mb: 1024, architecture: 'x86_64', region: 'sa-east-1')
      expect(sa_x86).to be_within(1e-12).of(x86_ms * 1.18)
    end

    it 'parses monthly invocation counts including K/M/B shorthand and validates invalid values' do
      expect(described_class.parse_monthly_invocations(500_000)).to eq(500_000)
      expect(described_class.parse_monthly_invocations('500K')).to eq(500_000)
      expect(described_class.parse_monthly_invocations('10M')).to eq(10_000_000)
      expect(described_class.parse_monthly_invocations('1.5B')).to eq(1_500_000_000)
      expect(described_class.parse_monthly_invocations('2,500,000')).to eq(2_500_000)

      expect { described_class.parse_monthly_invocations('0') }.to raise_error(ArgumentError, /positive/)
      expect { described_class.parse_monthly_invocations('-5M') }.to raise_error(ArgumentError, /--monthly-invocations/)
      expect { described_class.parse_monthly_invocations('abc') }.to raise_error(ArgumentError, /--monthly-invocations/)
    end
  end

  describe 'AWS Lambda dual-architecture benchmark execution' do
    let(:app) do
      Veltrunode.application 'shop-api' do
        aws region: 'ap-northeast-1'
        stage :prod
        runtime ruby: '3.3', architecture: :x86_64

        function :checkout do
          handler 'checkout.handler'
          memory 512
          timeout 30
        end
      end
    end

    let(:mock_lambda) { double('Aws::Lambda::Client') }
    let(:mock_cw) { double('Aws::CloudWatch::Client') }
    let(:created_functions) { [] }
    let(:deleted_functions) { [] }
    let(:invoke_counts) { Hash.new(0) }

    before do
      get_fn_resp = double(
        'GetFunctionResponse',
        configuration: double(
          'FunctionConfiguration',
          runtime: 'ruby3.3',
          handler: 'checkout.handler',
          role: 'arn:aws:iam::123456789012:role/shop-checkout-role',
          memory_size: 512,
          timeout: 30,
          environment: double('Env', variables: { 'STAGE' => 'prod' }),
          vpc_config: nil,
          file_system_configs: nil,
          layers: [double('Layer', arn: 'arn:aws:lambda:ap-northeast-1:123456789012:layer:gems:1')]
        ),
        code: double(
          'FunctionCodeLocation',
          s3_bucket: nil,
          s3_key: nil,
          zip_file: nil,
          location: 'https://awslambda-ap-northeast-1-tasks.s3.amazonaws.com/pkg.zip'
        )
      )

      allow(mock_lambda).to receive(:get_function)
        .with(function_name: 'shop-api-prod-checkout')
        .and_return(get_fn_resp)

      allow(mock_lambda).to receive(:create_function) do |params|
        created_functions << params
        double('CreateFnResp', function_name: params[:function_name])
      end

      allow(mock_lambda).to receive(:get_function_configuration) do |_params|
        double('CfgResp', state: 'Active', last_update_status: 'Successful')
      end

      allow(mock_lambda).to receive(:invoke) do |params|
        fn = params[:function_name]
        idx = (invoke_counts[fn] += 1)
        is_arm = fn.include?('-arm64-')
        # 1st invoke is warmup (with Init Duration); subsequent are steady-state warm invocations
        log = if is_arm
                encode_report_log(
                  duration_ms: idx == 1 ? 190.0 : 120.0,
                  billed_ms: idx == 1 ? 190 : 120,
                  memory_size: 512,
                  max_mem_used: 88,
                  init_ms: idx == 1 ? 210.5 : nil
                )
              else
                encode_report_log(
                  duration_ms: idx == 1 ? 230.0 : 150.0,
                  billed_ms: idx == 1 ? 230 : 150,
                  memory_size: 512,
                  max_mem_used: 96,
                  init_ms: idx == 1 ? 265.0 : nil
                )
              end
        double('InvokeResp', function_error: nil, log_result: log)
      end

      allow(mock_lambda).to receive(:delete_function) do |params|
        deleted_functions << params[:function_name]
        true
      end

      allow(mock_cw).to receive(:get_metric_statistics).and_return(
        double(
          'MetricStatsResp',
          datapoints: [
            double('DP1', sum: 12_000_000.0),
            double('DP2', sum: 8_000_000.0)
          ]
        )
      )
    end

    it 'deploys identical code to x86_64 and arm64, benchmarks both, calculates annual savings, and cleans up' do
      zip_payload = 'PK-IDENTICAL-TEST-ZIP-CONTENT'
      report = described_class.compare(
        app,
        function_name: 'checkout',
        iterations: 5,
        warmup_iterations: 1,
        parallel: false,
        lambda_client: mock_lambda,
        cloudwatch_client: mock_cw,
        code_downloader: ->(_url) { zip_payload }
      )

      expect(report.success?).to be(true)
      expect(report.cleaned_up).to be(true)

      # Identical code deployed to BOTH x86_64 and arm64
      expect(created_functions.size).to eq(2)
      expect(created_functions.map { |p| p[:architectures] }).to contain_exactly(['x86_64'], ['arm64'])
      expect(created_functions.map { |p| p[:code] }.uniq).to eq([{ zip_file: zip_payload }])
      expect(created_functions.map { |p| p[:memory_size] }.uniq).to eq([512])
      expect(created_functions.map { |p| p[:environment] }.uniq).to eq([{ variables: { 'STAGE' => 'prod' } }])

      # Both temporary functions were deleted after benchmark
      expect(deleted_functions).to match_array(created_functions.map { |p| p[:function_name] })

      # Warmup excluded from steady-state avg, Cold Start captured separately
      expect(report.x86_64.avg_duration_ms).to eq(150.0)
      expect(report.x86_64.cold_start_ms).to eq(265.0)
      expect(report.x86_64.max_memory_used_mb).to eq(96)
      expect(report.arm64.avg_duration_ms).to eq(120.0)
      expect(report.arm64.cold_start_ms).to eq(210.5)
      expect(report.arm64.max_memory_used_mb).to eq(88)

      # Speedup & Memory delta
      expect(report.speedup_pct).to eq(20.0)
      expect(report.memory_diff_mb).to eq(-8)

      # Per-ms compute cost and total cost savings
      expect(report.compute_rate_savings_pct).to be_within(0.05).of(20.0)
      expect(report.cost_savings_pct).to be > 30.0 # faster + 20% lower compute rate

      # CloudWatch 30-day invocations (20,000,000/month) auto-estimated
      expect(report.monthly_invocations).to eq(20_000_000)
      expect(report.invocations_source).to eq('cloudwatch')
      expect(report.monthly_savings_usd).to be > 0
      expect(report.annual_savings_usd).to be_within(0.05).of(report.monthly_savings_usd * 12.0)

      # Volume projections include configured 20M + standard 1M/10M/100M tiers
      expect(report.volume_projections.size).to eq(4)
      expect(report.volume_projections.first.monthly_invocations).to eq(20_000_000)

      # Recommendation and layer compatibility warning
      expect(report.migrate_recommended?).to be(true)
      expect(report.recommendation).to eq('migrate_to_arm64')
      expect(report.dsl_snippet).to include('architecture :arm64')

      layer_warn = report.diagnostics.find { |d| d.code == 'VLT-AWS-GRAVITON-LAYER' }
      expect(layer_warn).not_to be_nil
      expect(Veltrunode::Diagnostics::ErrorCodeRegistry.valid?(layer_warn.code)).to be(true)
      expect(layer_warn.severity).to eq(:warning)

      # ASCII comparison graphs rendered cleanly
      graphs = report.render_comparison_graphs
      expect(graphs).to include('Avg Execution Duration (ms)')
      expect(graphs).to include('Compute Rate per 1M ms')
      expect(graphs).to include('Total Cost per 1M Invocations')
      expect(graphs).to include('Max Memory Used')
      expect(graphs).to include('Estimated Annual Cost')
      expect(graphs).to include('x86_64')
      expect(graphs).to include('arm64 (Graviton)')
      expect(graphs).to include('Est. Annual Savings:')
    end

    it 'still deletes temporary functions in ensure and emits VLT-AWS-GRAVITON-CLEANUP if cleanup fails' do
      allow(mock_lambda).to receive(:delete_function).and_raise(StandardError, 'AccessDenied')

      report = described_class.compare(
        app,
        function_name: 'checkout',
        iterations: 2,
        warmup_iterations: 0,
        monthly_invocations: '10M',
        lambda_client: mock_lambda,
        code_downloader: ->(_url) { 'ZIP' }
      )

      expect(report.success?).to be(true)
      expect(report.cleaned_up).to be(false)
      cleanup_diags = report.diagnostics.select { |d| d.code == 'VLT-AWS-GRAVITON-CLEANUP' }
      expect(cleanup_diags.size).to eq(2)
      expect(cleanup_diags.all? { |d| d.severity == :warning }).to be(true)
    end

    it 'returns VLT-AWS-GRAVITON-002 error when all arm64 invocations fail' do
      allow(mock_lambda).to receive(:invoke) do |params|
        if params[:function_name].include?('-arm64-')
          double('InvokeResp', function_error: 'Unhandled', log_result: nil)
        else
          log = encode_report_log(duration_ms: 100.0, billed_ms: 100, memory_size: 512, max_mem_used: 80)
          double('InvokeResp', function_error: nil, log_result: log)
        end
      end

      report = described_class.compare(
        app,
        function_name: 'checkout',
        iterations: 3,
        warmup_iterations: 0,
        lambda_client: mock_lambda,
        code_downloader: ->(_url) { 'ZIP' }
      )

      expect(report.success?).to be(false)
      expect(report.recommendation).to eq('keep_x86_64')
      err = report.diagnostics.find { |d| d.code == 'VLT-AWS-GRAVITON-002' }
      expect(err).not_to be_nil
      expect(err.summary).to include('arm64')
      expect(deleted_functions.size).to eq(2)
    end
  end

  describe 'custom executor mode & recommendation logic' do
    it 'recommends keep_x86_64 when arm64 is significantly slower and costs more' do
      executor = lambda do |architecture:, **_kwargs|
        if architecture == 'x86_64'
          { duration_ms: 100.0, billed_duration_ms: 100, max_memory_used_mb: 128 }
        else
          # SIMD/x86-heavy workload running 60% slower on arm64 -> net higher cost
          { duration_ms: 160.0, billed_duration_ms: 160, max_memory_used_mb: 140 }
        end
      end

      report = described_class.compare(
        function_name: 'video_encoder',
        memory_mb: 1024,
        iterations: 4,
        warmup_iterations: 0,
        monthly_invocations: '5M',
        executor: executor
      )

      expect(report.success?).to be(true)
      expect(report.recommendation).to eq('keep_x86_64')
      expect(report.migrate_recommended?).to be(false)
      expect(report.annual_savings_usd).to be < 0
      expect(report.speedup_pct).to eq(-60.0)
    end

    it 'recommends neutral when total cost difference is marginal (e.g. request-fee dominated 1ms invocations)' do
      executor = lambda do |**_kwargs|
        { duration_ms: 1.0, billed_duration_ms: 1, max_memory_used_mb: 48 }
      end

      report = described_class.compare(
        function_name: 'ping',
        memory_mb: 128,
        iterations: 3,
        warmup_iterations: 0,
        monthly_invocations: '1M',
        executor: executor
      )

      expect(report.success?).to be(true)
      expect(report.recommendation).to eq('neutral')
      expect(report.cost_savings_pct).to be_between(0.0, 5.0)
    end
  end

  describe 'CLI integration (veltrunode bench arch / veltrunode graviton)' do
    let(:stdout) { StringIO.new }
    let(:stderr) { StringIO.new }

    let(:sample_report) do
      executor = lambda do |architecture:, warmup:, **_kwargs|
        if architecture == 'x86_64'
          { duration_ms: 150.0, billed_duration_ms: 150, max_memory_used_mb: 96,
            init_duration_ms: warmup ? 240.0 : nil }
        else
          { duration_ms: 125.0, billed_duration_ms: 125, max_memory_used_mb: 88,
            init_duration_ms: warmup ? 195.0 : nil }
        end
      end

      described_class.compare(
        function_name: 'api',
        memory_mb: 512,
        iterations: 5,
        warmup_iterations: 1,
        monthly_invocations: '10M',
        aws_region: 'ap-northeast-1',
        executor: executor
      )
    end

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

    it 'renders full comparison table, per-ms cost, ASCII bar graphs, and annual savings via `veltrunode bench arch`' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application "demo-app" do
            aws region: "ap-northeast-1"
            runtime ruby: "3.3"
            function :api do
              handler "api.handler"
              memory 512
            end
          end
        RUBY

        expect(described_class).to receive(:compare)
          .with(an_instance_of(Veltrunode::Model::Application),
                hash_including(
                  function_name: 'api',
                  memory_mb: '512',
                  monthly_invocations: '10M',
                  iterations: '5',
                  warmup_iterations: '1',
                  parallel: false
                ))
          .and_return(sample_report)

        code = run_cli([
                         'bench', 'arch', 'api',
                         '--file', vf,
                         '--memory', '512',
                         '--monthly-invocations', '10M',
                         '--num', '5',
                         '--warmup', '1',
                         '--no-parallel'
                       ])
        expect(code).to eq(0)

        out = stdout.string
        expect(out).to include('Veltrunode x86_64 vs Graviton (arm64) Cost & Performance Report (api)')
        expect(out).to include('1. Performance, Memory & Cost Comparison Table:')
        expect(out).to include('Compute Cost / ms ($)')
        expect(out).to include('Compute Cost / 1M ms ($)')
        expect(out).to include('Estimated Annual Cost ($)')
        expect(out).to include('2. Visual Comparison Graphs:')
        expect(out).to include('Avg Execution Duration (ms)')
        expect(out).to include('3. Estimated Annual Savings Projection by Monthly Volume:')
        expect(out).to include('10M / month')
        expect(out).to include('Recommendation: [MIGRATE TO ARM64 (Graviton)]')
        expect(out).to include('architecture :arm64')
      end
    end

    it 'supports `veltrunode graviton` alias and structured JSON output' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application "demo-app" do
            aws region: "ap-northeast-1"
            runtime ruby: "3.3"
            function :api do
              handler "api.handler"
            end
          end
        RUBY

        allow(described_class).to receive(:compare).and_return(sample_report)

        code = run_cli(['graviton', 'api', '--file', vf, '--format', 'json'])
        expect(code).to eq(0)

        parsed = JSON.parse(stdout.string)
        expect(parsed.keys).to contain_exactly('command', 'status', 'diagnostics', 'data')
        expect(parsed['command']).to eq('bench arch')
        expect(parsed['status']).to eq('success')
        x86_ms_cost = parsed['data']['x86_64']['compute_cost_per_ms_usd']
        arm_ms_cost = parsed['data']['arm64']['compute_cost_per_ms_usd']
        expect(x86_ms_cost).to be > 0
        expect(arm_ms_cost).to be < x86_ms_cost
        expect(parsed['data']['comparison']['annual_savings_usd']).to be > 0
        expect(parsed['data']['comparison_graphs']).to include('arm64 (Graviton)')
        expect(parsed['data']['recommendation']).to eq('migrate_to_arm64')
      end
    end

    it 'validates missing function name, invalid inputs, and exposes bench arch in help' do
      expect(run_cli(%w[bench arch])).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
      expect(stderr.string).to include('Function name is required')

      expect(run_cli(['--help'])).to eq(0)
      expect(stdout.string).to include('bench arch NAME')

      expect(run_cli(%w[--help --format json])).to eq(0)
      names = JSON.parse(stdout.string)['data']['commands'].map { |c| c['name'] }
      expect(names).to include('bench arch NAME')
    end
  end
end
