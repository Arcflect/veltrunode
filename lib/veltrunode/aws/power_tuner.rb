# frozen_string_literal: true

require 'base64'
require 'json'
require 'securerandom'
require_relative '../diagnostics/diagnostic'

module Veltrunode
  module AWS
    # AWS Lambda Power Tuning を CLI から実行（Step Functions 連携またはネイティブ Lambda API 並列ベンチマーク）し、
    # 複数メモリ設定での実行時間・コストを比較して最適トレードオフ点を自動算出するチューナー。
    class PowerTuner
      DEFAULT_POWER_VALUES = [128, 256, 512, 1024, 1536, 2048, 3008].freeze
      MIN_MEMORY_MB = 128
      MAX_MEMORY_MB = 10_240
      DEFAULT_ITERATIONS = 10
      DEFAULT_STRATEGY = 'balanced'
      DEFAULT_BALANCED_WEIGHT = 0.5
      SUPPORTED_STRATEGIES = %w[balanced cost speed].freeze

      # AWS Lambda 料金（USD / GB-second および USD / request）
      PRICE_PER_GB_SECOND_X86 = 0.0000166667
      PRICE_PER_GB_SECOND_ARM64 = 0.0000133334
      PRICE_PER_REQUEST = 0.0000002

      SFN_ENV_KEY = 'VELTRUNODE_POWER_TUNING_SFN_ARN'
      SFN_POLL_INTERVAL = 2.0
      SFN_MAX_POLLS = 180

      # 単一メモリ設定でのベンチマーク計測結果
      MemoryBenchmark = Struct.new(
        :memory_mb,
        :iterations,
        :avg_duration_ms,
        :min_duration_ms,
        :max_duration_ms,
        :p50_duration_ms,
        :p95_duration_ms,
        :avg_billed_duration_ms,
        :max_memory_used_mb,
        :cost_per_invocation_usd,
        :cost_per_1m_usd,
        :error_count,
        :score,
        keyword_init: true
      ) do
        def usable?
          iterations.to_i.positive? && error_count.to_i < iterations.to_i && avg_duration_ms.to_f.positive?
        end

        def to_h
          {
            'memory_mb' => memory_mb,
            'iterations' => iterations,
            'avg_duration_ms' => avg_duration_ms,
            'min_duration_ms' => min_duration_ms,
            'max_duration_ms' => max_duration_ms,
            'p50_duration_ms' => p50_duration_ms,
            'p95_duration_ms' => p95_duration_ms,
            'avg_billed_duration_ms' => avg_billed_duration_ms,
            'max_memory_used_mb' => max_memory_used_mb,
            'cost_per_invocation_usd' => cost_per_invocation_usd,
            'cost_per_1m_usd' => cost_per_1m_usd,
            'error_count' => error_count,
            'score' => score
          }
        end
      end

      # Power Tuning 総合レポート
      class Report
        attr_reader :function_name, :aws_function_name, :region, :architecture,
                    :strategy, :balanced_weight, :mode, :parallel,
                    :current_memory_mb, :recommended_memory_mb,
                    :best_cost_memory_mb, :best_speed_memory_mb,
                    :benchmarks, :visualization_url,
                    :execution_arn, :cost_savings_pct, :speed_improvement_pct,
                    :cost_delta_per_1m_usd, :diagnostics

        def initialize(
          function_name:,
          aws_function_name:,
          region:,
          architecture:,
          strategy:,
          balanced_weight:,
          mode:,
          parallel:,
          current_memory_mb:,
          recommended_memory_mb:,
          best_cost_memory_mb:,
          best_speed_memory_mb:,
          benchmarks:,
          visualization_url: nil,
          execution_arn: nil,
          cost_savings_pct: nil,
          speed_improvement_pct: nil,
          cost_delta_per_1m_usd: nil,
          diagnostics: []
        )
          @function_name = function_name.to_s.freeze
          @aws_function_name = aws_function_name.to_s.freeze
          @region = region.to_s.freeze
          @architecture = architecture.to_s.freeze
          @strategy = strategy.to_s.freeze
          @balanced_weight = balanced_weight.to_f
          @mode = mode.to_s.freeze
          @parallel = parallel ? true : false
          @current_memory_mb = current_memory_mb&.to_i
          @recommended_memory_mb = recommended_memory_mb&.to_i
          @best_cost_memory_mb = best_cost_memory_mb&.to_i
          @best_speed_memory_mb = best_speed_memory_mb&.to_i
          @benchmarks = Array(benchmarks).freeze
          @visualization_url = visualization_url&.to_s&.freeze
          @execution_arn = execution_arn&.to_s&.freeze
          @cost_savings_pct = cost_savings_pct
          @speed_improvement_pct = speed_improvement_pct
          @cost_delta_per_1m_usd = cost_delta_per_1m_usd
          @diagnostics = Array(diagnostics).freeze
          freeze
        end

        def success?
          @diagnostics.none? { |d| d.severity == :error } && !@recommended_memory_mb.nil?
        end

        def recommended_benchmark
          @benchmarks.find { |b| b.memory_mb == @recommended_memory_mb }
        end

        def current_benchmark
          @benchmarks.find { |b| b.memory_mb == @current_memory_mb }
        end

        def memory_changed?
          !@recommended_memory_mb.nil? && @recommended_memory_mb != @current_memory_mb
        end

        def to_h
          data = {
            'function_name' => @function_name,
            'aws_function_name' => @aws_function_name,
            'region' => @region,
            'architecture' => @architecture,
            'strategy' => @strategy,
            'balanced_weight' => @balanced_weight,
            'mode' => @mode,
            'parallel' => @parallel,
            'current_memory_mb' => @current_memory_mb,
            'recommended_memory_mb' => @recommended_memory_mb,
            'best_cost_memory_mb' => @best_cost_memory_mb,
            'best_speed_memory_mb' => @best_speed_memory_mb,
            'memory_changed' => memory_changed?,
            'cost_savings_pct' => @cost_savings_pct,
            'speed_improvement_pct' => @speed_improvement_pct,
            'cost_delta_per_1m_usd' => @cost_delta_per_1m_usd,
            'benchmarks' => @benchmarks.map(&:to_h)
          }
          data['visualization_url'] = @visualization_url if @visualization_url
          data['execution_arn'] = @execution_arn if @execution_arn
          data
        end
      end

      class << self
        def run(application = nil, function_name:, **)
          new(application, function_name: function_name, **).run
        end

        def normalize_power_values(values)
          raw = if values.nil? || (values.respond_to?(:empty?) && values.empty?)
                  DEFAULT_POWER_VALUES
                elsif values.is_a?(String)
                  values.split(',')
                else
                  Array(values).flat_map { |v| v.to_s.split(',') }
                end

          parsed = raw.map do |item|
            val = Integer(item.to_s.strip, 10)
            unless val.between?(MIN_MEMORY_MB, MAX_MEMORY_MB)
              raise ArgumentError,
                    "Invalid memory value #{val}MB. Must be between #{MIN_MEMORY_MB} and #{MAX_MEMORY_MB} MB."
            end
            val
          rescue ArgumentError => e
            raise e if e.message.include?('Invalid memory value')

            raise ArgumentError, "Invalid memory value '#{item}'. Expected integer megabytes (e.g. 128,256,512,1024)."
          end.uniq.sort

          raise ArgumentError, 'At least one memory value is required for power tuning.' if parsed.empty?

          parsed
        end

        def normalize_strategy(strategy)
          val = strategy.to_s.strip.downcase
          val = DEFAULT_STRATEGY if val.empty?
          return val if SUPPORTED_STRATEGIES.include?(val)

          raise ArgumentError,
                "Unsupported tuning strategy '#{strategy}'. Supported strategies: #{SUPPORTED_STRATEGIES.join(', ')}."
        end

        def normalize_balanced_weight(weight)
          val = Float(weight)
          unless val.between?(0.0, 1.0)
            raise ArgumentError, "Invalid --balanced-weight #{val}. Must be between 0.0 and 1.0."
          end

          val
        rescue TypeError, ArgumentError => e
          raise e if e.message.include?('Invalid --balanced-weight')

          raise ArgumentError, "Invalid --balanced-weight '#{weight}'. Expected float between 0.0 and 1.0."
        end

        def calculate_invocation_cost(memory_mb:, billed_duration_ms:, architecture: 'x86_64')
          gb = memory_mb.to_f / 1024.0
          seconds = [billed_duration_ms.to_f, 1.0].max / 1000.0
          rate = architecture.to_s.downcase == 'arm64' ? PRICE_PER_GB_SECOND_ARM64 : PRICE_PER_GB_SECOND_X86
          (gb * seconds * rate) + PRICE_PER_REQUEST
        end

        # 複数メモリ設定の計測結果から戦略に応じた最適メモリ値・最安/最速値を算出する
        def select_optimal(benchmarks, strategy: DEFAULT_STRATEGY, balanced_weight: DEFAULT_BALANCED_WEIGHT)
          usable = Array(benchmarks).select(&:usable?)
          return { recommended: nil, best_cost: nil, best_speed: nil, scored: benchmarks } if usable.empty?

          costs = usable.map(&:cost_per_invocation_usd)
          durations = usable.map(&:avg_duration_ms)
          min_cost, max_cost = costs.minmax
          min_dur, max_dur = durations.minmax
          cost_span = (max_cost - min_cost).zero? ? 1.0 : (max_cost - min_cost)
          dur_span = (max_dur - min_dur).zero? ? 1.0 : (max_dur - min_dur)

          scored = benchmarks.map do |b|
            if b.usable?
              norm_cost = (b.cost_per_invocation_usd - min_cost) / cost_span
              norm_dur = (b.avg_duration_ms - min_dur) / dur_span
              s = case strategy
                  when 'cost' then norm_cost
                  when 'speed' then norm_dur
                  else (balanced_weight * norm_cost) + ((1.0 - balanced_weight) * norm_dur)
                  end
              dup_b = b.dup
              dup_b.score = s.round(4)
              dup_b
            else
              b
            end
          end

          scored_usable = scored.select(&:usable?)
          best_cost = scored_usable.min_by { |b| [b.cost_per_invocation_usd, b.avg_duration_ms, b.memory_mb] }
          best_speed = scored_usable.min_by { |b| [b.avg_duration_ms, b.cost_per_invocation_usd, b.memory_mb] }
          recommended = scored_usable.min_by { |b| [b.score, b.cost_per_invocation_usd, b.memory_mb] }

          {
            recommended: recommended.memory_mb,
            best_cost: best_cost.memory_mb,
            best_speed: best_speed.memory_mb,
            scored: scored
          }
        end

        def parse_report_log(log_result_base64)
          return {} if log_result_base64.nil? || log_result_base64.to_s.empty?

          decoded = Base64.decode64(log_result_base64.to_s)
          report_line = decoded.lines.reverse.find { |line| line.include?('REPORT RequestId:') }
          return {} unless report_line

          info = {}
          if (m = report_line.match(/Duration:\s+([\d.]+)\s*ms/))
            info[:duration_ms] = m[1].to_f
          end
          if (m = report_line.match(/Billed Duration:\s+([\d.]+)\s*ms/))
            info[:billed_duration_ms] = m[1].to_f
          end
          if (m = report_line.match(/Max Memory Used:\s+(\d+)\s*MB/))
            info[:max_memory_used_mb] = m[1].to_i
          end
          info
        end
      end

      attr_reader :application, :function_name, :power_values, :iterations,
                  :strategy, :balanced_weight, :payload, :parallel,
                  :state_machine_arn

      def initialize(
        application = nil,
        function_name:,
        power_values: nil,
        iterations: DEFAULT_ITERATIONS,
        strategy: DEFAULT_STRATEGY,
        balanced_weight: DEFAULT_BALANCED_WEIGHT,
        payload: {},
        parallel: true,
        state_machine_arn: nil,
        aws_region: nil,
        stage: nil,
        lambda_client: nil,
        sfn_client: nil,
        poll_interval: SFN_POLL_INTERVAL,
        max_polls: SFN_MAX_POLLS
      )
        @application = application
        @function_name = function_name.to_s.strip
        raise ArgumentError, 'Function name is required for power tuning.' if @function_name.empty?

        @power_values = self.class.normalize_power_values(power_values)
        @iterations = normalize_iterations(iterations)
        @strategy = self.class.normalize_strategy(strategy)
        @balanced_weight = self.class.normalize_balanced_weight(balanced_weight)
        @payload = payload.nil? ? {} : payload
        @parallel = parallel ? true : false
        @state_machine_arn = resolve_state_machine_arn(state_machine_arn)
        @configured_region = aws_region
        @configured_stage = stage
        @lambda_client = lambda_client
        @sfn_client = sfn_client
        @poll_interval = poll_interval.to_f
        @max_polls = max_polls.to_i
      end

      def run
        if @state_machine_arn
          run_via_step_functions
        else
          run_via_native_lambda_benchmark
        end
      end

      def region
        @configured_region ||
          (@application.respond_to?(:region) && @application.region) ||
          ENV['AWS_REGION'] || ENV['AWS_DEFAULT_REGION'] || 'ap-northeast-1'
      end

      def architecture
        fn = target_function
        if fn.respond_to?(:architecture) && fn.architecture
          fn.architecture.to_s
        else
          'x86_64'
        end
      end

      def current_memory_mb
        fn = target_function
        return fn.memory.to_i if fn.respond_to?(:memory) && fn.memory

        128
      end

      def resolved_aws_function_name
        fn = target_function
        return fn.function_name.to_s if fn.respond_to?(:function_name) && fn.function_name && !fn.function_name.empty?

        app_name = @application.respond_to?(:name) ? @application.name : nil
        stage = @configured_stage || (@application.respond_to?(:stage) ? @application.stage : nil)
        return @function_name if app_name.nil? || app_name.to_s.empty?

        parts = [app_name.to_s, stage&.to_s, @function_name].compact.reject(&:empty?)
        parts.join('-')
      end

      private

      def target_function
        return nil unless @application.respond_to?(:functions)

        funcs = @application.functions
        if funcs.is_a?(Hash)
          funcs[@function_name] || funcs[@function_name.to_sym]
        else
          Array(funcs).find { |f| f.respond_to?(:logical_name) && f.logical_name.to_s == @function_name }
        end
      end

      def normalize_iterations(val)
        n = Integer(val)
        raise ArgumentError, "Invalid --num #{n}. Must be between 1 and 100." unless n.between?(1, 100)

        n
      rescue TypeError, ArgumentError => e
        raise e if e.message.include?('Invalid --num')

        raise ArgumentError, "Invalid --num '#{val}'. Expected integer between 1 and 100."
      end

      def resolve_state_machine_arn(explicit)
        val = explicit || ENV.fetch(SFN_ENV_KEY, nil)
        return nil if val.nil? || val.to_s.strip.empty?

        val.to_s.strip
      end

      # ------------------------------------------------------------------
      # Mode A: AWS Step Functions (Official AWS Lambda Power Tuning)
      # ------------------------------------------------------------------

      def run_via_step_functions
        sfn = resolve_sfn_client
        unless sfn
          return build_error_report(
            mode: 'step_functions',
            code: 'VLT-AWS-AUTH-001',
            summary: 'AWS SDK (aws-sdk-states) is not available or credentials could not be loaded.',
            suggested_action: 'Install aws-sdk-states and configure AWS credentials, or omit --state-machine ' \
                              'to run native Lambda parallel benchmarking.'
          )
        end

        lambda_arn = resolve_lambda_arn_for_sfn
        input = {
          'lambdaARN' => lambda_arn,
          'powerValues' => @power_values,
          'num' => @iterations,
          'payload' => @payload,
          'parallelInvocation' => @parallel,
          'strategy' => @strategy,
          'balancedWeight' => @balanced_weight
        }

        exec_name = "veltrunode-tune-#{SecureRandom.hex(6)}"
        started = sfn.start_execution(
          state_machine_arn: @state_machine_arn,
          name: exec_name,
          input: JSON.generate(input)
        )
        exec_arn = started.execution_arn

        desc = poll_step_function_execution(sfn, exec_arn)
        unless desc.status == 'SUCCEEDED'
          return build_error_report(
            mode: 'step_functions',
            code: 'VLT-AWS-TUNE-001',
            summary: "AWS Lambda Power Tuning execution ended with status '#{desc.status}'.",
            suggested_action: "Inspect Step Functions execution '#{exec_arn}' for error details.",
            execution_arn: exec_arn
          )
        end

        parse_sfn_output(desc.output, exec_arn)
      rescue StandardError => e
        build_error_report(
          mode: 'step_functions',
          code: 'VLT-AWS-TUNE-001',
          summary: "Power Tuning Step Functions execution failed: #{e.message}",
          suggested_action: 'Verify --state-machine ARN, IAM permissions ' \
                            '(states:StartExecution / DescribeExecution), and Lambda function ARN.'
        )
      end

      def poll_step_function_execution(sfn, exec_arn)
        desc = nil
        @max_polls.times do
          desc = sfn.describe_execution(execution_arn: exec_arn)
          return desc unless desc.status == 'RUNNING'

          sleep(@poll_interval) if @poll_interval.positive?
        end
        desc
      end

      def parse_sfn_output(raw_output, exec_arn)
        data = JSON.parse(raw_output.to_s)
        benchmarks = extract_sfn_benchmarks(data)
        selection = self.class.select_optimal(benchmarks, strategy: @strategy, balanced_weight: @balanced_weight)
        rec_mem = selection[:recommended] || data['power']&.to_i
        viz = data.dig('stateMachine', 'visualization') || data['visualization']

        build_final_report(
          mode: 'step_functions',
          benchmarks: selection[:scored],
          recommended_memory_mb: rec_mem,
          best_cost_memory_mb: selection[:best_cost] || rec_mem,
          best_speed_memory_mb: selection[:best_speed] || rec_mem,
          visualization_url: viz,
          execution_arn: exec_arn
        )
      end

      def extract_sfn_benchmarks(data)
        raw_results = data['results'] || data['stats']
        if raw_results.is_a?(Array) && !raw_results.empty?
          raw_results.map do |entry|
            mem = (entry['power'] || entry['value'] || entry['memory_mb']).to_i
            dur = (entry['duration'] || entry['averageDuration'] || entry['avg_duration_ms']).to_f.round(2)
            cost = if entry['cost'] || entry['averagePrice']
                     (entry['cost'] || entry['averagePrice']).to_f
                   else
                     self.class.calculate_invocation_cost(
                       memory_mb: mem, billed_duration_ms: dur.ceil, architecture: architecture
                     )
                   end
            MemoryBenchmark.new(
              memory_mb: mem,
              iterations: @iterations,
              avg_duration_ms: dur,
              min_duration_ms: dur,
              max_duration_ms: dur,
              p50_duration_ms: dur,
              p95_duration_ms: dur,
              avg_billed_duration_ms: dur.ceil.to_f,
              max_memory_used_mb: entry['maxMemoryUsed']&.to_i,
              cost_per_invocation_usd: cost.round(10),
              cost_per_1m_usd: (cost * 1_000_000.0).round(4),
              error_count: entry['errors'].to_i
            )
          end.sort_by(&:memory_mb)
        elsif data['power']
          mem = data['power'].to_i
          dur = data['duration'].to_f.round(2)
          cost = (data['cost'] || self.class.calculate_invocation_cost(
            memory_mb: mem, billed_duration_ms: dur.ceil, architecture: architecture
          )).to_f
          [
            MemoryBenchmark.new(
              memory_mb: mem,
              iterations: @iterations,
              avg_duration_ms: dur,
              min_duration_ms: dur,
              max_duration_ms: dur,
              p50_duration_ms: dur,
              p95_duration_ms: dur,
              avg_billed_duration_ms: dur.ceil.to_f,
              max_memory_used_mb: nil,
              cost_per_invocation_usd: cost.round(10),
              cost_per_1m_usd: (cost * 1_000_000.0).round(4),
              error_count: 0
            )
          ]
        else
          []
        end
      end

      # ------------------------------------------------------------------
      # Mode B: Native Lambda Parallel Benchmarking (No SFN Setup Needed)
      # ------------------------------------------------------------------

      def run_via_native_lambda_benchmark
        client = resolve_lambda_client
        unless client
          return build_error_report(
            mode: 'native_parallel',
            code: 'VLT-AWS-AUTH-001',
            summary: 'AWS SDK (aws-sdk-lambda) is not available or valid AWS credentials could not be loaded.',
            suggested_action: 'Install aws-sdk-lambda and configure AWS credentials, then retry `veltrunode tune`.'
          )
        end

        aws_fn = resolved_aws_function_name
        orig_config = client.get_function_configuration(function_name: aws_fn)
        orig_memory = orig_config.memory_size.to_i
        detected_arch = resolve_detected_architecture(orig_config)
        published_versions = {}
        diagnostics = []

        begin
          # 1. 各メモリ候補ごとの不変バージョンを発行（全候補を同時並列ベンチマークするため）
          @power_values.each do |mem_mb|
            version = publish_memory_version(client, aws_fn, mem_mb)
            published_versions[mem_mb] = version
          end

          # 2. 複数メモリ設定でのベンチマークを並列（または逐次）実行
          benchmarks = execute_memory_benchmarks(client, aws_fn, published_versions, detected_arch)
        ensure
          restore_function_and_cleanup(client, aws_fn, orig_memory, published_versions, diagnostics)
        end

        selection = self.class.select_optimal(benchmarks, strategy: @strategy, balanced_weight: @balanced_weight)
        if selection[:recommended].nil?
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-TUNE-002',
            severity: :error,
            summary: "All memory configurations failed during tuning of '#{aws_fn}'.",
            suggested_action: 'Verify the function handler, payload (--event / --payload), and IAM execution role.'
          )
        end

        build_final_report(
          mode: 'native_parallel',
          benchmarks: selection[:scored],
          recommended_memory_mb: selection[:recommended],
          best_cost_memory_mb: selection[:best_cost],
          best_speed_memory_mb: selection[:best_speed],
          detected_architecture: detected_arch,
          detected_current_memory: orig_memory,
          diagnostics: diagnostics
        )
      rescue StandardError => e
        build_error_report(
          mode: 'native_parallel',
          code: 'VLT-AWS-TUNE-001',
          summary: "Lambda power tuning failed for '#{resolved_aws_function_name}': #{e.message}",
          suggested_action: 'Verify the function is deployed, AWS credentials are valid, and IAM permissions ' \
                            'include lambda:GetFunctionConfiguration, UpdateFunctionConfiguration, PublishVersion, ' \
                            'and InvokeFunction.'
        )
      end

      def publish_memory_version(client, aws_fn, mem_mb)
        client.update_function_configuration(function_name: aws_fn, memory_size: mem_mb)
        wait_for_function_active(client, aws_fn)
        pub = client.publish_version(
          function_name: aws_fn,
          description: "veltrunode-power-tuning-#{mem_mb}mb"
        )
        pub.version.to_s
      end

      def wait_for_function_active(client, aws_fn)
        return unless client.respond_to?(:get_function_configuration)

        15.times do
          cfg = client.get_function_configuration(function_name: aws_fn)
          status = cfg.respond_to?(:last_update_status) ? cfg.last_update_status.to_s : 'Successful'
          return if status.empty? || status == 'Successful'
          raise Veltrunode::Error, "Lambda configuration update failed: #{status}" if status == 'Failed'

          sleep(0.2)
        end
      end

      def execute_memory_benchmarks(client, aws_fn, published_versions, arch)
        if @parallel && published_versions.size > 1
          threads = published_versions.map do |mem_mb, version|
            Thread.new do
              benchmark_single_memory(client, aws_fn, mem_mb, version, arch)
            end
          end
          threads.map(&:value).sort_by(&:memory_mb)
        else
          published_versions.map do |mem_mb, version|
            benchmark_single_memory(client, aws_fn, mem_mb, version, arch)
          end.sort_by(&:memory_mb)
        end
      end

      def benchmark_single_memory(client, aws_fn, mem_mb, version, arch)
        payload_json = JSON.generate(@payload)
        durations = []
        billed_durations = []
        max_mem_used = nil
        errors = 0

        @iterations.times do
          t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          resp = client.invoke(
            function_name: aws_fn,
            qualifier: version,
            invocation_type: 'RequestResponse',
            log_type: 'Tail',
            payload: payload_json
          )
          wall_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0

          if resp.respond_to?(:function_error) && resp.function_error && !resp.function_error.to_s.empty?
            errors += 1
            next
          end

          log_metrics = self.class.parse_report_log(resp.respond_to?(:log_result) ? resp.log_result : nil)
          dur = log_metrics[:duration_ms] || wall_ms
          billed = log_metrics[:billed_duration_ms] || dur.ceil.to_f
          durations << dur
          billed_durations << billed
          mem_used = log_metrics[:max_memory_used_mb]
          max_mem_used = [max_mem_used || 0, mem_used].max if mem_used
        rescue StandardError
          errors += 1
        end

        summarize_memory_benchmark(mem_mb, durations, billed_durations, max_mem_used, errors, arch)
      end

      def summarize_memory_benchmark(mem_mb, durations, billed_durations, max_mem_used, errors, arch)
        if durations.empty?
          return MemoryBenchmark.new(
            memory_mb: mem_mb,
            iterations: @iterations,
            avg_duration_ms: 0.0,
            min_duration_ms: 0.0,
            max_duration_ms: 0.0,
            p50_duration_ms: 0.0,
            p95_duration_ms: 0.0,
            avg_billed_duration_ms: 0.0,
            max_memory_used_mb: max_mem_used,
            cost_per_invocation_usd: 0.0,
            cost_per_1m_usd: 0.0,
            error_count: errors
          )
        end

        sorted = durations.sort
        avg_dur = (durations.sum / durations.size.to_f).round(2)
        avg_billed = (billed_durations.sum / billed_durations.size.to_f).round(2)
        cost = self.class.calculate_invocation_cost(
          memory_mb: mem_mb,
          billed_duration_ms: avg_billed,
          architecture: arch
        )

        MemoryBenchmark.new(
          memory_mb: mem_mb,
          iterations: @iterations,
          avg_duration_ms: avg_dur,
          min_duration_ms: sorted.first.round(2),
          max_duration_ms: sorted.last.round(2),
          p50_duration_ms: percentile(sorted, 50).round(2),
          p95_duration_ms: percentile(sorted, 95).round(2),
          avg_billed_duration_ms: avg_billed,
          max_memory_used_mb: max_mem_used,
          cost_per_invocation_usd: cost.round(10),
          cost_per_1m_usd: (cost * 1_000_000.0).round(4),
          error_count: errors
        )
      end

      def percentile(sorted_values, pct)
        return 0.0 if sorted_values.empty?

        rank = ((pct / 100.0) * (sorted_values.size - 1)).ceil
        sorted_values[[rank, sorted_values.size - 1].min]
      end

      def restore_function_and_cleanup(client, aws_fn, orig_memory, published_versions, diagnostics)
        begin
          client.update_function_configuration(function_name: aws_fn, memory_size: orig_memory)
        rescue StandardError => e
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-TUNE-CLEANUP',
            severity: :warning,
            summary: "Failed to restore original memory size (#{orig_memory}MB) on '#{aws_fn}': #{e.message}",
            suggested_action: "Manually verify Lambda memory size for '#{aws_fn}'."
          )
        end

        return unless client.respond_to?(:delete_function)

        published_versions.each_value do |version|
          next if version.nil? || version.empty? || version == '$LATEST'

          begin
            client.delete_function(function_name: aws_fn, qualifier: version)
          rescue StandardError
            nil
          end
        end
      end

      def resolve_detected_architecture(orig_config)
        if orig_config.respond_to?(:architectures) && Array(orig_config.architectures).first
          return Array(orig_config.architectures).first.to_s
        end

        architecture
      end

      def resolve_lambda_arn_for_sfn
        return @function_name if @function_name.start_with?('arn:aws:lambda:')

        client = resolve_lambda_client
        if client
          cfg = client.get_function_configuration(function_name: resolved_aws_function_name)
          return cfg.function_arn.to_s if cfg.respond_to?(:function_arn) && cfg.function_arn
        end

        acct = (@application.respond_to?(:account_constraint) && @application.account_constraint) || '000000000000'
        "arn:aws:lambda:#{region}:#{acct}:function:#{resolved_aws_function_name}"
      end

      def build_final_report(
        mode:,
        benchmarks:,
        recommended_memory_mb:,
        best_cost_memory_mb:,
        best_speed_memory_mb:,
        detected_architecture: nil,
        detected_current_memory: nil,
        visualization_url: nil,
        execution_arn: nil,
        diagnostics: []
      )
        curr_mem = detected_current_memory || current_memory_mb
        curr_b = benchmarks.find { |b| b.memory_mb == curr_mem && b.usable? }
        rec_b = benchmarks.find { |b| b.memory_mb == recommended_memory_mb && b.usable? }

        cost_savings_pct = nil
        speed_improvement_pct = nil
        cost_delta_1m = nil

        if curr_b && rec_b
          if curr_b.cost_per_invocation_usd.positive?
            cost_savings_pct = (((curr_b.cost_per_invocation_usd - rec_b.cost_per_invocation_usd) /
                                 curr_b.cost_per_invocation_usd) * 100.0).round(2)
            cost_delta_1m = (rec_b.cost_per_1m_usd - curr_b.cost_per_1m_usd).round(4)
          end
          if curr_b.avg_duration_ms.positive?
            speed_improvement_pct = (((curr_b.avg_duration_ms - rec_b.avg_duration_ms) /
                                      curr_b.avg_duration_ms) * 100.0).round(2)
          end
        end

        Report.new(
          function_name: @function_name,
          aws_function_name: resolved_aws_function_name,
          region: region,
          architecture: detected_architecture || architecture,
          strategy: @strategy,
          balanced_weight: @balanced_weight,
          mode: mode,
          parallel: @parallel,
          current_memory_mb: curr_mem,
          recommended_memory_mb: recommended_memory_mb,
          best_cost_memory_mb: best_cost_memory_mb,
          best_speed_memory_mb: best_speed_memory_mb,
          benchmarks: benchmarks,
          visualization_url: visualization_url,
          execution_arn: execution_arn,
          cost_savings_pct: cost_savings_pct,
          speed_improvement_pct: speed_improvement_pct,
          cost_delta_per_1m_usd: cost_delta_1m,
          diagnostics: diagnostics
        )
      end

      def build_error_report(mode:, code:, summary:, suggested_action:, execution_arn: nil)
        diag = Diagnostics::Diagnostic.new(
          code: code,
          severity: :error,
          summary: summary,
          suggested_action: suggested_action
        )
        Report.new(
          function_name: @function_name,
          aws_function_name: resolved_aws_function_name,
          region: region,
          architecture: architecture,
          strategy: @strategy,
          balanced_weight: @balanced_weight,
          mode: mode,
          parallel: @parallel,
          current_memory_mb: current_memory_mb,
          recommended_memory_mb: nil,
          best_cost_memory_mb: nil,
          best_speed_memory_mb: nil,
          benchmarks: [],
          execution_arn: execution_arn,
          diagnostics: [diag]
        )
      end

      def resolve_lambda_client
        return @lambda_client if @lambda_client

        require 'aws-sdk-lambda'
        ::Aws::Lambda::Client.new(region: region)
      rescue LoadError, StandardError
        nil
      end

      def resolve_sfn_client
        return @sfn_client if @sfn_client

        require 'aws-sdk-states'
        ::Aws::States::Client.new(region: region)
      rescue LoadError, StandardError
        nil
      end
    end
  end
end
