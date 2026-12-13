# frozen_string_literal: true

require 'json'
require 'yaml'

module Veltrunode
  module IAM
    # 必須タグ 1 ルールを表す不変オブジェクト（キー必須 + 任意の許可値・正規表現パターン）
    class RequiredTagRule
      attr_reader :key, :allowed_values, :pattern, :description

      def initialize(key:, allowed_values: nil, pattern: nil, description: nil)
        k = key.to_s.strip
        raise ArgumentError, 'RequiredTagRule key must not be empty' if k.empty?

        @key = k.freeze
        @allowed_values = Array(allowed_values).map(&:to_s).reject(&:empty?).uniq.freeze
        @pattern = pattern && !pattern.to_s.strip.empty? ? pattern.to_s.strip.freeze : nil
        @description = description ? description.to_s.strip.freeze : nil
        freeze
      end

      def allowed_values?
        !@allowed_values.empty?
      end

      def pattern?
        !@pattern.nil?
      end

      def matches_value?(val)
        str = val.to_s.strip
        return false if str.empty?
        return false if allowed_values? && !@allowed_values.include?(str)
        return false if pattern? && !Regexp.new(@pattern).match?(str)

        true
      rescue RegexpError
        false
      end

      def to_h
        data = { 'key' => @key }
        data['allowed_values'] = @allowed_values if allowed_values?
        data['pattern'] = @pattern if pattern?
        data['description'] = @description if @description && !@description.empty?
        data
      end
    end

    # 組織の SCP / ガードレール定義ファイル（YAML / JSON / AWS Organizations SCP JSON）を表す不変モデル
    class GuardrailPolicy
      DEFAULT_FILENAMES = %w[
        .veltrunode/guardrails.yml
        .veltrunode/guardrails.yaml
        .veltrunode/guardrails.json
        veltrunode-guardrails.yml
        veltrunode-guardrails.yaml
        veltrunode-guardrails.json
      ].freeze

      ENV_GUARDRAILS_KEYS = %w[
        VELTRUNODE_GUARDRAILS_FILE
        VELTRUNODE_SCP_FILE
      ].freeze

      # 短縮エイリアス → CloudFormation リソース種別パターン
      RESOURCE_ALIASES = {
        'efs' => 'AWS::EFS::*',
        'efs_file_system' => 'AWS::EFS::FileSystem',
        'efs_access_point' => 'AWS::EFS::AccessPoint',
        'function_url' => 'AWS::Lambda::Url',
        'lambda_url' => 'AWS::Lambda::Url',
        'http_api' => 'AWS::ApiGatewayV2::*',
        'rest_api' => 'AWS::ApiGateway::*',
        'api_gateway' => 'AWS::ApiGateway*::*',
        'schedule' => 'AWS::Scheduler::*',
        'scheduler' => 'AWS::Scheduler::*',
        'sqs' => 'AWS::SQS::*',
        'sns' => 'AWS::SNS::*',
        'security_group' => 'AWS::EC2::SecurityGroup',
        'backup' => 'AWS::Backup::*',
        'dashboard' => 'AWS::CloudWatch::Dashboard',
        'alarm' => 'AWS::CloudWatch::Alarm',
        'code_deploy' => 'AWS::CodeDeploy::*',
        'event_rule' => 'AWS::Events::Rule'
      }.freeze

      # SCP の Deny Action プレフィックス → 該当する CloudFormation リソース種別パターン
      SCP_SERVICE_RESOURCE_MAP = {
        'efs' => 'AWS::EFS::*',
        'elasticfilesystem' => 'AWS::EFS::*',
        'apigateway' => 'AWS::ApiGateway*::*',
        'scheduler' => 'AWS::Scheduler::*',
        'sqs' => 'AWS::SQS::*',
        'sns' => 'AWS::SNS::*',
        'backup' => 'AWS::Backup::*',
        'codedeploy' => 'AWS::CodeDeploy::*',
        'events' => 'AWS::Events::*',
        'lambda:createfunctionurlconfig' => 'AWS::Lambda::Url',
        'ec2:createsecuritygroup' => 'AWS::EC2::SecurityGroup'
      }.freeze

      class LoadError < StandardError
        attr_reader :source_path

        def initialize(message, source_path: nil)
          super(message)
          @source_path = source_path
        end
      end

      attr_reader :name,
                  :version,
                  :description,
                  :source_path,
                  :enforcement,
                  :allowed_regions,
                  :denied_regions,
                  :required_tags,
                  :denied_resources,
                  :denied_actions,
                  :allowed_accounts,
                  :allowed_runtimes,
                  :stages,
                  :scp_statements

      class << self
        def load_file(path)
          abs_path = File.expand_path(path.to_s)
          unless File.file?(abs_path)
            raise LoadError.new("Guardrail policy file not found: #{path}", source_path: path.to_s)
          end

          raw_content = File.read(abs_path, encoding: 'UTF-8')
          data = parse_content(raw_content, abs_path)
          from_hash(data, source_path: abs_path)
        rescue LoadError
          raise
        rescue Psych::SyntaxError, JSON::ParserError => e
          raise LoadError.new("Failed to parse guardrail policy file '#{path}': #{e.message}", source_path: path.to_s)
        rescue StandardError => e
          raise LoadError.new("Failed to load guardrail policy file '#{path}': #{e.message}", source_path: path.to_s)
        end

        def from_hash(raw_data, source_path: nil)
          unless raw_data.is_a?(Hash)
            raise LoadError.new('Guardrail policy definition must be a YAML/JSON mapping (object).',
                                source_path: source_path)
          end

          data = deep_stringify_keys(raw_data)

          # ネイティブ AWS Organizations SCP JSON (Version + Statement) を自動認識
          return parse_native_scp(data, source_path: source_path) if native_scp_document?(data)

          base = build_from_veltrunode_schema(data, source_path: source_path)
          if data['scp_statements'].is_a?(Array) && !data['scp_statements'].empty?
            scp_policy = parse_native_scp({ 'Statement' => data['scp_statements'] }, source_path: source_path)
            merge(base, scp_policy)
          else
            base
          end
        end

        def discover_default_file(source_dir)
          return nil if source_dir.nil? || source_dir.to_s.strip.empty?

          base_dir = File.expand_path(source_dir.to_s)
          DEFAULT_FILENAMES.each do |rel|
            candidate = File.join(base_dir, rel)
            return candidate if File.file?(candidate)
          end
          nil
        end

        def env_guardrails_path
          ENV_GUARDRAILS_KEYS.each do |key|
            val = ENV.fetch(key, '').to_s.strip
            return val unless val.empty?
          end
          nil
        end

        def merge(*policies)
          list = policies.flatten.compact
          return nil if list.empty?
          return list.first if list.size == 1

          allowed_regions = intersect_allowlists(list.map(&:allowed_regions))
          allowed_accounts = intersect_allowlists(list.map(&:allowed_accounts))
          allowed_runtimes = intersect_allowlists(list.map(&:allowed_runtimes))
          denied_regions = list.flat_map(&:denied_regions).uniq.sort
          denied_resources = list.flat_map(&:denied_resources).uniq.sort
          denied_actions = list.flat_map(&:denied_actions).uniq.sort
          required_tags = merge_required_tags(list.flat_map(&:required_tags))
          enforcement = list.any? { |p| p.enforcement == 'error' } ? 'error' : 'warning'

          new(
            name: list.map(&:name).compact.uniq.join(' + '),
            version: list.first.version,
            description: list.map(&:description).compact.reject(&:empty?).join(' / '),
            source_path: list.map(&:source_path).compact.join(', '),
            enforcement: enforcement,
            allowed_regions: allowed_regions,
            denied_regions: denied_regions,
            required_tags: required_tags,
            denied_resources: denied_resources,
            denied_actions: denied_actions,
            allowed_accounts: allowed_accounts,
            allowed_runtimes: allowed_runtimes,
            scp_statements: list.flat_map(&:scp_statements)
          )
        end

        def normalize_resource_pattern(raw)
          str = raw.to_s.strip
          return nil if str.empty?

          RESOURCE_ALIASES[str.downcase] || str
        end

        def default_template_yaml
          <<~YAML
            # Veltrunode Organization Guardrails (AWS Organizations SCP Compliance)
            version: "1.0"
            name: "organization-scp-guardrails"
            description: "Local pre-deploy compliance guardrails mirroring AWS Organizations SCPs"
            enforcement: error

            # Allowed AWS regions (deployments to other regions are blocked)
            allowed_regions:
              - ap-northeast-1
              - ap-northeast-3

            # Required resource tags across all stacks
            required_tags:
              - Owner
              - CostCenter
              - key: Environment
                allowed_values:
                  - dev
                  - staging
                  - prod
                  - production

            # Prohibited CloudFormation resource types (exact match or wildcard)
            denied_resources:
              - AWS::Lambda::Url
              - AWS::EFS::FileSystem

            # Prohibited IAM actions in function policies
            denied_actions:
              - "iam:*"
              - "organizations:*"
          YAML
        end

        private

        def parse_content(raw_content, abs_path)
          if abs_path.downcase.end_with?('.json')
            JSON.parse(raw_content)
          else
            YAML.safe_load(raw_content, permitted_classes: [Symbol], aliases: true)
          end
        end

        def native_scp_document?(data)
          data.key?('Statement') && !data.key?('allowed_regions') &&
            !data.key?('required_tags') && !data.key?('denied_resources')
        end

        def build_from_veltrunode_schema(data, source_path:)
          rules_node = data['rules'].is_a?(Hash) ? data['rules'] : data
          new(
            name: data['name'] || (source_path ? File.basename(source_path) : 'organization-guardrails'),
            version: data['version'] || '1.0',
            description: data['description'],
            source_path: source_path,
            enforcement: data['enforcement'] || rules_node['enforcement'] || 'error',
            allowed_regions: rules_node['allowed_regions'],
            denied_regions: rules_node['denied_regions'],
            required_tags: parse_required_tags(rules_node['required_tags']),
            denied_resources: rules_node['denied_resources'] || rules_node['prohibited_resources'],
            denied_actions: rules_node['denied_actions'] || rules_node['prohibited_actions'],
            allowed_accounts: rules_node['allowed_accounts'],
            allowed_runtimes: rules_node['allowed_runtimes'],
            stages: data['stages'] || rules_node['stages'],
            scp_statements: Array(data['scp_statements'])
          )
        end

        def parse_native_scp(data, source_path:)
          statements = Array(data['Statement'])
          allowed_regions = []
          denied_regions = []
          required_tags = []
          denied_resources = []
          denied_actions = []

          statements.each do |stmt|
            next unless stmt.is_a?(Hash)
            next unless stmt['Effect'].to_s.casecmp?('Deny')

            extract_scp_statement_rules(
              stmt,
              allowed_regions: allowed_regions,
              denied_regions: denied_regions,
              required_tags: required_tags,
              denied_resources: denied_resources,
              denied_actions: denied_actions
            )
          end

          new(
            name: data['name'] || (source_path ? File.basename(source_path) : 'aws-organizations-scp'),
            version: data['Version'] || '2012-10-17',
            description: data['description'] || 'Parsed from AWS Organizations SCP JSON',
            source_path: source_path,
            enforcement: 'error',
            allowed_regions: allowed_regions.uniq,
            denied_regions: denied_regions.uniq,
            required_tags: merge_required_tags(required_tags),
            denied_resources: denied_resources.uniq,
            denied_actions: denied_actions.uniq,
            scp_statements: statements
          )
        end

        def extract_scp_statement_rules(stmt, allowed_regions:, denied_regions:, required_tags:,
                                        denied_resources:, denied_actions:)
          condition = stmt['Condition'].is_a?(Hash) ? stmt['Condition'] : {}
          actions = Array(stmt['Action']).map(&:to_s).reject(&:empty?)

          extract_scp_region_conditions(condition, allowed_regions, denied_regions)
          extract_scp_tag_conditions(condition, required_tags)

          # Condition なしの無条件 Deny Action を禁止アクションおよび禁止リソースへ展開
          return unless condition.empty?

          actions.each do |act|
            next if act == '*'

            denied_actions << act
            res_type = map_scp_action_to_resource(act)
            denied_resources << res_type if res_type
          end
        end

        def extract_scp_region_conditions(condition, allowed_regions, denied_regions)
          %w[StringNotEquals StringNotLike].each do |op|
            cond = condition[op]
            next unless cond.is_a?(Hash)

            regions = cond['aws:RequestedRegion']
            allowed_regions.concat(Array(regions).map(&:to_s)) if regions
          end

          %w[StringEquals StringLike].each do |op|
            cond = condition[op]
            next unless cond.is_a?(Hash)

            regions = cond['aws:RequestedRegion']
            denied_regions.concat(Array(regions).map(&:to_s)) if regions
          end
        end

        def extract_scp_tag_conditions(condition, required_tags)
          null_cond = condition['Null']
          if null_cond.is_a?(Hash)
            null_cond.each do |k, v|
              next unless v.to_s.downcase == 'true'
              next unless k.to_s.start_with?('aws:RequestTag/')

              tag_key = k.to_s.delete_prefix('aws:RequestTag/')
              required_tags << RequiredTagRule.new(key: tag_key) unless tag_key.empty?
            end
          end

          str_not_eq = condition['StringNotEquals']
          return unless str_not_eq.is_a?(Hash)

          str_not_eq.each do |k, v|
            next unless k.to_s.start_with?('aws:RequestTag/')

            tag_key = k.to_s.delete_prefix('aws:RequestTag/')
            required_tags << RequiredTagRule.new(key: tag_key, allowed_values: Array(v)) unless tag_key.empty?
          end
        end

        def map_scp_action_to_resource(action)
          lower = action.to_s.strip.downcase
          return SCP_SERVICE_RESOURCE_MAP[lower] if SCP_SERVICE_RESOURCE_MAP.key?(lower)

          if lower.end_with?(':*')
            svc = lower.delete_suffix(':*')
            return SCP_SERVICE_RESOURCE_MAP[svc]
          end

          nil
        end

        def parse_required_tags(raw)
          return [] if raw.nil?

          case raw
          when Array
            raw.filter_map do |entry|
              case entry
              when RequiredTagRule
                entry
              when Hash
                k = entry['key'] || entry[:key] || entry['name'] || entry[:name]
                next if k.nil? || k.to_s.strip.empty?

                vals = entry['allowed_values'] || entry[:allowed_values] || entry['values'] || entry[:values]
                RequiredTagRule.new(
                  key: k,
                  allowed_values: vals,
                  pattern: entry['pattern'] || entry[:pattern],
                  description: entry['description'] || entry[:description]
                )
              else
                str = entry.to_s.strip
                RequiredTagRule.new(key: str) unless str.empty?
              end
            end
          when Hash
            raw.map do |k, v|
              if v.is_a?(Array)
                RequiredTagRule.new(key: k, allowed_values: v)
              elsif v.is_a?(Hash)
                RequiredTagRule.new(
                  key: k,
                  allowed_values: v['allowed_values'] || v[:allowed_values],
                  pattern: v['pattern'] || v[:pattern],
                  description: v['description'] || v[:description]
                )
              else
                RequiredTagRule.new(key: k, pattern: v.is_a?(String) && !v.empty? ? v : nil)
              end
            end
          else
            [RequiredTagRule.new(key: raw.to_s)]
          end
        end

        def intersect_allowlists(lists)
          non_empty = lists.reject(&:empty?)
          return [] if non_empty.empty?

          non_empty.reduce { |acc, cur| acc & cur }.sort
        end

        def merge_required_tags(rules)
          by_key = {}
          rules.each do |rule|
            if by_key.key?(rule.key)
              prev = by_key[rule.key]
              vals = if prev.allowed_values? && rule.allowed_values?
                       prev.allowed_values & rule.allowed_values
                     elsif rule.allowed_values?
                       rule.allowed_values
                     else
                       prev.allowed_values
                     end
              by_key[rule.key] = RequiredTagRule.new(
                key: rule.key,
                allowed_values: vals,
                pattern: rule.pattern || prev.pattern,
                description: rule.description || prev.description
              )
            else
              by_key[rule.key] = rule
            end
          end
          by_key.values.sort_by(&:key)
        end

        def deep_stringify_keys(obj)
          case obj
          when Hash
            obj.each_with_object({}) { |(k, v), memo| memo[k.to_s] = deep_stringify_keys(v) }
          when Array
            obj.map { |v| deep_stringify_keys(v) }
          else
            obj
          end
        end
      end

      def initialize(
        name: 'organization-guardrails',
        version: '1.0',
        description: nil,
        source_path: nil,
        enforcement: 'error',
        allowed_regions: [],
        denied_regions: [],
        required_tags: [],
        denied_resources: [],
        denied_actions: [],
        allowed_accounts: [],
        allowed_runtimes: [],
        stages: [],
        scp_statements: []
      )
        @name = name.to_s.strip.freeze
        @version = version.to_s.strip.freeze
        @description = description ? description.to_s.strip.freeze : nil
        @source_path = source_path&.to_s&.freeze
        @enforcement = normalize_enforcement(enforcement)
        @allowed_regions = Array(allowed_regions).map { |r| r.to_s.strip }.reject(&:empty?).uniq.sort.freeze
        @denied_regions = Array(denied_regions).map { |r| r.to_s.strip }.reject(&:empty?).uniq.sort.freeze
        @required_tags = normalize_required_tag_rules(required_tags).freeze
        @denied_resources = Array(denied_resources).filter_map { |r| self.class.normalize_resource_pattern(r) }
                                                   .uniq.sort.freeze
        @denied_actions = Array(denied_actions).map { |a| a.to_s.strip }.reject(&:empty?).uniq.sort.freeze
        @allowed_accounts = Array(allowed_accounts).map { |a| a.to_s.strip }.reject(&:empty?).uniq.sort.freeze
        @allowed_runtimes = Array(allowed_runtimes).map { |r| r.to_s.strip }.reject(&:empty?).uniq.sort.freeze
        @stages = Array(stages).map { |s| s.to_s.strip.downcase }.reject(&:empty?).uniq.freeze
        @scp_statements = Array(scp_statements).freeze
        freeze
      end

      def severity
        @enforcement == 'warning' ? :warning : :error
      end

      def applies_to_stage?(stage)
        return true if @stages.empty? || @stages.include?('*')

        @stages.include?(stage.to_s.strip.downcase)
      end

      def empty?
        @allowed_regions.empty? &&
          @denied_regions.empty? &&
          @required_tags.empty? &&
          @denied_resources.empty? &&
          @denied_actions.empty? &&
          @allowed_accounts.empty? &&
          @allowed_runtimes.empty?
      end

      def to_h
        {
          'name' => @name,
          'version' => @version,
          'description' => @description,
          'source_path' => @source_path,
          'enforcement' => @enforcement,
          'allowed_regions' => @allowed_regions,
          'denied_regions' => @denied_regions,
          'required_tags' => @required_tags.map(&:to_h),
          'denied_resources' => @denied_resources,
          'denied_actions' => @denied_actions,
          'allowed_accounts' => @allowed_accounts,
          'allowed_runtimes' => @allowed_runtimes,
          'stages' => @stages
        }.compact
      end

      private

      def normalize_enforcement(raw)
        val = raw.to_s.strip.downcase
        %w[warn warning].include?(val) ? 'warning' : 'error'
      end

      def normalize_required_tag_rules(list)
        Array(list).filter_map do |item|
          case item
          when RequiredTagRule
            item
          when Hash
            k = item['key'] || item[:key] || item['name'] || item[:name]
            next if k.nil? || k.to_s.strip.empty?

            RequiredTagRule.new(
              key: k,
              allowed_values: item['allowed_values'] || item[:allowed_values],
              pattern: item['pattern'] || item[:pattern],
              description: item['description'] || item[:description]
            )
          else
            s = item.to_s.strip
            RequiredTagRule.new(key: s) unless s.empty?
          end
        end.uniq(&:key).sort_by(&:key)
      end
    end
  end
end
