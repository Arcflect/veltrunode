# frozen_string_literal: true

require 'spec_helper'
require 'base64'
require 'json'
require 'tmpdir'
require 'stringio'
require 'veltrunode'

RSpec.describe Veltrunode::AWS::PowerTuner do
  def build_report_log(duration_ms:, billed_ms:, memory_mb:, max_used_mb:)
    raw = "START RequestId: req-1\n" \
          "END RequestId: req-1\n" \
          "REPORT RequestId: req-1\tDuration: #{duration_ms} ms\t" \
          "Billed Duration: #{billed_ms} ms\tMemory Size: #{memory_mb} MB\t" \
          "Max Memory Used: #{max_used_mb} MB\n"
    Base64.strict_encode64(raw)
  end

  let(:sample_app) do
    Veltrunode.parse(<<~RUBY)
      Veltrunode.application 'invoice-engine' do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :prod

        function :worker do
          handler 'functions/worker.handler'
          runtime 'ruby3.3'
          memory 128
          timeout 30
        end

        function :notifier do
          handler 'functions/notifier.handler'
          runtime 'ruby3.3'
          memory 256
        end
      end
    RUBY
  end

  describe '.select_optimal' do
    let(:benchmarks) do
      [
        # 128MB: slow and expensive due to long runtime
        described_class::MemoryBenchmark.new(
          memory_mb: 128, iterations: 5, avg_duration_ms: 2000.0,
          avg_billed_duration_ms: 2000.0, cost_per_invocation_usd: 0.0000043667,
          cost_per_1m_usd: 4.3667, error_count: 0
        ),
        # 512MB: lowest cost sweet spot
        described_class::MemoryBenchmark.new(
          memory_mb: 512, iterations: 5, avg_duration_ms: 420.0,
          avg_billed_duration_ms: 420.0, cost_per_invocation_usd: 0.0000037000,
          cost_per_1m_usd: 3.7000, error_count: 0
        ),
        # 1024MB: balanced trade-off (fast and low cost)
        described_class::MemoryBenchmark.new(
          memory_mb: 1024, iterations: 5, avg_duration_ms: 220.0,
          avg_billed_duration_ms: 220.0, cost_per_invocation_usd: 0.0000038667,
          cost_per_1m_usd: 3.8667, error_count: 0
        ),
        # 3008MB: fastest but expensive
        described_class::MemoryBenchmark.new(
          memory_mb: 3008, iterations: 5, avg_duration_ms: 170.0,
          avg_billed_duration_ms: 170.0, cost_per_invocation_usd: 0.0000085200,
          cost_per_1m_usd: 8.5200, error_count: 0
        )
      ]
    end

    it 'picks cheapest memory under cost strategy' do
      res = described_class.select_optimal(benchmarks, strategy: 'cost')
      expect(res[:recommended]).to eq(512)
      expect(res[:best_cost]).to eq(512)
      expect(res[:best_speed]).to eq(3008)
    end

    it 'picks fastest memory under speed strategy' do
      res = described_class.select_optimal(benchmarks, strategy: 'speed')
      expect(res[:recommended]).to eq(3008)
    end

    it 'picks optimal cost/speed trade-off under balanced strategy' do
      res = described_class.select_optimal(benchmarks, strategy: 'balanced', balanced_weight: 0.5)
      expect(res[:recommended]).to eq(1024)
      expect(res[:best_cost]).to eq(512)
      expect(res[:best_speed]).to eq(3008)
    end

    it 'ignores memory configurations where all invocations failed' do
      with_oom = [
        described_class::MemoryBenchmark.new(
          memory_mb: 128, iterations: 5, avg_duration_ms: 0.0,
          avg_billed_duration_ms: 0.0, cost_per_invocation_usd: 0.0,
          cost_per_1m_usd: 0.0, error_count: 5
        )
      ] + benchmarks[1..]

      res = described_class.select_optimal(with_oom, strategy: 'cost')
      expect(res[:recommended]).to eq(512)
    end
  end

  describe '#run in native parallel benchmark mode' do
    it 'benchmarks multiple memory configurations in parallel, calculates optimal trade-off, and cleans up' do
      mutex = Mutex.new
      current_mem = 128
      version_seq = 0
      version_to_mem = {}
      invoked_thread_ids = []
      deleted_versions = []
      updated_memories = []

      # Realistic CPU-bound scaling profile: 128MB slow -> 1024MB sweet spot -> 2048MB diminishing returns
      profile = {
        128 => { dur: 1600.0, billed: 1600, max_mem: 118 },
        512 => { dur: 410.0, billed: 410, max_mem: 124 },
        1024 => { dur: 205.0, billed: 205, max_mem: 128 },
        2048 => { dur: 185.0, billed: 185, max_mem: 132 }
      }

      fake_lambda = Object.new
      fake_lambda.define_singleton_method(:get_function_configuration) do |function_name:|
        Struct.new(:function_name, :memory_size, :architectures, :last_update_status, :function_arn)
              .new(function_name, current_mem, ['arm64'], 'Successful',
                   "arn:aws:lambda:ap-northeast-1:123456789012:function:#{function_name}")
      end
      fake_lambda.define_singleton_method(:update_function_configuration) do |function_name:, memory_size:|
        mutex.synchronize do
          current_mem = memory_size
          updated_memories << memory_size
        end
        Struct.new(:function_name, :memory_size).new(function_name, memory_size)
      end
      fake_lambda.define_singleton_method(:publish_version) do |function_name:, description:|
        _ = [function_name, description]
        ver = mutex.synchronize do
          version_seq += 1
          version_to_mem[version_seq.to_s] = current_mem
          version_seq.to_s
        end
        Struct.new(:version).new(ver)
      end
      fake_lambda.define_singleton_method(:invoke) do |function_name:, qualifier:, **_opts|
        _ = function_name
        mem = mutex.synchronize do
          invoked_thread_ids << Thread.current.object_id
          version_to_mem[qualifier]
        end
        sleep(0.01) # allow concurrent threads to overlap
        p_data = profile.fetch(mem)
        log = Base64.strict_encode64(
          "REPORT RequestId: r1\tDuration: #{p_data[:dur]} ms\t" \
          "Billed Duration: #{p_data[:billed]} ms\tMemory Size: #{mem} MB\t" \
          "Max Memory Used: #{p_data[:max_mem]} MB\n"
        )
        Struct.new(:function_error, :log_result).new(nil, log)
      end
      fake_lambda.define_singleton_method(:delete_function) do |function_name:, qualifier:|
        _ = function_name
        mutex.synchronize { deleted_versions << qualifier }
        true
      end

      report = described_class.run(
        sample_app,
        function_name: 'worker',
        power_values: [128, 512, 1024, 2048],
        iterations: 3,
        strategy: 'balanced',
        balanced_weight: 0.5,
        parallel: true,
        lambda_client: fake_lambda
      )

      expect(report.success?).to be(true)
      expect(report.mode).to eq('native_parallel')
      expect(report.parallel).to be(true)
      expect(report.architecture).to eq('arm64')
      expect(report.current_memory_mb).to eq(128)
      expect(report.recommended_memory_mb).to eq(1024)
      expect(report.best_speed_memory_mb).to eq(2048)
      expect(report.benchmarks.map(&:memory_mb)).to eq([128, 512, 1024, 2048])
      expect(report.speed_improvement_pct).to be > 80.0
      expect(report.memory_changed?).to be(true)

      # Verified parallel multi-thread execution across memory configurations
      expect(invoked_thread_ids.uniq.size).to be >= 2

      # Original memory (128MB) restored and temporary versions cleaned up
      expect(updated_memories.last).to eq(128)
      expect(deleted_versions).to contain_exactly('1', '2', '3', '4')
    end
  end

  describe '#run in Step Functions (AWS Lambda Power Tuning) mode' do
    it 'triggers the Step Functions State Machine, polls until SUCCEEDED, and parses results' do
      started_input = nil
      poll_count = 0

      sfn_output = {
        'power' => 1024,
        'cost' => 0.0000038,
        'duration' => 210.5,
        'stateMachine' => {
          'visualization' => 'https://lambda-power-tuning.show/#gAAAAQACAAQ='
        },
        'results' => [
          { 'power' => 256, 'duration' => 880.0, 'cost' => 0.0000039 },
          { 'power' => 1024, 'duration' => 210.5, 'cost' => 0.0000038 },
          { 'power' => 2048, 'duration' => 195.0, 'cost' => 0.0000067 }
        ]
      }

      fake_sfn = Object.new
      fake_sfn.define_singleton_method(:start_execution) do |state_machine_arn:, name:, input:|
        started_input = { arn: state_machine_arn, name: name, input: JSON.parse(input) }
        Struct.new(:execution_arn).new("arn:aws:states:ap-northeast-1:123456789012:execution:tune:#{name}")
      end
      fake_sfn.define_singleton_method(:describe_execution) do |execution_arn:|
        _ = execution_arn
        poll_count += 1
        if poll_count == 1
          Struct.new(:status, :output).new('RUNNING', nil)
        else
          Struct.new(:status, :output).new('SUCCEEDED', JSON.generate(sfn_output))
        end
      end

      fake_lambda = Object.new
      fake_lambda.define_singleton_method(:get_function_configuration) do |function_name:|
        Struct.new(:function_arn).new("arn:aws:lambda:ap-northeast-1:123456789012:function:#{function_name}")
      end

      sfn_arn = 'arn:aws:states:ap-northeast-1:123456789012:stateMachine:powerTuningStateMachine'
      report = described_class.run(
        sample_app,
        function_name: 'worker',
        power_values: '256,1024,2048',
        iterations: 5,
        strategy: 'balanced',
        payload: { 'job' => 'invoice' },
        state_machine_arn: sfn_arn,
        lambda_client: fake_lambda,
        sfn_client: fake_sfn,
        poll_interval: 0.0
      )

      expect(report.success?).to be(true)
      expect(report.mode).to eq('step_functions')
      expect(report.recommended_memory_mb).to eq(1024)
      expect(report.visualization_url).to eq('https://lambda-power-tuning.show/#gAAAAQACAAQ=')
      expect(started_input[:arn]).to eq(sfn_arn)
      expect(started_input[:input]['powerValues']).to eq([256, 1024, 2048])
      expect(started_input[:input]['parallelInvocation']).to be(true)
      expect(started_input[:input]['payload']).to eq({ 'job' => 'invoice' })
      expect(poll_count).to eq(2)
    end
  end

  describe 'input validation' do
    it 'raises ArgumentError for out-of-range memory values, invalid strategy, or invalid weight' do
      expect { described_class.normalize_power_values([64, 256]) }
        .to raise_error(ArgumentError, /between 128 and 10240/)
      expect { described_class.normalize_power_values([20_000]) }
        .to raise_error(ArgumentError, /between 128 and 10240/)
      expect { described_class.normalize_strategy('quantum') }
        .to raise_error(ArgumentError, /Unsupported tuning strategy/)
      expect { described_class.normalize_balanced_weight(1.5) }
        .to raise_error(ArgumentError, /between 0.0 and 1.0/)
    end
  end

  describe Veltrunode::AWS::VeltrunodefileMemoryUpdater do
    it 'updates existing memory line inside a function block without altering other functions' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application 'invoice-engine' do
            aws region: 'ap-northeast-1', account: '123456789012'
            stage :prod

            function :worker do
              handler 'functions/worker.handler'
              runtime 'ruby3.3'
              memory 128 # initial default
              timeout 30
            end

            function :notifier do
              handler 'functions/notifier.handler'
              memory 256
            end
          end
        RUBY

        res = described_class.apply(file_path: vf, function_name: 'worker', new_memory_mb: 1024)
        expect(res.applied?).to be(true)
        expect(res.changed?).to be(true)
        expect(res.previous_memory_mb).to eq(128)
        expect(res.new_memory_mb).to eq(1024)
        expect(res.diff_lines).to include(
          '-8:     memory 128 # initial default',
          '+8:     memory 1024 # initial default'
        )

        reloaded = Veltrunode.load_file(vf)
        expect(reloaded.functions['worker'].memory).to eq(1024)
        expect(reloaded.functions['notifier'].memory).to eq(256)
      end
    end

    it 'inserts memory directive into a function block that did not specify memory yet' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application 'invoice-engine' do
            aws region: 'ap-northeast-1', account: '123456789012'
            stage :dev

            function :worker do
              handler 'functions/worker.handler'
              runtime 'ruby3.3'
            end
          end
        RUBY

        res = described_class.apply(file_path: vf, function_name: 'worker', new_memory_mb: 512)
        expect(res.applied?).to be(true)
        expect(res.previous_memory_mb).to be_nil

        reloaded = Veltrunode.load_file(vf)
        expect(reloaded.functions['worker'].memory).to eq(512)
      end
    end

    it 'supports dry_run preview without modifying Veltrunodefile' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        original = <<~RUBY
          Veltrunode.application 'demo' do
            function :worker do
              handler 'worker.handler'
              memory 256
            end
          end
        RUBY
        File.write(vf, original)

        res = described_class.apply(file_path: vf, function_name: 'worker', new_memory_mb: 1024, dry_run: true)
        expect(res.applied?).to be(false)
        expect(res.changed?).to be(true)
        expect(res.dry_run).to be(true)
        expect(res.previous_memory_mb).to eq(256)
        expect(File.read(vf)).to eq(original)
      end
    end

    it 'expands a one-line function definition into a block with memory when applying' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application 'demo' do
            function :worker, runtime: 'ruby3.3'
          end
        RUBY

        res = described_class.apply(file_path: vf, function_name: 'worker', new_memory_mb: 512)
        expect(res.applied?).to be(true)
        expect(Veltrunode.load_file(vf).functions['worker'].memory).to eq(512)
      end
    end
  end

  describe 'CLI integration (veltrunode tune)' do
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

    let(:mock_report) do
      described_class::Report.new(
        function_name: 'worker',
        aws_function_name: 'invoice-engine-prod-worker',
        region: 'ap-northeast-1',
        architecture: 'arm64',
        strategy: 'balanced',
        balanced_weight: 0.5,
        mode: 'native_parallel',
        parallel: true,
        current_memory_mb: 128,
        recommended_memory_mb: 1024,
        best_cost_memory_mb: 512,
        best_speed_memory_mb: 2048,
        cost_savings_pct: 12.5,
        speed_improvement_pct: 85.0,
        cost_delta_per_1m_usd: -0.55,
        benchmarks: [
          described_class::MemoryBenchmark.new(
            memory_mb: 128, iterations: 5, avg_duration_ms: 1600.0, p95_duration_ms: 1700.0,
            max_memory_used_mb: 118, cost_per_invocation_usd: 0.0000044, cost_per_1m_usd: 4.4,
            error_count: 0, score: 0.65
          ),
          described_class::MemoryBenchmark.new(
            memory_mb: 1024, iterations: 5, avg_duration_ms: 240.0, p95_duration_ms: 260.0,
            max_memory_used_mb: 126, cost_per_invocation_usd: 0.00000385, cost_per_1m_usd: 3.85,
            error_count: 0, score: 0.12
          )
        ]
      )
    end

    it 'displays recommendation table and one-click --apply guidance, then applies to Veltrunodefile' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application 'invoice-engine' do
            aws region: 'ap-northeast-1', account: '123456789012'
            stage :prod

            function :worker do
              handler 'functions/worker.handler'
              runtime 'ruby3.3'
              memory 128
            end
          end
        RUBY

        allow(described_class).to receive(:run).and_return(mock_report)

        # 1. Recommendation report without --apply
        code = run_cli(['tune', 'worker', '--file', vf, '--power-values', '128,1024'])
        expect(code).to eq(0)
        expect(stdout.string).to include('Veltrunode AWS Lambda Power Tuning Report (worker)')
        expect(stdout.string).to include('Recommended:   1024 MB')
        expect(stdout.string).to include('RECOMMENDED')
        expect(stdout.string).to include('veltrunode tune worker --apply')

        # 2. One-click --apply updates Veltrunodefile in place
        code_apply = run_cli(['tune', 'worker', '--file', vf, '--apply'])
        expect(code_apply).to eq(0)
        expect(stdout.string).to include('Applied recommended memory (1024 MB)')
        expect(Veltrunode.load_file(vf).functions['worker'].memory).to eq(1024)

        # 3. JSON output format conforms to common schema with apply_result
        code_json = run_cli(['tune', 'worker', '--file', vf, '--apply', '--dry-run', '--format', 'json'])
        expect(code_json).to eq(0)
        parsed = JSON.parse(stdout.string)
        expect(parsed.keys).to contain_exactly('command', 'status', 'diagnostics', 'data')
        expect(parsed['command']).to eq('tune')
        expect(parsed['status']).to eq('success')
        expect(parsed['data']['recommended_memory_mb']).to eq(1024)
        expect(parsed['data']['apply_result']['new_memory_mb']).to eq(1024)
      end
    end

    it 'returns exit code 2 when function name is missing or invalid --payload JSON is given' do
      expect(run_cli(['tune'])).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
      expect(stderr.string).to include('Function name is required')

      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application 'demo' do
            function :worker, handler: 'worker.handler'
          end
        RUBY
        expect(run_cli(['tune', 'worker', '--file', vf, '--payload', '{invalid'])).to eq(2)
        expect(stderr.string).to include('Invalid JSON in --payload')
      end
    end

    it 'lists tune command in both text and json help output' do
      expect(run_cli(['--help'])).to eq(0)
      expect(stdout.string).to include('tune NAME')
      expect(stdout.string).to include('--apply')

      expect(run_cli(%w[--help --format json])).to eq(0)
      names = JSON.parse(stdout.string)['data']['commands'].map { |c| c['name'] }
      expect(names).to include('tune NAME')
    end
  end
end
