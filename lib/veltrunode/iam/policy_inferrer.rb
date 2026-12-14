# frozen_string_literal: true

require 'json'
require_relative 'sdk_action_catalog'
require_relative 'source_analyzer'
require_relative '../diagnostics/diagnostic'
require_relative '../model/capability_expander'

module Veltrunode
  module IAM
    # 関数単位の IAM 最小権限推論・差分監査結果を表す値オブジェクト
    class FunctionInferenceResult
      attr_reader :function_name,
                  :language,
                  :analyzed_files,
                  :detected_calls,
                  :inferred_actions,
                  :granted_actions,
                  :missing_actions,
                  :excessive_actions,
                  :wildcard_actions,
                  :inferred_statements,
                  :diagnostics

      def initialize(
        function_name:,
        language: nil,
        analyzed_files: [],
        detected_calls: [],
        inferred_actions: [],
        granted_actions: [],
        missing_actions: [],
        excessive_actions: [],
        wildcard_actions: [],
        inferred_statements: [],
        diagnostics: []
      )
        @function_name = function_name.to_s.freeze
        @language = language&.to_sym
        @analyzed_files = Array(analyzed_files).map(&:to_s).freeze
        @detected_calls = Array(detected_calls).freeze
        @inferred_actions = Array(inferred_actions).map(&:to_s).uniq.sort.freeze
        @granted_actions = Array(granted_actions).map(&:to_s).uniq.sort.freeze
        @missing_actions = Array(missing_actions).map(&:to_s).uniq.sort.freeze
        @excessive_actions = Array(excessive_actions).map(&:to_s).uniq.sort.freeze
        @wildcard_actions = Array(wildcard_actions).map(&:to_s).uniq.sort.freeze
        @inferred_statements = Array(inferred_statements).freeze
        @diagnostics = Array(diagnostics).freeze
        freeze
      end

      def inferred_policy
        {
          'Version' => '2012-10-17',
          'Statement' => @inferred_statements
        }
      end

      def to_policy_json(pretty: true)
        pretty ? JSON.pretty_generate(inferred_policy) : JSON.generate(inferred_policy)
      end

      def missing_permissions?
        !@missing_actions.empty?
      end

      def excessive_permissions?
        !@excessive_actions.empty?
      end

      def least_privilege_compliant?
        !missing_permissions? && !excessive_permissions?
      end

      def to_h
        {
          'function' => @function_name,
          'language' => @language&.to_s,
          'analyzed_files' => @analyzed_files,
          'inferred_actions' => @inferred_actions,
          'granted_actions' => @granted_actions,
          'missing_actions' => @missing_actions,
          'excessive_actions' => @excessive_actions,
          'wildcard_actions' => @wildcard_actions,
          'compliant' => least_privilege_compliant?,
          'detected_calls' => @detected_calls.map(&:to_h),
          'inferred_policy' => inferred_policy
        }
      end
    end

    # アプリケーション全体の IAM 最小権限推論・監査レポート
    class ApplicationInferenceReport
      attr_reader :application_name, :functions, :diagnostics

      def initialize(application_name:, functions: [], diagnostics: [])
        @application_name = application_name.to_s.freeze
        @functions = Array(functions).freeze
        @diagnostics = Array(diagnostics).freeze
        freeze
      end

      def compliant?
        @functions.all?(&:least_privilege_compliant?)
      end

      def inferred_statements_by_function
        @functions.each_with_object({}) do |fn_res, memo|
          memo[fn_res.function_name] = fn_res.inferred_statements unless fn_res.inferred_statements.empty?
        end
      end

      def to_h
        {
          'application' => @application_name,
          'compliant' => compliant?,
          'functions' => @functions.map(&:to_h),
          'diagnostics' => @diagnostics.map(&:to_h)
        }
      end
    end

    # 静的解析結果から最小権限 IAM Policy を自動生成し、
    # 付与済み権限との過不足を監査して警告診断を出力するエンジン
    class PolicyInferrer
      CODE_MISSING_ACTION = 'VLT-IAM-MISSING-ACTION'
      CODE_EXCESSIVE_ACTION = 'VLT-IAM-EXCESSIVE-ACTION'

      # Lambda 実行ロールに標準付与されるため不足対象から除外する基本ログアクション
      BASELINE_LAMBDA_ACTIONS = %w[
        logs:CreateLogStream
        logs:PutLogEvents
      ].freeze

      class << self
        def infer_application(application, source_dir:, function_names: nil, infer_resources: true,
                              respect_auto_infer: false)
          new(
            source_dir: source_dir,
            region: application.respond_to?(:region) ? application.region : nil,
            account: application.respond_to?(:account_constraint) ? application.account_constraint : nil,
            infer_resources: infer_resources
          ).infer_application(
            application,
            function_names: function_names,
            respect_auto_infer: respect_auto_infer
          )
        end

        def infer_function(function, source_dir:, region: nil, account: nil, infer_resources: true,
                           respect_auto_infer: false)
          new(
            source_dir: source_dir,
            region: region,
            account: account,
            infer_resources: infer_resources
          ).infer_function(function, respect_auto_infer: respect_auto_infer)
        end

        def build_policy_from_calls(detected_calls, region: nil, account: nil, infer_resources: true,
                                    resource_overrides: {})
          inferrer = new(
            source_dir: Dir.pwd,
            region: region,
            account: account,
            infer_resources: infer_resources
          )
          statements = inferrer.build_statements(detected_calls, resource_overrides: resource_overrides)
          {
            'Version' => '2012-10-17',
            'Statement' => statements
          }
        end
      end

      def initialize(source_dir:, region: nil, account: nil, infer_resources: true)
        @source_dir = File.expand_path(source_dir.to_s)
        @region = region&.to_s
        @account = account&.to_s
        @infer_resources = infer_resources ? true : false
        @analyzer = SourceAnalyzer.new(source_dir: @source_dir)
      end

      def infer_application(application, function_names: nil, respect_auto_infer: false)
        target_names = Array(function_names).map(&:to_s).reject(&:empty?)
        fns = Array(application.respond_to?(:functions) ? application.functions : [])
        fns = fns.select { |fn| target_names.include?(fn.logical_name.to_s) } unless target_names.empty?

        results = fns.map { |fn| infer_function(fn, respect_auto_infer: respect_auto_infer) }
        all_diags = results.flat_map(&:diagnostics)

        ApplicationInferenceReport.new(
          application_name: application.respond_to?(:name) ? application.name : 'application',
          functions: results,
          diagnostics: all_diags
        )
      end

      def infer_function(function, respect_auto_infer: false)
        fn_name = function.respond_to?(:logical_name) ? function.logical_name.to_s : function.to_s
        analysis = @analyzer.analyze_function(function)

        infer_cfg = extract_infer_config(function)
        overrides = infer_cfg[:resources] || {}
        use_res_hints = infer_cfg.key?(:infer_resources) ? infer_cfg[:infer_resources] : @infer_resources

        inferred_actions = analysis.inferred_actions
        statements = build_statements(
          analysis.detected_calls,
          resource_overrides: overrides,
          infer_resources: use_res_hints
        )

        granted_actions = collect_granted_actions(function)
        auto_ref_actions = collect_dynamic_reference_actions(function)

        # 解析対象ファイルが 0 件の場合（未存在・コンテナイメージ等）は差分診断を行わない
        if analysis.analyzed_files.empty?
          return FunctionInferenceResult.new(
            function_name: fn_name,
            language: analysis.language,
            analyzed_files: [],
            detected_calls: [],
            inferred_actions: [],
            granted_actions: granted_actions,
            inferred_statements: []
          )
        end

        auto_applied = respect_auto_infer && infer_cfg[:enabled] && infer_cfg[:mode] != 'warn_only'

        missing_actions = compute_missing_actions(
          inferred_actions,
          granted_actions + auto_ref_actions,
          auto_applied: auto_applied
        )
        wildcard_actions = granted_actions.select { |a| SdkActionCatalog.wildcard_action?(a) }
        excessive_actions = compute_excessive_actions(
          inferred_actions,
          granted_actions,
          wildcard_actions: wildcard_actions,
          replace_mode: auto_applied && infer_cfg[:mode] == 'replace'
        )

        diagnostics = build_diagnostics(
          fn_name: fn_name,
          detected_calls: analysis.detected_calls,
          inferred_actions: inferred_actions,
          granted_actions: granted_actions,
          missing_actions: missing_actions,
          excessive_actions: excessive_actions,
          wildcard_actions: wildcard_actions,
          inferred_statements: statements
        )

        FunctionInferenceResult.new(
          function_name: fn_name,
          language: analysis.language,
          analyzed_files: analysis.analyzed_files,
          detected_calls: analysis.detected_calls,
          inferred_actions: inferred_actions,
          granted_actions: granted_actions,
          missing_actions: missing_actions,
          excessive_actions: excessive_actions,
          wildcard_actions: wildcard_actions,
          inferred_statements: statements,
          diagnostics: diagnostics
        )
      end

      def build_statements(detected_calls, resource_overrides: {}, infer_resources: @infer_resources)
        return [] if detected_calls.nil? || detected_calls.empty?

        # アクションごとに呼び出し元リストを集約
        calls_by_action = Hash.new { |h, k| h[k] = [] }
        detected_calls.each do |call|
          call.iam_actions.each { |action| calls_by_action[action] << call }
        end

        # (service, resources) キーごとにアクションを集約してステートメント数を最適化
        grouped = Hash.new { |h, k| h[k] = [] }
        calls_by_action.keys.sort.each do |action|
          service = action.split(':', 2).first
          resources = resolve_resources_for_action(
            action: action,
            service: service,
            calls: calls_by_action[action],
            overrides: resource_overrides,
            infer_resources: infer_resources
          )
          grouped[[service, resources]] << action
        end

        sid_counts = Hash.new(0)
        grouped.keys.sort_by { |(svc, res)| [svc, res] }.map do |(svc, res)|
          base_sid = build_statement_sid(svc, grouped[[svc, res]])
          sid_counts[base_sid] += 1
          sid = sid_counts[base_sid] == 1 ? base_sid : "#{base_sid}#{sid_counts[base_sid]}"

          {
            'Sid' => sid,
            'Effect' => 'Allow',
            'Action' => grouped[[svc, res]].uniq.sort,
            'Resource' => res
          }
        end
      end

      private

      def extract_infer_config(function)
        return { enabled: false, mode: nil, resources: {} } unless function.respond_to?(:infer_permissions)

        raw = function.infer_permissions
        case raw
        when true
          { enabled: true, mode: 'replace', resources: {} }
        when Hash
          enabled = raw.key?('enabled') ? raw['enabled'] : true
          res = raw['resources'].is_a?(Hash) ? raw['resources'] : {}
          cfg = {
            enabled: enabled ? true : false,
            mode: (raw['mode'] || 'replace').to_s,
            resources: res
          }
          cfg[:infer_resources] = raw['infer_resources'] if raw.key?('infer_resources')
          cfg
        else
          { enabled: false, mode: nil, resources: {} }
        end
      end

      def collect_granted_actions(function)
        actions = []

        if function.respond_to?(:iam_capabilities)
          caps = Array(function.iam_capabilities)
          unless caps.empty?
            expander = Model::CapabilityExpander.new(
              stage: 'dev',
              region: @region || 'ap-northeast-1',
              account: @account
            )

            caps.each do |cap|
              stmts = expander.expand(cap)
              stmts.each { |stmt| actions.concat(Array(stmt['Action']).map(&:to_s)) }
            rescue StandardError
              # 不正なケーパビリティは既存バリデーションに委譲し、ここでは安全にスキップ
              next
            end
          end
        end

        actions.uniq.sort
      end

      def collect_dynamic_reference_actions(function)
        return [] unless function.respond_to?(:dynamic_references?) && function.dynamic_references?

        function.dynamic_references.flat_map { |ref| Array(ref.required_iam_actions).map(&:to_s) }.uniq.sort
      end

      def compute_missing_actions(inferred_actions, granted_actions, auto_applied:)
        return [] if auto_applied

        inferred_actions.reject do |req|
          next true if BASELINE_LAMBDA_ACTIONS.include?(req)

          granted_actions.any? { |granted| SdkActionCatalog.action_matches?(granted, req) }
        end
      end

      def compute_excessive_actions(inferred_actions, granted_actions, wildcard_actions:, replace_mode:)
        return [] if granted_actions.empty? || replace_mode

        excessive = wildcard_actions.dup
        granted_actions.each do |granted|
          next if SdkActionCatalog.wildcard_action?(granted)
          next if inferred_actions.any? { |req| req.casecmp?(granted) }

          excessive << granted
        end
        excessive.uniq.sort
      end

      def build_diagnostics(
        fn_name:,
        detected_calls:,
        inferred_actions:,
        granted_actions:,
        missing_actions:,
        excessive_actions:,
        wildcard_actions:,
        inferred_statements:
      )
        diags = []
        policy_doc = { 'Version' => '2012-10-17', 'Statement' => inferred_statements }

        unless missing_actions.empty?
          call_sites = detected_calls
                       .select { |c| c.iam_actions.intersect?(missing_actions) }
                       .map { |c| "#{c.file}:#{c.line} (#{c.service}.#{c.sdk_method})" }
                       .uniq

          diags << Diagnostics::Diagnostic.new(
            code: CODE_MISSING_ACTION,
            severity: :warning,
            summary: "Function '#{fn_name}' invokes AWS SDK actions not granted in its IAM policy: " \
                     "#{missing_actions.join(', ')}.",
            suggested_action: "Add the required least-privilege actions [#{missing_actions.join(', ')}] " \
                              "to function '#{fn_name}' via `permit { allow actions: ... }` " \
                              'or enable `infer_permissions true`.',
            evidence: {
              'function' => fn_name,
              'missing_actions' => missing_actions,
              'inferred_actions' => inferred_actions,
              'granted_actions' => granted_actions,
              'call_sites' => call_sites,
              'suggested_policy' => policy_doc
            }
          )
        end

        unless excessive_actions.empty?
          summary = build_excessive_summary(fn_name, excessive_actions, wildcard_actions)
          action_guide = build_excessive_guide(fn_name, inferred_actions, wildcard_actions, excessive_actions)

          diags << Diagnostics::Diagnostic.new(
            code: CODE_EXCESSIVE_ACTION,
            severity: :warning,
            summary: summary,
            suggested_action: action_guide,
            evidence: {
              'function' => fn_name,
              'excessive_actions' => excessive_actions,
              'wildcard_actions' => wildcard_actions,
              'inferred_actions' => inferred_actions,
              'granted_actions' => granted_actions,
              'suggested_policy' => policy_doc
            }
          )
        end

        diags
      end

      def build_excessive_summary(fn_name, excessive_actions, wildcard_actions)
        if wildcard_actions.any?
          "Function '#{fn_name}' grants overly broad or unused IAM permissions " \
            "(wildcards: #{wildcard_actions.join(', ')}; excessive: #{excessive_actions.join(', ')})."
        else
          "Function '#{fn_name}' grants IAM actions not detected in its source code: " \
            "#{excessive_actions.join(', ')}."
        end
      end

      def build_excessive_guide(fn_name, inferred_actions, wildcard_actions, excessive_actions)
        if !inferred_actions.empty? && wildcard_actions.any?
          "Replace wildcard permissions (#{wildcard_actions.join(', ')}) on function '#{fn_name}' " \
            "with only the inferred least-privilege actions: [#{inferred_actions.join(', ')}], " \
            'or enable `infer_permissions true`.'
        elsif !inferred_actions.empty?
          "Narrow IAM permissions on function '#{fn_name}' to only the detected actions: " \
            "[#{inferred_actions.join(', ')}] (remove unused: #{excessive_actions.join(', ')})."
        else
          "Remove unused IAM actions (#{excessive_actions.join(', ')}) from function '#{fn_name}' " \
            'if no AWS SDK calls require them.'
        end
      end

      def resolve_resources_for_action(action:, service:, calls:, overrides:, infer_resources:)
        return ['*'] if SdkActionCatalog::GLOBAL_WILDCARD_ACTIONS.include?(action)

        override = overrides[action] || overrides[service] || overrides[service.to_sym]
        return Array(override).map(&:to_s).uniq.sort if override && !Array(override).empty?

        return ['*'] unless infer_resources

        hints = calls.map(&:resource_hint)
        # 1 つでも動的（ヒントなし）な呼び出しが含まれる場合は安全のため '*' とする
        return ['*'] if hints.empty? || hints.any?(&:nil?)

        arns = hints.filter_map { |h| hint_to_arn(action, h) }.uniq.sort
        arns.empty? ? ['*'] : arns
      end

      def hint_to_arn(action, hint)
        type = hint['type']
        val = hint['value']
        return nil if val.nil? || val.empty?

        case type
        when 's3_bucket'
          SdkActionCatalog.s3_arn_for_action(action, val)
        when 'arn'
          val
        when 'dynamodb_table'
          return nil unless @region && @account

          "arn:aws:dynamodb:#{@region}:#{@account}:table/#{val}"
        when 'ssm_parameter'
          return nil unless @region && @account

          param_path = val.sub(%r{\A/}, '')
          "arn:aws:ssm:#{@region}:#{@account}:parameter/#{param_path}"
        end
      end

      def build_statement_sid(service, actions)
        svc_part = service.gsub(/[^a-zA-Z0-9]/, '').capitalize
        suffix = if actions.all? { |a| SdkActionCatalog::S3_BUCKET_LEVEL_ACTIONS.include?(a) }
                   'Bucket'
                 else
                   ''
                 end
        "Inferred#{svc_part}#{suffix}LeastPrivilege"
      end
    end
  end
end
