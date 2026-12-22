# frozen_string_literal: true

require_relative 'inspectors/efs_quota_inspector'
require_relative '../diagnostics/diagnostic'

module Veltrunode
  module AWS
    # 現在の EFS 保存データ量とアクセス頻度に基づき、Standard / Infrequent Access (IA) / Archive
    # 各ストレージクラスの月額費用と最適な transition_to_ia / transition_to_archive 日数を
    # シミュレーション算出するクラス。
    class EfsCostSimulator
      BYTES_PER_GB = 1_073_741_824.0

      # AWS EFS 公式の transition_to_ia 候補日数（昇順）
      CANDIDATE_IA_DAYS = [1, 7, 14, 30, 60, 90].freeze
      CANDIDATE_ARCHIVE_DAYS = [1, 7, 14, 30, 60, 90, 180, 270, 365].freeze
      DEFAULT_ARCHIVE_DAYS = 90

      TRANSITION_POLICY_NAMES = {
        1 => 'AFTER_1_DAY',
        7 => 'AFTER_7_DAYS',
        14 => 'AFTER_14_DAYS',
        30 => 'AFTER_30_DAYS',
        60 => 'AFTER_60_DAYS',
        90 => 'AFTER_90_DAYS',
        180 => 'AFTER_180_DAYS',
        270 => 'AFTER_270_DAYS',
        365 => 'AFTER_365_DAYS'
      }.freeze

      # リージョン別 AWS EFS 月額ストレージ単価 (USD / GB-month) および IA/Archive アクセス単価 (USD / GB)
      REGION_PRICING = {
        'us-east-1' => {
          standard: { standard: 0.30, ia: 0.016, archive: 0.008, read: 0.03, write: 0.06 },
          one_zone: { standard: 0.16, ia: 0.0133, archive: 0.0067, read: 0.03, write: 0.06 }
        },
        'us-east-2' => {
          standard: { standard: 0.30, ia: 0.016, archive: 0.008, read: 0.03, write: 0.06 },
          one_zone: { standard: 0.16, ia: 0.0133, archive: 0.0067, read: 0.03, write: 0.06 }
        },
        'us-west-2' => {
          standard: { standard: 0.30, ia: 0.016, archive: 0.008, read: 0.03, write: 0.06 },
          one_zone: { standard: 0.16, ia: 0.0133, archive: 0.0067, read: 0.03, write: 0.06 }
        },
        'ap-northeast-1' => {
          standard: { standard: 0.36, ia: 0.025, archive: 0.0125, read: 0.03, write: 0.06 },
          one_zone: { standard: 0.19, ia: 0.017, archive: 0.0085, read: 0.03, write: 0.06 }
        },
        'ap-northeast-3' => {
          standard: { standard: 0.36, ia: 0.025, archive: 0.0125, read: 0.03, write: 0.06 },
          one_zone: { standard: 0.19, ia: 0.017, archive: 0.0085, read: 0.03, write: 0.06 }
        },
        'eu-west-1' => {
          standard: { standard: 0.33, ia: 0.0176, archive: 0.0088, read: 0.03, write: 0.06 },
          one_zone: { standard: 0.176, ia: 0.0146, archive: 0.0073, read: 0.03, write: 0.06 }
        },
        'eu-central-1' => {
          standard: { standard: 0.36, ia: 0.0192, archive: 0.0096, read: 0.03, write: 0.06 },
          one_zone: { standard: 0.192, ia: 0.016, archive: 0.008, read: 0.03, write: 0.06 }
        },
        'ap-southeast-1' => {
          standard: { standard: 0.36, ia: 0.025, archive: 0.0125, read: 0.03, write: 0.06 },
          one_zone: { standard: 0.19, ia: 0.017, archive: 0.0085, read: 0.03, write: 0.06 }
        }
      }.freeze

      DEFAULT_PRICING = REGION_PRICING['ap-northeast-1'].freeze

      # アクセス頻度プロファイル定義
      # - active_window_days: ホット層の代表アクセス周期（日）
      # - hot_share: 常にホット層に残るアクティブデータ割合
      # - warm_share: 数週間〜数ヶ月周期で再アクセスされる中間データ割合
      # - cold_share: 長期間アクセスされないアーカイブ適性データ割合
      # - warm_reaccess_multiplier: 早期 IA 移行時に発生する月間再読み出し・書き戻し倍率
      ACCESS_PROFILES = {
        'hot' => {
          label: 'High-frequency (Hot)',
          hot_share: 0.55,
          warm_share: 0.30,
          cold_share: 0.15,
          active_window_days: 30.0,
          warm_reaccess_multiplier: 6.0,
          cold_read_fraction: 0.05
        },
        'balanced' => {
          label: 'Balanced (General Workload)',
          hot_share: 0.20,
          warm_share: 0.25,
          cold_share: 0.55,
          active_window_days: 14.0,
          warm_reaccess_multiplier: 4.5,
          cold_read_fraction: 0.02
        },
        'cold' => {
          label: 'Low-frequency (Archive / Logs)',
          hot_share: 0.05,
          warm_share: 0.15,
          cold_share: 0.80,
          active_window_days: 7.0,
          warm_reaccess_multiplier: 2.2,
          cold_read_fraction: 0.01
        }
      }.freeze

      SUPPORTED_PATTERNS = ACCESS_PROFILES.keys.freeze
      SUPPORTED_STORAGE_CLASSES = %w[standard one-zone].freeze

      # 個別シナリオ（Standard Only / IA 候補日数 / IA + Archive 等）の月額費用試算結果
      ScenarioCost = Struct.new(
        :name,
        :label,
        :transition_to_ia_days,
        :transition_to_ia_policy,
        :transition_to_archive_days,
        :transition_to_archive_policy,
        :standard_gb,
        :ia_gb,
        :archive_gb,
        :ia_read_gb,
        :storage_cost_usd,
        :access_cost_usd,
        :total_monthly_usd,
        :monthly_savings_usd,
        :annual_savings_usd,
        :savings_pct,
        keyword_init: true
      ) do
        def to_h
          {
            'name' => name,
            'label' => label,
            'transition_to_ia_days' => transition_to_ia_days,
            'transition_to_ia_policy' => transition_to_ia_policy,
            'transition_to_archive_days' => transition_to_archive_days,
            'transition_to_archive_policy' => transition_to_archive_policy,
            'standard_gb' => standard_gb,
            'ia_gb' => ia_gb,
            'archive_gb' => archive_gb,
            'ia_read_gb' => ia_read_gb,
            'storage_cost_usd' => storage_cost_usd,
            'access_cost_usd' => access_cost_usd,
            'total_monthly_usd' => total_monthly_usd,
            'monthly_savings_usd' => monthly_savings_usd,
            'annual_savings_usd' => annual_savings_usd,
            'savings_pct' => savings_pct
          }
        end
      end

      # シミュレーション総合レポート
      class Report
        attr_reader :target_name, :file_system_id, :region, :storage_class,
                    :data_source, :total_gb, :current_standard_gb,
                    :current_ia_gb, :current_archive_gb,
                    :access_pattern, :hot_ratio_pct, :pricing,
                    :standard_only_scenario, :recommended_ia_scenario,
                    :recommended_archive_scenario, :ia_day_scenarios,
                    :dsl_snippet, :diagnostics

        def initialize(
          target_name:,
          file_system_id:,
          region:,
          storage_class:,
          data_source:,
          total_gb:,
          current_standard_gb:,
          current_ia_gb:,
          current_archive_gb:,
          access_pattern:,
          hot_ratio_pct:,
          pricing:,
          standard_only_scenario:,
          recommended_ia_scenario:,
          recommended_archive_scenario:,
          ia_day_scenarios:,
          dsl_snippet:,
          diagnostics: []
        )
          @target_name = target_name.to_s.freeze
          @file_system_id = file_system_id&.to_s&.freeze
          @region = region.to_s.freeze
          @storage_class = storage_class.to_s.freeze
          @data_source = data_source.to_s.freeze
          @total_gb = total_gb.to_f.round(2)
          @current_standard_gb = current_standard_gb.to_f.round(2)
          @current_ia_gb = current_ia_gb.to_f.round(2)
          @current_archive_gb = current_archive_gb.to_f.round(2)
          @access_pattern = access_pattern.to_s.freeze
          @hot_ratio_pct = hot_ratio_pct.to_f.round(1)
          @pricing = pricing.dup.freeze
          @standard_only_scenario = standard_only_scenario
          @recommended_ia_scenario = recommended_ia_scenario
          @recommended_archive_scenario = recommended_archive_scenario
          @ia_day_scenarios = Array(ia_day_scenarios).freeze
          @dsl_snippet = dsl_snippet.to_s.freeze
          @diagnostics = Array(diagnostics).freeze
          freeze
        end

        def success?
          @diagnostics.none? { |d| d.severity == :error }
        end

        def recommended_transition_to_ia_days
          @recommended_ia_scenario&.transition_to_ia_days
        end

        def recommended_transition_to_ia_policy
          @recommended_ia_scenario&.transition_to_ia_policy
        end

        def recommended_transition_to_archive_policy
          @recommended_archive_scenario&.transition_to_archive_policy
        end

        def class_comparison
          [@standard_only_scenario, @recommended_ia_scenario, @recommended_archive_scenario].compact
        end

        def to_h
          {
            'target_name' => @target_name,
            'file_system_id' => @file_system_id,
            'region' => @region,
            'storage_class' => @storage_class,
            'data_source' => @data_source,
            'total_gb' => @total_gb,
            'current_breakdown_gb' => {
              'standard' => @current_standard_gb,
              'ia' => @current_ia_gb,
              'archive' => @current_archive_gb
            },
            'access_pattern' => @access_pattern,
            'hot_ratio_pct' => @hot_ratio_pct,
            'pricing_usd_per_gb' => @pricing.transform_keys(&:to_s),
            'recommended_transition_to_ia_days' => recommended_transition_to_ia_days,
            'recommended_transition_to_ia_policy' => recommended_transition_to_ia_policy,
            'recommended_transition_to_archive_policy' => recommended_transition_to_archive_policy,
            'class_comparison' => class_comparison.map(&:to_h),
            'ia_day_scenarios' => @ia_day_scenarios.map(&:to_h),
            'dsl_snippet' => @dsl_snippet
          }
        end
      end

      class << self
        def simulate(application = nil, **)
          new(application, **).simulate
        end

        def pricing_for(region:, storage_class: 'standard')
          reg_table = REGION_PRICING[region.to_s] || DEFAULT_PRICING
          key = normalize_storage_class(storage_class) == 'one-zone' ? :one_zone : :standard
          reg_table.fetch(key)
        end

        def normalize_access_pattern(pattern)
          val = pattern.to_s.strip.downcase
          val = 'balanced' if val.empty?
          return val if SUPPORTED_PATTERNS.include?(val)

          raise ArgumentError,
                "Unsupported --access-pattern '#{pattern}'. Supported patterns: #{SUPPORTED_PATTERNS.join(', ')}."
        end

        def normalize_storage_class(value)
          val = value.to_s.strip.downcase.tr('_', '-')
          val = 'standard' if val.empty?
          return val if SUPPORTED_STORAGE_CLASSES.include?(val)

          raise ArgumentError,
                "Unsupported --storage-class '#{value}'. Supported values: #{SUPPORTED_STORAGE_CLASSES.join(', ')}."
        end

        def normalize_archive_days(value)
          return DEFAULT_ARCHIVE_DAYS if value.nil? || value.to_s.strip.empty?

          days = Integer(value.to_s.strip, 10)
          return days if CANDIDATE_ARCHIVE_DAYS.include?(days)

          raise ArgumentError,
                "Invalid --archive-days #{days}. Supported EFS values: #{CANDIDATE_ARCHIVE_DAYS.join(', ')}."
        rescue ArgumentError => e
          raise e if e.message.include?('Invalid --archive-days')

          raise ArgumentError, "Invalid --archive-days '#{value}'. Expected integer days (e.g. 90, 180, 365)."
        end
      end

      attr_reader :application, :target_name, :access_pattern, :storage_class, :archive_days

      def initialize(
        application = nil,
        target_name: nil,
        size_gb: nil,
        access_pattern: 'balanced',
        hot_ratio_pct: nil,
        monthly_read_gb: nil,
        storage_class: 'standard',
        archive_days: DEFAULT_ARCHIVE_DAYS,
        aws_region: nil,
        efs_client: nil,
        quota_report: nil
      )
        @application = application
        @target_name = target_name&.to_s&.strip
        @explicit_size_gb = normalize_optional_positive_float(size_gb, '--size-gb')
        @access_pattern = self.class.normalize_access_pattern(access_pattern)
        @explicit_hot_ratio_pct = normalize_optional_percentage(hot_ratio_pct, '--hot-ratio')
        @explicit_monthly_read_gb = normalize_optional_non_negative_float(monthly_read_gb, '--monthly-read-gb')
        @storage_class = self.class.normalize_storage_class(storage_class)
        @archive_days = self.class.normalize_archive_days(archive_days)
        @configured_region = aws_region
        @efs_client = efs_client
        @quota_report = quota_report
      end

      def region
        @configured_region ||
          (@application.respond_to?(:region) && @application.region) ||
          ENV['AWS_REGION'] || ENV['AWS_DEFAULT_REGION'] || 'ap-northeast-1'
      end

      def simulate
        usage, data_source, diagnostics = resolve_storage_usage
        return build_error_report(diagnostics) if diagnostics.any? { |d| d.severity == :error }

        pricing = self.class.pricing_for(region: region, storage_class: @storage_class)
        total_gb = usage[:total_gb]
        profile = build_effective_profile

        baseline = build_standard_only_scenario(total_gb, pricing)
        ia_scenarios = CANDIDATE_IA_DAYS.map do |days|
          simulate_ia_scenario(total_gb, days, profile, pricing, baseline.total_monthly_usd)
        end

        # ストレージ削減と IA アクセス課金のバランスが最良（月額最小）となる transition_to_ia を選定
        best_ia = ia_scenarios.min_by { |s| [s.total_monthly_usd, s.transition_to_ia_days] }
        effective_archive_days = resolve_effective_archive_days(best_ia.transition_to_ia_days)
        best_archive = simulate_archive_scenario(
          total_gb,
          best_ia.transition_to_ia_days,
          effective_archive_days,
          profile,
          pricing,
          baseline.total_monthly_usd
        )

        # Standard Only の方が安い（極めて高アクセス頻度）場合はその旨を診断警告で明示
        if best_ia.total_monthly_usd >= baseline.total_monthly_usd
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-COST-HOT',
            severity: :warning,
            summary: 'High re-access frequency makes IA transition more expensive than Standard storage.',
            suggested_action: 'Keep data in EFS Standard storage or increase transition_to_ia to AFTER_60_DAYS / ' \
                              'AFTER_90_DAYS for cold subdirectories.'
          )
        end

        Report.new(
          target_name: usage[:display_name],
          file_system_id: usage[:file_system_id],
          region: region,
          storage_class: @storage_class,
          data_source: data_source,
          total_gb: total_gb,
          current_standard_gb: usage[:standard_gb],
          current_ia_gb: usage[:ia_gb],
          current_archive_gb: usage[:archive_gb],
          access_pattern: @access_pattern,
          hot_ratio_pct: (profile[:hot_share] * 100.0).round(1),
          pricing: pricing,
          standard_only_scenario: baseline,
          recommended_ia_scenario: best_ia,
          recommended_archive_scenario: best_archive,
          ia_day_scenarios: ia_scenarios,
          dsl_snippet: build_dsl_snippet(usage[:display_name], best_ia, best_archive),
          diagnostics: diagnostics
        )
      end

      private

      def resolve_storage_usage
        if @explicit_size_gb
          name = @target_name && !@target_name.empty? ? @target_name : default_mount_name
          return [
            {
              display_name: name,
              file_system_id: nil,
              total_gb: @explicit_size_gb,
              standard_gb: @explicit_size_gb,
              ia_gb: 0.0,
              archive_gb: 0.0
            },
            'manual (--size-gb)',
            []
          ]
        end

        q_report = @quota_report || Inspectors::EfsQuotaInspector.inspect(
          @application,
          target_name: (@target_name && !@target_name.empty? ? @target_name : nil),
          efs_client: @efs_client,
          aws_region: region
        )

        return [nil, 'aws', q_report.diagnostics] unless q_report.success?

        fs = select_file_system(q_report.file_systems)
        unless fs
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-COST-NO-FS',
            severity: :error,
            summary: 'No matching EFS file system found to simulate.',
            suggested_action: 'Deploy an EFS file system first or run offline simulation with `--size-gb <GB>` ' \
                              '(e.g. `veltrunode efs cost --size-gb 500`).'
          )
          return [nil, 'aws', [diag]]
        end

        total_gb = (fs.total_bytes / BYTES_PER_GB).round(4)
        std_gb = (fs.standard_bytes / BYTES_PER_GB).round(4)
        ia_gb = (fs.ia_bytes / BYTES_PER_GB).round(4)
        arc_gb = (fs.archive_bytes / BYTES_PER_GB).round(4)
        # バイトサイズが 0 の新規 FS でも比率確認できるよう 0 扱い
        [
          {
            display_name: fs.display_name == '-' ? fs.file_system_id : fs.display_name,
            file_system_id: fs.file_system_id,
            total_gb: total_gb,
            standard_gb: std_gb,
            ia_gb: ia_gb,
            archive_gb: arc_gb
          },
          "aws (#{fs.file_system_id})",
          []
        ]
      end

      def select_file_system(file_systems)
        list = Array(file_systems)
        return nil if list.empty?
        return list.first if @target_name.nil? || @target_name.empty?

        list.find do |fs|
          fs.mount_name == @target_name || fs.name == @target_name || fs.file_system_id == @target_name
        end || list.first
      end

      def default_mount_name
        if @application.respond_to?(:mounts) && !Array(@application.mounts).empty?
          return Array(@application.mounts).first.symbolic_name.to_s
        end

        'shared_storage'
      end

      def build_effective_profile
        base = ACCESS_PROFILES.fetch(@access_pattern).dup
        return base unless @explicit_hot_ratio_pct

        hot = @explicit_hot_ratio_pct / 100.0
        remaining = [1.0 - hot, 0.0].max
        orig_non_hot = base[:warm_share] + base[:cold_share]
        warm_ratio = orig_non_hot.positive? ? (base[:warm_share] / orig_non_hot) : 0.3
        base[:hot_share] = hot
        base[:warm_share] = remaining * warm_ratio
        base[:cold_share] = remaining * (1.0 - warm_ratio)
        base
      end

      def build_standard_only_scenario(total_gb, pricing)
        storage_cost = (total_gb * pricing[:standard]).round(2)
        ScenarioCost.new(
          name: 'standard_only',
          label: 'Standard Only (No Lifecycle)',
          transition_to_ia_days: nil,
          transition_to_ia_policy: nil,
          transition_to_archive_days: nil,
          transition_to_archive_policy: nil,
          standard_gb: total_gb.round(2),
          ia_gb: 0.0,
          archive_gb: 0.0,
          ia_read_gb: 0.0,
          storage_cost_usd: storage_cost,
          access_cost_usd: 0.0,
          total_monthly_usd: storage_cost,
          monthly_savings_usd: 0.0,
          annual_savings_usd: 0.0,
          savings_pct: 0.0
        )
      end

      # 指定 transition_to_ia 日数でのデータ分布および IA 再アクセスコストを算出する
      def simulate_ia_scenario(total_gb, ia_days, profile, pricing, baseline_usd)
        # 移行日数が長いほど中間層 (warm) は Standard に残留しやすくなり、IA 移行時の誤再アクセス（churn）は減る
        window = profile[:active_window_days]
        warm_migrated_fraction = Math.exp(-ia_days.to_f / (window * 2.2))
        cold_migrated_fraction = 1.0 - (0.08 * Math.exp(-ia_days.to_f / 14.0))

        warm_in_ia_gb = total_gb * profile[:warm_share] * warm_migrated_fraction
        cold_in_ia_gb = total_gb * profile[:cold_share] * cold_migrated_fraction
        ia_gb = [warm_in_ia_gb + cold_in_ia_gb, total_gb].min
        std_gb = [total_gb - ia_gb, 0.0].max

        # IA に移行した warm 層は移行日数が短いほど月内の再読み出し（Read + 書き戻し Write）が高確率で発生
        churn_factor = Math.exp(-ia_days.to_f / window) * profile[:warm_reaccess_multiplier]
        estimated_read_gb = (warm_in_ia_gb * churn_factor) + (cold_in_ia_gb * profile[:cold_read_fraction])
        if @explicit_monthly_read_gb
          ia_fraction = total_gb.positive? ? (ia_gb / total_gb) : 0.0
          estimated_read_gb = @explicit_monthly_read_gb * ia_fraction * (1.0 + Math.exp(-ia_days.to_f / window))
        end

        # IA Read 課金 + 書き戻し（transition_to_primary_storage_class 想定: 読み戻しの 25% 相当が書き戻し再移行）
        storage_cost = (std_gb * pricing[:standard]) + (ia_gb * pricing[:ia])
        access_cost = (estimated_read_gb * pricing[:read]) + (estimated_read_gb * 0.25 * pricing[:write])
        total_cost = storage_cost + access_cost

        build_scenario_cost(
          name: "ia_#{ia_days}d",
          label: "Standard + IA (#{ia_days} days)",
          ia_days: ia_days,
          archive_days: nil,
          std_gb: std_gb,
          ia_gb: ia_gb,
          archive_gb: 0.0,
          ia_read_gb: estimated_read_gb,
          storage_cost: storage_cost,
          access_cost: access_cost,
          total_cost: total_cost,
          baseline_usd: baseline_usd
        )
      end

      def simulate_archive_scenario(total_gb, ia_days, archive_days, profile, pricing, baseline_usd)
        ia_base = simulate_ia_scenario(total_gb, ia_days, profile, pricing, baseline_usd)
        # コールド層のうち Archive 移行日数経過分（おおむね 75%〜90%）が IA -> Archive へ移行
        archive_eligible_ratio = [0.85 * Math.exp(-(archive_days - 90).clamp(0, 365) / 450.0), 0.35].max
        cold_gb = total_gb * profile[:cold_share]
        archive_gb = [cold_gb * archive_eligible_ratio, ia_base.ia_gb].min
        remaining_ia_gb = [ia_base.ia_gb - archive_gb, 0.0].max
        std_gb = ia_base.standard_gb

        archive_read_gb = archive_gb * profile[:cold_read_fraction] * 0.5
        total_non_std_read_gb = (ia_base.ia_read_gb * 0.9) + archive_read_gb

        storage_cost = (std_gb * pricing[:standard]) +
                       (remaining_ia_gb * pricing[:ia]) +
                       (archive_gb * pricing[:archive])
        access_cost = (total_non_std_read_gb * pricing[:read]) +
                      (total_non_std_read_gb * 0.25 * pricing[:write])
        total_cost = storage_cost + access_cost

        build_scenario_cost(
          name: "ia_#{ia_days}d_archive_#{archive_days}d",
          label: "Standard + IA (#{ia_days}d) + Archive (#{archive_days}d)",
          ia_days: ia_days,
          archive_days: archive_days,
          std_gb: std_gb,
          ia_gb: remaining_ia_gb,
          archive_gb: archive_gb,
          ia_read_gb: total_non_std_read_gb,
          storage_cost: storage_cost,
          access_cost: access_cost,
          total_cost: total_cost,
          baseline_usd: baseline_usd
        )
      end

      def build_scenario_cost(name:, label:, ia_days:, archive_days:, std_gb:, ia_gb:, archive_gb:,
                              ia_read_gb:, storage_cost:, access_cost:, total_cost:, baseline_usd:)
        rounded_total = total_cost.round(2)
        monthly_savings = (baseline_usd - rounded_total).round(2)
        savings_pct = baseline_usd.positive? ? ((monthly_savings / baseline_usd) * 100.0).round(1) : 0.0

        ScenarioCost.new(
          name: name,
          label: label,
          transition_to_ia_days: ia_days,
          transition_to_ia_policy: ia_days ? TRANSITION_POLICY_NAMES[ia_days] : nil,
          transition_to_archive_days: archive_days,
          transition_to_archive_policy: archive_days ? TRANSITION_POLICY_NAMES[archive_days] : nil,
          standard_gb: std_gb.round(2),
          ia_gb: ia_gb.round(2),
          archive_gb: archive_gb.round(2),
          ia_read_gb: ia_read_gb.round(2),
          storage_cost_usd: storage_cost.round(2),
          access_cost_usd: access_cost.round(2),
          total_monthly_usd: rounded_total,
          monthly_savings_usd: monthly_savings,
          annual_savings_usd: (monthly_savings * 12.0).round(2),
          savings_pct: savings_pct
        )
      end

      def resolve_effective_archive_days(ia_days)
        return @archive_days if @archive_days >= ia_days

        CANDIDATE_ARCHIVE_DAYS.find { |d| d >= ia_days } || 90
      end

      def build_dsl_snippet(mount_name, best_ia, best_archive)
        safe_name = mount_name.to_s.gsub(/[^a-zA-Z0-9_]/, '_')
        safe_name = 'shared_storage' if safe_name.empty?
        use_archive = best_archive.total_monthly_usd < best_ia.total_monthly_usd

        lines = ["efs_mount :#{safe_name} do"]
        lines << '  lifecycle_policies do'
        lines << "    transition_to_ia '#{best_ia.transition_to_ia_policy}'"
        lines << "    transition_to_archive '#{best_archive.transition_to_archive_policy}'" if use_archive
        lines << '  end'
        lines << 'end'
        "#{lines.join("\n")}\n"
      end

      def build_error_report(diagnostics)
        Report.new(
          target_name: @target_name || '-',
          file_system_id: nil,
          region: region,
          storage_class: @storage_class,
          data_source: 'aws',
          total_gb: 0.0,
          current_standard_gb: 0.0,
          current_ia_gb: 0.0,
          current_archive_gb: 0.0,
          access_pattern: @access_pattern,
          hot_ratio_pct: 0.0,
          pricing: self.class.pricing_for(region: region, storage_class: @storage_class),
          standard_only_scenario: nil,
          recommended_ia_scenario: nil,
          recommended_archive_scenario: nil,
          ia_day_scenarios: [],
          dsl_snippet: '',
          diagnostics: diagnostics
        )
      end

      def normalize_optional_positive_float(val, flag)
        return nil if val.nil? || val.to_s.strip.empty?

        num = Float(val)
        raise ArgumentError, "Invalid #{flag} '#{val}'. Must be a positive number." unless num.positive?

        num
      rescue TypeError, ArgumentError => e
        raise e if e.message.include?("Invalid #{flag}")

        raise ArgumentError, "Invalid #{flag} '#{val}'. Expected numeric GB value."
      end

      def normalize_optional_non_negative_float(val, flag)
        return nil if val.nil? || val.to_s.strip.empty?

        num = Float(val)
        raise ArgumentError, "Invalid #{flag} '#{val}'. Must be >= 0." if num.negative?

        num
      rescue TypeError, ArgumentError => e
        raise e if e.message.include?("Invalid #{flag}")

        raise ArgumentError, "Invalid #{flag} '#{val}'. Expected numeric GB value."
      end

      def normalize_optional_percentage(val, flag)
        return nil if val.nil? || val.to_s.strip.empty?

        num = Float(val)
        raise ArgumentError, "Invalid #{flag} '#{val}'. Must be between 0 and 100." unless num.between?(0.0, 100.0)

        num
      rescue TypeError, ArgumentError => e
        raise e if e.message.include?("Invalid #{flag}")

        raise ArgumentError, "Invalid #{flag} '#{val}'. Expected percentage (0-100)."
      end
    end
  end
end
