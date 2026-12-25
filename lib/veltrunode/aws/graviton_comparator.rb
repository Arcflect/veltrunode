# frozen_string_literal: true

require 'base64'
require 'json'
require 'net/http'
require 'securerandom'
require 'uri'
require_relative '../diagnostics/diagnostic'

module Veltrunode
  module AWS
    # 同一 Lambda コードを x86_64 と arm64 (AWS Graviton) の両アーキテクチャで実ベンチマーク実行し、
    # 所要時間・消費メモリ・実行ミリ秒あたり料金・比較グラフ・推定年間削減額を算出するコンパレータ。
    class GravitonComparator
      ARCHITECTURES = %w[x86_64 arm64].freeze
      DEFAULT_ITERATIONS = 10
      DEFAULT_WARMUP_ITERATIONS = 1
      DEFAULT_MONTHLY_INVOCATIONS = 1_000_000
      MIN_MEMORY_MB = 128
      MAX_MEMORY_MB = 10_240
      PROJECTION_VOLUMES = [
        ['1M / month', 1_000_000],
        ['10M / month', 10_000_000],
        ['100M / month', 100_000_000]
      ].freeze

      # AWS Lambda 料金単価（USD / GB-second および USD / request）
      BASE_PRICING = {
        x86_64: 0.0000166667,
        arm64: 0.0000133334,
        request: 0.0000002
      }.freeze

      # リージョン別係数（主要リージョンは 1.0、南米・一部リージョンは AWS 公開単価比を反映）
      REGION_MULTIPLIERS = {
        'us-east-1' => 1.0,
        'us-east-2' => 1.0,
        'us-west-2' => 1.0,
        'ap-northeast-1' => 1.0,
        'ap-northeast-2' => 1.0,
        'ap-southeast-1' => 1.0,
        'ap-southeast-2' => 1.0,
        'eu-west-1' => 1.0,
        'eu-central-1' => 1.0,
        'us-west-1' => 1.0,
        'ap-south-1' => 1.0,
        'ap-southeast-3' => 1.07,
        'me-central-1' => 1.10,
        'af-south-1' => 1.15,
        'sa-east-1' => 1.18
      }.freeze

      # 単一アーキテクチャ（x86_64 または arm64）でのベンチマーク計測結果
      ArchitectureBenchmark = Struct.new(
        :architecture,
        :memory_mb,
        :iterations,
        :warmup_iterations,
        :avg_duration_ms,
        :min_duration_ms,
        :max_duration_ms,
        :p50_duration_ms,
        :p95_duration_ms,
        :cold_start_ms,
        :avg_billed_duration_ms,
        :max_memory_used_mb,
        :avg_memory_used_mb,
        :compute_cost_per_ms_usd,
        :cost_per_1m_ms_usd,
        :effective_cost_per_ms_usd,
        :cost_per_invocation_usd,
        :cost_per_1m_usd,
        :monthly_cost_usd,
        :annual_cost_usd,
        :error_count,
        :temp_function_name,
        keyword_init: true
      ) do
        def usable?
          iterations.to_i.positive? && error_count.to_i < iterations.to_i && avg_duration_ms.to_f.positive?
        end

        def error_rate_pct
          return 0.0 unless iterations.to_i.positive?

          ((error_count.to_f / iterations) * 100.0).round(2)
        end

        def label
          architecture == 'arm64' ? 'arm64 (Graviton)' : 'x86_64'
        end

        def to_h
          {
            'architecture' => architecture,
            'memory_mb' => memory_mb,
            'iterations' => iterations,
            'warmup_iterations' => warmup_iterations,
            'avg_duration_ms' => avg_duration_ms,
            'min_duration_ms' => min_duration_ms,
            'max_duration_ms' => max_duration_ms,
            'p50_duration_ms' => p50_duration_ms,
            'p95_duration_ms' => p95_duration_ms,
            'cold_start_ms' => cold_start_ms,
            'avg_billed_duration_ms' => avg_billed_duration_ms,
            'max_memory_used_mb' => max_memory_used_mb,
            'avg_memory_used_mb' => avg_memory_used_mb,
            'compute_cost_per_ms_usd' => compute_cost_per_ms_usd,
            'cost_per_1m_ms_usd' => cost_per_1m_ms_usd,
            'effective_cost_per_ms_usd' => effective_cost_per_ms_usd,
            'cost_per_invocation_usd' => cost_per_invocation_usd,
            'cost_per_1m_usd' => cost_per_1m_usd,
            'monthly_cost_usd' => monthly_cost_usd,
            'annual_cost_usd' => annual_cost_usd,
            'error_count' => error_count,
            'error_rate_pct' => error_rate_pct,
            'temp_function_name' => temp_function_name
          }
        end
      end

      # 月間呼び出し規模ごとの年間削減額シミュレーション行
      VolumeProjection = Struct.new(
        :label,
        :monthly_invocations,
        :x86_annual_usd,
        :arm64_annual_usd,
        :monthly_savings_usd,
        :annual_savings_usd,
        keyword_init: true
      ) do
        def to_h
          {
            'label' => label,
            'monthly_invocations' => monthly_invocations,
            'x86_annual_usd' => x86_annual_usd,
            'arm64_annual_usd' => arm64_annual_usd,
            'monthly_savings_usd' => monthly_savings_usd,
            'annual_savings_usd' => annual_savings_usd
          }
        end
      end

      # x86_64 vs Graviton (arm64) 総合比較レポート
      class Report
        BAR_WIDTH = 36

        attr_reader :function_name, :aws_function_name, :region, :runtime, :memory_mb,
                    :iterations, :warmup_iterations, :parallel, :monthly_invocations,
                    :invocations_source, :pricing, :x86_64, :arm64,
                    :speedup_pct, :billed_duration_delta_ms, :memory_diff_mb, :memory_diff_pct,
                    :compute_rate_savings_pct, :effective_cost_per_ms_savings_pct,
                    :cost_savings_pct, :cost_delta_per_1m_usd,
                    :monthly_savings_usd, :annual_savings_usd,
                    :volume_projections, :recommendation, :recommendation_reason,
                    :dsl_snippet, :cleaned_up, :diagnostics

        def initialize(
          function_name:,
          aws_function_name:,
          region:,
          runtime:,
          memory_mb:,
          iterations:,
          warmup_iterations:,
          parallel:,
          monthly_invocations:,
          invocations_source:,
          pricing:,
          x86_64:,
          arm64:,
          speedup_pct: nil,
          billed_duration_delta_ms: nil,
          memory_diff_mb: nil,
          memory_diff_pct: nil,
          compute_rate_savings_pct: nil,
          effective_cost_per_ms_savings_pct: nil,
          cost_savings_pct: nil,
          cost_delta_per_1m_usd: nil,
          monthly_savings_usd: nil,
          annual_savings_usd: nil,
          volume_projections: [],
          recommendation: 'neutral',
          recommendation_reason: '',
          dsl_snippet: '',
          cleaned_up: true,
          diagnostics: []
        )
          @function_name = function_name.to_s.freeze
          @aws_function_name = aws_function_name.to_s.freeze
          @region = region.to_s.freeze
          @runtime = runtime&.to_s&.freeze
          @memory_mb = memory_mb.to_i
          @iterations = iterations.to_i
          @warmup_iterations = warmup_iterations.to_i
          @parallel = parallel ? true : false
          @monthly_invocations = monthly_invocations.to_i
          @invocations_source = invocations_source.to_s.freeze
          @pricing = pricing.dup.freeze
          @x86_64 = x86_64
          @arm64 = arm64
          @speedup_pct = speedup_pct
          @billed_duration_delta_ms = billed_duration_delta_ms
          @memory_diff_mb = memory_diff_mb
          @memory_diff_pct = memory_diff_pct
          @compute_rate_savings_pct = compute_rate_savings_pct
          @effective_cost_per_ms_savings_pct = effective_cost_per_ms_savings_pct
          @cost_savings_pct = cost_savings_pct
          @cost_delta_per_1m_usd = cost_delta_per_1m_usd
          @monthly_savings_usd = monthly_savings_usd
          @annual_savings_usd = annual_savings_usd
          @volume_projections = Array(volume_projections).freeze
          @recommendation = recommendation.to_s.freeze
          @recommendation_reason = recommendation_reason.to_s.freeze
          @dsl_snippet = dsl_snippet.to_s.freeze
          @cleaned_up = cleaned_up ? true : false
          @diagnostics = Array(diagnostics).freeze
          freeze
        end

        def success?
          @diagnostics.none? { |d| d.severity == :error } &&
            !@x86_64.nil? && !@arm64.nil? && @x86_64.usable? && @arm64.usable?
        end

        def migrate_recommended?
          @recommendation == 'migrate_to_arm64'
        end

        # ターミナル表示用の ASCII 比較グラフ（所要時間・ms 単価・100万回料金・消費メモリ・年間コスト）を生成する
        def render_comparison_graphs(bar_width: BAR_WIDTH)
          return '' unless @x86_64 && @arm64

          lines = []
          lines << render_bar_section(
            title: 'Avg Execution Duration (ms) — lower is better',
            x86_val: @x86_64.avg_duration_ms,
            arm_val: @arm64.avg_duration_ms,
            x86_label: format('%<v>.2f ms', v: @x86_64.avg_duration_ms),
            arm_label: format('%<v>.2f ms (%<d>s)', v: @arm64.avg_duration_ms, d: format_speed_delta),
            bar_width: bar_width
          )
          lines << render_bar_section(
            title: "Compute Rate per 1M ms ($ / 1,000,000 ms @ #{@memory_mb} MB) — lower is better",
            x86_val: @x86_64.cost_per_1m_ms_usd,
            arm_val: @arm64.cost_per_1m_ms_usd,
            x86_label: format('$%<v>.6f / 1M ms ($%<ms>.10f/ms)',
                              v: @x86_64.cost_per_1m_ms_usd, ms: @x86_64.compute_cost_per_ms_usd),
            arm_label: format('$%<v>.6f / 1M ms ($%<ms>.10f/ms, -%<p>.1f%%)',
                              v: @arm64.cost_per_1m_ms_usd, ms: @arm64.compute_cost_per_ms_usd,
                              p: @compute_rate_savings_pct.to_f),
            bar_width: bar_width
          )
          lines << render_bar_section(
            title: 'Total Cost per 1M Invocations ($) — lower is better',
            x86_val: @x86_64.cost_per_1m_usd,
            arm_val: @arm64.cost_per_1m_usd,
            x86_label: format('$%<v>.4f', v: @x86_64.cost_per_1m_usd),
            arm_label: format('$%<v>.4f (%<d>s)', v: @arm64.cost_per_1m_usd, d: format_cost_delta),
            bar_width: bar_width
          )
          if @x86_64.max_memory_used_mb.to_i.positive? || @arm64.max_memory_used_mb.to_i.positive?
            x86_m = @x86_64.max_memory_used_mb.to_i
            arm_m = @arm64.max_memory_used_mb.to_i
            diff_m = arm_m - x86_m
            diff_str = diff_m >= 0 ? "+#{diff_m} MB" : "#{diff_m} MB"
            lines << render_bar_section(
              title: "Max Memory Used (MB / #{@memory_mb} MB allocated)",
              x86_val: x86_m,
              arm_val: arm_m,
              max_ref: [@memory_mb, x86_m, arm_m].max,
              x86_label: "#{x86_m} MB",
              arm_label: "#{arm_m} MB (#{diff_str})",
              bar_width: bar_width
            )
          end
          lines << render_bar_section(
            title: "Estimated Annual Cost ($/year @ #{format_integer(@monthly_invocations)} invokes/mo)",
            x86_val: @x86_64.annual_cost_usd,
            arm_val: @arm64.annual_cost_usd,
            x86_label: format('$%<v>.2f / year', v: @x86_64.annual_cost_usd),
            arm_label: format('$%<v>.2f / year (Est. Annual Savings: %<s>s)',
                              v: @arm64.annual_cost_usd, s: format_signed_usd(@annual_savings_usd)),
            bar_width: bar_width
          )
          lines.join("\n\n")
        end

        def to_h
          {
            'function_name' => @function_name,
            'aws_function_name' => @aws_function_name,
            'region' => @region,
            'runtime' => @runtime,
            'memory_mb' => @memory_mb,
            'iterations' => @iterations,
            'warmup_iterations' => @warmup_iterations,
            'parallel' => @parallel,
            'monthly_invocations' => @monthly_invocations,
            'invocations_source' => @invocations_source,
            'pricing' => @pricing.transform_keys(&:to_s),
            'x86_64' => @x86_64&.to_h,
            'arm64' => @arm64&.to_h,
            'comparison' => {
              'speedup_pct' => @speedup_pct,
              'billed_duration_delta_ms' => @billed_duration_delta_ms,
              'memory_diff_mb' => @memory_diff_mb,
              'memory_diff_pct' => @memory_diff_pct,
              'compute_rate_savings_pct' => @compute_rate_savings_pct,
              'effective_cost_per_ms_savings_pct' => @effective_cost_per_ms_savings_pct,
              'cost_savings_pct' => @cost_savings_pct,
              'cost_delta_per_1m_usd' => @cost_delta_per_1m_usd,
              'monthly_savings_usd' => @monthly_savings_usd,
              'annual_savings_usd' => @annual_savings_usd
            },
            'volume_projections' => @volume_projections.map(&:to_h),
            'recommendation' => @recommendation,
            'recommendation_reason' => @recommendation_reason,
            'dsl_snippet' => @dsl_snippet,
            'comparison_graphs' => render_comparison_graphs,
            'cleaned_up' => @cleaned_up
          }
        end

        private

        def render_bar_section(title:, x86_val:, arm_val:, x86_label:, arm_label:, bar_width:, max_ref: nil)
          peak = [max_ref.to_f, x86_val.to_f, arm_val.to_f, 0.000000001].max
          x86_len = bar_length(x86_val.to_f, peak, bar_width)
          arm_len = bar_length(arm_val.to_f, peak, bar_width)

          [
            "  #{title}",
            "    #{'x86_64'.ljust(16)} | #{('#' * x86_len).ljust(bar_width)}  #{x86_label}",
            "    #{'arm64 (Graviton)'.ljust(16)} | #{('=' * arm_len).ljust(bar_width)}  #{arm_label}"
          ].join("\n")
        end

        def bar_length(val, peak, width)
          return 0 if val <= 0.0

          [((val / peak) * width).round, 1].max.clamp(1, width)
        end

        def format_speed_delta
          return 'n/a' if @speedup_pct.nil?

          if @speedup_pct >= 0
            format('%<v>.1f%% faster', v: @speedup_pct)
          else
            format('%<v>.1f%% slower', v: @speedup_pct.abs)
          end
        end

        def format_cost_delta
          return 'n/a' if @cost_savings_pct.nil?

          if @cost_savings_pct >= 0
            format('-%<v>.1f%% cheaper', v: @cost_savings_pct)
          else
            format('+%<v>.1f%% more', v: @cost_savings_pct.abs)
          end
        end

        def format_signed_usd(val)
          return '$0.00/yr' if val.nil?

          if val >= 0
            format('$%<v>.2f/yr', v: val)
          else
            format('-$%<v>.2f/yr', v: val.abs)
          end
        end

        def format_integer(num)
          num.to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
        end
      end

      class << self
        def compare(application = nil, function_name:, **)
          new(application, function_name: function_name, **).compare
        end
        alias run compare

        def pricing_for(region)
          mult = REGION_MULTIPLIERS.fetch(region.to_s.strip.downcase, 1.0)
          {
            x86_64_gb_sec: (BASE_PRICING[:x86_64] * mult).round(12),
            arm64_gb_sec: (BASE_PRICING[:arm64] * mult).round(12),
            request: (BASE_PRICING[:request] * mult).round(12),
            region_multiplier: mult
          }
        end

        # 指定メモリ・アーキテクチャでの 1 ミリ秒あたりコンピュート料金（USD / ms）を算出する
        def compute_cost_per_ms(memory_mb:, architecture:, region: 'ap-northeast-1')
          rates = pricing_for(region)
          gb_sec_rate = architecture.to_s.downcase == 'arm64' ? rates[:arm64_gb_sec] : rates[:x86_64_gb_sec]
          (memory_mb.to_f / 1024.0) * (gb_sec_rate / 1000.0)
        end

        # 1 呼び出しあたりの合計料金（コンピュート課金 + リクエスト課金、USD）を算出する
        def calculate_invocation_cost(memory_mb:, billed_duration_ms:, architecture:, region: 'ap-northeast-1')
          rates = pricing_for(region)
          ms = [billed_duration_ms.to_f, 1.0].max
          compute = compute_cost_per_ms(memory_mb: memory_mb, architecture: architecture, region: region) * ms
          compute + rates[:request]
        end

        # "10M", "500K", "1_000_000" 等を月間呼び出し数（正の整数）に正規化する
        def parse_monthly_invocations(raw)
          return nil if raw.nil? || raw.to_s.strip.empty?

          str = raw.to_s.strip.delete(',').delete('_')
          match = str.match(/\A(\d+(?:\.\d+)?)([kmb])?\z/i)
          unless match
            raise ArgumentError,
                  "Invalid --monthly-invocations '#{raw}'. Expected positive integer or shorthand (e.g. 1000000, 10M)."
          end

          mult = case match[2]&.downcase
                 when 'k' then 1_000.0
                 when 'm' then 1_000_000.0
                 when 'b' then 1_000_000_000.0
                 else 1.0
                 end
          val = (match[1].to_f * mult).round
          raise ArgumentError, 'Invalid --monthly-invocations: must be a positive integer.' unless val.positive?

          val
        end

        def parse_report_log(log_result_base64)
          return {} if log_result_base64.nil? || log_result_base64.to_s.empty?

          decoded = Base64.decode64(log_result_base64.to_s)
          report_line = decoded.lines.reverse.find { |line| line.include?('REPORT RequestId:') }
          return {} unless report_line

          info = {}
          info[:duration_ms] = Regexp.last_match(1).to_f if report_line.match(/Duration:\s+([\d.]+)\s*ms/)
          info[:billed_duration_ms] = Regexp.last_match(1).to_f if report_line.match(/Billed Duration:\s+([\d.]+)\s*ms/)
          info[:max_memory_used_mb] = Regexp.last_match(1).to_i if report_line.match(/Max Memory Used:\s+(\d+)\s*MB/)
          info[:init_duration_ms] = Regexp.last_match(1).to_f if report_line.match(/Init Duration:\s+([\d.]+)\s*ms/)
          info
        end
      end

      attr_reader :application, :function_name, :iterations, :warmup_iterations,
                  :memory_override_mb, :payload, :parallel, :explicit_monthly_invocations

      def initialize(
        application = nil,
        function_name:,
        iterations: DEFAULT_ITERATIONS,
        warmup_iterations: DEFAULT_WARMUP_ITERATIONS,
        memory_mb: nil,
        monthly_invocations: nil,
        payload: {},
        parallel: true,
        zip_bytes: nil,
        zip_path: nil,
        aws_region: nil,
        stage: nil,
        lambda_client: nil,
        cloudwatch_client: nil,
        executor: nil,
        code_downloader: nil
      )
        @application = application
        @function_name = function_name.to_s.strip
        raise ArgumentError, 'Function name is required for Graviton architecture comparison.' if @function_name.empty?

        @iterations = normalize_iterations(iterations)
        @warmup_iterations = normalize_warmup(warmup_iterations)
        @memory_override_mb = normalize_memory(memory_mb)
        @explicit_monthly_invocations = self.class.parse_monthly_invocations(monthly_invocations)
        @payload = payload.nil? ? {} : payload
        @parallel = parallel ? true : false
        @zip_bytes = zip_bytes
        @zip_path = zip_path
        @configured_region = aws_region
        @configured_stage = stage
        @lambda_client = lambda_client
        @cloudwatch_client = cloudwatch_client
        @executor = executor
        @code_downloader = code_downloader
      end

      def compare
        if @executor
          run_with_custom_executor
        else
          run_via_aws_lambda
        end
      end

      def region
        @configured_region ||
          (@application.respond_to?(:region) && @application.region) ||
          ENV['AWS_REGION'] || ENV['AWS_DEFAULT_REGION'] || 'ap-northeast-1'
      end

      def resolved_aws_function_name
        fn = target_function
        return fn.function_name.to_s if fn.respond_to?(:function_name) && fn.function_name && !fn.function_name.empty?

        app_name = @application.respond_to?(:name) ? @application.name : nil
        stage = @configured_stage || (@application.respond_to?(:stage) ? @application.stage : nil)
        return @function_name if app_name.nil? || app_name.to_s.empty?

        [app_name.to_s, stage&.to_s, @function_name].compact.reject(&:empty?).join('-')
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

      def normalize_warmup(val)
        n = Integer(val)
        raise ArgumentError, "Invalid --warmup #{n}. Must be between 0 and 10." unless n.between?(0, 10)

        n
      rescue TypeError, ArgumentError => e
        raise e if e.message.include?('Invalid --warmup')

        raise ArgumentError, "Invalid --warmup '#{val}'. Expected integer between 0 and 10."
      end

      def normalize_memory(val)
        return nil if val.nil? || val.to_s.strip.empty?

        m = Integer(val)
        unless m.between?(MIN_MEMORY_MB, MAX_MEMORY_MB)
          raise ArgumentError, "Invalid --memory #{m}. Must be between #{MIN_MEMORY_MB} and #{MAX_MEMORY_MB} MB."
        end

        m
      rescue TypeError, ArgumentError => e
        raise e if e.message.include?('Invalid --memory')

        raise ArgumentError, "Invalid --memory '#{val}'. Expected integer megabytes (128..10240)."
      end

      def default_memory_mb
        fn = target_function
        return @memory_override_mb if @memory_override_mb
        return fn.memory.to_i if fn.respond_to?(:memory) && fn.memory

        512
      end

      def default_runtime
        fn = target_function
        return fn.runtime.to_s if fn.respond_to?(:runtime) && fn.runtime

        'ruby3.3'
      end

      # ------------------------------------------------------------------
      # Mode A: AWS Lambda Native Dual-Architecture Benchmark
      # ------------------------------------------------------------------

      def run_via_aws_lambda
        client = resolve_lambda_client
        unless client
          return build_error_report(
            code: 'VLT-AWS-AUTH-001',
            summary: 'AWS SDK (aws-sdk-lambda) is not available or valid AWS credentials could not be loaded.',
            suggested_action: 'Install aws-sdk-lambda and configure valid AWS credentials, then retry.'
          )
        end

        aws_fn = resolved_aws_function_name
        diagnostics = []
        base_config, code_param = fetch_source_function_and_code(client, aws_fn, diagnostics)
        mem_mb = @memory_override_mb || extract_cfg_field(base_config, :memory_size)&.to_i || default_memory_mb
        rt = extract_cfg_field(base_config, :runtime)&.to_s || default_runtime

        monthly_count, inv_source = resolve_monthly_invocations(aws_fn)
        suffix = SecureRandom.hex(4)
        temp_names = {
          'x86_64' => build_temp_function_name(aws_fn, 'x86', suffix),
          'arm64' => build_temp_function_name(aws_fn, 'arm64', suffix)
        }
        created_names = []
        results = {}

        begin
          ARCHITECTURES.each do |arch|
            create_benchmark_function(client, temp_names[arch], arch, base_config, code_param, mem_mb)
            created_names << temp_names[arch]
            wait_for_function_active(client, temp_names[arch])
          end

          results = execute_dual_benchmarks(
            mem_mb: mem_mb,
            monthly_invocations: monthly_count,
            temp_names: temp_names
          ) do |arch|
            invoke_lambda_series(client, temp_names[arch])
          end
        ensure
          cleaned_up = cleanup_temp_functions(client, created_names, diagnostics)
        end

        build_final_report(
          runtime: rt,
          memory_mb: mem_mb,
          monthly_invocations: monthly_count,
          invocations_source: inv_source,
          x86_bench: results['x86_64'],
          arm64_bench: results['arm64'],
          cleaned_up: cleaned_up,
          diagnostics: diagnostics
        )
      rescue StandardError => e
        build_error_report(
          code: 'VLT-AWS-GRAVITON-001',
          summary: "x86_64 vs Graviton benchmark failed for '#{resolved_aws_function_name}': #{e.message}",
          suggested_action: 'Verify the target function is deployed and IAM permissions allow ' \
                            'lambda:GetFunction, CreateFunction, InvokeFunction, and DeleteFunction.'
        )
      end

      # ------------------------------------------------------------------
      # Mode B: Custom / Injected Executor (Unit Tests & Local Runners)
      # ------------------------------------------------------------------

      def run_with_custom_executor
        aws_fn = resolved_aws_function_name
        mem_mb = default_memory_mb
        rt = default_runtime
        monthly_count, inv_source = resolve_monthly_invocations(aws_fn)

        results = execute_dual_benchmarks(
          mem_mb: mem_mb,
          monthly_invocations: monthly_count,
          temp_names: { 'x86_64' => nil, 'arm64' => nil }
        ) do |arch|
          run_executor_series(arch, mem_mb)
        end

        build_final_report(
          runtime: rt,
          memory_mb: mem_mb,
          monthly_invocations: monthly_count,
          invocations_source: inv_source,
          x86_bench: results['x86_64'],
          arm64_bench: results['arm64'],
          cleaned_up: true,
          diagnostics: []
        )
      rescue StandardError => e
        build_error_report(
          code: 'VLT-AWS-GRAVITON-001',
          summary: "x86_64 vs Graviton benchmark failed for '#{resolved_aws_function_name}': #{e.message}",
          suggested_action: 'Inspect the handler and payload for errors on x86_64 / arm64.'
        )
      end

      def fetch_source_function_and_code(client, aws_fn, diagnostics)
        if client.respond_to?(:get_function)
          resp = client.get_function(function_name: aws_fn)
          cfg = resp.respond_to?(:configuration) ? resp.configuration : resp
          code_info = resp.respond_to?(:code) ? resp.code : nil
        else
          cfg = client.get_function_configuration(function_name: aws_fn)
          code_info = nil
        end

        layers = Array(extract_cfg_field(cfg, :layers))
        unless layers.empty?
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-GRAVITON-LAYER',
            severity: :warning,
            summary: "Function '#{aws_fn}' attaches #{layers.size} layer(s). " \
                     'Native binary layers built only for x86_64 must be rebuilt for arm64 before migration.',
            suggested_action: 'Ensure attached Lambda Layers specify `architectures :x86_64, :arm64` ' \
                              'or rebuild with `architecture :arm64` in Veltrunodefile.',
            evidence: { 'function' => aws_fn, 'layer_count' => layers.size }
          )
        end

        code_param = resolve_code_parameter(code_info)
        [cfg, code_param]
      end

      def resolve_code_parameter(code_info)
        return { zip_file: @zip_bytes } if @zip_bytes
        return { zip_file: File.binread(@zip_path) } if @zip_path && File.file?(@zip_path)

        if code_info
          s3_bucket = extract_cfg_field(code_info, :s3_bucket)
          s3_key = extract_cfg_field(code_info, :s3_key)
          return { s3_bucket: s3_bucket, s3_key: s3_key } if s3_bucket && s3_key

          zip_inline = extract_cfg_field(code_info, :zip_file)
          return { zip_file: zip_inline } if zip_inline

          location = extract_cfg_field(code_info, :location)
          return { zip_file: download_code_zip(location) } if location && !location.to_s.strip.empty?
        end

        raise Veltrunode::Error,
              'Could not obtain deployment package zip/S3 code from target Lambda function. ' \
              'Ensure the function is deployed or specify zip_path/zip_bytes.'
      end

      def download_code_zip(url)
        return @code_downloader.call(url) if @code_downloader

        uri = URI.parse(url.to_s)
        response = Net::HTTP.get_response(uri)
        unless response.is_a?(Net::HTTPSuccess)
          raise Veltrunode::Error, "Failed to download Lambda code package (HTTP #{response.code})."
        end

        response.body
      end

      def build_temp_function_name(aws_fn, arch_tag, suffix)
        max_prefix = 64 - "-vlt-bench-#{arch_tag}-#{suffix}".length
        prefix = aws_fn.to_s[0, [max_prefix, 1].max]
        "#{prefix}-vlt-bench-#{arch_tag}-#{suffix}"
      end

      def create_benchmark_function(client, temp_name, arch, base_config, code_param, mem_mb)
        params = {
          function_name: temp_name,
          runtime: extract_cfg_field(base_config, :runtime)&.to_s || default_runtime,
          role: extract_cfg_field(base_config, :role)&.to_s || 'arn:aws:iam::123456789012:role/lambda-bench-role',
          handler: extract_cfg_field(base_config, :handler)&.to_s || 'index.handler',
          code: code_param,
          architectures: [arch],
          memory_size: mem_mb,
          timeout: extract_cfg_field(base_config, :timeout)&.to_i || 30,
          description: "Veltrunode temporary #{arch} benchmark for #{resolved_aws_function_name}"
        }

        env_cfg = normalize_env_param(extract_cfg_field(base_config, :environment))
        params[:environment] = env_cfg if env_cfg

        vpc_cfg = normalize_vpc_param(extract_cfg_field(base_config, :vpc_config))
        params[:vpc_config] = vpc_cfg if vpc_cfg

        fs_cfgs = extract_cfg_field(base_config, :file_system_configs)
        params[:file_system_configs] = fs_cfgs if fs_cfgs && !Array(fs_cfgs).empty?

        client.create_function(params)
      end

      def normalize_env_param(env_obj)
        return nil unless env_obj

        vars = if env_obj.is_a?(Hash)
                 env_obj[:variables] || env_obj['variables'] || env_obj['Variables']
               elsif env_obj.respond_to?(:variables)
                 env_obj.variables
               end
        return nil unless vars.is_a?(Hash) && !vars.empty?

        { variables: vars }
      end

      def normalize_vpc_param(vpc_obj)
        return nil unless vpc_obj

        subnets = extract_cfg_field(vpc_obj, :subnet_ids)
        sgs = extract_cfg_field(vpc_obj, :security_group_ids)
        return nil if Array(subnets).empty? || Array(sgs).empty?

        { subnet_ids: Array(subnets), security_group_ids: Array(sgs) }
      end

      def wait_for_function_active(client, fn_name)
        return unless client.respond_to?(:get_function_configuration)

        20.times do
          cfg = client.get_function_configuration(function_name: fn_name)
          state = extract_cfg_field(cfg, :state).to_s
          last_status = extract_cfg_field(cfg, :last_update_status).to_s
          return if (state.empty? || state == 'Active') && (last_status.empty? || last_status == 'Successful')
          raise Veltrunode::Error, "Temporary benchmark function '#{fn_name}' failed: #{state}" if state == 'Failed'

          sleep(0.2)
        end
      end

      def execute_dual_benchmarks(mem_mb:, monthly_invocations:, temp_names:)
        raw_series = if @parallel
                       threads = ARCHITECTURES.to_h do |arch|
                         [arch, Thread.new { yield(arch) }]
                       end
                       threads.transform_values(&:value)
                     else
                       ARCHITECTURES.to_h { |arch| [arch, yield(arch)] }
                     end

        ARCHITECTURES.to_h do |arch|
          series = raw_series[arch]
          bench = summarize_architecture(
            arch: arch,
            memory_mb: mem_mb,
            monthly_invocations: monthly_invocations,
            temp_name: temp_names[arch],
            durations: series[:durations],
            billed_durations: series[:billed_durations],
            memory_samples: series[:memory_samples],
            cold_start_ms: series[:cold_start_ms],
            errors: series[:errors]
          )
          [arch, bench]
        end
      end

      def invoke_lambda_series(client, fn_name)
        payload_json = JSON.generate(@payload)
        cold_start_ms = nil
        durations = []
        billed_durations = []
        memory_samples = []
        errors = 0

        @warmup_iterations.times do
          metrics = invoke_single_lambda(client, fn_name, payload_json)
          cold_start_ms ||= metrics[:init_duration_ms] if metrics[:init_duration_ms]
        rescue StandardError
          nil
        end

        @iterations.times do
          metrics = invoke_single_lambda(client, fn_name, payload_json)
          if metrics[:error]
            errors += 1
            next
          end

          cold_start_ms ||= metrics[:init_duration_ms] if metrics[:init_duration_ms]
          durations << metrics[:duration_ms]
          billed_durations << metrics[:billed_duration_ms]
          memory_samples << metrics[:max_memory_used_mb] if metrics[:max_memory_used_mb]
        rescue StandardError
          errors += 1
        end

        {
          durations: durations,
          billed_durations: billed_durations,
          memory_samples: memory_samples,
          cold_start_ms: cold_start_ms,
          errors: errors
        }
      end

      def invoke_single_lambda(client, fn_name, payload_json)
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        resp = client.invoke(
          function_name: fn_name,
          invocation_type: 'RequestResponse',
          log_type: 'Tail',
          payload: payload_json
        )
        wall_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0

        if resp.respond_to?(:function_error) && resp.function_error && !resp.function_error.to_s.empty?
          return { error: resp.function_error.to_s }
        end

        log_metrics = self.class.parse_report_log(resp.respond_to?(:log_result) ? resp.log_result : nil)
        dur = log_metrics[:duration_ms] || wall_ms
        billed = log_metrics[:billed_duration_ms] || dur.ceil.to_f
        {
          duration_ms: dur,
          billed_duration_ms: billed,
          max_memory_used_mb: log_metrics[:max_memory_used_mb],
          init_duration_ms: log_metrics[:init_duration_ms]
        }
      end

      def run_executor_series(arch, mem_mb)
        cold_start_ms = nil
        durations = []
        billed_durations = []
        memory_samples = []
        errors = 0

        @warmup_iterations.times do |idx|
          res = @executor.call(
            architecture: arch, memory_mb: mem_mb, payload: @payload, iteration: idx + 1, warmup: true
          )
          init_ms = res[:init_duration_ms] || res['init_duration_ms']
          cold_start_ms ||= init_ms.to_f if init_ms
        rescue StandardError
          nil
        end

        @iterations.times do |idx|
          res = @executor.call(
            architecture: arch, memory_mb: mem_mb, payload: @payload, iteration: idx + 1, warmup: false
          )
          if res[:error] || res['error']
            errors += 1
            next
          end

          dur = (res[:duration_ms] || res['duration_ms']).to_f
          billed = (res[:billed_duration_ms] || res['billed_duration_ms'] || dur.ceil).to_f
          mem_used = res[:max_memory_used_mb] || res['max_memory_used_mb']
          init_ms = res[:init_duration_ms] || res['init_duration_ms']
          cold_start_ms ||= init_ms.to_f if init_ms
          durations << dur
          billed_durations << billed
          memory_samples << mem_used.to_i if mem_used
        rescue StandardError
          errors += 1
        end

        {
          durations: durations,
          billed_durations: billed_durations,
          memory_samples: memory_samples,
          cold_start_ms: cold_start_ms,
          errors: errors
        }
      end

      def summarize_architecture(arch:, memory_mb:, monthly_invocations:, temp_name:, durations:,
                                 billed_durations:, memory_samples:, cold_start_ms:, errors:)
        compute_per_ms = self.class.compute_cost_per_ms(
          memory_mb: memory_mb, architecture: arch, region: region
        )

        if durations.empty?
          return ArchitectureBenchmark.new(
            architecture: arch,
            memory_mb: memory_mb,
            iterations: @iterations,
            warmup_iterations: @warmup_iterations,
            avg_duration_ms: 0.0,
            min_duration_ms: 0.0,
            max_duration_ms: 0.0,
            p50_duration_ms: 0.0,
            p95_duration_ms: 0.0,
            cold_start_ms: cold_start_ms&.round(2),
            avg_billed_duration_ms: 0.0,
            max_memory_used_mb: memory_samples.max,
            avg_memory_used_mb: memory_samples.empty? ? nil : (memory_samples.sum / memory_samples.size.to_f).round(1),
            compute_cost_per_ms_usd: compute_per_ms.round(12),
            cost_per_1m_ms_usd: (compute_per_ms * 1_000_000.0).round(6),
            effective_cost_per_ms_usd: 0.0,
            cost_per_invocation_usd: 0.0,
            cost_per_1m_usd: 0.0,
            monthly_cost_usd: 0.0,
            annual_cost_usd: 0.0,
            error_count: errors,
            temp_function_name: temp_name
          )
        end

        sorted = durations.sort
        avg_dur = (durations.sum / durations.size.to_f).round(2)
        avg_billed = (billed_durations.sum / billed_durations.size.to_f).round(2)
        cost_inv = self.class.calculate_invocation_cost(
          memory_mb: memory_mb,
          billed_duration_ms: avg_billed,
          architecture: arch,
          region: region
        )
        effective_per_ms = cost_inv / [avg_billed, 1.0].max
        monthly_cost = (cost_inv * monthly_invocations).round(4)
        annual_cost = (monthly_cost * 12.0).round(2)

        ArchitectureBenchmark.new(
          architecture: arch,
          memory_mb: memory_mb,
          iterations: @iterations,
          warmup_iterations: @warmup_iterations,
          avg_duration_ms: avg_dur,
          min_duration_ms: sorted.first.round(2),
          max_duration_ms: sorted.last.round(2),
          p50_duration_ms: percentile(sorted, 50).round(2),
          p95_duration_ms: percentile(sorted, 95).round(2),
          cold_start_ms: cold_start_ms&.round(2),
          avg_billed_duration_ms: avg_billed,
          max_memory_used_mb: memory_samples.max,
          avg_memory_used_mb: memory_samples.empty? ? nil : (memory_samples.sum / memory_samples.size.to_f).round(1),
          compute_cost_per_ms_usd: compute_per_ms.round(12),
          cost_per_1m_ms_usd: (compute_per_ms * 1_000_000.0).round(6),
          effective_cost_per_ms_usd: effective_per_ms.round(12),
          cost_per_invocation_usd: cost_inv.round(10),
          cost_per_1m_usd: (cost_inv * 1_000_000.0).round(4),
          monthly_cost_usd: monthly_cost,
          annual_cost_usd: annual_cost,
          error_count: errors,
          temp_function_name: temp_name
        )
      end

      def cleanup_temp_functions(client, created_names, diagnostics)
        return true if created_names.empty? || !client.respond_to?(:delete_function)

        all_deleted = true
        created_names.each do |fn_name|
          client.delete_function(function_name: fn_name)
        rescue StandardError => e
          all_deleted = false
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-GRAVITON-CLEANUP',
            severity: :warning,
            summary: "Failed to delete temporary benchmark function '#{fn_name}': #{e.message}",
            suggested_action: "Manually remove temporary Lambda function '#{fn_name}' via AWS Console or CLI."
          )
        end
        all_deleted
      end

      def resolve_monthly_invocations(aws_fn)
        return [@explicit_monthly_invocations, 'option'] if @explicit_monthly_invocations

        cw_count = fetch_cloudwatch_monthly_invocations(aws_fn)
        return [cw_count, 'cloudwatch'] if cw_count&.positive?

        [DEFAULT_MONTHLY_INVOCATIONS, 'default_1m']
      end

      def fetch_cloudwatch_monthly_invocations(aws_fn)
        cw = resolve_cloudwatch_client
        return nil unless cw

        now = Time.now.utc
        resp = cw.get_metric_statistics(
          namespace: 'AWS/Lambda',
          metric_name: 'Invocations',
          dimensions: [{ name: 'FunctionName', value: aws_fn }],
          start_time: now - (30 * 86_400),
          end_time: now,
          period: 86_400,
          statistics: ['Sum']
        )
        points = resp.respond_to?(:datapoints) ? Array(resp.datapoints) : []
        total = points.sum { |dp| dp.respond_to?(:sum) ? dp.sum.to_f : 0.0 }.round
        total.positive? ? total : nil
      rescue StandardError
        nil
      end

      def build_final_report(runtime:, memory_mb:, monthly_invocations:, invocations_source:,
                             x86_bench:, arm64_bench:, cleaned_up:, diagnostics:)
        all_diags = diagnostics.dup
        unless x86_bench.usable? && arm64_bench.usable?
          failed_archs = ARCHITECTURES.reject { |a| (a == 'x86_64' ? x86_bench : arm64_bench).usable? }
          all_diags << Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-GRAVITON-002',
            severity: :error,
            summary: "Benchmark failed on architecture(s): #{failed_archs.join(', ')}.",
            suggested_action: 'Verify handler compatibility (especially native gems/extensions) on arm64 and retry.'
          )
        end

        metrics = compute_comparison_metrics(x86_bench, arm64_bench)
        rec, reason = determine_recommendation(x86_bench, arm64_bench, metrics)
        projections = build_volume_projections(x86_bench, arm64_bench, monthly_invocations)

        Report.new(
          function_name: @function_name,
          aws_function_name: resolved_aws_function_name,
          region: region,
          runtime: runtime,
          memory_mb: memory_mb,
          iterations: @iterations,
          warmup_iterations: @warmup_iterations,
          parallel: @parallel,
          monthly_invocations: monthly_invocations,
          invocations_source: invocations_source,
          pricing: self.class.pricing_for(region),
          x86_64: x86_bench,
          arm64: arm64_bench,
          speedup_pct: metrics[:speedup_pct],
          billed_duration_delta_ms: metrics[:billed_duration_delta_ms],
          memory_diff_mb: metrics[:memory_diff_mb],
          memory_diff_pct: metrics[:memory_diff_pct],
          compute_rate_savings_pct: metrics[:compute_rate_savings_pct],
          effective_cost_per_ms_savings_pct: metrics[:effective_cost_per_ms_savings_pct],
          cost_savings_pct: metrics[:cost_savings_pct],
          cost_delta_per_1m_usd: metrics[:cost_delta_per_1m_usd],
          monthly_savings_usd: metrics[:monthly_savings_usd],
          annual_savings_usd: metrics[:annual_savings_usd],
          volume_projections: projections,
          recommendation: rec,
          recommendation_reason: reason,
          dsl_snippet: build_dsl_snippet,
          cleaned_up: cleaned_up,
          diagnostics: all_diags
        )
      end

      def compute_comparison_metrics(x86_b, arm_b)
        return {} unless x86_b&.usable? && arm_b&.usable?

        speedup_pct = if x86_b.avg_duration_ms.positive?
                        (((x86_b.avg_duration_ms - arm_b.avg_duration_ms) / x86_b.avg_duration_ms) * 100.0).round(2)
                      end
        billed_delta = (arm_b.avg_billed_duration_ms - x86_b.avg_billed_duration_ms).round(2)

        mem_diff = nil
        mem_diff_pct = nil
        if x86_b.max_memory_used_mb.to_i.positive? && arm_b.max_memory_used_mb.to_i.positive?
          mem_diff = arm_b.max_memory_used_mb.to_i - x86_b.max_memory_used_mb.to_i
          mem_diff_pct = ((mem_diff.to_f / x86_b.max_memory_used_mb) * 100.0).round(2)
        end

        compute_rate_savings = if x86_b.compute_cost_per_ms_usd.positive?
                                 (((x86_b.compute_cost_per_ms_usd - arm_b.compute_cost_per_ms_usd) /
                                   x86_b.compute_cost_per_ms_usd) * 100.0).round(2)
                               end
        eff_ms_savings = if x86_b.effective_cost_per_ms_usd.positive?
                           (((x86_b.effective_cost_per_ms_usd - arm_b.effective_cost_per_ms_usd) /
                             x86_b.effective_cost_per_ms_usd) * 100.0).round(2)
                         end
        cost_savings = if x86_b.cost_per_invocation_usd.positive?
                         (((x86_b.cost_per_invocation_usd - arm_b.cost_per_invocation_usd) /
                           x86_b.cost_per_invocation_usd) * 100.0).round(2)
                       end

        {
          speedup_pct: speedup_pct,
          billed_duration_delta_ms: billed_delta,
          memory_diff_mb: mem_diff,
          memory_diff_pct: mem_diff_pct,
          compute_rate_savings_pct: compute_rate_savings,
          effective_cost_per_ms_savings_pct: eff_ms_savings,
          cost_savings_pct: cost_savings,
          cost_delta_per_1m_usd: (arm_b.cost_per_1m_usd - x86_b.cost_per_1m_usd).round(4),
          monthly_savings_usd: (x86_b.monthly_cost_usd - arm_b.monthly_cost_usd).round(4),
          annual_savings_usd: (x86_b.annual_cost_usd - arm_b.annual_cost_usd).round(2)
        }
      end

      def determine_recommendation(x86_b, arm_b, metrics)
        unless arm_b&.usable?
          return ['keep_x86_64', 'arm64 benchmark failed; verify native dependency compatibility before migrating.']
        end
        if arm_b.error_count.to_i > x86_b.error_count.to_i
          return ['keep_x86_64',
                  "arm64 experienced higher error rate (#{arm_b.error_rate_pct}% vs #{x86_b.error_rate_pct}%)."]
        end

        savings_pct = metrics[:cost_savings_pct].to_f
        speedup_pct = metrics[:speedup_pct].to_f
        annual_sav = metrics[:annual_savings_usd].to_f

        if savings_pct >= 5.0 && speedup_pct >= -15.0
          speed_str = if speedup_pct >= 0
                        format('%<v>.1f%% faster', v: speedup_pct)
                      else
                        format('%<v>.1f%% slower', v: speedup_pct.abs)
                      end
          reason = format(
            'Migrating to arm64 (Graviton) reduces total cost by %<c>.1f%% ' \
            '(est. $%<a>.2f/year savings) with %<s>s duration change.',
            c: savings_pct,
            a: annual_sav,
            s: speed_str
          )
          ['migrate_to_arm64', reason]
        elsif savings_pct.negative? || speedup_pct < -25.0
          reason = format(
            'Keep x86_64: arm64 showed %<s>.1f%% duration change and %<c>.1f%% cost delta.',
            s: -speedup_pct,
            c: -savings_pct
          )
          ['keep_x86_64', reason]
        else
          reason = format(
            'Comparable cost/performance (cost savings: %<c>.1f%%, est. $%<a>.2f/year). ' \
            'Migrate to arm64 if native dependencies are compatible.',
            c: savings_pct,
            a: annual_sav
          )
          ['neutral', reason]
        end
      end

      def build_volume_projections(x86_b, arm_b, configured_monthly)
        return [] unless x86_b&.usable? && arm_b&.usable?

        entries = PROJECTION_VOLUMES.dup
        unless entries.any? { |_lbl, vol| vol == configured_monthly }
          entries.unshift(["#{format_compact_volume(configured_monthly)} / month (target)", configured_monthly])
        end

        entries.map do |label, vol|
          x86_ann = (x86_b.cost_per_invocation_usd * vol * 12.0).round(2)
          arm_ann = (arm_b.cost_per_invocation_usd * vol * 12.0).round(2)
          ann_sav = (x86_ann - arm_ann).round(2)
          VolumeProjection.new(
            label: label,
            monthly_invocations: vol,
            x86_annual_usd: x86_ann,
            arm64_annual_usd: arm_ann,
            monthly_savings_usd: (ann_sav / 12.0).round(2),
            annual_savings_usd: ann_sav
          )
        end
      end

      def format_compact_volume(vol)
        if vol >= 1_000_000_000
          format('%<v>.1fB', v: vol / 1_000_000_000.0)
        elsif vol >= 1_000_000
          format('%<v>.1fM', v: vol / 1_000_000.0)
        elsif vol >= 1_000
          format('%<v>.1fK', v: vol / 1_000.0)
        else
          vol.to_s
        end
      end

      def build_dsl_snippet
        <<~RUBY.chomp
          function :#{@function_name} do
            architecture :arm64
          end
        RUBY
      end

      def build_error_report(code:, summary:, suggested_action:)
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
          runtime: default_runtime,
          memory_mb: default_memory_mb,
          iterations: @iterations,
          warmup_iterations: @warmup_iterations,
          parallel: @parallel,
          monthly_invocations: @explicit_monthly_invocations || DEFAULT_MONTHLY_INVOCATIONS,
          invocations_source: @explicit_monthly_invocations ? 'option' : 'default_1m',
          pricing: self.class.pricing_for(region),
          x86_64: nil,
          arm64: nil,
          recommendation: 'keep_x86_64',
          recommendation_reason: summary,
          dsl_snippet: build_dsl_snippet,
          cleaned_up: true,
          diagnostics: [diag]
        )
      end

      def extract_cfg_field(obj, key)
        return nil unless obj

        if obj.is_a?(Hash)
          obj[key] || obj[key.to_s]
        elsif obj.respond_to?(key)
          obj.public_send(key)
        end
      end

      def percentile(sorted_values, pct)
        return 0.0 if sorted_values.empty?

        rank = ((pct / 100.0) * (sorted_values.size - 1)).ceil
        sorted_values[[rank, sorted_values.size - 1].min]
      end

      def resolve_lambda_client
        return @lambda_client if @lambda_client

        require 'aws-sdk-lambda'
        ::Aws::Lambda::Client.new(region: region)
      rescue LoadError, StandardError
        nil
      end

      def resolve_cloudwatch_client
        return @cloudwatch_client if @cloudwatch_client
        return nil if @lambda_client

        require 'aws-sdk-cloudwatch'
        ::Aws::CloudWatch::Client.new(region: region)
      rescue LoadError, StandardError
        nil
      end
    end
  end
end
