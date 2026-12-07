# frozen_string_literal: true

require_relative 'application_builder'
require_relative '../model/stack'

module Veltrunode
  module DSL
    # Application 内の stack :name do ... end ブロック用 DSL ビルダー
    class StackBuilder < ApplicationBuilder
      attr_reader :stack_logical_name

      def initialize(name, depends_on: nil, stack_name: nil, description: nil,
                     region: 'ap-northeast-1', stage: 'dev', runtime_defaults: {}, tags: {})
        super(name)
        @stack_logical_name = name.to_s
        @depends_on = normalize_dep_list(depends_on)
        @explicit_stack_name = stack_name&.to_s
        @description = description&.to_s
        @region = region.to_s
        @stage = stage.to_s
        @runtime_defaults = runtime_defaults.dup
        @tags = tags.dup
        @exports = []
      end

      def depends_on(*names)
        @depends_on.concat(normalize_dep_list(names))
        @depends_on.uniq!
      end

      def stack_name(val)
        @explicit_stack_name = val.to_s
      end

      def description(val)
        @description = val.to_s
      end

      def export(name, value: nil, export_name: nil, description: nil)
        @exports << Model::StackExport.new(
          name: name,
          value: value,
          export_name: export_name,
          description: description
        )
      end
      alias output export

      def stack(*_args, **_kwargs)
        raise ValidationError, "Nested stack definitions inside stack '#{@stack_logical_name}' are not supported."
      end

      def build
        app_arch = @runtime_defaults[:architecture]
        if app_arch
          @function_builders.each do |fb|
            fb.apply_inferred_architecture(app_arch) if fb.respond_to?(:apply_inferred_architecture)
          end
        end

        functions = @function_builders.map(&:build)

        @layer_builders.each do |lb|
          next if lb.respond_to?(:explicit_architectures?) && lb.explicit_architectures?

          referencing_archs = functions.select do |fn|
            Array(fn.layers).map(&:to_s).include?(lb.name.to_s)
          end.map(&:architecture).compact.uniq

          if referencing_archs.any?
            lb.apply_inferred_architectures(referencing_archs)
          elsif app_arch
            lb.apply_inferred_architectures([app_arch])
          end
        end

        layers = @layer_builders.map(&:build)
        top_mounts = @efs_mount_builders.map(&:build)
        inline_mounts = @function_builders.flat_map(&:inline_mounts)
        mounts = (top_mounts + inline_mounts).uniq(&:symbolic_name)
        schedules = @schedule_builders.map(&:build)
        rules = @rule_builders.map(&:build)
        http_apis = @http_api_builders.map(&:build)
        rest_apis = @rest_api_builders.map(&:build)

        mount_sgs = mounts.map(&:security_group_helper).compact
        explicit_sgs = @security_group_builders.map(&:build)
        all_sgs = (explicit_sgs + mount_sgs).uniq(&:symbolic_name)

        Model::Stack.new(
          name: @stack_logical_name,
          depends_on: @depends_on,
          stack_name: @explicit_stack_name,
          description: @description,
          functions: functions,
          layers: layers,
          schedules: schedules,
          rules: rules,
          mounts: mounts,
          security_groups: all_sgs,
          policies: @policies,
          tags: @tags,
          dashboard: @dashboard_builder&.build,
          http_apis: http_apis,
          rest_apis: rest_apis,
          exports: @exports,
          hooks: build_deploy_hooks
        )
      end

      private

      def normalize_dep_list(raw)
        Array(raw).flatten.compact.map { |item| item.to_s.strip }.reject(&:empty?)
      end
    end
  end
end
