# frozen_string_literal: true

require 'json'
require 'yaml'
require_relative '../compiler/cloudformation'
require_relative '../compiler/unified_diff'

module Veltrunode
  module AWS
    # テンプレート差分取得に関するエラー
    class TemplateDiffError < Veltrunode::Error
      attr_reader :stack_name, :original_error, :exit_code

      def initialize(message, stack_name: nil, original_error: nil, exit_code: 4)
        super(message)
        @stack_name = stack_name
        @original_error = original_error
        @exit_code = exit_code
      end
    end

    # デプロイ済みテンプレートとローカル生成テンプレートの差分結果
    class TemplateDiffResult
      attr_reader :stack_name,
                  :added_lines,
                  :removed_lines,
                  :added_resources,
                  :removed_resources,
                  :modified_resources,
                  :hunks,
                  :unified_diff,
                  :colored_diff,
                  :remote_template,
                  :local_template

      def initialize(
        stack_name:,
        remote_exists:,
        has_changes:,
        added_lines: 0,
        removed_lines: 0,
        added_resources: [],
        removed_resources: [],
        modified_resources: [],
        hunks: [],
        unified_diff: '',
        colored_diff: '',
        remote_template: '',
        local_template: ''
      )
        @stack_name = stack_name.to_s.freeze
        @remote_exists = remote_exists ? true : false
        @has_changes = has_changes ? true : false
        @added_lines = added_lines.to_i
        @removed_lines = removed_lines.to_i
        @added_resources = Array(added_resources).map(&:to_s).sort.freeze
        @removed_resources = Array(removed_resources).map(&:to_s).sort.freeze
        @modified_resources = Array(modified_resources).map(&:to_s).sort.freeze
        @hunks = Array(hunks).freeze
        @unified_diff = unified_diff.to_s.freeze
        @colored_diff = colored_diff.to_s.freeze
        @remote_template = remote_template.to_s.freeze
        @local_template = local_template.to_s.freeze
        freeze
      end

      def remote_exists?
        @remote_exists
      end

      def changes?
        @has_changes
      end
      alias has_changes? changes?

      def to_h
        {
          'stack_name' => @stack_name,
          'remote_exists' => @remote_exists,
          'has_changes' => @has_changes,
          'summary' => {
            'added_lines' => @added_lines,
            'removed_lines' => @removed_lines,
            'added_resources' => @added_resources,
            'removed_resources' => @removed_resources,
            'modified_resources' => @modified_resources
          },
          'hunks' => @hunks.map(&:to_h),
          'unified_diff' => @unified_diff
        }
      end
    end

    # デプロイ済み CloudFormation テンプレートとローカルコンパイル済みテンプレートを比較するアダプター
    class TemplateDiffer
      DEFAULT_CONTEXT_LINES = 3

      class << self
        def diff(application:, stack_name: nil, region: nil, cfn_client: nil,
                 context_lines: DEFAULT_CONTEXT_LINES, template_stage: 'Original', local_template: nil)
          new(
            application: application,
            stack_name: stack_name,
            region: region,
            cfn_client: cfn_client,
            context_lines: context_lines,
            template_stage: template_stage,
            local_template: local_template
          ).diff
        end
      end

      attr_reader :application, :stack_name, :region, :context_lines, :template_stage

      def initialize(application:, stack_name: nil, region: nil, cfn_client: nil,
                     context_lines: DEFAULT_CONTEXT_LINES, template_stage: 'Original', local_template: nil)
        raise ArgumentError, 'Application model must be provided' unless application

        @application = application
        @stack_name = resolve_stack_name(stack_name, application)
        @region = resolve_region(region, application)
        @cfn_client = cfn_client
        @context_lines = context_lines.to_i
        @template_stage = template_stage.to_s
        @local_template = local_template
      end

      def diff
        local_hash = resolve_local_template_hash
        local_yaml = normalize_to_yaml(local_hash)

        remote_raw, remote_exists = fetch_deployed_template
        remote_hash = remote_exists ? parse_template_body(remote_raw) : {}
        remote_yaml = if !remote_exists
                        ''
                      elsif remote_hash
                        normalize_to_yaml(remote_hash)
                      else
                        remote_raw.to_s
                      end

        diff_result = Compiler::UnifiedDiff.generate(
          remote_yaml,
          local_yaml,
          old_label: remote_exists ? "deployed/#{@stack_name}.yml" : '/dev/null (new stack)',
          new_label: "local/#{@stack_name}.yml",
          context_lines: @context_lines
        )

        added_res, removed_res, modified_res = compute_resource_changes(remote_hash || {}, local_hash || {})

        TemplateDiffResult.new(
          stack_name: @stack_name,
          remote_exists: remote_exists,
          has_changes: diff_result.changes?,
          added_lines: diff_result.added_lines,
          removed_lines: diff_result.removed_lines,
          added_resources: added_res,
          removed_resources: removed_res,
          modified_resources: modified_res,
          hunks: diff_result.hunks,
          unified_diff: diff_result.plain_text,
          colored_diff: diff_result.colored_text,
          remote_template: remote_yaml,
          local_template: local_yaml
        )
      end

      private

      def resolve_local_template_hash
        if @local_template.is_a?(Hash)
          @local_template
        elsif @local_template.is_a?(String)
          parsed = parse_template_body(@local_template)
          parsed || {}
        else
          Compiler::CloudFormation.compile(@application)
        end
      end

      def fetch_deployed_template
        resp = client.get_template(stack_name: @stack_name, template_stage: @template_stage)
        body = resp.respond_to?(:template_body) ? resp.template_body : resp[:template_body] || resp['template_body']
        if body.nil? || body.to_s.strip.empty?
          ['', false]
        else
          [body.to_s, true]
        end
      rescue StandardError => e
        return ['', false] if stack_not_found_error?(e)

        raise TemplateDiffError.new(
          "Failed to fetch deployed template for stack '#{@stack_name}': #{e.message}",
          stack_name: @stack_name,
          original_error: e
        )
      end

      def parse_template_body(body)
        return nil if body.nil? || body.to_s.strip.empty?

        parsed = YAML.safe_load(body.to_s, permitted_classes: [Date, Time, Symbol], aliases: true)
        parsed.is_a?(Hash) ? parsed : nil
      rescue StandardError
        nil
      end

      def normalize_to_yaml(obj)
        YAML.dump(deep_sort_keys(obj))
      end

      def deep_sort_keys(obj)
        case obj
        when Hash
          obj.keys.sort_by(&:to_s).to_h { |k| [k.to_s, deep_sort_keys(obj[k])] }
        when Array
          obj.map { |v| deep_sort_keys(v) }
        else
          obj
        end
      end

      def compute_resource_changes(remote_hash, local_hash)
        remote_res = remote_hash['Resources'].is_a?(Hash) ? remote_hash['Resources'] : {}
        local_res = local_hash['Resources'].is_a?(Hash) ? local_hash['Resources'] : {}

        remote_keys = remote_res.keys.map(&:to_s)
        local_keys = local_res.keys.map(&:to_s)

        added = local_keys - remote_keys
        removed = remote_keys - local_keys
        common = remote_keys & local_keys
        modified = common.reject do |key|
          deep_sort_keys(remote_res[key]) == deep_sort_keys(local_res[key])
        end

        [added.sort, removed.sort, modified.sort]
      end

      def resolve_stack_name(explicit, application)
        return explicit.to_s.strip unless explicit.nil? || explicit.to_s.strip.empty?

        if application.respond_to?(:effective_stack_name)
          application.effective_stack_name
        else
          "#{application.name}-#{application.stage}"
        end
      end

      def resolve_region(explicit, application)
        return explicit.to_s.strip unless explicit.nil? || explicit.to_s.strip.empty?
        if application.respond_to?(:region) && !application.region.to_s.strip.empty?
          return application.region.to_s.strip
        end

        ENV.fetch('AWS_REGION', nil) || ENV.fetch('AWS_DEFAULT_REGION', nil) || 'ap-northeast-1'
      end

      def stack_not_found_error?(error)
        msg = error.message.to_s
        error_class = error.class.name.to_s
        msg.include?('does not exist') || msg.include?('Stack with id') || error_class.include?('ValidationError')
      end

      def client
        @client ||= resolve_cfn_client
      end

      def resolve_cfn_client
        return @cfn_client if @cfn_client

        begin
          require 'aws-sdk-cloudformation' unless defined?(::Aws::CloudFormation::Client)
          ::Aws::CloudFormation::Client.new(region: @region)
        rescue LoadError => e
          raise TemplateDiffError.new(
            "AWS SDK (aws-sdk-cloudformation) is not available: #{e.message}. " \
            'Please install aws-sdk-cloudformation.',
            stack_name: @stack_name,
            original_error: e
          )
        rescue StandardError => e
          raise TemplateDiffError.new(
            "Failed to initialize CloudFormation client: #{e.message}",
            stack_name: @stack_name,
            original_error: e
          )
        end
      end
    end
  end
end
