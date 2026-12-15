# frozen_string_literal: true

module Veltrunode
  module Model
    class Application
      attr_reader :name,
                  :region,
                  :stage,
                  :account_constraint,
                  :artifact_bucket,
                  :runtime_defaults,
                  :functions,
                  :layers,
                  :schedules,
                  :rules,
                  :mounts,
                  :security_groups,
                  :vpcs,
                  :policies,
                  :tags,
                  :cache_config,
                  :dashboard,
                  :http_api,
                  :http_apis,
                  :rest_api,
                  :rest_apis,
                  :blue_green,
                  :hooks,
                  :stack_name,
                  :stacks,
                  :stack_exports,
                  :parent_stacks_map,
                  :rollback_notification,
                  :guardrails

      def initialize(
        positional_name = nil,
        name: nil,
        region: 'ap-northeast-1',
        stage: 'dev',
        stack_name: nil,
        account_constraint: nil,
        artifact_bucket: nil,
        cache: nil,
        cache_config: nil,
        runtime_defaults: {},
        functions: [],
        layers: [],
        schedules: [],
        rules: [],
        mounts: [],
        security_groups: [],
        vpcs: [],
        policies: [],
        tags: {},
        dashboard: nil,
        http_api: nil,
        http_apis: [],
        rest_api: nil,
        rest_apis: [],
        blue_green: nil,
        hooks: nil,
        stacks: [],
        stack_exports: [],
        parent_stacks_map: {},
        rollback_notification: nil,
        guardrails: nil
      )
        app_name = positional_name || name
        validate!(name: app_name, region: region, stage: stage)

        @name = app_name.to_s.freeze
        @region = region.to_s.freeze
        @stage = stage.to_s.freeze
        @stack_name = stack_name&.to_s&.strip
        @stack_name = nil if @stack_name.nil? || @stack_name.empty?
        @stack_name&.freeze
        @account_constraint = account_constraint&.to_s&.freeze
        @artifact_bucket = artifact_bucket&.to_s&.freeze
        @runtime_defaults = runtime_defaults.dup.freeze
        @functions = normalize_collection_with_lookup(functions, :logical_name).freeze
        @layers = layers.dup.freeze
        @schedules = schedules.dup.freeze
        @rules = rules.dup.freeze
        @mounts = mounts.dup.freeze
        mount_sgs = Array(mounts).map do |m|
          m.respond_to?(:security_group_helper) ? m.security_group_helper : nil
        end.compact
        @security_groups = (Array(security_groups) + mount_sgs).uniq do |sg|
          sg.respond_to?(:symbolic_name) ? sg.symbolic_name.to_s : sg.to_s
        end.freeze
        @vpcs = normalize_collection_with_lookup(vpcs, :name).freeze
        @policies = policies.dup.freeze
        @tags = tags.dup.freeze
        @cache_config = freeze_value(cache || cache_config || {})
        @dashboard = dashboard
        @http_apis = resolve_http_apis(http_api, http_apis)
        @http_api = @http_apis.first
        @rest_apis = resolve_http_apis(rest_api, rest_apis)
        @rest_api = @rest_apis.first
        @blue_green = blue_green
        @hooks = hooks
        @stacks = normalize_collection_with_lookup(stacks, :name).freeze
        @stack_exports = Array(stack_exports).dup.freeze
        @parent_stacks_map = (parent_stacks_map || {}).dup.freeze
        @rollback_notification = rollback_notification
        @guardrails = Array(guardrails).compact.freeze

        freeze
      end

      def guardrails?
        !@guardrails.empty?
      end

      def rollback_notification?
        !@rollback_notification.nil? && @rollback_notification.any?
      end
      alias on_rollback rollback_notification

      def multi_stack?
        !@stacks.empty?
      end

      def effective_stack_name
        @stack_name || "#{@name}-#{@stage}"
      end

      def deploy_hooks
        @hooks
      end

      def hooks?
        !@hooks.nil? && @hooks.any?
      end

      def blue_green?
        !@blue_green.nil? && @blue_green.enabled?
      end

      def with_stage(new_stage, extra_tags: {})
        merged_tags = @tags.merge(extra_tags || {})
        self.class.new(
          name: @name,
          region: @region,
          stage: new_stage,
          account_constraint: @account_constraint,
          artifact_bucket: @artifact_bucket,
          cache_config: @cache_config,
          runtime_defaults: @runtime_defaults,
          functions: @functions,
          layers: @layers,
          schedules: @schedules,
          rules: @rules,
          mounts: @mounts,
          security_groups: @security_groups,
          vpcs: @vpcs,
          policies: @policies,
          tags: merged_tags,
          dashboard: @dashboard,
          http_apis: @http_apis,
          rest_apis: @rest_apis,
          blue_green: @blue_green,
          hooks: @hooks,
          stacks: @stacks,
          stack_exports: @stack_exports,
          parent_stacks_map: @parent_stacks_map,
          rollback_notification: @rollback_notification,
          guardrails: @guardrails
        )
      end

      def http_api?
        !@http_api.nil?
      end

      def rest_api?
        !@rest_api.nil?
      end

      def managed_file_systems
        @mounts.select { |m| m.respond_to?(:managed_file_system?) && m.managed_file_system? }
      end
      alias file_systems managed_file_systems

      def cache
        @cache_config
      end

      def account
        account_constraint
      end

      def runtime
        ruby_ver = runtime_defaults[:ruby] || runtime_defaults['ruby']
        return "ruby#{ruby_ver.to_s.sub(/^ruby/, '')}" if ruby_ver

        py_ver = runtime_defaults[:python] || runtime_defaults['python']
        return "python#{py_ver.to_s.sub(/^python/, '')}" if py_ver

        node_ver = runtime_defaults[:nodejs] || runtime_defaults['nodejs'] ||
                   runtime_defaults[:node] || runtime_defaults['node']
        return "nodejs#{node_ver.to_s.sub(/^node(js)?/, '')}" if node_ver

        nil
      end

      def architecture
        runtime_defaults[:architecture] || runtime_defaults['architecture']
      end

      private

      def validate!(name:, region:, stage:)
        raise ValidationError, 'Application name is required' if blank?(name)
        raise ValidationError, 'Application region is required' if blank?(region)
        raise ValidationError, 'Application stage is required' if blank?(stage)
      end

      def blank?(val)
        val.nil? || val.to_s.strip.empty?
      end

      def freeze_value(val)
        case val
        when Hash
          freeze_hash(val)
        when Array
          val.map { |item| freeze_value(item) }.freeze
        when String
          val.dup.freeze
        else
          val.frozen? ? val : val.freeze
        end
      end

      def freeze_hash(hash)
        return {}.freeze if hash.nil?

        hash.each_with_object({}) do |(k, v), memo|
          memo[k.to_s.freeze] = freeze_value(v)
        end.freeze
      end

      def normalize_collection_with_lookup(collection, key_method)
        arr = Array(collection).dup
        arr.define_singleton_method(:[]) do |key|
          if key.is_a?(Integer)
            super(key)
          else
            find do |item|
              item_name = item.respond_to?(key_method) ? item.public_send(key_method) : nil
              item_name.to_s == key.to_s
            end
          end
        end
        arr
      end

      def resolve_http_apis(single_api, multiple_apis)
        list = Array(multiple_apis).compact
        list << single_api if single_api && !list.include?(single_api)
        list.freeze
      end
    end
  end
end
