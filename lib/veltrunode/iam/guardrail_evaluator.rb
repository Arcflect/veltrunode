# frozen_string_literal: true

require_relative 'guardrail_policy'
require_relative 'sdk_action_catalog'
require_relative '../diagnostics/diagnostic'
require_relative '../model/capability_expander'

module Veltrunode
  module IAM
    # 組織 SCP / ガードレール定義に対して Application とコンパイル予定リソースを評価し、
    # コンプライアンス違反のエラーコード・詳細エビデンス・修正ガイドを生成するエンジン
    class GuardrailEvaluator
      CODE_FILE = 'VLT-IAM-SCP-FILE'
      CODE_REGION = 'VLT-IAM-SCP-REGION'
      CODE_TAG = 'VLT-IAM-SCP-TAG'
      CODE_RESOURCE = 'VLT-IAM-SCP-RESOURCE'
      CODE_ACTION = 'VLT-IAM-SCP-ACTION'
      CODE_ACCOUNT = 'VLT-IAM-SCP-ACCOUNT'
      CODE_RUNTIME = 'VLT-IAM-SCP-RUNTIME'

      EvaluationReport = Struct.new(:policy, :diagnostics, :checked_resources, keyword_init: true) do
        def compliant?
          diagnostics.none? { |d| d.severity == :error }
        end

        def errors_count
          diagnostics.count { |d| d.severity == :error }
        end

        def warnings_count
          diagnostics.count { |d| d.severity == :warning }
        end

        def to_h
          {
            'policy' => policy&.to_h,
            'compliant' => compliant?,
            'errors_count' => errors_count,
            'warnings_count' => warnings_count,
            'checked_resources_count' => Array(checked_resources).size,
            'checked_resources' => Array(checked_resources),
            'diagnostics' => diagnostics.map(&:to_h)
          }
        end
      end

      class << self
        # CLI オプション / 環境変数 / Application DSL / プロジェクト既定ファイルから
        # 適用対象の GuardrailPolicy を解決し、評価を実行する
        def evaluate_application(application, source_dir: nil, guardrails_path: nil, policy: nil)
          resolved_policy, load_diagnostics = resolve_policy(
            application,
            source_dir: source_dir,
            guardrails_path: guardrails_path,
            explicit_policy: policy
          )

          unless load_diagnostics.empty?
            return EvaluationReport.new(
              policy: resolved_policy,
              diagnostics: load_diagnostics.freeze,
              checked_resources: [].freeze
            )
          end

          if resolved_policy.nil? || resolved_policy.empty?
            return EvaluationReport.new(policy: nil, diagnostics: [].freeze, checked_resources: [].freeze)
          end

          new(resolved_policy).evaluate(application)
        end

        def resolve_policy(application, source_dir: nil, guardrails_path: nil, explicit_policy: nil)
          policies = []
          diagnostics = []

          policies << explicit_policy if explicit_policy.is_a?(GuardrailPolicy)

          # 1. Application DSL の guardrails 設定
          collect_application_guardrails(application, source_dir, policies, diagnostics)

          # 2. CLI 明示パス (--guardrails / --scp) または環境変数 (VELTRUNODE_GUARDRAILS_FILE)
          external_path = guardrails_path || GuardrailPolicy.env_guardrails_path
          if external_path && !external_path.to_s.strip.empty?
            resolved_path = resolve_file_path(external_path, source_dir)
            load_into(resolved_path, policies, diagnostics)
          elsif policies.empty? && source_dir
            # 3. プロジェクト既定ファイル (.veltrunode/guardrails.yml 等) が存在すれば自動適用
            discovered = GuardrailPolicy.discover_default_file(source_dir)
            load_into(discovered, policies, diagnostics) if discovered
          end

          [GuardrailPolicy.merge(policies), diagnostics]
        end

        private

        def collect_application_guardrails(application, source_dir, policies, diagnostics)
          return unless application.respond_to?(:guardrails) && application.guardrails

          entries = application.guardrails.is_a?(Array) ? application.guardrails : [application.guardrails]
          entries.compact.each do |entry|
            case entry
            when GuardrailPolicy
              policies << entry
            when Hash
              policies << GuardrailPolicy.from_hash(entry, source_path: 'Veltrunodefile')
            when String, Symbol
              resolved = resolve_file_path(entry.to_s, source_dir)
              load_into(resolved, policies, diagnostics)
            end
          rescue GuardrailPolicy::LoadError => e
            diagnostics << build_load_error_diagnostic(e)
          end
        end

        def resolve_file_path(path_str, source_dir)
          return path_str if File.absolute_path?(path_str) || source_dir.nil? || source_dir.to_s.strip.empty?

          rel_to_source = File.expand_path(path_str, source_dir.to_s)
          return rel_to_source if File.file?(rel_to_source)

          File.expand_path(path_str)
        end

        def load_into(path, policies, diagnostics)
          policies << GuardrailPolicy.load_file(path)
        rescue GuardrailPolicy::LoadError => e
          diagnostics << build_load_error_diagnostic(e)
        end

        def build_load_error_diagnostic(error)
          Diagnostics::Diagnostic.new(
            code: CODE_FILE,
            severity: :error,
            summary: error.message,
            suggested_action: 'Check the guardrail policy file path and YAML/JSON syntax, ' \
                              'or generate a starter file with `veltrunode guardrails init`.',
            source_path: error.source_path,
            evidence: {
              'policy_violation' => true,
              'guardrail_rule' => 'file_load',
              'file' => error.source_path
            }.compact
          )
        end
      end

      attr_reader :policy

      def initialize(policy)
        @policy = policy
      end

      def evaluate(application)
        unless @policy.applies_to_stage?(application.stage)
          return EvaluationReport.new(policy: @policy, diagnostics: [].freeze, checked_resources: [].freeze)
        end

        diagnostics = []
        checked_resources = extract_compiled_resources(application)

        evaluate_region(application, diagnostics)
        evaluate_account(application, diagnostics)
        evaluate_required_tags(application, diagnostics)
        evaluate_denied_resources(application, checked_resources, diagnostics)
        evaluate_denied_actions(application, diagnostics)
        evaluate_allowed_runtimes(application, diagnostics)

        EvaluationReport.new(
          policy: @policy,
          diagnostics: diagnostics.freeze,
          checked_resources: checked_resources.freeze
        )
      end

      private

      def evaluate_region(application, diagnostics)
        region = application.region.to_s.strip
        return if region.empty?

        if !@policy.allowed_regions.empty? && !@policy.allowed_regions.include?(region)
          diagnostics << build_violation(
            code: CODE_REGION,
            rule: 'allowed_regions',
            summary: "Region '#{region}' is not allowed by organization guardrail '#{@policy.name}' " \
                     "(allowed: #{@policy.allowed_regions.join(', ')}).",
            suggested_action: 'Change `aws region:` in Veltrunodefile to one of the approved regions: ' \
                              "#{@policy.allowed_regions.join(', ')}.",
            evidence: {
              'region' => region,
              'allowed_regions' => @policy.allowed_regions
            }
          )
        end

        return unless @policy.denied_regions.include?(region)

        diagnostics << build_violation(
          code: CODE_REGION,
          rule: 'denied_regions',
          summary: "Region '#{region}' is explicitly prohibited by organization guardrail '#{@policy.name}'.",
          suggested_action: "Migrate deployment away from prohibited region '#{region}' " \
                            'to an organization-approved AWS region.',
          evidence: {
            'region' => region,
            'denied_regions' => @policy.denied_regions
          }
        )
      end

      def evaluate_account(application, diagnostics)
        return if @policy.allowed_accounts.empty?

        account = application.account_constraint.to_s.strip
        if account.empty?
          diagnostics << build_violation(
            code: CODE_ACCOUNT,
            rule: 'allowed_accounts',
            summary: "Application '#{application.name}' must declare an approved AWS account_constraint " \
                     "under organization guardrail '#{@policy.name}'.",
            suggested_action: "Configure `aws account: '#{@policy.allowed_accounts.first}'` " \
                              "(approved accounts: #{@policy.allowed_accounts.join(', ')}).",
            evidence: {
              'account' => nil,
              'allowed_accounts' => @policy.allowed_accounts
            }
          )
        elsif !@policy.allowed_accounts.include?(account)
          diagnostics << build_violation(
            code: CODE_ACCOUNT,
            rule: 'allowed_accounts',
            summary: "AWS account '#{account}' is not in the approved accounts list of guardrail '#{@policy.name}' " \
                     "(allowed: #{@policy.allowed_accounts.join(', ')}).",
            suggested_action: "Update `aws account:` to one of: #{@policy.allowed_accounts.join(', ')}.",
            evidence: {
              'account' => account,
              'allowed_accounts' => @policy.allowed_accounts
            }
          )
        end
      end

      def evaluate_required_tags(application, diagnostics)
        return if @policy.required_tags.empty?

        app_tags = normalize_tags(application.respond_to?(:tags) ? application.tags : {})

        @policy.required_tags.each do |tag_rule|
          val = find_tag_value(app_tags, tag_rule.key)

          if val.nil? || val.to_s.strip.empty?
            diagnostics << build_violation(
              code: CODE_TAG,
              rule: 'required_tags',
              summary: "Required tag '#{tag_rule.key}' is missing on application '#{application.name}' " \
                       "(guardrail '#{@policy.name}').",
              suggested_action: build_tag_fix_guide(tag_rule),
              evidence: {
                'missing_tag' => tag_rule.key,
                'existing_tags' => app_tags.keys.sort,
                'rule' => tag_rule.to_h
              }
            )
          elsif !tag_rule.matches_value?(val)
            diagnostics << build_violation(
              code: CODE_TAG,
              rule: 'required_tags',
              summary: "Tag '#{tag_rule.key}' has non-compliant value '#{val}' on application '#{application.name}' " \
                       "(guardrail '#{@policy.name}').",
              suggested_action: build_tag_fix_guide(tag_rule),
              evidence: {
                'tag' => tag_rule.key,
                'actual_value' => val.to_s,
                'rule' => tag_rule.to_h
              }
            )
          end
        end
      end

      def evaluate_denied_resources(application, checked_resources, diagnostics)
        return if @policy.denied_resources.empty?

        checked_resources.each do |res|
          res_type = res['type']
          logical_id = res['logical_id']
          matched_pattern = @policy.denied_resources.find { |pat| wildcard_match?(pat, res_type) }
          next unless matched_pattern

          diagnostics << build_violation(
            code: CODE_RESOURCE,
            rule: 'denied_resources',
            summary: "Resource '#{logical_id}' of type '#{res_type}' is prohibited by organization guardrail " \
                     "'#{@policy.name}' (matched rule: '#{matched_pattern}').",
            suggested_action: "Remove or replace resource '#{logical_id}' (#{res_type}) from application " \
                              "'#{application.name}' to comply with organization SCP guardrails.",
            evidence: {
              'logical_id' => logical_id,
              'resource_type' => res_type,
              'matched_rule' => matched_pattern,
              'denied_resources' => @policy.denied_resources
            }
          )
        end
      end

      def evaluate_denied_actions(application, diagnostics)
        return if @policy.denied_actions.empty?

        expander = Model::CapabilityExpander.new(
          stage: 'dev',
          region: application.region,
          account: application.account_constraint
        )

        Array(application.functions).each do |fn|
          actions_to_check = collect_function_actions_for_guardrail(fn, expander)
          actions_to_check.each do |act|
            matched_deny = @policy.denied_actions.find do |deny_pat|
              SdkActionCatalog.action_matches?(deny_pat, act) || SdkActionCatalog.action_matches?(act, deny_pat)
            end
            next unless matched_deny

            diagnostics << build_violation(
              code: CODE_ACTION,
              rule: 'denied_actions',
              summary: "IAM action '#{act}' on function '#{fn.logical_name}' is prohibited by organization " \
                       "guardrail '#{@policy.name}' (matched rule: '#{matched_deny}').",
              suggested_action: "Remove prohibited IAM action '#{act}' from function '#{fn.logical_name}' " \
                                'permit block or dynamic secret/parameter references.',
              evidence: {
                'function' => fn.logical_name,
                'action' => act.to_s,
                'matched_rule' => matched_deny
              }
            )
          end
        end
      end

      def collect_function_actions_for_guardrail(fn, expander)
        actions = []
        Array(fn.iam_capabilities).each do |cap|
          statements = expander.expand(cap)
          statements.each { |stmt| actions.concat(Array(stmt['Action']).map(&:to_s)) }
        rescue StandardError
          next
        end
        if fn.respond_to?(:dynamic_references?) && fn.dynamic_references?
          fn.dynamic_references.each { |ref| actions.concat(Array(ref.required_iam_actions).map(&:to_s)) }
        end
        actions.uniq
      end

      def evaluate_allowed_runtimes(application, diagnostics)
        return if @policy.allowed_runtimes.empty?

        Array(application.functions).each do |fn|
          rt = fn.respond_to?(:runtime) ? fn.runtime.to_s.strip : ''
          next if rt.empty?
          next if @policy.allowed_runtimes.any? { |pat| wildcard_match?(pat, rt) }

          diagnostics << build_violation(
            code: CODE_RUNTIME,
            rule: 'allowed_runtimes',
            summary: "Runtime '#{rt}' on function '#{fn.logical_name}' is not allowed by organization guardrail " \
                     "'#{@policy.name}' (allowed: #{@policy.allowed_runtimes.join(', ')}).",
            suggested_action: "Update runtime on function '#{fn.logical_name}' to one of the approved runtimes: " \
                              "#{@policy.allowed_runtimes.join(', ')}.",
            evidence: {
              'function' => fn.logical_name,
              'runtime' => rt,
              'allowed_runtimes' => @policy.allowed_runtimes
            }
          )
        end
      end

      def extract_compiled_resources(application)
        require_relative '../compiler/cloudformation/template_compiler'
        template = Compiler::CloudFormation::TemplateCompiler.compile(application)
        resources = template['Resources'] || {}
        resources.keys.sort.map do |logical_id|
          {
            'logical_id' => logical_id.to_s,
            'type' => resources[logical_id]['Type'].to_s
          }
        end
      rescue StandardError
        extract_fallback_resources(application)
      end

      def extract_fallback_resources(application)
        list = []
        Array(application.functions).each do |fn|
          list << { 'logical_id' => "#{fn.logical_name}Function", 'type' => 'AWS::Lambda::Function' }
          if fn.respond_to?(:function_url?) && fn.function_url?
            list << { 'logical_id' => "#{fn.logical_name}FunctionUrl", 'type' => 'AWS::Lambda::Url' }
          end
          if fn.respond_to?(:deployment_preference?) && fn.deployment_preference?
            list << { 'logical_id' => "#{fn.logical_name}DeploymentGroup", 'type' => 'AWS::CodeDeploy::DeploymentGroup' }
          end
        end
        Array(application.mounts).each do |m|
          if m.respond_to?(:managed_file_system?) && m.managed_file_system?
            list << { 'logical_id' => "#{m.symbolic_name}FileSystem", 'type' => 'AWS::EFS::FileSystem' }
          end
          if m.respond_to?(:managed_access_point?) && m.managed_access_point?
            list << { 'logical_id' => "#{m.symbolic_name}AccessPoint", 'type' => 'AWS::EFS::AccessPoint' }
          end
        end
        Array(application.security_groups).each do |sg|
          list << { 'logical_id' => "#{sg.symbolic_name}SecurityGroup", 'type' => 'AWS::EC2::SecurityGroup' }
        end
        Array(application.schedules).each do |s|
          list << { 'logical_id' => "#{s.name}Schedule", 'type' => 'AWS::Scheduler::Schedule' }
        end
        Array(application.http_apis).each do |api|
          list << { 'logical_id' => "#{api.name}HttpApi", 'type' => 'AWS::ApiGatewayV2::Api' }
        end
        Array(application.rest_apis).each do |api|
          list << { 'logical_id' => "#{api.name}RestApi", 'type' => 'AWS::ApiGateway::RestApi' }
        end
        if application.dashboard&.enabled?
          list << { 'logical_id' => 'ApplicationDashboard', 'type' => 'AWS::CloudWatch::Dashboard' }
        end
        list
      end

      def normalize_tags(tags)
        return {} unless tags.is_a?(Hash)

        tags.each_with_object({}) { |(k, v), memo| memo[k.to_s] = v }
      end

      def find_tag_value(tags, key)
        return tags[key] if tags.key?(key)

        found_key = tags.keys.find { |k| k.casecmp?(key) }
        found_key ? tags[found_key] : nil
      end

      def build_tag_fix_guide(tag_rule)
        if tag_rule.allowed_values?
          "Add tag `#{tag_rule.key}` with one of [#{tag_rule.allowed_values.join(', ')}] in Veltrunodefile " \
            "(e.g. `defaults { tags #{tag_rule.key}: '#{tag_rule.allowed_values.first}' }`)."
        elsif tag_rule.pattern?
          "Add tag `#{tag_rule.key}` matching pattern `#{tag_rule.pattern}` in Veltrunodefile " \
            "(e.g. `defaults { tags #{tag_rule.key}: '<value>' }`)."
        else
          "Add required tag `#{tag_rule.key}` in Veltrunodefile " \
            "(e.g. `defaults { tags #{tag_rule.key}: '<value>' }`)."
        end
      end

      def wildcard_match?(pattern, value)
        pat = pattern.to_s.strip
        val = value.to_s.strip
        return false if pat.empty? || val.empty?
        return true if pat == '*' || pat.casecmp?(val)

        regex_str = Regexp.escape(pat).gsub('\*', '.*').gsub('\?', '.')
        Regexp.new("\\A#{regex_str}\\z", Regexp::IGNORECASE).match?(val)
      end

      def build_violation(code:, rule:, summary:, suggested_action:, evidence: {})
        ev = {
          'policy_violation' => true,
          'guardrail_policy' => @policy.name,
          'guardrail_rule' => rule
        }.merge(evidence)

        Diagnostics::Diagnostic.new(
          code: code,
          severity: @policy.severity,
          summary: summary,
          suggested_action: suggested_action,
          source_path: @policy.source_path,
          evidence: ev
        )
      end
    end
  end
end
