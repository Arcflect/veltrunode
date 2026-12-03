# frozen_string_literal: true

require 'yaml'
require_relative '../logical_id'
require_relative 'function_compiler'
require_relative 'alarm_compiler'
require_relative '../../model/deployment_preference'

module Veltrunode
  module Compiler
    module CloudFormation
      # AWS CodeDeploy による Lambda カナリア / リニアデプロイリソース群のコンパイラ
      #
      # 生成対象リソース:
      # - AWS::CodeDeploy::Application (ComputePlatform: Lambda)
      # - AWS::IAM::Role (CodeDeployServiceRole - カスタム role 未指定時)
      # - AWS::Lambda::Version (DeletionPolicy: Retain)
      # - AWS::Lambda::Alias (UpdatePolicy.CodeDeployLambdaAliasUpdate 連携)
      # - AWS::CodeDeploy::DeploymentGroup (AlarmConfiguration / AutoRollbackConfiguration)
      class CodeDeployCompiler
        CODEDEPLOY_MANAGED_POLICY_ARN = 'arn:aws:iam::aws:policy/service-role/AWSCodeDeployRoleForLambda'
        KNOWN_ALARM_METRICS = %w[errors duration throttles error_rate].freeze

        attr_reader :functions, :context

        class << self
          def compile(functions_or_function, context: {})
            list = functions_or_function.is_a?(Array) ? functions_or_function : [functions_or_function]
            new(list, context: context).to_h
          end

          def to_yaml(functions_or_function, context: {})
            list = functions_or_function.is_a?(Array) ? functions_or_function : [functions_or_function]
            new(list, context: context).to_yaml
          end

          def application_logical_id(name = nil)
            LogicalId.for_codedeploy_application(name)
          end

          def role_logical_id(name = nil)
            LogicalId.for_codedeploy_role(name)
          end

          def deployment_group_logical_id_for(function_name)
            LogicalId.for_deployment_group(function_name)
          end

          def version_logical_id_for(function_name, code_hash: nil)
            LogicalId.for_function_version(function_name, code_hash: code_hash)
          end

          def alias_logical_id_for(function_name, alias_name = Model::DeploymentPreference::DEFAULT_ALIAS_NAME)
            LogicalId.for_function_alias(function_name, alias_name)
          end
        end

        def initialize(functions, context: {})
          @functions = Array(functions).compact
          @context = freeze_hash(context)
        end

        def target_functions
          @target_functions ||= @functions.select do |fn|
            fn.respond_to?(:deployment_preference?) && fn.deployment_preference?
          end
        end

        def to_h
          return {} if target_functions.empty?

          resources = {}
          app_id = self.class.application_logical_id
          role_id = self.class.role_logical_id

          resources[app_id] = build_application_resource

          needs_managed_role = target_functions.any? { |fn| fn.deployment_preference.role.nil? }
          resources[role_id] = build_service_role_resource if needs_managed_role

          target_functions.each do |fn|
            pref = fn.deployment_preference
            fn_name = extract_function_name(fn)
            fn_id = FunctionCompiler.logical_id_for(fn_name)
            code_hash = resolve_code_hash(fn_name)
            ver_id = self.class.version_logical_id_for(fn_name, code_hash: code_hash)
            alias_id = self.class.alias_logical_id_for(fn_name, pref.alias_name)
            dg_id = self.class.deployment_group_logical_id_for(fn_name)

            resources[ver_id] = build_version_resource(fn_id)
            resources[alias_id] = build_alias_resource(fn_id, ver_id, app_id, dg_id, pref)
            resources[dg_id] = build_deployment_group_resource(fn, fn_name, app_id, role_id, pref)
          end

          deep_sort_keys(resources)
        end

        def to_yaml
          YAML.dump(to_h)
        end

        private

        def build_application_resource
          {
            'Type' => 'AWS::CodeDeploy::Application',
            'Properties' => {
              'ComputePlatform' => 'Lambda'
            }
          }
        end

        def build_service_role_resource
          props = {
            'AssumeRolePolicyDocument' => {
              'Version' => '2012-10-17',
              'Statement' => [
                {
                  'Effect' => 'Allow',
                  'Principal' => {
                    'Service' => 'codedeploy.amazonaws.com'
                  },
                  'Action' => 'sts:AssumeRole'
                }
              ]
            },
            'ManagedPolicyArns' => [CODEDEPLOY_MANAGED_POLICY_ARN]
          }

          hook_resources = collect_hook_arn_resources
          unless hook_resources.empty?
            props['Policies'] = [
              {
                'PolicyName' => 'CodeDeployHookInvokePolicy',
                'PolicyDocument' => {
                  'Version' => '2012-10-17',
                  'Statement' => [
                    {
                      'Effect' => 'Allow',
                      'Action' => ['lambda:InvokeFunction'],
                      'Resource' => hook_resources
                    }
                  ]
                }
              }
            ]
          end

          {
            'Type' => 'AWS::IAM::Role',
            'Properties' => props
          }
        end

        def build_version_resource(fn_id)
          {
            'Type' => 'AWS::Lambda::Version',
            'DeletionPolicy' => 'Retain',
            'Properties' => {
              'FunctionName' => { 'Ref' => fn_id }
            }
          }
        end

        def build_alias_resource(fn_id, ver_id, app_id, dg_id, pref)
          update_cfg = {
            'ApplicationName' => { 'Ref' => app_id },
            'DeploymentGroupName' => { 'Ref' => dg_id }
          }
          update_cfg['BeforeAllowTrafficHook'] = format_hook_ref(pref.pre_traffic_hook) if pref.pre_traffic_hook
          update_cfg['AfterAllowTrafficHook'] = format_hook_ref(pref.post_traffic_hook) if pref.post_traffic_hook

          {
            'Type' => 'AWS::Lambda::Alias',
            'Properties' => {
              'FunctionName' => { 'Ref' => fn_id },
              'FunctionVersion' => { 'Fn::GetAtt' => [ver_id, 'Version'] },
              'Name' => pref.alias_name
            },
            'UpdatePolicy' => {
              'CodeDeployLambdaAliasUpdate' => update_cfg
            }
          }
        end

        def build_deployment_group_resource(fn, fn_name, app_id, default_role_id, pref)
          props = {
            'ApplicationName' => { 'Ref' => app_id },
            'DeploymentConfigName' => pref.deployment_config_name,
            'DeploymentStyle' => {
              'DeploymentOption' => 'WITH_TRAFFIC_CONTROL',
              'DeploymentType' => 'BLUE_GREEN'
            },
            'ServiceRoleArn' => resolve_service_role_arn(pref.role, default_role_id)
          }

          props['AutoRollbackConfiguration'] = if pref.auto_rollback?
                                                 {
                                                   'Enabled' => true,
                                                   'Events' => pref.effective_rollback_events
                                                 }
                                               else
                                                 {
                                                   'Enabled' => false
                                                 }
                                               end

          alarm_entries = resolve_alarm_entries(fn, fn_name, pref.alarms)
          unless alarm_entries.empty?
            props['AlarmConfiguration'] = {
              'Alarms' => alarm_entries,
              'Enabled' => true,
              'IgnorePollAlarmFailure' => pref.ignore_poll_alarm_failure
            }
          end

          props['TriggerConfigurations'] = pref.trigger_configurations unless pref.trigger_configurations.empty?

          {
            'Type' => 'AWS::CodeDeploy::DeploymentGroup',
            'Properties' => props
          }
        end

        def resolve_service_role_arn(custom_role, default_role_id)
          return { 'Fn::GetAtt' => [default_role_id, 'Arn'] } if custom_role.nil?
          return custom_role if custom_role.is_a?(Hash)
          return { 'Ref' => LogicalId.pascalize(custom_role.name) } if custom_role.respond_to?(:name)
          return { 'Ref' => LogicalId.pascalize(custom_role) } if custom_role.is_a?(Symbol)

          str = custom_role.to_s.strip
          str.start_with?('arn:') ? str : { 'Ref' => str }
        end

        def resolve_alarm_entries(fn, fn_name, raw_alarms)
          defined_alarm_metrics = if fn.respond_to?(:alarms) && fn.alarms
                                    Array(fn.alarms).map { |a| a.metric.to_s.downcase }
                                  else
                                    []
                                  end
          defined_alarm_ids = defined_alarm_metrics.map { |m| AlarmCompiler.logical_id_for(fn_name, m) }

          Array(raw_alarms).filter_map do |alarm_ref|
            resolved = resolve_single_alarm(alarm_ref, fn_name, defined_alarm_metrics, defined_alarm_ids)
            next if resolved.nil?

            { 'Name' => resolved }
          end
        end

        def resolve_single_alarm(alarm_ref, fn_name, defined_alarm_metrics, defined_alarm_ids)
          return alarm_ref if alarm_ref.is_a?(Hash)

          if !alarm_ref.is_a?(Symbol) && alarm_ref.respond_to?(:name)
            return { 'Ref' => LogicalId.pascalize(alarm_ref.name) }
          end

          if alarm_ref.is_a?(Symbol)
            sym_str = alarm_ref.to_s.downcase
            if defined_alarm_metrics.include?(sym_str) || KNOWN_ALARM_METRICS.include?(sym_str)
              return { 'Ref' => AlarmCompiler.logical_id_for(fn_name, alarm_ref) }
            end

            return { 'Ref' => LogicalId.pascalize(alarm_ref) }
          end

          str = alarm_ref.to_s.strip
          return nil if str.empty?

          return { 'Ref' => str } if defined_alarm_ids.include?(str)

          return { 'Ref' => AlarmCompiler.logical_id_for(fn_name, str) } if defined_alarm_metrics.include?(str.downcase)

          str
        end

        def format_hook_ref(hook_val)
          return hook_val if hook_val.is_a?(Hash)
          if !hook_val.is_a?(Symbol) && hook_val.respond_to?(:name)
            return { 'Ref' => LogicalId.pascalize(hook_val.name) }
          end

          hook_str = hook_val.to_s.strip
          return hook_str if hook_str.start_with?('arn:')

          known_fn_names = @functions.map { |f| extract_function_name(f) }
          if known_fn_names.include?(hook_str) || hook_val.is_a?(Symbol)
            { 'Ref' => FunctionCompiler.logical_id_for(hook_str) }
          else
            hook_str
          end
        end

        def collect_hook_arn_resources
          hooks = target_functions.flat_map do |fn|
            pref = fn.deployment_preference
            [pref.pre_traffic_hook, pref.post_traffic_hook].compact
          end

          hooks.map { |h| resolve_hook_arn(h) }.uniq
        end

        def resolve_hook_arn(hook_val)
          return hook_val if hook_val.is_a?(Hash)
          if !hook_val.is_a?(Symbol) && hook_val.respond_to?(:name)
            return { 'Ref' => LogicalId.pascalize(hook_val.name) }
          end

          hook_str = hook_val.to_s.strip
          return hook_str if hook_str.start_with?('arn:')

          known_fn_names = @functions.map { |f| extract_function_name(f) }
          if known_fn_names.include?(hook_str) || hook_val.is_a?(Symbol)
            { 'Fn::GetAtt' => [FunctionCompiler.logical_id_for(hook_str), 'Arn'] }
          else
            hook_str
          end
        end

        def extract_function_name(fn)
          fn.respond_to?(:logical_name) ? fn.logical_name.to_s : fn.to_s
        end

        def resolve_code_hash(fn_name)
          hashes_map = @context[:function_code_hashes] || @context['function_code_hashes']
          return nil unless hashes_map.is_a?(Hash)

          entry = hashes_map[fn_name] || hashes_map[fn_name.to_sym]
          case entry
          when Hash
            val = entry[:content_hash] || entry['content_hash'] || entry[:sha256] || entry['sha256']
            val && !val.to_s.strip.empty? ? val.to_s.strip : nil
          when String
            entry.strip.empty? ? nil : entry.strip
          end
        end

        def freeze_hash(hash)
          return {}.freeze if hash.nil?

          hash.transform_values { |v| v.is_a?(Hash) ? freeze_hash(v) : v }.freeze
        end

        def deep_sort_keys(obj)
          case obj
          when Hash
            obj.keys.sort_by(&:to_s).to_h do |k|
              [k.to_s, deep_sort_keys(obj[k])]
            end
          when Array
            obj.map { |item| deep_sort_keys(item) }
          else
            obj
          end
        end
      end
    end
  end
end
