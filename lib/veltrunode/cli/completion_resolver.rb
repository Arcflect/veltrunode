# frozen_string_literal: true

module Veltrunode
  class CLI
    # Veltrunodefile を解析し、シェルタブ補完用の動的候補
    # （関数名、ステージ名、Layer 名、EFS マウント名、スケジュール名、スタック名等）を抽出するリゾルバ。
    #
    # 編集中で構文エラーや未設定の環境変数が含まれる Veltrunodefile であっても、
    # 静的スキャンへフォールバックして安全かつ高速に候補を返却する。
    class CompletionResolver
      DEFAULT_STAGES = %w[dev staging prod].freeze
      SUPPORTED_KINDS = %w[
        functions
        stages
        layers
        mounts
        schedules
        stacks
        vpcs
        efs_targets
        layer_targets
      ].freeze

      IDENT_CAPTURE = /(?::([a-zA-Z0-9_-]+)|['"]([a-zA-Z0-9_-]+)['"])/

      MOUNT_KEYWORDS = 'efs_mount|efs|managed_access_point|managed_file_system|efs_file_system|file_system'

      # 静的フォールバック解析用パターン（編集中・ENV未設定時でも候補抽出可能にする）
      STATIC_PATTERNS = {
        functions: /^\s*function\s+#{IDENT_CAPTURE}/,
        stages: /^\s*(?:stage|stage_policy|policy|policy_pack|blue_stage|green_stage)\s+#{IDENT_CAPTURE}/,
        layers: /^\s*layer\s+#{IDENT_CAPTURE}/,
        mounts: /^\s*(?:#{MOUNT_KEYWORDS})\s+#{IDENT_CAPTURE}/,
        schedules: /^\s*schedule\s+#{IDENT_CAPTURE}/,
        stacks: /^\s*stack\s+#{IDENT_CAPTURE}/,
        vpcs: /^\s*(?:vpc|vpc_helper|network)\s+#{IDENT_CAPTURE}/
      }.freeze

      class << self
        def resolve(kind, file_path: 'Veltrunodefile', prefix: nil)
          new(file_path: file_path).resolve(kind, prefix: prefix)
        end

        def resolve_all(file_path: 'Veltrunodefile')
          new(file_path: file_path).resolve_all
        end
      end

      attr_reader :file_path

      def initialize(file_path: 'Veltrunodefile')
        path = file_path.to_s.strip
        @file_path = path.empty? ? 'Veltrunodefile' : path
      end

      def resolve(kind, prefix: nil)
        normalized = kind.to_s.strip.downcase
        return [] unless SUPPORTED_KINDS.include?(normalized)

        candidates = resolve_candidates_for(normalized)
        filter_by_prefix(candidates, prefix)
      end

      def resolve_all
        data = extract_data
        {
          'functions' => data[:functions],
          'stages' => data[:stages].empty? ? DEFAULT_STAGES : data[:stages],
          'layers' => data[:layers],
          'mounts' => data[:mounts],
          'schedules' => data[:schedules],
          'stacks' => data[:stacks],
          'vpcs' => data[:vpcs]
        }
      end

      private

      def resolve_candidates_for(kind)
        data = extract_data
        case kind
        when 'functions' then data[:functions]
        when 'stages' then data[:stages].empty? ? DEFAULT_STAGES : data[:stages]
        when 'layers' then data[:layers]
        when 'mounts' then data[:mounts]
        when 'schedules' then data[:schedules]
        when 'stacks' then data[:stacks]
        when 'vpcs' then data[:vpcs]
        when 'efs_targets' then (data[:mounts] + data[:functions]).uniq
        when 'layer_targets' then (data[:layers] + data[:functions]).uniq
        else []
        end
      end

      def extract_data
        @extract_data ||= begin
          abs_path = File.expand_path(@file_path)
          if File.file?(abs_path)
            extract_from_application(abs_path) || extract_statically(abs_path)
          else
            empty_data
          end
        end
      end

      def extract_from_application(abs_path)
        app = Veltrunode.load_file(abs_path)
        return nil unless app

        functions = collect_names(app.functions, :logical_name)
        layers = collect_names(app.layers, :name)
        mounts = collect_names(app.mounts, :symbolic_name)
        schedules = collect_names(app.schedules, :name)
        stacks = app.respond_to?(:stacks) ? collect_names(app.stacks, :name) : []
        vpcs = app.respond_to?(:vpcs) ? collect_names(app.vpcs, :name) : []
        stages = collect_stages_from_app(app, abs_path)

        # マルチスタック構成の場合、各スタック内に定義された関数・Layer・マウント・スケジュールも集約する
        if app.respond_to?(:stacks) && !Array(app.stacks).empty?
          Array(app.stacks).each do |st|
            functions.concat(collect_names(st.functions, :logical_name)) if st.respond_to?(:functions)
            layers.concat(collect_names(st.layers, :name)) if st.respond_to?(:layers)
            mounts.concat(collect_names(st.mounts, :symbolic_name)) if st.respond_to?(:mounts)
            schedules.concat(collect_names(st.schedules, :name)) if st.respond_to?(:schedules)
          end
        end

        {
          functions: functions.uniq,
          stages: stages.uniq,
          layers: layers.uniq,
          mounts: mounts.uniq,
          schedules: schedules.uniq,
          stacks: stacks.uniq,
          vpcs: vpcs.uniq
        }
      rescue StandardError, SyntaxError
        nil
      end

      def collect_stages_from_app(app, abs_path)
        stages = []
        stages << app.stage.to_s if app.respond_to?(:stage) && !app.stage.to_s.strip.empty?

        if app.respond_to?(:policies) && app.policies
          Array(app.policies).each do |pol|
            st = pol.respond_to?(:stage) ? pol.stage.to_s.strip : ''
            stages << st unless st.empty?
          end
        end

        if app.respond_to?(:blue_green?) && app.blue_green?
          bg = app.blue_green
          stages << bg.blue_stage.to_s if bg.respond_to?(:blue_stage) && !bg.blue_stage.to_s.strip.empty?
          stages << bg.green_stage.to_s if bg.respond_to?(:green_stage) && !bg.green_stage.to_s.strip.empty?
        end

        # 静的スキャンで拾える追加ステージ名（policy / stage 定義等）もマージ
        static = extract_statically(abs_path)
        stages.concat(static[:stages])
        stages.reject(&:empty?).uniq
      end

      def extract_statically(abs_path)
        content = File.read(abs_path)
        result = empty_data

        content.each_line do |line|
          stripped = line.lstrip
          next if stripped.start_with?('#')

          STATIC_PATTERNS.each do |key, pattern|
            match = line.match(pattern)
            next unless match

            name = (match[1] || match[2]).to_s.strip
            result[key] << name unless name.empty?
          end

          # stage: / stages: キーワード引数の値も抽出
          extract_inline_stages(line, result[:stages])
        end

        result.transform_values(&:uniq)
      rescue StandardError
        empty_data
      end

      def extract_inline_stages(line, stages)
        if (m = line.match(/\bstage:\s*(?::([a-zA-Z0-9_-]+)|['"]([a-zA-Z0-9_-]+)['"])/))
          val = (m[1] || m[2]).to_s.strip
          stages << val unless val.empty?
        end

        return unless (arr_match = line.match(/\b(?:stages|only|except):\s*\[([^\]]+)\]/))

        arr_match[1].scan(/(?::([a-zA-Z0-9_-]+)|['"]([a-zA-Z0-9_-]+)['"])/).each do |pair|
          val = (pair[0] || pair[1]).to_s.strip
          stages << val unless val.empty?
        end
      end

      def collect_names(collection, attr_name)
        return [] if collection.nil?

        items = collection.is_a?(Hash) ? collection.values : Array(collection)
        items.filter_map do |item|
          val = item.respond_to?(attr_name) ? item.public_send(attr_name) : item
          str = val.to_s.strip
          str.empty? ? nil : str
        end
      end

      def filter_by_prefix(candidates, prefix)
        pref = prefix.to_s
        return candidates if pref.empty?

        candidates.select { |c| c.start_with?(pref) }
      end

      def empty_data
        {
          functions: [],
          stages: [],
          layers: [],
          mounts: [],
          schedules: [],
          stacks: [],
          vpcs: []
        }
      end
    end
  end
end
