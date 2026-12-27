# frozen_string_literal: true

require 'json'
require 'open3'
require 'yaml'
require_relative 'pricing_catalog'
require_relative '../diagnostics/diagnostic'

module Veltrunode
  module AWS
    # Veltrunodefile（Application モデル）と予想ワークロードパラメータ（月間呼び出し数、平均実行時間、
    # メモリサイズ、EFS ストレージ量）から月額・年額の推定 AWS 費用を算出し、
    # ベースラインとのコスト差分（FinOps PR レビュー向け）を計算するエスティメータ。
    class CostEstimator
      DEFAULT_MONTHLY_INVOCATIONS = 1_000_000
      DEFAULT_AVG_DURATION_MS = 100.0
      DEFAULT_EFS_STORAGE_GB = 10.0
      DEFAULT_API_MONTHLY_REQUESTS = 1_000_000
      DEFAULT_SCHEDULE_MONTHLY_RUNS = 730
      HOURS_PER_MONTH = 730.0
      SECONDS_PER_HOUR = 3600.0

      # 個別リソースの月額コスト見積もり
      ResourceEstimate = Struct.new(
        :service,
        :resource_name,
        :category,
        :details,
        :monthly_cost_usd,
        :annual_cost_usd,
        :breakdown,
        keyword_init: true
      ) do
        def key
          "#{service}::#{resource_name}"
        end

        def to_h
          {
            'service' => service,
            'resource_name' => resource_name,
            'category' => category,
            'details' => details,
            'monthly_cost_usd' => monthly_cost_usd,
            'annual_cost_usd' => annual_cost_usd,
            'breakdown' => breakdown
          }
        end
      end

      # ベースラインとの個別リソース差分
      ResourceDiff = Struct.new(
        :service,
        :resource_name,
        :status,
        :before_monthly_usd,
        :after_monthly_usd,
        :delta_monthly_usd,
        :delta_annual_usd,
        :delta_pct,
        :details,
        keyword_init: true
      ) do
        def to_h
          {
            'service' => service,
            'resource_name' => resource_name,
            'status' => status.to_s,
            'before_monthly_usd' => before_monthly_usd,
            'after_monthly_usd' => after_monthly_usd,
            'delta_monthly_usd' => delta_monthly_usd,
            'delta_annual_usd' => delta_annual_usd,
            'delta_pct' => delta_pct,
            'details' => details
          }
        end
      end

      # FinOps コスト見積もり総合レポート
      class Report
        attr_reader :application_name, :stage, :region, :pricing_source, :pricing_rates,
                    :include_free_tier, :free_tier_discount_usd, :usage_assumptions,
                    :resources, :service_totals, :total_monthly_usd, :total_annual_usd,
                    :baseline_label, :baseline_monthly_usd, :baseline_annual_usd,
                    :delta_monthly_usd, :delta_annual_usd, :delta_pct,
                    :resource_diffs, :recommendations, :diagnostics

        def initialize(
          application_name:,
          stage:,
          region:,
          pricing_source:,
          pricing_rates:,
          include_free_tier:,
          free_tier_discount_usd:,
          usage_assumptions:,
          resources:,
          service_totals:,
          total_monthly_usd:,
          total_annual_usd:,
          baseline_label: nil,
          baseline_monthly_usd: nil,
          baseline_annual_usd: nil,
          delta_monthly_usd: nil,
          delta_annual_usd: nil,
          delta_pct: nil,
          resource_diffs: [],
          recommendations: [],
          diagnostics: []
        )
          @application_name = application_name.to_s.freeze
          @stage = stage.to_s.freeze
          @region = region.to_s.freeze
          @pricing_source = pricing_source.to_s.freeze
          @pricing_rates = pricing_rates.dup.freeze
          @include_free_tier = include_free_tier ? true : false
          @free_tier_discount_usd = free_tier_discount_usd.to_f.round(4)
          @usage_assumptions = usage_assumptions.dup.freeze
          @resources = Array(resources).freeze
          @service_totals = service_totals.dup.freeze
          @total_monthly_usd = total_monthly_usd.to_f.round(2)
          @total_annual_usd = total_annual_usd.to_f.round(2)
          @baseline_label = baseline_label&.to_s&.freeze
          @baseline_monthly_usd = baseline_monthly_usd&.to_f&.round(2)
          @baseline_annual_usd = baseline_annual_usd&.to_f&.round(2)
          @delta_monthly_usd = delta_monthly_usd&.to_f&.round(2)
          @delta_annual_usd = delta_annual_usd&.to_f&.round(2)
          @delta_pct = delta_pct&.to_f&.round(2)
          @resource_diffs = Array(resource_diffs).freeze
          @recommendations = Array(recommendations).freeze
          @diagnostics = Array(diagnostics).freeze
          freeze
        end

        def success?
          @diagnostics.none? { |d| d.severity == :error }
        end

        def diff?
          !@baseline_monthly_usd.nil?
        end
        alias has_diff? diff?

        def to_h
          data = {
            'application_name' => @application_name,
            'stage' => @stage,
            'region' => @region,
            'pricing_source' => @pricing_source,
            'include_free_tier' => @include_free_tier,
            'free_tier_discount_usd' => @free_tier_discount_usd,
            'usage_assumptions' => @usage_assumptions,
            'total_monthly_usd' => @total_monthly_usd,
            'total_annual_usd' => @total_annual_usd,
            'service_totals' => @service_totals,
            'resources' => @resources.map(&:to_h),
            'recommendations' => @recommendations
          }
          if diff?
            data['diff'] = {
              'baseline_label' => @baseline_label,
              'baseline_monthly_usd' => @baseline_monthly_usd,
              'baseline_annual_usd' => @baseline_annual_usd,
              'delta_monthly_usd' => @delta_monthly_usd,
              'delta_annual_usd' => @delta_annual_usd,
              'delta_pct' => @delta_pct,
              'resources' => @resource_diffs.map(&:to_h)
            }
          end
          data
        end
      end

      class << self
        def estimate(application, **)
          new(application, **).estimate
        end

        def parse_count(raw, flag_name: '--monthly-invocations')
          return nil if raw.nil? || raw.to_s.strip.empty?

          str = raw.to_s.strip.delete(',').delete('_')
          match = str.match(/\A(\d+(?:\.\d+)?)([kmb])?\z/i)
          unless match
            raise ArgumentError,
                  "Invalid #{flag_name} '#{raw}'. Expected non-negative number or shorthand (e.g. 1000000, 10M, 500K)."
          end

          mult = case match[2]&.downcase
                 when 'k' then 1_000.0
                 when 'm' then 1_000_000.0
                 when 'b' then 1_000_000_000.0
                 else 1.0
                 end
          (match[1].to_f * mult).round
        end

        def parse_non_negative_float(raw, flag_name:)
          return nil if raw.nil? || raw.to_s.strip.empty?

          val = Float(raw)
          raise ArgumentError, "Invalid #{flag_name} '#{raw}': must be >= 0." if val.negative?

          val
        rescue TypeError, ArgumentError => e
          raise e if e.message.include?(flag_name)

          raise ArgumentError, "Invalid #{flag_name} '#{raw}'. Expected numeric value."
        end
      end

      attr_reader :application, :monthly_invocations, :avg_duration_ms, :efs_storage_gb,
                  :include_free_tier, :pricing_source

      def initialize(
        application,
        monthly_invocations: DEFAULT_MONTHLY_INVOCATIONS,
        avg_duration_ms: DEFAULT_AVG_DURATION_MS,
        efs_storage_gb: DEFAULT_EFS_STORAGE_GB,
        usage_file: nil,
        usage_overrides: nil,
        include_free_tier: false,
        pricing_source: 'static',
        pricing_client: nil,
        aws_region: nil,
        stage: nil,
        baseline: nil,
        base_ref: nil,
        veltrunodefile_path: 'Veltrunodefile'
      )
        @application = application
        @monthly_invocations = resolve_monthly_invocations(monthly_invocations)
        @avg_duration_ms = resolve_avg_duration_ms(avg_duration_ms)
        @efs_storage_gb = resolve_efs_storage_gb(efs_storage_gb)
        @usage_overrides = load_usage_overrides(usage_file, usage_overrides)
        @include_free_tier = include_free_tier ? true : false
        @pricing_source = pricing_source || 'static'
        @pricing_client = pricing_client
        @configured_region = aws_region
        @configured_stage = stage
        @baseline = baseline
        @base_ref = base_ref
        @veltrunodefile_path = veltrunodefile_path
      end

      def estimate
        pricing_res = PricingCatalog.resolve(
          region: region,
          pricing_source: @pricing_source,
          pricing_client: @pricing_client
        )
        diagnostics = pricing_res.warnings.map do |msg|
          Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-COST-PRICING',
            severity: :warning,
            summary: msg,
            suggested_action: 'Use --pricing-source static for offline estimation or verify AWS Pricing API access.'
          )
        end

        resources, lambda_totals = estimate_all_resources(@application, pricing_res.rates)
        free_tier_discount = compute_free_tier_discount(lambda_totals, pricing_res.rates)

        if free_tier_discount.positive?
          resources << ResourceEstimate.new(
            service: 'AWS Lambda',
            resource_name: 'Always-Free Tier Credit',
            category: 'discount',
            details: '1M requests + 400,000 GB-seconds / month',
            monthly_cost_usd: (-free_tier_discount).round(4),
            annual_cost_usd: (-free_tier_discount * 12.0).round(2),
            breakdown: { 'free_tier_discount_usd' => free_tier_discount.round(4) }
          )
        end

        service_totals = aggregate_service_totals(resources)
        total_monthly = [resources.sum(&:monthly_cost_usd), 0.0].max.round(2)
        total_annual = (total_monthly * 12.0).round(2)
        recommendations = build_recommendations(@application, pricing_res.rates)

        diff_info = compute_baseline_diff(resources, total_monthly, total_annual, pricing_res.rates, diagnostics)

        Report.new(
          application_name: @application.name,
          stage: @configured_stage || @application.stage,
          region: region,
          pricing_source: pricing_res.source,
          pricing_rates: pricing_res.rates,
          include_free_tier: @include_free_tier,
          free_tier_discount_usd: free_tier_discount,
          usage_assumptions: build_usage_assumptions,
          resources: resources,
          service_totals: service_totals,
          total_monthly_usd: total_monthly,
          total_annual_usd: total_annual,
          baseline_label: diff_info[:label],
          baseline_monthly_usd: diff_info[:baseline_monthly_usd],
          baseline_annual_usd: diff_info[:baseline_annual_usd],
          delta_monthly_usd: diff_info[:delta_monthly_usd],
          delta_annual_usd: diff_info[:delta_annual_usd],
          delta_pct: diff_info[:delta_pct],
          resource_diffs: diff_info[:resource_diffs] || [],
          recommendations: recommendations,
          diagnostics: diagnostics
        )
      end

      def region
        @configured_region ||
          (@application.respond_to?(:region) && @application.region) ||
          'ap-northeast-1'
      end

      private

      def resolve_monthly_invocations(val)
        return DEFAULT_MONTHLY_INVOCATIONS if val.nil? || val.to_s.strip.empty?

        self.class.parse_count(val, flag_name: '--monthly-invocations')
      end

      def resolve_avg_duration_ms(val)
        return DEFAULT_AVG_DURATION_MS if val.nil? || val.to_s.strip.empty?

        parsed = self.class.parse_non_negative_float(val, flag_name: '--avg-duration-ms')
        raise ArgumentError, 'Invalid --avg-duration-ms: must be > 0.' unless parsed.positive?

        parsed
      end

      def resolve_efs_storage_gb(val)
        return DEFAULT_EFS_STORAGE_GB if val.nil? || val.to_s.strip.empty?

        self.class.parse_non_negative_float(val, flag_name: '--efs-gb')
      end

      def load_usage_overrides(usage_file, inline_overrides)
        data = {}
        if usage_file && !usage_file.to_s.strip.empty?
          path = File.expand_path(usage_file.to_s)
          raise ArgumentError, "Usage file not found: #{usage_file}" unless File.file?(path)

          parsed = if path.end_with?('.json')
                     JSON.parse(File.read(path))
                   else
                     YAML.safe_load_file(path, permitted_classes: [Symbol])
                   end
          unless parsed.is_a?(Hash)
            raise ArgumentError, "Invalid usage file format in '#{usage_file}': expected YAML/JSON mapping."
          end

          data = stringify_keys(parsed)
        end

        data = deep_merge(data, stringify_keys(inline_overrides)) if inline_overrides.is_a?(Hash)
        data
      rescue JSON::ParserError, Psych::SyntaxError => e
        raise ArgumentError, "Failed to parse usage file '#{usage_file}': #{e.message}"
      end

      def estimate_all_resources(app, rates)
        resources = []
        lambda_totals = { requests: 0, gb_seconds: 0.0, compute_cost: 0.0 }

        all_functions(app).each do |fn|
          est, fn_stats = estimate_function(fn, rates)
          resources << est
          lambda_totals[:requests] += fn_stats[:requests]
          lambda_totals[:gb_seconds] += fn_stats[:gb_seconds]
          lambda_totals[:compute_cost] += fn_stats[:compute_cost]
        end

        all_mounts(app).each do |mount|
          resources << estimate_efs_mount(mount, rates)
        end

        alarm_est = estimate_cloudwatch_alarms(app, rates)
        resources << alarm_est if alarm_est

        resources.concat(estimate_api_gateways(app, rates))

        sched_est = estimate_schedules(app, rates)
        resources << sched_est if sched_est

        [resources, lambda_totals]
      end

      def estimate_function(fn, rates)
        fn_name = fn.logical_name.to_s
        fn_usage = (@usage_overrides['functions'] || {})[fn_name] || {}

        invocations = if fn_usage['monthly_invocations']
                        self.class.parse_count(fn_usage['monthly_invocations'],
                                               flag_name: "functions.#{fn_name}.monthly_invocations")
                      else
                        @monthly_invocations
                      end
        duration_ms = if fn_usage['avg_duration_ms']
                        self.class.parse_non_negative_float(fn_usage['avg_duration_ms'],
                                                            flag_name: "functions.#{fn_name}.avg_duration_ms")
                      else
                        @avg_duration_ms
                      end

        mem_mb = (fn.respond_to?(:memory) && fn.memory ? fn.memory : 128).to_i
        arch = (fn.respond_to?(:architecture) && fn.architecture ? fn.architecture : :x86_64).to_s.downcase
        ephemeral_mb = (fn.respond_to?(:ephemeral_storage) && fn.ephemeral_storage ? fn.ephemeral_storage : 512).to_i

        gb_sec_rate = arch == 'arm64' ? rates[:lambda_gb_second_arm64] : rates[:lambda_gb_second_x86]
        duration_sec = [duration_ms.to_f, 1.0].max / 1000.0
        gb_seconds = invocations * duration_sec * (mem_mb / 1024.0)

        requests_usd = invocations * rates[:lambda_request]
        compute_usd = gb_seconds * gb_sec_rate

        extra_ephemeral_gb = [(ephemeral_mb - 512) / 1024.0, 0.0].max
        ephemeral_usd = extra_ephemeral_gb * duration_sec * invocations * rates[:lambda_ephemeral_gb_second]

        pc_units = extract_provisioned_concurrency(fn)
        pc_rate = arch == 'arm64' ? rates[:lambda_pc_gb_second_arm64] : rates[:lambda_pc_gb_second_x86]
        pc_usd = pc_units * (mem_mb / 1024.0) * HOURS_PER_MONTH * SECONDS_PER_HOUR * pc_rate

        monthly = (requests_usd + compute_usd + ephemeral_usd + pc_usd).round(4)
        details = "#{mem_mb}MB, #{arch}, #{format_compact_count(invocations)}/mo @ #{duration_ms.round(1)}ms"
        details += ", PC=#{pc_units}" if pc_units.positive?

        est = ResourceEstimate.new(
          service: 'AWS Lambda',
          resource_name: fn_name,
          category: 'function',
          details: details,
          monthly_cost_usd: monthly,
          annual_cost_usd: (monthly * 12.0).round(2),
          breakdown: {
            'memory_mb' => mem_mb,
            'architecture' => arch,
            'ephemeral_storage_mb' => ephemeral_mb,
            'monthly_invocations' => invocations,
            'avg_duration_ms' => duration_ms.round(2),
            'gb_seconds' => gb_seconds.round(2),
            'provisioned_concurrency' => pc_units,
            'requests_usd' => requests_usd.round(4),
            'compute_usd' => compute_usd.round(4),
            'ephemeral_storage_usd' => ephemeral_usd.round(4),
            'provisioned_concurrency_usd' => pc_usd.round(4)
          }
        )

        [est, { requests: invocations, gb_seconds: gb_seconds, compute_cost: compute_usd }]
      end

      def estimate_efs_mount(mount, rates)
        m_name = mount.symbolic_name.to_s
        m_usage = (@usage_overrides['efs'] || @usage_overrides['mounts'] || {})[m_name] || {}

        total_gb = if m_usage['storage_gb']
                     self.class.parse_non_negative_float(m_usage['storage_gb'],
                                                         flag_name: "efs.#{m_name}.storage_gb")
                   else
                     @efs_storage_gb
                   end

        std_ratio, ia_ratio, arc_ratio = resolve_efs_class_ratios(mount, m_usage)
        std_gb = (total_gb * std_ratio).round(2)
        ia_gb = (total_gb * ia_ratio).round(2)
        arc_gb = (total_gb * arc_ratio).round(2)

        storage_usd = (std_gb * rates[:efs_standard_gb_month]) +
                      (ia_gb * rates[:efs_ia_gb_month]) +
                      (arc_gb * rates[:efs_archive_gb_month])

        tp_mode = mount.respond_to?(:throughput_mode) ? mount.throughput_mode.to_s.downcase : 'bursting'
        prov_mibps = if tp_mode == 'provisioned' && mount.respond_to?(:provisioned_throughput_in_mibps)
                       mount.provisioned_throughput_in_mibps.to_f
                     else
                       0.0
                     end
        tp_usd = prov_mibps * rates[:efs_provisioned_mibps_month]

        monthly = (storage_usd + tp_usd).round(4)
        details = "#{total_gb.round(1)}GB (Std:#{std_gb}G"
        details += ", IA:#{ia_gb}G" if ia_gb.positive?
        details += ", Arc:#{arc_gb}G" if arc_gb.positive?
        details += ')'
        details += " + #{prov_mibps.round(1)}MiB/s provisioned" if prov_mibps.positive?

        ResourceEstimate.new(
          service: 'Amazon EFS',
          resource_name: m_name,
          category: 'efs_mount',
          details: details,
          monthly_cost_usd: monthly,
          annual_cost_usd: (monthly * 12.0).round(2),
          breakdown: {
            'storage_gb' => total_gb.round(2),
            'standard_gb' => std_gb,
            'ia_gb' => ia_gb,
            'archive_gb' => arc_gb,
            'throughput_mode' => tp_mode.empty? ? 'bursting' : tp_mode,
            'provisioned_mibps' => prov_mibps,
            'storage_usd' => storage_usd.round(4),
            'provisioned_throughput_usd' => tp_usd.round(4)
          }
        )
      end

      def resolve_efs_class_ratios(mount, m_usage)
        if m_usage['ia_ratio'] || m_usage['archive_ratio']
          ia = m_usage['ia_ratio'].to_f.clamp(0.0, 1.0)
          arc = m_usage['archive_ratio'].to_f.clamp(0.0, 1.0 - ia)
          return [(1.0 - ia - arc).clamp(0.0, 1.0), ia, arc]
        end

        lc = mount.respond_to?(:lifecycle_policies) ? mount.lifecycle_policies : nil
        has_ia = lc.is_a?(Hash) && !lc['transition_to_ia'].to_s.empty?
        has_arc = lc.is_a?(Hash) && !lc['transition_to_archive'].to_s.empty?

        if has_ia && has_arc
          [0.20, 0.35, 0.45]
        elsif has_ia
          [0.25, 0.75, 0.0]
        elsif has_arc
          [0.40, 0.0, 0.60]
        else
          [1.0, 0.0, 0.0]
        end
      end

      def estimate_cloudwatch_alarms(app, rates)
        fn_alarms = all_functions(app).sum { |fn| fn.respond_to?(:alarms) ? Array(fn.alarms).size : 0 }
        efs_alarms = all_mounts(app).sum { |m| m.respond_to?(:alarms?) && m.alarms? ? 2 : 0 }
        total_alarms = fn_alarms + efs_alarms
        return nil unless total_alarms.positive?

        monthly = (total_alarms * rates[:cloudwatch_alarm_month]).round(4)
        ResourceEstimate.new(
          service: 'Amazon CloudWatch',
          resource_name: 'alarms',
          category: 'monitoring',
          details: "#{total_alarms} standard alarm(s) (Lambda: #{fn_alarms}, EFS: #{efs_alarms})",
          monthly_cost_usd: monthly,
          annual_cost_usd: (monthly * 12.0).round(2),
          breakdown: {
            'total_alarms' => total_alarms,
            'lambda_alarms' => fn_alarms,
            'efs_alarms' => efs_alarms
          }
        )
      end

      def estimate_api_gateways(app, rates)
        results = []
        api_usage = @usage_overrides['api_gateway'] || {}
        default_reqs = if api_usage['monthly_requests']
                         self.class.parse_count(api_usage['monthly_requests'],
                                                flag_name: 'api_gateway.monthly_requests')
                       else
                         @monthly_invocations
                       end

        http_apis = all_http_apis(app)
        http_apis.each do |api|
          name = api.respond_to?(:name) ? api.name.to_s : 'http_api'
          reqs = default_reqs
          monthly = ((reqs / 1_000_000.0) * rates[:api_gw_http_per_million]).round(4)
          results << ResourceEstimate.new(
            service: 'Amazon API Gateway',
            resource_name: "http:#{name}",
            category: 'http_api',
            details: "HTTP API, #{format_compact_count(reqs)} req/mo",
            monthly_cost_usd: monthly,
            annual_cost_usd: (monthly * 12.0).round(2),
            breakdown: { 'type' => 'http', 'monthly_requests' => reqs }
          )
        end

        rest_apis = all_rest_apis(app)
        rest_apis.each do |api|
          name = api.respond_to?(:name) ? api.name.to_s : 'rest_api'
          reqs = default_reqs
          monthly = ((reqs / 1_000_000.0) * rates[:api_gw_rest_per_million]).round(4)
          results << ResourceEstimate.new(
            service: 'Amazon API Gateway',
            resource_name: "rest:#{name}",
            category: 'rest_api',
            details: "REST API, #{format_compact_count(reqs)} req/mo",
            monthly_cost_usd: monthly,
            annual_cost_usd: (monthly * 12.0).round(2),
            breakdown: { 'type' => 'rest', 'monthly_requests' => reqs }
          )
        end

        results
      end

      def estimate_schedules(app, rates)
        schedules = all_schedules(app)
        return nil if schedules.empty?

        total_runs = schedules.size * DEFAULT_SCHEDULE_MONTHLY_RUNS
        monthly = ((total_runs / 1_000_000.0) * rates[:scheduler_per_million]).round(4)
        ResourceEstimate.new(
          service: 'Amazon EventBridge Scheduler',
          resource_name: 'schedules',
          category: 'scheduler',
          details: "#{schedules.size} schedule(s) (~#{format_compact_count(total_runs)} runs/mo)",
          monthly_cost_usd: monthly,
          annual_cost_usd: (monthly * 12.0).round(2),
          breakdown: { 'schedule_count' => schedules.size, 'estimated_monthly_runs' => total_runs }
        )
      end

      def compute_free_tier_discount(lambda_totals, rates)
        return 0.0 unless @include_free_tier

        free_req = [lambda_totals[:requests], PricingCatalog::FREE_TIER[:lambda_requests]].min
        req_credit = free_req * rates[:lambda_request]

        avg_gb_rate = if lambda_totals[:gb_seconds].positive?
                        lambda_totals[:compute_cost] / lambda_totals[:gb_seconds]
                      else
                        rates[:lambda_gb_second_x86]
                      end
        free_gb_sec = [lambda_totals[:gb_seconds], PricingCatalog::FREE_TIER[:lambda_gb_seconds]].min
        compute_credit = free_gb_sec * avg_gb_rate

        (req_credit + compute_credit).round(4)
      end

      def aggregate_service_totals(resources)
        grouped = Hash.new(0.0)
        resources.each do |res|
          grouped[res.service] += res.monthly_cost_usd
        end
        grouped.transform_values { |v| [v, 0.0].max.round(2) }
      end

      def build_recommendations(app, rates)
        recs = []
        x86_fns = all_functions(app).select do |fn|
          (fn.respond_to?(:architecture) ? fn.architecture.to_s.downcase : 'x86_64') == 'x86_64'
        end
        unless x86_fns.empty?
          ratio = ((rates[:lambda_gb_second_x86] - rates[:lambda_gb_second_arm64]) /
                   rates[:lambda_gb_second_x86] * 100.0).round(1)
          names = x86_fns.map(&:logical_name).join(', ')
          recs << "Graviton (arm64): #{x86_fns.size} x86_64 function(s) (#{names}) can save ~#{ratio}% on compute " \
                  'cost by migrating to `architecture :arm64` (verify with `veltrunode bench arch <fn>`).'
        end

        unoptimized_efs = all_mounts(app).reject do |m|
          lc = m.respond_to?(:lifecycle_policies) ? m.lifecycle_policies : nil
          lc.is_a?(Hash) && (!lc['transition_to_ia'].to_s.empty? || !lc['transition_to_archive'].to_s.empty?)
        end
        unless unoptimized_efs.empty?
          names = unoptimized_efs.map(&:symbolic_name).join(', ')
          recs << "EFS Lifecycle: Mount(s) #{names} have no IA/Archive lifecycle policy; " \
                  'run `veltrunode efs cost <name>` to simulate storage savings.'
        end

        recs
      end

      def compute_baseline_diff(current_resources, current_monthly, current_annual, rates, diagnostics)
        base_data = resolve_baseline_data(rates, diagnostics)
        return {} unless base_data

        base_resources = base_data[:resources]
        base_monthly = base_data[:total_monthly_usd].to_f.round(2)
        base_annual = (base_monthly * 12.0).round(2)

        curr_map = current_resources.to_h { |r| [r.key, r] }
        base_map = base_resources.to_h { |r| [r.key, r] }
        all_keys = (base_map.keys + curr_map.keys).uniq

        diffs = all_keys.map do |k|
          before = base_map[k]
          after = curr_map[k]
          before_m = before ? before.monthly_cost_usd.to_f.round(2) : 0.0
          after_m = after ? after.monthly_cost_usd.to_f.round(2) : 0.0
          delta_m = (after_m - before_m).round(2)
          status = if before.nil?
                     :added
                   elsif after.nil?
                     :removed
                   elsif delta_m.abs >= 0.01
                     :changed
                   else
                     :unchanged
                   end
          pct = before_m.positive? ? ((delta_m / before_m) * 100.0).round(2) : nil

          ref = after || before
          ResourceDiff.new(
            service: ref.service,
            resource_name: ref.resource_name,
            status: status,
            before_monthly_usd: before_m,
            after_monthly_usd: after_m,
            delta_monthly_usd: delta_m,
            delta_annual_usd: (delta_m * 12.0).round(2),
            delta_pct: pct,
            details: after ? after.details : "Removed (was: #{before.details})"
          )
        end

        delta_monthly = (current_monthly - base_monthly).round(2)
        delta_annual = (current_annual - base_annual).round(2)
        delta_pct = base_monthly.positive? ? ((delta_monthly / base_monthly) * 100.0).round(2) : nil

        {
          label: base_data[:label],
          baseline_monthly_usd: base_monthly,
          baseline_annual_usd: base_annual,
          delta_monthly_usd: delta_monthly,
          delta_annual_usd: delta_annual,
          delta_pct: delta_pct,
          resource_diffs: diffs
        }
      end

      def resolve_baseline_data(rates, diagnostics)
        return resolve_git_base_ref(@base_ref, rates, diagnostics) if @base_ref && !@base_ref.to_s.strip.empty?
        return nil if @baseline.nil?

        case @baseline
        when Report
          { label: "baseline (#{@baseline.application_name})", resources: @baseline.resources,
            total_monthly_usd: @baseline.total_monthly_usd }
        when Veltrunode::Model::Application
          res, l_tot = estimate_all_resources(@baseline, rates)
          ft = compute_free_tier_discount(l_tot, rates)
          total = [res.sum(&:monthly_cost_usd) - ft, 0.0].max.round(2)
          { label: "baseline (#{@baseline.name})", resources: res, total_monthly_usd: total }
        when String
          load_baseline_from_path(@baseline, rates)
        else
          raise ArgumentError, "Unsupported baseline type: #{@baseline.class}"
        end
      end

      def load_baseline_from_path(path_str, rates)
        abs_path = File.expand_path(path_str)
        raise ArgumentError, "Baseline file not found: #{path_str}" unless File.file?(abs_path)

        content = File.read(abs_path)
        if abs_path.end_with?('.json') || content.lstrip.start_with?('{')
          parsed = JSON.parse(content)
          payload = parsed.key?('data') && parsed['data'].is_a?(Hash) ? parsed['data'] : parsed
          resources = Array(payload['resources']).map do |r|
            ResourceEstimate.new(
              service: r['service'],
              resource_name: r['resource_name'],
              category: r['category'] || 'resource',
              details: r['details'].to_s,
              monthly_cost_usd: r['monthly_cost_usd'].to_f,
              annual_cost_usd: r['annual_cost_usd'].to_f,
              breakdown: r['breakdown'] || {}
            )
          end
          total = (payload['total_monthly_usd'] || resources.sum(&:monthly_cost_usd)).to_f.round(2)
          { label: File.basename(path_str), resources: resources, total_monthly_usd: total }
        else
          base_app = Veltrunode.load_file(abs_path)
          res, l_tot = estimate_all_resources(base_app, rates)
          ft = compute_free_tier_discount(l_tot, rates)
          total = [res.sum(&:monthly_cost_usd) - ft, 0.0].max.round(2)
          { label: path_str, resources: res, total_monthly_usd: total }
        end
      end

      def resolve_git_base_ref(git_ref, rates, diagnostics)
        rel_path = @veltrunodefile_path.to_s
        stdout, stderr, status = Open3.capture3('git', 'show', "#{git_ref}:#{rel_path}")
        unless status.success?
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-COST-BASELINE',
            severity: :warning,
            summary: "Could not load baseline '#{git_ref}:#{rel_path}' via git show (#{stderr.strip}); " \
                     'skipping cost diff.',
            suggested_action: 'Verify --base-ref points to a valid git ref containing Veltrunodefile.'
          )
          return nil
        end

        base_app = Veltrunode.parse(stdout, "#{git_ref}:#{rel_path}")
        res, l_tot = estimate_all_resources(base_app, rates)
        ft = compute_free_tier_discount(l_tot, rates)
        total = [res.sum(&:monthly_cost_usd) - ft, 0.0].max.round(2)
        { label: "#{git_ref}:#{rel_path}", resources: res, total_monthly_usd: total }
      rescue StandardError => e
        diagnostics << Diagnostics::Diagnostic.new(
          code: 'VLT-AWS-COST-BASELINE',
          severity: :warning,
          summary: "Failed to parse baseline '#{git_ref}:#{rel_path}': #{e.message}",
          suggested_action: 'Check the Veltrunodefile syntax on the base branch or provide --baseline JSON.'
        )
        nil
      end

      def all_functions(app)
        fns = app.respond_to?(:functions) ? extract_collection(app.functions) : []
        if app.respond_to?(:stacks) && !Array(app.stacks).empty?
          Array(app.stacks).each do |st|
            fns.concat(extract_collection(st.functions)) if st.respond_to?(:functions)
          end
        end
        fns.uniq { |f| f.logical_name.to_s }
      end

      def all_mounts(app)
        mounts = app.respond_to?(:mounts) ? Array(app.mounts).dup : []
        if app.respond_to?(:stacks) && !Array(app.stacks).empty?
          Array(app.stacks).each do |st|
            mounts.concat(Array(st.mounts)) if st.respond_to?(:mounts)
          end
        end
        mounts.uniq { |m| m.symbolic_name.to_s }
      end

      def all_schedules(app)
        scheds = app.respond_to?(:schedules) ? Array(app.schedules).dup : []
        if app.respond_to?(:stacks) && !Array(app.stacks).empty?
          Array(app.stacks).each do |st|
            scheds.concat(Array(st.schedules)) if st.respond_to?(:schedules)
          end
        end
        scheds.uniq { |s| s.name.to_s }
      end

      def all_http_apis(app)
        apis = app.respond_to?(:http_apis) ? Array(app.http_apis).dup : []
        if app.respond_to?(:stacks) && !Array(app.stacks).empty?
          Array(app.stacks).each do |st|
            apis.concat(Array(st.http_apis)) if st.respond_to?(:http_apis)
          end
        end
        apis.uniq { |a| a.respond_to?(:name) ? a.name.to_s : a.object_id.to_s }
      end

      def all_rest_apis(app)
        apis = app.respond_to?(:rest_apis) ? Array(app.rest_apis).dup : []
        if app.respond_to?(:stacks) && !Array(app.stacks).empty?
          Array(app.stacks).each do |st|
            apis.concat(Array(st.rest_apis)) if st.respond_to?(:rest_apis)
          end
        end
        apis.uniq { |a| a.respond_to?(:name) ? a.name.to_s : a.object_id.to_s }
      end

      def extract_collection(col)
        col.is_a?(Hash) ? col.values : Array(col).dup
      end

      def extract_provisioned_concurrency(fn)
        return 0 unless fn.respond_to?(:aliases) && fn.aliases

        Array(fn.aliases).sum do |al|
          al.respond_to?(:provisioned_concurrency?) && al.provisioned_concurrency? ? al.provisioned_concurrency.to_i : 0
        end
      end

      def build_usage_assumptions
        {
          'monthly_invocations' => @monthly_invocations,
          'avg_duration_ms' => @avg_duration_ms,
          'efs_storage_gb' => @efs_storage_gb,
          'include_free_tier' => @include_free_tier
        }
      end

      def format_compact_count(num)
        if num >= 1_000_000_000
          format('%<v>.1fB', v: num / 1_000_000_000.0)
        elsif num >= 1_000_000
          format('%<v>.1fM', v: num / 1_000_000.0)
        elsif num >= 1_000
          format('%<v>.1fK', v: num / 1_000.0)
        else
          num.to_s
        end
      end

      def stringify_keys(obj)
        case obj
        when Hash
          obj.each_with_object({}) { |(k, v), memo| memo[k.to_s] = stringify_keys(v) }
        when Array
          obj.map { |v| stringify_keys(v) }
        else
          obj
        end
      end

      def deep_merge(base, override)
        base.merge(override) do |_k, old_val, new_val|
          old_val.is_a?(Hash) && new_val.is_a?(Hash) ? deep_merge(old_val, new_val) : new_val
        end
      end
    end
  end
end
