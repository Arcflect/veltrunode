# frozen_string_literal: true

require_relative '../compiler/logical_id'
require_relative '../validation'
require_relative 'cross_stack_ref'

module Veltrunode
  module Model
    # マルチスタック構成における単一 CloudFormation スタック定義
    class Stack
      attr_reader :name,
                  :depends_on,
                  :stack_name,
                  :description,
                  :functions,
                  :layers,
                  :schedules,
                  :rules,
                  :mounts,
                  :security_groups,
                  :policies,
                  :tags,
                  :dashboard,
                  :http_api,
                  :http_apis,
                  :rest_api,
                  :rest_apis,
                  :exports,
                  :hooks

      def initialize(
        name:,
        depends_on: [],
        stack_name: nil,
        description: nil,
        functions: [],
        layers: [],
        schedules: [],
        rules: [],
        mounts: [],
        security_groups: [],
        policies: [],
        tags: {},
        dashboard: nil,
        http_api: nil,
        http_apis: [],
        rest_api: nil,
        rest_apis: [],
        exports: [],
        hooks: nil
      )
        @name = normalize_string(name)
        @depends_on = normalize_depends_on(depends_on).freeze
        @stack_name = normalize_string(stack_name)
        @description = normalize_string(description)
        @functions = normalize_collection_with_lookup(functions, :logical_name).freeze
        @layers = Array(layers).dup.freeze
        @schedules = Array(schedules).dup.freeze
        @rules = Array(rules).dup.freeze
        @mounts = Array(mounts).dup.freeze
        mount_sgs = @mounts.map do |m|
          m.respond_to?(:security_group_helper) ? m.security_group_helper : nil
        end.compact
        @security_groups = (Array(security_groups) + mount_sgs).uniq do |sg|
          sg.respond_to?(:symbolic_name) ? sg.symbolic_name.to_s : sg.to_s
        end.freeze
        @policies = Array(policies).dup.freeze
        @tags = (tags || {}).dup.freeze
        @dashboard = dashboard
        @http_apis = resolve_apis(http_api, http_apis)
        @http_api = @http_apis.first
        @rest_apis = resolve_apis(rest_api, rest_apis)
        @rest_api = @rest_apis.first
        @exports = normalize_exports(exports).freeze
        @hooks = hooks

        validate!
        freeze
      end

      def cloudformation_stack_name(application)
        return @stack_name if @stack_name

        "#{application.name}-#{application.stage}-#{@name}"
      end

      def export_name_for(output_key, application: nil)
        pascal_key = Compiler::LogicalId.pascalize(output_key)
        explicit = @exports.find { |exp| exp.name == output_key.to_s || exp.output_key == pascal_key }
        return explicit.export_name if explicit&.export_name

        if application
          "#{cloudformation_stack_name(application)}-#{pascal_key}"
        else
          "#{@name}-#{pascal_key}"
        end
      end

      # このスタック内の全リソースから CrossStackRef（ImportValue 参照）を収集します
      def cross_stack_refs
        refs = []
        collect_cross_stack_refs(@functions, refs)
        collect_cross_stack_refs(@layers, refs)
        collect_cross_stack_refs(@schedules, refs)
        collect_cross_stack_refs(@rules, refs)
        collect_cross_stack_refs(@mounts, refs)
        collect_cross_stack_refs(@security_groups, refs)
        collect_cross_stack_refs(@http_apis, refs)
        collect_cross_stack_refs(@rest_apis, refs)
        collect_cross_stack_refs(@exports, refs)
        refs.uniq
      end

      # 明示的 depends_on と CrossStackRef から推論される暗黙依存の和集合
      def all_dependencies
        inferred = cross_stack_refs.map(&:stack)
        (@depends_on + inferred).uniq
      end

      # 単体ビルド・コンパイル・デプロイ・破棄用の独立 Application モデルへ変換します
      def to_application(parent_app)
        merged_tags = parent_app.tags.merge(@tags).merge(
          'veltrunode:stack' => @name
        )
        merged_policies = (Array(parent_app.policies) + @policies).uniq
        cfn_stack_name = cloudformation_stack_name(parent_app)
        stack_map = Array(parent_app.stacks).to_h { |st| [st.name, st] }

        Application.new(
          name: parent_app.name,
          region: parent_app.region,
          stage: parent_app.stage,
          stack_name: cfn_stack_name,
          account_constraint: parent_app.account_constraint,
          artifact_bucket: parent_app.artifact_bucket,
          cache_config: parent_app.cache_config,
          runtime_defaults: parent_app.runtime_defaults,
          functions: @functions,
          layers: @layers,
          schedules: @schedules,
          rules: @rules,
          mounts: @mounts,
          security_groups: @security_groups,
          vpcs: parent_app.vpcs,
          policies: merged_policies,
          tags: merged_tags,
          dashboard: @dashboard,
          http_apis: @http_apis,
          rest_apis: @rest_apis,
          hooks: @hooks || parent_app.hooks,
          stack_exports: @exports,
          parent_stacks_map: stack_map,
          rollback_notification: parent_app.rollback_notification,
          guardrails: parent_app.guardrails
        )
      end

      def to_h(application: nil)
        data = {
          'name' => @name,
          'depends_on' => @depends_on,
          'all_dependencies' => all_dependencies,
          'functions' => @functions.map(&:logical_name),
          'layers' => @layers.map(&:name),
          'mounts' => @mounts.map(&:symbolic_name),
          'schedules' => @schedules.map(&:name)
        }
        data['stack_name'] = application ? cloudformation_stack_name(application) : @stack_name
        data['description'] = @description if @description
        data['exports'] = @exports.map(&:to_h) unless @exports.empty?
        refs = cross_stack_refs
        data['imports'] = refs.map(&:to_h) unless refs.empty?
        data.compact
      end

      private

      def normalize_string(val)
        return nil if val.nil?

        s = val.to_s.strip
        s.empty? ? nil : s.freeze
      end

      def normalize_depends_on(val)
        Array(val).flatten.compact.map { |d| d.to_s.strip.freeze }.reject(&:empty?).uniq
      end

      def normalize_exports(items)
        Array(items).compact.map do |item|
          if item.is_a?(StackExport)
            item
          elsif item.is_a?(Hash)
            StackExport.new(**item.transform_keys(&:to_sym))
          else
            raise ValidationError, "Invalid stack export entry: #{item.inspect}"
          end
        end
      end

      def resolve_apis(single_api, multiple_apis)
        list = Array(multiple_apis).compact
        list << single_api if single_api && !list.include?(single_api)
        list.freeze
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

      def collect_cross_stack_refs(obj, acc, visited = {}.compare_by_identity)
        return if obj.nil? || obj.is_a?(Numeric) || obj.is_a?(Symbol) || obj.is_a?(String) ||
                  obj == true || obj == false

        if obj.is_a?(CrossStackRef)
          acc << obj
          return
        end

        return if visited[obj]

        visited[obj] = true

        case obj
        when Array
          obj.each { |item| collect_cross_stack_refs(item, acc, visited) }
        when Hash
          obj.each_value { |v| collect_cross_stack_refs(v, acc, visited) }
        else
          obj.instance_variables.each do |ivar|
            collect_cross_stack_refs(obj.instance_variable_get(ivar), acc, visited)
          end
        end
      end

      def validate!
        raise ValidationError, 'Stack name is required' if @name.nil?
      end
    end
  end
end
