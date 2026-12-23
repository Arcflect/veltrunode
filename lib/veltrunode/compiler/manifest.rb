# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'time'
require_relative '../version'
require_relative '../model/capability_expander'
require_relative '../graph/stack_graph'

module Veltrunode
  module Compiler
    class Manifest
      MANIFEST_SCHEMA_VERSION = '1.0'

      class << self
        def build_data(application:, function_results: [], layer_results: [], built_at: Time.now.utc, sbom_path: nil,
                       inferred_iam_policies: nil)
          new(
            application: application,
            function_results: function_results,
            layer_results: layer_results,
            built_at: built_at,
            sbom_path: sbom_path,
            inferred_iam_policies: inferred_iam_policies
          ).build_data
        end

        def to_h(application:, function_results: [], layer_results: [], built_at: Time.now.utc, sbom_path: nil,
                 inferred_iam_policies: nil)
          new(
            application: application,
            function_results: function_results,
            layer_results: layer_results,
            built_at: built_at,
            sbom_path: sbom_path,
            inferred_iam_policies: inferred_iam_policies
          ).to_h
        end

        def to_json(application:, function_results: [], layer_results: [], built_at: Time.now.utc, sbom_path: nil,
                    inferred_iam_policies: nil)
          new(
            application: application,
            function_results: function_results,
            layer_results: layer_results,
            built_at: built_at,
            sbom_path: sbom_path,
            inferred_iam_policies: inferred_iam_policies
          ).to_json
        end

        def generate(application:, output_path:, function_results: [], layer_results: [], built_at: Time.now.utc,
                     sbom_path: nil, inferred_iam_policies: nil)
          new(
            application: application,
            function_results: function_results,
            layer_results: layer_results,
            built_at: built_at,
            sbom_path: sbom_path,
            inferred_iam_policies: inferred_iam_policies
          ).generate(output_path)
        end
      end

      def initialize(application:, function_results: [], layer_results: [], built_at: Time.now.utc, sbom_path: nil,
                     inferred_iam_policies: nil)
        @application = application
        @function_results = Array(function_results)
        @layer_results = Array(layer_results)
        @built_at = built_at.is_a?(Time) ? built_at.utc : Time.parse(built_at.to_s).utc
        @sbom_path = sbom_path&.to_s
        @inferred_iam_policies = inferred_iam_policies
      end

      def build_data
        data = {
          'manifest_schema_version' => MANIFEST_SCHEMA_VERSION,
          'schema_version' => MANIFEST_SCHEMA_VERSION,
          'compiler_version' => Veltrunode::VERSION,
          'built_at' => @built_at.iso8601,
          'application' => build_application_section,
          'functions' => build_functions_section,
          'layers' => build_layers_section,
          'schedules' => build_schedules_section,
          'iam_capabilities' => build_iam_capabilities_section
        }

        if @application.respond_to?(:dashboard) && @application.dashboard&.enabled?
          data['dashboard'] = @application.dashboard.to_h
        end

        if @application.respond_to?(:blue_green?) && @application.blue_green?
          data['blue_green'] = @application.blue_green.to_h
        end

        data['hooks'] = @application.hooks.to_h if @application.respond_to?(:hooks?) && @application.hooks?

        if @application.respond_to?(:rollback_notification?) && @application.rollback_notification?
          data['rollback_notification'] = @application.rollback_notification.to_h
        end

        if @inferred_iam_policies.is_a?(Hash) && !@inferred_iam_policies.empty?
          data['inferred_iam_policies'] = deep_stringify_keys(@inferred_iam_policies)
        end

        if @application.respond_to?(:multi_stack?) && @application.multi_stack?
          graph = Graph::StackGraph.build(@application, validate: false)
          deploy_order = graph.deploy_order
          data['stacks'] = deploy_order.map { |st| st.to_h(application: @application) }
          data['deploy_order'] = deploy_order.map(&:name)
          data['destroy_order'] = graph.destroy_order.map(&:name)
        end

        if @sbom_path && !@sbom_path.strip.empty?
          rel_sbom = File.basename(@sbom_path)
          data['sbom_path'] = rel_sbom
          data['sbom'] = {
            'path' => rel_sbom,
            'format' => @sbom_path.end_with?('.spdx.json') ? 'SPDX' : 'CycloneDX'
          }
        end

        data
      end

      def to_h
        deep_sort_keys(build_data)
      end

      def to_json(*_args)
        "#{JSON.pretty_generate(to_h)}\n"
      end

      def generate(output_path)
        content = to_json
        FileUtils.mkdir_p(File.dirname(output_path))
        File.write(output_path, content)
        to_h
      end

      def deep_sort_keys(obj)
        case obj
        when Hash
          obj.keys.sort_by(&:to_s).to_h do |k|
            [k.to_s, deep_sort_keys(obj[k])]
          end
        when Array
          obj.map { |v| deep_sort_keys(v) }
        else
          obj
        end
      end

      private

      def build_application_section
        return {} unless @application

        res = {}
        name_val = extract_val(@application, :name)
        region_val = extract_val(@application, :region)
        stage_val = extract_val(@application, :stage)
        account_val = extract_val(@application, :account_constraint)

        res['name'] = name_val if name_val
        res['region'] = region_val if region_val
        res['stage'] = stage_val if stage_val
        res['account_constraint'] = account_val if account_val
        res
      end

      def build_functions_section
        return {} unless @application&.functions

        results_map = @function_results.each_with_object({}) do |res, memo|
          memo[res.function_name.to_s] = res if res.respond_to?(:function_name)
        end

        @application.functions.each_with_object({}) do |fn, memo|
          fn_name = extract_name(fn)
          res = results_map[fn_name]

          fn_info = {
            'logical_name' => fn_name,
            'handler' => extract_val(fn, :handler),
            'runtime' => extract_val(fn, :runtime),
            'architecture' => extract_val(fn, :architecture)&.to_s,
            'memory' => extract_val(fn, :memory),
            'timeout' => extract_val(fn, :timeout),
            'ephemeral_storage' => extract_val(fn, :ephemeral_storage)
          }

          if fn.respond_to?(:image?) && fn.image?
            fn_info['package_type'] = 'Image'
            img = extract_val(fn, :image)
            fn_info['image'] = img if present?(img)
          end

          if fn.respond_to?(:custom_runtime) && present?(fn.custom_runtime)
            fn_info['custom_runtime'] = extract_val(fn, :custom_runtime)
          end

          if fn.respond_to?(:node_bundle) && present?(fn.node_bundle)
            fn_info['node_bundle'] = extract_val(fn, :node_bundle)
          end

          if res
            ch = extract_val(res, :content_hash) || extract_val(res, :sha256)
            sha = extract_val(res, :sha256)
            zip = extract_val(res, :zip_path)
            img_uri = extract_val(res, :image_uri)
            img_tag = extract_val(res, :image_tag)

            fn_info['content_hash'] = ch if ch
            fn_info['sha256'] = sha if sha
            fn_info['artifact_hash'] = sha if sha
            fn_info['zip_path'] = File.basename(zip) if zip
            fn_info['image_uri'] = img_uri if img_uri
            fn_info['image_tag'] = img_tag if img_tag
          end

          env = extract_val(fn, :environment)
          fn_info['environment'] = env if present?(env)

          if fn.respond_to?(:dynamic_references?) && fn.dynamic_references?
            fn_info['dynamic_references'] = fn.dynamic_references.map(&:to_h)
          end

          vpc_ref = extract_val(fn, :vpc_reference)
          fn_info['vpc_reference'] = vpc_ref if present?(vpc_ref)

          attached_layers = extract_val(fn, :layers)
          fn_info['layers'] = Array(attached_layers) if present?(attached_layers)

          mount_list = extract_val(fn, :mounts)
          fn_info['mounts'] = Array(mount_list) if present?(mount_list)

          conc = extract_val(fn, :concurrency)
          fn_info['concurrency'] = conc if present?(conc)

          log_cfg = extract_val(fn, :logging)
          fn_info['logging'] = log_cfg if present?(log_cfg)

          alarms_list = extract_val(fn, :alarms)
          if present?(alarms_list)
            fn_info['alarms'] = Array(alarms_list).map do |alarm|
              entry = {
                'metric' => alarm.metric.to_s,
                'threshold' => alarm.threshold,
                'evaluation_periods' => alarm.evaluation_periods,
                'period' => alarm.period,
                'statistic' => alarm.statistic,
                'comparison_operator' => alarm.comparison_operator,
                'treat_missing_data' => alarm.treat_missing_data
              }
              entry['alarm_actions'] = deep_stringify_keys(Array(alarm.alarm_actions)) if present?(alarm.alarm_actions)
              entry
            end
          end

          sf_list = extract_val(fn, :subscription_filters)
          if present?(sf_list)
            fn_info['subscription_filters'] = Array(sf_list).map do |sf|
              entry = {
                'destination' => deep_stringify_keys(sf.destination),
                'filter_pattern' => sf.filter_pattern
              }
              entry['name'] = sf.name if sf.name
              entry['destination_type'] = sf.destination_type.to_s if sf.destination_type
              entry['role_arn'] = deep_stringify_keys(sf.role_arn) if sf.role_arn
              entry['distribution'] = sf.distribution if sf.distribution
              entry
            end
          end

          tracing_cfg = extract_val(fn, :tracing)
          fn_info['tracing'] = tracing_cfg if present?(tracing_cfg)

          insights_cfg = extract_val(fn, :insights)
          fn_info['insights'] = insights_cfg if present?(insights_cfg)

          async_cfg = extract_val(fn, :async_invoke)
          if present?(async_cfg)
            fn_info['async_invoke'] = async_cfg.respond_to?(:to_h) ? async_cfg.to_h : async_cfg
          end

          snap_cfg = extract_val(fn, :snap_start)
          fn_info['snap_start'] = snap_cfg if present?(snap_cfg)

          memo[fn_name] = fn_info
        end
      end

      def build_layers_section
        return {} unless @application.respond_to?(:layers) && @application.layers

        results_map = @layer_results.each_with_object({}) do |res, memo|
          memo[res.layer_name.to_s] = res if res.respond_to?(:layer_name)
        end

        @application.layers.each_with_object({}) do |layer, memo|
          layer_name = extract_name(layer)
          res = results_map[layer_name]

          runtimes = extract_val(layer, :compatible_runtimes) || extract_val(layer, :runtimes) || []
          architectures = extract_val(layer, :architectures) || []

          layer_info = {
            'name' => layer_name,
            'compatible_runtimes' => Array(runtimes).map(&:to_s),
            'architectures' => Array(architectures).map(&:to_s)
          }

          src_spec = extract_val(layer, :source_spec)
          layer_info['source_spec'] = src_spec if present?(src_spec)

          build_env = extract_val(layer, :build_environment)
          layer_info['build_environment'] = build_env if present?(build_env)

          ret_policy = extract_val(layer, :retention_policy)
          layer_info['retention_policy'] = ret_policy if present?(ret_policy)

          desc = extract_val(layer, :description)
          layer_info['description'] = desc if present?(desc)

          lic = extract_val(layer, :license_metadata)
          layer_info['license_metadata'] = lic if present?(lic)

          if res
            ch = extract_val(res, :content_hash) || extract_val(res, :sha256)
            sha = extract_val(res, :sha256)
            zip = extract_val(res, :zip_path)

            layer_info['content_hash'] = ch if ch
            layer_info['sha256'] = sha if sha
            layer_info['artifact_hash'] = sha if sha
            layer_info['zip_path'] = File.basename(zip) if zip

            reused_val = extract_val(res, :reused) || (res.respond_to?(:reused?) && res.reused?)
            layer_info['reused'] = true if reused_val
            arn = extract_val(res, :layer_version_arn)
            layer_info['layer_version_arn'] = arn.to_s if present?(arn)
          end

          memo[layer_name] = layer_info
        end
      end

      def build_schedules_section
        return {} unless @application.respond_to?(:schedules) && @application.schedules

        @application.schedules.each_with_object({}) do |sch, memo|
          sch_name = extract_name(sch)

          sch_info = {
            'name' => sch_name,
            'target_function' => extract_val(sch, :target_function),
            'expression_type' => extract_val(sch, :expression_type)&.to_s,
            'expression' => extract_val(sch, :expression),
            'timezone' => extract_val(sch, :timezone),
            'state' => extract_val(sch, :state)&.to_s
          }

          flex = extract_val(sch, :flexible_window)
          sch_info['flexible_window'] = flex if present?(flex)
          input_val = extract_val(sch, :input)
          sch_info['input'] = input_val if present?(input_val)
          retry_pol = extract_val(sch, :retry_policy)
          sch_info['retry_policy'] = retry_pol if present?(retry_pol)
          dlq_val = extract_val(sch, :dlq)
          sch_info['dlq'] = dlq_val if present?(dlq_val)
          exec_role = extract_val(sch, :execution_role)
          sch_info['execution_role'] = exec_role if present?(exec_role)

          memo[sch_name] = sch_info
        end
      end

      def build_iam_capabilities_section
        return {} unless @application.respond_to?(:functions) && @application.functions

        context = {
          stage: extract_val(@application, :stage) || 'dev',
          region: extract_val(@application, :region) || 'ap-northeast-1',
          account: extract_val(@application, :account_constraint)
        }

        @application.functions.each_with_object({}) do |fn, memo|
          fn_name = extract_name(fn)
          caps = fn.respond_to?(:iam_capabilities) ? fn.iam_capabilities : []
          statements = Model::CapabilityExpander.expand_all(caps, context)
          memo[fn_name] = statements.map { |stmt| deep_stringify_keys(stmt) }
        end
      end

      def extract_name(item)
        if item.respond_to?(:logical_name)
          item.logical_name
        elsif item.respond_to?(:name)
          item.name
        else
          item.to_s
        end
      end

      def extract_val(item, method_name)
        return nil unless item.respond_to?(method_name)

        val = item.public_send(method_name)
        deep_stringify_keys(val)
      end

      def present?(val)
        return false if val.nil?

        if val.respond_to?(:empty?)
          !val.empty?
        else
          !val.to_s.strip.empty?
        end
      end

      def deep_stringify_keys(obj)
        return obj.to_cfn_string if obj.respond_to?(:dynamic_reference?) && obj.dynamic_reference?
        return '[FILTERED]' if obj.respond_to?(:secret?) && obj.secret?
        return obj.to_s if obj.respond_to?(:name) && obj.class.name.to_s.end_with?('Reference')

        case obj
        when Hash
          obj.each_with_object({}) do |(k, v), memo|
            memo[k.to_s] = deep_stringify_keys(v)
          end
        when Array
          obj.map { |v| deep_stringify_keys(v) }
        when Symbol
          obj.to_s
        else
          obj
        end
      end
    end
  end
end
