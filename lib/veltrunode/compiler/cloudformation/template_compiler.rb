# frozen_string_literal: true

require 'fileutils'
require 'yaml'
require_relative 'access_point_compiler'
require_relative 'file_system_compiler'
require_relative 'mount_target_compiler'
require_relative 'replication_compiler'
require_relative 'backup_compiler'
require_relative 'efs_alarm_compiler'
require_relative 'alarm_compiler'
require_relative 'function_compiler'
require_relative 'layer_version_compiler'
require_relative 'log_group_compiler'
require_relative 'queue_compiler'
require_relative 'role_compiler'
require_relative 'schedule_compiler'
require_relative 'security_group_compiler'
require_relative 'subscription_filter_compiler'
require_relative 'dashboard_compiler'
require_relative 'event_invoke_config_compiler'
require_relative 'event_source_mapping_compiler'
require_relative 'sns_subscription_compiler'
require_relative 's3_notification_compiler'
require_relative 'event_rule_compiler'
require_relative 'http_api_compiler'
require_relative 'rest_api_compiler'
require_relative 'function_url_compiler'
require_relative 'alias_compiler'
require_relative 'code_deploy_compiler'
require_relative '../../graph/resource_graph'
require_relative '../../graph/stack_graph'
require_relative '../../iam/policy_inferrer'
require_relative '../../version'

module Veltrunode
  module Compiler
    module CloudFormation
      class TemplateCompiler
        DEFAULT_TEMPLATE_VERSION = '2010-09-09'

        attr_reader :application, :defaults, :context, :parameters, :description

        class << self
          def compile(application, **)
            new(application, **).to_h
          end

          def to_yaml(application, **)
            new(application, **).to_yaml
          end

          def generate(application, output_path: 'build/template.yml', **)
            new(application, **).generate(output_path)
          end

          def compile_stacks(application, **)
            return { 'default' => compile(application, **) } unless application.respond_to?(:multi_stack?) &&
                                                                    application.multi_stack?

            graph = Graph::StackGraph.build(application)
            graph.deploy_order.to_h do |stack|
              [stack.name, compile(stack.to_application(application), **)]
            end
          end
        end

        def initialize(application, defaults: {}, context: {}, parameters: {}, description: nil)
          @application = application
          @defaults = freeze_hash(defaults)
          @parameters = freeze_hash(parameters)
          @description = description
          @context = freeze_hash(resolve_initial_context(context))
        end

        def to_h
          template = {
            'AWSTemplateFormatVersion' => DEFAULT_TEMPLATE_VERSION,
            'Description' => format_description
          }

          params = format_parameters
          template['Parameters'] = params unless params.empty?

          template['Resources'] = format_resources

          outs = format_outputs
          template['Outputs'] = outs unless outs.empty?

          resolve_cross_stack_refs(template)
        end

        def to_yaml
          YAML.dump(to_h)
        end

        def generate(output_path = 'build/template.yml')
          hash = to_h
          content = YAML.dump(hash)
          FileUtils.mkdir_p(File.dirname(output_path))
          File.write(output_path, content)
          hash
        end

        private

        def format_description
          return description.to_s if description

          app_name = application.respond_to?(:name) ? application.name : 'Application'
          app_stage = application.respond_to?(:stage) ? application.stage : 'dev'
          "#{app_name} - #{app_stage} (compiled by Veltrunode v#{Veltrunode::VERSION})"
        end

        def format_parameters
          params = {
            'ArtifactBucket' => {
              'Description' => 'S3 bucket name where function and layer zip packages are stored',
              'Type' => 'String'
            }
          }

          # Include context parameters (defaults)
          ctx_params = context[:parameters] || context['parameters']
          if ctx_params.is_a?(Hash)
            ctx_params.each do |k, v|
              params[k.to_s] = v.is_a?(Hash) ? v : { 'Type' => 'String', 'Default' => v.to_s }
            end
          end

          # Include explicitly specified parameters (highest precedence)
          parameters.each do |k, v|
            param_def = if v.is_a?(Hash)
                          v
                        else
                          { 'Type' => 'String', 'Default' => v.to_s }
                        end
            params[k.to_s] = param_def
          end

          # Include referenced VPC ID parameters from security group helpers
          sg_nodes = extract_collection(:security_groups)
          sg_nodes.each do |sg|
            v_id = extract_vpc_id_from_sg(sg)
            param_key = resolve_vpc_param_key(v_id)
            next if param_key.nil? || params.key?(param_key)

            params[param_key] = {
              'Description' => 'VPC ID for EFS and Lambda security groups',
              'Type' => 'AWS::EC2::VPC::Id'
            }
          end

          # Include referenced SNS topic ARN parameters from alarms and subscription filters
          fn_nodes = extract_collection(:functions)
          fn_nodes.each do |fn|
            if fn.respond_to?(:alarms) && fn.alarms
              Array(fn.alarms).each do |alarm|
                Array(alarm.alarm_actions).each do |act|
                  param_key = resolve_sns_topic_param_key(act)
                  next if param_key.nil? || params.key?(param_key)

                  params[param_key] = {
                    'Description' => "SNS topic ARN for #{param_key}",
                    'Type' => 'String'
                  }
                end
              end
            end

            if fn.respond_to?(:event_sources) && fn.event_sources
              Array(fn.event_sources).each do |source|
                if source.respond_to?(:sns?) && source.sns?
                  param_key = resolve_sns_topic_param_key(source.topic)
                  if param_key && !params.key?(param_key)
                    params[param_key] = {
                      'Description' => "SNS topic ARN for #{param_key}",
                      'Type' => 'String'
                    }
                  end
                elsif source.respond_to?(:s3?) && source.s3?
                  param_key = resolve_s3_bucket_param_key(source.bucket)
                  if param_key && !params.key?(param_key)
                    params[param_key] = {
                      'Description' => "S3 bucket name for #{param_key}",
                      'Type' => 'String'
                    }
                  end
                elsif source.respond_to?(:dynamodb_stream?) && source.dynamodb_stream?
                  param_key = resolve_sns_topic_param_key(source.stream)
                  if param_key && !params.key?(param_key)
                    params[param_key] = {
                      'Description' => "DynamoDB stream ARN for #{param_key}",
                      'Type' => 'String'
                    }
                  end
                elsif source.respond_to?(:kinesis_stream?) && source.kinesis_stream?
                  param_key = resolve_sns_topic_param_key(source.stream)
                  if param_key && !params.key?(param_key)
                    params[param_key] = {
                      'Description' => "Kinesis stream ARN for #{param_key}",
                      'Type' => 'String'
                    }
                  end
                elsif source.respond_to?(:msk?) && source.msk?
                  cluster_param = resolve_sns_topic_param_key(source.cluster)
                  if cluster_param && !params.key?(cluster_param)
                    params[cluster_param] = {
                      'Description' => "MSK cluster ARN for #{cluster_param}",
                      'Type' => 'String'
                    }
                  end
                  secret_param = resolve_sns_topic_param_key(source.secret)
                  if secret_param && !params.key?(secret_param)
                    params[secret_param] = {
                      'Description' => "Secrets Manager secret ARN for #{secret_param}",
                      'Type' => 'String'
                    }
                  end
                elsif source.respond_to?(:mq?) && source.mq?
                  broker_param = resolve_sns_topic_param_key(source.broker)
                  if broker_param && !params.key?(broker_param)
                    params[broker_param] = {
                      'Description' => "Amazon MQ broker ARN for #{broker_param}",
                      'Type' => 'String'
                    }
                  end
                  secret_param = resolve_sns_topic_param_key(source.secret)
                  if secret_param && !params.key?(secret_param)
                    params[secret_param] = {
                      'Description' => "Secrets Manager secret ARN for #{secret_param}",
                      'Type' => 'String'
                    }
                  end
                elsif source.respond_to?(:rule?) && source.rule?
                  param_key = resolve_s3_bucket_param_key(source.bus)
                  if param_key && !params.key?(param_key)
                    params[param_key] = {
                      'Description' => "EventBridge event bus name for #{param_key}",
                      'Type' => 'String'
                    }
                  end
                end
              end
            end

            if fn.respond_to?(:image?) && fn.image? && fn.respond_to?(:image_uri) && fn.image_uri
              img_param = resolve_kms_key_param_key(fn.image_uri)
              if img_param && !params.key?(img_param)
                params[img_param] = {
                  'Description' => "Container image URI for #{img_param}",
                  'Type' => 'String'
                }
              end
            end

            if fn.respond_to?(:deployment_preference?) && fn.deployment_preference?
              register_deployment_preference_parameters(fn.deployment_preference, params)
            end

            next unless fn.respond_to?(:subscription_filters) && fn.subscription_filters

            Array(fn.subscription_filters).each do |filter|
              dest_param = resolve_subscription_destination_param_key(filter.destination)
              if dest_param && !params.key?(dest_param)
                params[dest_param] = {
                  'Description' => "Destination ARN for #{dest_param}",
                  'Type' => 'String'
                }
              end

              role_param = resolve_subscription_role_param_key(filter.role_arn)
              next unless role_param && !params.key?(role_param)

              params[role_param] = {
                'Description' => "Role ARN for #{role_param}",
                'Type' => 'String'
              }
            end

            # Async invoke destination parameters
            next unless fn.respond_to?(:async_invoke?) && fn.async_invoke? && fn.async_invoke&.destination_config?

            [fn.async_invoke.on_success, fn.async_invoke.on_failure].compact.each do |dest|
              dest_param = resolve_async_destination_param_key(dest)
              next if dest_param.nil? || params.key?(dest_param)

              params[dest_param] = {
                'Description' => "Destination ARN for #{dest_param}",
                'Type' => 'String'
              }
            end
          end

          # Include referenced SNS topic ARN parameters from schedule DLQ alarms
          sched_nodes = extract_collection(:schedules)
          sched_nodes.each do |sched|
            next unless sched.respond_to?(:dlq_alarm?) && sched.dlq_alarm?

            topic = sched.respond_to?(:dlq_alarm_topic) ? sched.dlq_alarm_topic : nil
            next if topic.nil?

            param_key = resolve_sns_topic_param_key(topic)
            next if param_key.nil? || params.key?(param_key)

            params[param_key] = {
              'Description' => "SNS topic ARN for #{param_key}",
              'Type' => 'String'
            }
          end

          # Include referenced SNS topic ARN parameters from EFS alarms and KMS key / Subnet parameters from EFS
          mount_nodes = extract_collection(:mounts)
          mount_nodes.each do |mount|
            kms_key = mount.respond_to?(:kms_key_id) ? mount.kms_key_id : nil
            kms_param = resolve_kms_key_param_key(kms_key)
            if kms_param && !params.key?(kms_param)
              params[kms_param] = {
                'Description' => "KMS key ARN for #{kms_param}",
                'Type' => 'String'
              }
            end

            rep_kms = mount.respond_to?(:replication_kms_key_id) ? mount.replication_kms_key_id : nil
            rep_kms_param = resolve_kms_key_param_key(rep_kms)
            if rep_kms_param && !params.key?(rep_kms_param)
              params[rep_kms_param] = {
                'Description' => "KMS key ARN for #{rep_kms_param}",
                'Type' => 'String'
              }
            end

            if mount.respond_to?(:subnet_ids) && mount.subnet_ids
              Array(mount.subnet_ids).each do |sub|
                sub_param = resolve_kms_key_param_key(sub)
                next if sub_param.nil? || params.key?(sub_param)

                params[sub_param] = {
                  'Description' => "Subnet ID for #{sub_param}",
                  'Type' => 'AWS::EC2::Subnet::Id'
                }
              end
            end

            next unless mount.respond_to?(:alarms?) && mount.alarms?

            topic = mount.respond_to?(:alarm_topic) ? mount.alarm_topic : nil
            next if topic.nil?

            Array(topic).each do |t|
              param_key = resolve_sns_topic_param_key(t)
              next if param_key.nil? || params.key?(param_key)

              params[param_key] = {
                'Description' => "SNS topic ARN for #{param_key}",
                'Type' => 'String'
              }
            end
          end

          # Include referenced EventBridge event bus parameters from top-level rules
          rule_nodes = extract_collection(:rules)
          rule_nodes.each do |rule|
            next unless rule.respond_to?(:bus) && rule.bus

            param_key = resolve_s3_bucket_param_key(rule.bus)
            next if param_key.nil? || params.key?(param_key)

            params[param_key] = {
              'Description' => "EventBridge event bus name for #{param_key}",
              'Type' => 'String'
            }
          end

          # Include referenced REST API ID / Resource ID / Authorizer ID parameters from rest_apis
          extract_rest_apis.each do |api|
            register_rest_api_parameters(api, params)
          end

          # Include referenced parameters from explicit stack exports
          register_stack_export_parameters(params)

          deep_sort_keys(params)
        end

        def format_resources
          resources = {}

          reused_layers_map = resolve_reused_layers

          # 1. Compile Layers
          layer_nodes = extract_collection(:layers)
          fn_nodes = extract_collection(:functions)
          layer_nodes.each do |layer|
            layer_name = extract_name(layer).to_s
            next if reused_layers_map.key?(layer_name)

            layer_ctx = resolve_layer_compilation_context(layer, layer_name, fn_nodes)
            layer_res = LayerVersionCompiler.compile(layer, context: layer_ctx)
            resources.merge!(layer_res)
          end

          # 2. Compile Queues (e.g. newly created DLQs referenced in schedules)
          generated_queues = discover_generated_queues
          generated_queues.each do |q_name|
            queue_res = QueueCompiler.compile(q_name, context: context)
            resources.merge!(queue_res)
          end

          # 2.1. Compile DLQ Alarms
          sched_nodes = extract_collection(:schedules)
          compiled_dlq_alarms = {}
          sched_nodes.each do |sched|
            next unless sched.respond_to?(:dlq_alarm?) && sched.dlq_alarm?

            q_name = sched.respond_to?(:dlq_name) ? sched.dlq_name : nil
            next if q_name.nil? || q_name.empty?
            next if compiled_dlq_alarms.key?(q_name)

            alarm_res = DlqAlarmCompiler.compile(q_name, topic: sched.dlq_alarm_topic, context: context)
            resources.merge!(alarm_res)
            compiled_dlq_alarms[q_name] = true
          end

          # 3. Compile EFS Access Points (AWS::EFS::AccessPoint)
          mount_nodes = extract_collection(:mounts)
          mount_map = mount_nodes.each_with_object({}) do |mount, memo|
            name = extract_name(mount).to_s
            next if name.strip.empty?

            memo[name] = mount
          end

          mount_nodes.each do |mount|
            has_fs = (mount.respond_to?(:file_system_configuration?) && mount.file_system_configuration?) ||
                     (mount.respond_to?(:lifecycle_policies?) && mount.lifecycle_policies?)
            if has_fs
              fs_res = FileSystemCompiler.compile(mount, context: context)
              resources.merge!(fs_res)
            end

            if (mount.respond_to?(:managed_file_system?) && mount.managed_file_system?) ||
               (mount.respond_to?(:subnet_ids) && !Array(mount.subnet_ids).empty?)
              mt_res = MountTargetCompiler.compile(mount, context: context)
              resources.merge!(mt_res)
            end

            if mount.respond_to?(:backup?) && mount.backup?
              backup_res = BackupCompiler.compile(mount, context: context)
              resources.merge!(backup_res)
            end

            if mount.respond_to?(:alarms?) && mount.alarms?
              alarm_res = EfsAlarmCompiler.compile(mount, context: context)
              resources.merge!(alarm_res)
            end

            if mount.respond_to?(:replication?) && mount.replication?
              rep_res = ReplicationCompiler.compile(mount, context: context)
              resources.merge!(rep_res)
            end

            next unless mount.respond_to?(:managed_access_point?) && mount.managed_access_point?

            ap_res = AccessPointCompiler.compile(mount, context: context)
            resources.merge!(ap_res)
          end

          # 4. Compile Security Groups (AWS::EC2::SecurityGroup, Ingress, Egress)
          sg_nodes = extract_collection(:security_groups)
          sg_nodes.each do |sg|
            sg_res = SecurityGroupCompiler.compile(sg, context: context)
            resources.merge!(sg_res)
          end

          # 5. Compile Functions (Role, LogGroup, Function with DependsOn)
          fn_nodes = extract_collection(:functions)
          layer_ref_map = layer_nodes.each_with_object({}) do |layer, memo|
            name = extract_name(layer).to_s
            next if name.strip.empty?

            memo[name] = if reused_layers_map.key?(name)
                           reused_layers_map[name]
                         else
                           { 'Ref' => LayerVersionCompiler.logical_id_for(name) }
                         end
          end
          local_layer_names = layer_ref_map.keys.reject { |k| reused_layers_map.key?(k) }

          inferred_iam_map = resolve_inferred_iam_statements_map(fn_nodes)

          fn_nodes.each do |fn|
            # Lambda Execution Role
            role_ctx = context.merge(mount_map: mount_map)
            role_ctx = role_ctx.merge(inferred_iam_statements: inferred_iam_map) unless inferred_iam_map.empty?
            role_res = RoleCompiler.compile_lambda_role(
              fn,
              context: role_ctx,
              mount_map: mount_map
            )
            resources.merge!(role_res)

            # CloudWatch Log Group
            log_res = LogGroupCompiler.compile(
              fn,
              defaults: resolve_function_defaults,
              context: context
            )
            resources.merge!(log_res)

            # Lambda Function with Graph-aware DependsOn
            depends_on = resolve_function_dependencies(fn, local_layer_names, mount_map)
            vpc_nodes = extract_collection(:vpcs)
            fn_ctx = context.merge(security_groups: sg_nodes)
            fn_ctx = fn_ctx.merge(vpcs: vpc_nodes) unless vpc_nodes.empty?
            fn_res = FunctionCompiler.compile(
              fn,
              context: fn_ctx,
              depends_on: depends_on,
              layer_map: layer_ref_map,
              mount_map: mount_map
            )
            resources.merge!(fn_res)

            # CloudWatch Alarms
            if fn.respond_to?(:alarms) && fn.alarms
              Array(fn.alarms).each do |alarm|
                alarm_res = AlarmCompiler.compile(fn, alarm, context: context)
                resources.merge!(alarm_res)
              end
            end

            # CloudWatch Logs Subscription Filters
            if fn.respond_to?(:subscription_filters) && fn.subscription_filters
              Array(fn.subscription_filters).each do |filter|
                sf_res = SubscriptionFilterCompiler.compile(fn, filter, context: context)
                resources.merge!(sf_res)
              end
            end

            # EventSourceMapping / SNS Subscription / S3 Notification / EventBridge Rule
            if fn.respond_to?(:event_sources) && fn.event_sources
              Array(fn.event_sources).each do |source|
                if source.respond_to?(:sns?) && source.sns?
                  sns_res = SnsSubscriptionCompiler.compile(fn, source, context: context)
                  resources.merge!(sns_res)
                elsif source.respond_to?(:s3?) && source.s3?
                  s3_res = S3NotificationCompiler.compile(fn, source, context: context)
                  S3NotificationCompiler.merge_into_resources!(resources, s3_res)
                elsif source.respond_to?(:rule?) && source.rule?
                  rule_res = EventRuleCompiler.compile(fn, source, context: context)
                  resources.merge!(rule_res)
                else
                  esm_res = EventSourceMappingCompiler.compile(fn, source, context: context)
                  resources.merge!(esm_res)
                end
              end
            end

            # EventInvokeConfig (AWS::Lambda::EventInvokeConfig)
            if fn.respond_to?(:async_invoke?) && fn.async_invoke?
              eic_res = EventInvokeConfigCompiler.compile(fn, context: context)
              resources.merge!(eic_res)
            end

            # Lambda Version and Alias with RoutingConfig (AWS::Lambda::Version, AWS::Lambda::Alias)
            if (fn.respond_to?(:versioning?) && fn.versioning?) ||
               (fn.respond_to?(:aliases?) && fn.aliases?) ||
               (fn.respond_to?(:snap_start_enabled?) && fn.snap_start_enabled?)
              alias_res = AliasCompiler.compile(fn, context: context)
              resources.merge!(alias_res)
            end

            # Function URL (AWS::Lambda::Url and AWS::Lambda::Permission)
            next unless fn.respond_to?(:function_url?) && fn.function_url?

            url_res = FunctionUrlCompiler.compile(fn, context: context)
            resources.merge!(url_res)
          end

          # 5.1. Compile CodeDeploy Canary / Linear Deployment Resources
          codedeploy_res = CodeDeployCompiler.compile(fn_nodes, context: context)
          codedeploy_res.each do |res_id, res_def|
            next if resources.key?(res_id) && res_def['Type'] == 'AWS::Lambda::Version'

            resources[res_id] = res_def
          end

          # 6. Compile Schedules (Role, Schedule) and top-level EventBridge Rules
          sched_nodes = extract_collection(:schedules)
          sched_nodes.each do |sched|
            role_res = RoleCompiler.compile_scheduler_role(sched, context: context)
            resources.merge!(role_res)

            sched_res = ScheduleCompiler.compile(sched, context: context)
            resources.merge!(sched_res)
          end

          rule_nodes = extract_collection(:rules)
          rule_nodes.each do |rule|
            target_fn = rule.respond_to?(:target_function) ? rule.target_function : nil
            next if target_fn.nil? || target_fn.to_s.strip.empty?

            rule_res = EventRuleCompiler.compile(target_fn, rule, context: context)
            resources.merge!(rule_res)
          end

          # 7. Compile Dashboard (AWS::CloudWatch::Dashboard)
          if application.respond_to?(:dashboard) && application.dashboard&.enabled?
            dashboard_res = DashboardCompiler.compile(
              application.dashboard,
              functions: fn_nodes,
              context: context
            )
            resources.merge!(dashboard_res)
          end

          # 8. Compile HTTP APIs (AWS::ApiGatewayV2::Api, Stage, Integration, Route, Permission)
          extract_http_apis.each do |api|
            api_res = HttpApiCompiler.compile(api, context: context)
            resources.merge!(api_res)
          end

          # 9. Compile REST APIs (AWS::ApiGateway::RestApi, Method, Deployment, Stage, Permission)
          extract_rest_apis.each do |api|
            api_res = RestApiCompiler.compile(api, context: context)
            resources.merge!(api_res)
          end

          deep_sort_keys(resources)
        end

        def format_outputs
          outputs = {}

          # Application Stack Metadata
          if application.respond_to?(:name)
            outputs['ApplicationName'] = {
              'Description' => 'Veltrunode application name',
              'Value' => application.name.to_s
            }
          end

          if application.respond_to?(:stage)
            outputs['ApplicationStage'] = {
              'Description' => 'Veltrunode application stage',
              'Value' => application.stage.to_s
            }
          end

          # Function Outputs
          fn_nodes = extract_collection(:functions)
          fn_nodes.each do |fn|
            fn_name = extract_name(fn)
            fn_id = FunctionCompiler.logical_id_for(fn_name)

            outputs["#{fn_id}Arn"] = {
              'Description' => "ARN of #{fn_name} Lambda function",
              'Value' => { 'Fn::GetAtt' => [fn_id, 'Arn'] },
              'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{fn_id}Arn" } }
            }

            outputs["#{fn_id}Name"] = {
              'Description' => "Name of #{fn_name} Lambda function",
              'Value' => { 'Ref' => fn_id },
              'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{fn_id}Name" } }
            }

            if fn.respond_to?(:snap_start_enabled?) && fn.snap_start_enabled?
              ver_id = AliasCompiler.new(fn, context: context).resolved_version_logical_id
              outputs["#{fn_id}VersionArn"] = {
                'Description' => "Published SnapStart version ARN of #{fn_name} Lambda function",
                'Value' => { 'Ref' => ver_id },
                'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{fn_id}VersionArn" } }
              }
              outputs["#{fn_id}Version"] = {
                'Description' => "Published SnapStart version number of #{fn_name} Lambda function",
                'Value' => { 'Fn::GetAtt' => [ver_id, 'Version'] },
                'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{fn_id}Version" } }
              }
            end

            if fn.respond_to?(:aliases?) && fn.aliases?
              Array(fn.aliases).each do |alias_obj|
                alias_id = AliasCompiler.alias_logical_id_for(fn_name, alias_obj.name)
                outputs["#{alias_id}Arn"] = {
                  'Description' => "Alias ARN for #{fn_name} (#{alias_obj.name})",
                  'Value' => { 'Ref' => alias_id },
                  'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{alias_id}Arn" } }
                }
              end
            end

            if fn.respond_to?(:deployment_preference?) && fn.deployment_preference?
              pref = fn.deployment_preference
              alias_id = CodeDeployCompiler.alias_logical_id_for(fn_name, pref.alias_name)
              dg_id = CodeDeployCompiler.deployment_group_logical_id_for(fn_name)
              outputs["#{alias_id}Arn"] = {
                'Description' => "Alias ARN for #{fn_name} (#{pref.alias_name})",
                'Value' => { 'Ref' => alias_id },
                'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{alias_id}Arn" } }
              }
              outputs[dg_id] = {
                'Description' => "CodeDeploy DeploymentGroup for #{fn_name}",
                'Value' => { 'Ref' => dg_id },
                'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{dg_id}" } }
              }
            end

            next unless fn.respond_to?(:function_url?) && fn.function_url?

            url_id = FunctionUrlCompiler.logical_id_for(fn_name)
            outputs[url_id] = {
              'Description' => "Function URL of #{fn_name} Lambda function",
              'Value' => { 'Fn::GetAtt' => [url_id, 'FunctionUrl'] },
              'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{url_id}" } }
            }
          end

          # Layer Outputs
          reused_layers_map = resolve_reused_layers
          layer_nodes = extract_collection(:layers)
          layer_nodes.each do |layer|
            layer_name = extract_name(layer)
            layer_id = LayerVersionCompiler.logical_id_for(layer_name)

            output_val = if reused_layers_map.key?(layer_name.to_s)
                           reused_layers_map[layer_name.to_s]
                         else
                           { 'Ref' => layer_id }
                         end

            outputs["#{layer_id}Arn"] = {
              'Description' => "ARN of #{layer_name} Lambda layer version",
              'Value' => output_val,
              'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{layer_id}Arn" } }
            }
          end

          # Schedule Outputs
          sched_nodes = extract_collection(:schedules)
          sched_nodes.each do |sched|
            sched_name = extract_name(sched)
            sched_id = ScheduleCompiler.logical_id_for(sched_name)

            outputs["#{sched_id}Arn"] = {
              'Description' => "ARN of #{sched_name} EventBridge schedule",
              'Value' => { 'Fn::GetAtt' => [sched_id, 'Arn'] },
              'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{sched_id}Arn" } }
            }
          end

          # EFS Access Point and Managed FileSystem Outputs
          mount_nodes = extract_collection(:mounts)
          mount_nodes.each do |mount|
            mount_name = extract_name(mount)

            if mount.respond_to?(:managed_file_system?) && mount.managed_file_system?
              fs_id = FileSystemCompiler.logical_id_for(mount_name)
              outputs["#{fs_id}Id"] = {
                'Description' => "File system ID of #{mount_name} managed EFS file system",
                'Value' => { 'Ref' => fs_id },
                'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{fs_id}Id" } }
              }
            end

            next unless mount.respond_to?(:managed_access_point?) && mount.managed_access_point?

            ap_id = AccessPointCompiler.logical_id_for(mount_name)

            outputs["#{ap_id}Arn"] = {
              'Description' => "ARN of #{mount_name} managed EFS access point",
              'Value' => { 'Fn::GetAtt' => [ap_id, 'Arn'] },
              'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{ap_id}Arn" } }
            }
          end

          # Security Group Outputs
          sg_nodes = extract_collection(:security_groups)
          sg_nodes.each do |sg|
            sg_name = extract_name(sg)
            lambda_sg_id = SecurityGroupCompiler.lambda_security_group_id_for(sg_name)
            efs_sg_id = SecurityGroupCompiler.efs_security_group_id_for(sg_name)

            outputs["#{lambda_sg_id}Id"] = {
              'Description' => "Security group ID of #{sg_name} Lambda function",
              'Value' => { 'Ref' => lambda_sg_id },
              'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{lambda_sg_id}Id" } }
            }

            outputs["#{efs_sg_id}Id"] = {
              'Description' => "Security group ID of #{sg_name} EFS mount target",
              'Value' => { 'Ref' => efs_sg_id },
              'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{efs_sg_id}Id" } }
            }
          end

          # Dashboard Output
          if application.respond_to?(:dashboard) && application.dashboard&.enabled?
            dashboard_id = DashboardCompiler.logical_id_for(application.dashboard.name)
            outputs['DashboardUrl'] = {
              'Description' => 'URL of CloudWatch Dashboard',
              'Value' => {
                'Fn::Sub' => "https://${AWS::Region}.console.aws.amazon.com/cloudwatch/home?region=${AWS::Region}#dashboards/dashboard/${#{dashboard_id}}"
              }
            }
          end

          # HTTP API Outputs
          extract_http_apis.each do |api|
            api_name = extract_name(api)
            api_id = HttpApiCompiler.logical_id_for(api_name)

            outputs["#{api_id}Url"] = {
              'Description' => "Endpoint URL of #{api_name} HTTP API",
              'Value' => { 'Fn::GetAtt' => [api_id, 'ApiEndpoint'] },
              'Export' => { 'Name' => { 'Fn::Sub' => "${AWS::StackName}-#{api_id}Url" } }
            }
          end

          # Explicit Stack Exports (Multi-stack Export/ImportValue)
          append_stack_exports(outputs)

          deep_sort_keys(outputs)
        end

        def resolve_function_dependencies(fn, local_layer_names, mount_map = {})
          fn_name = extract_name(fn)
          fn_id = FunctionCompiler.logical_id_for(fn_name)

          deps = ["#{fn_id}LogGroup"]

          # If attached layers are locally defined in this application, add their LayerVersion logical IDs
          attached_layers = fn.respond_to?(:layers) ? Array(fn.layers) : []
          attached_layers.each do |l_ref|
            l_name = extract_name(l_ref)
            deps << LayerVersionCompiler.logical_id_for(l_name) if local_layer_names.include?(l_name)
          end

          # If attached mounts are managed access points, add their AccessPoint logical IDs
          attached_mounts = fn.respond_to?(:mounts) ? Array(fn.mounts) : []
          attached_mounts.each do |m_ref|
            m_name = extract_mount_name(m_ref)
            next if m_name.nil?

            mount_obj = mount_map[m_name.to_s]
            if mount_obj.respond_to?(:managed_access_point?) && mount_obj.managed_access_point?
              deps << AccessPointCompiler.logical_id_for(m_name)
            end
            if mount_obj.respond_to?(:managed_file_system?) && mount_obj.managed_file_system?
              deps.concat(MountTargetCompiler.logical_ids_for(mount_obj))
            end
          end

          deps.uniq.sort
        end

        def extract_mount_name(m_ref)
          if m_ref.respond_to?(:symbolic_name)
            m_ref.symbolic_name
          elsif m_ref.respond_to?(:name)
            m_ref.name
          elsif m_ref.is_a?(Hash)
            m_ref[:name] || m_ref['name'] || m_ref[:symbolic_name] || m_ref['symbolic_name'] ||
              m_ref[:mount] || m_ref['mount']
          else
            m_ref.to_s.split(':', 2).first
          end
        end

        def discover_generated_queues
          sched_nodes = extract_collection(:schedules)
          queues = []

          sched_nodes.each do |sched|
            q_name = if sched.respond_to?(:dlq_name) && sched.dlq_name
                       sched.dlq_name
                     else
                       dlq = sched.respond_to?(:dlq) ? sched.dlq : nil
                       next if dlq.nil? || dlq.is_a?(Hash)

                       dlq_str = dlq.to_s.strip
                       next if dlq_str.empty? || dlq_str.start_with?('arn:')

                       dlq_str
                     end

            next if q_name.nil? || q_name.empty? || q_name.start_with?('arn:')

            queues << q_name
          end

          queues.uniq.sort
        end

        def resolve_function_defaults
          if application.respond_to?(:runtime_defaults) && application.runtime_defaults
            application.runtime_defaults
          else
            defaults
          end
        end

        def extract_collection(name)
          if application.respond_to?(name) && application.public_send(name)
            Array(application.public_send(name))
          elsif application.is_a?(Hash)
            Array(application[name.to_sym] || application[name.to_s])
          else
            []
          end
        end

        def extract_http_apis
          apis = extract_collection(:http_apis)
          return apis unless apis.empty?

          single = if application.respond_to?(:http_api) && application.http_api
                     application.http_api
                   elsif application.is_a?(Hash)
                     application[:http_api] || application['http_api']
                   end
          single ? [single] : []
        end

        def extract_rest_apis
          apis = extract_collection(:rest_apis)
          return apis unless apis.empty?

          single = if application.respond_to?(:rest_api) && application.rest_api
                     application.rest_api
                   elsif application.is_a?(Hash)
                     application[:rest_api] || application['rest_api']
                   end
          single ? [single] : []
        end

        def register_rest_api_parameters(api, params)
          api_id_param = resolve_rest_api_param_key(api.respond_to?(:rest_api_id) ? api.rest_api_id : nil)
          if api_id_param && !params.key?(api_id_param)
            params[api_id_param] = {
              'Description' => "REST API ID for #{api_id_param}",
              'Type' => 'String'
            }
          end

          root_res_param = resolve_rest_api_param_key(api.respond_to?(:root_resource_id) ? api.root_resource_id : nil)
          if root_res_param && !params.key?(root_res_param)
            params[root_res_param] = {
              'Description' => "REST API root resource ID for #{root_res_param}",
              'Type' => 'String'
            }
          end

          return unless api.respond_to?(:methods) && api.methods

          Array(api.methods).each do |m|
            res_param = resolve_rest_api_param_key(m.resource_id)
            if res_param && !params.key?(res_param)
              params[res_param] = {
                'Description' => "REST API resource ID for #{res_param}",
                'Type' => 'String'
              }
            end

            auth_param = resolve_rest_api_param_key(m.authorizer_id)
            next unless auth_param && !params.key?(auth_param)

            params[auth_param] = {
              'Description' => "REST API authorizer ID for #{auth_param}",
              'Type' => 'String'
            }
          end
        end

        def resolve_rest_api_param_key(val)
          return nil if val.nil?
          return LogicalId.pascalize(val) if val.is_a?(Symbol)

          resolve_s3_bucket_param_key(val)
        end

        def extract_name(item)
          if item.respond_to?(:logical_name)
            item.logical_name
          elsif item.respond_to?(:symbolic_name)
            item.symbolic_name
          elsif item.respond_to?(:name)
            item.name
          elsif item.is_a?(Hash)
            item[:logical_name] || item['logical_name'] ||
              item[:symbolic_name] || item['symbolic_name'] ||
              item[:name] || item['name']
          else
            item.to_s
          end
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

        def resolve_initial_context(user_context)
          app_ctx = build_application_context
          base = {}
          app_ctx.each { |k, v| base[k.to_s] = v }
          (user_context || {}).each { |k, v| base[k.to_s] = v }
          base
        end

        def build_application_context
          app_ctx = {}
          region = extract_app_val(:region)
          app_ctx[:region] = region.to_s if region

          account = extract_app_val(:account_constraint) || extract_app_val(:account)
          app_ctx[:account] = account.to_s if account

          stage = extract_app_val(:stage)
          app_ctx[:stage] = stage.to_s if stage

          app_ctx
        end

        def extract_app_val(method_name)
          if application.respond_to?(method_name) && application.public_send(method_name)
            application.public_send(method_name)
          elsif application.is_a?(Hash)
            application[method_name.to_sym] || application[method_name.to_s]
          end
        end

        def resolve_inferred_iam_statements_map(fn_nodes)
          explicit = context['inferred_iam_statements'] || context[:inferred_iam_statements]
          return explicit if explicit.is_a?(Hash) && !explicit.empty?

          src_dir = context['source_dir'] || context[:source_dir]
          return {} if src_dir.nil? || src_dir.to_s.strip.empty?
          return {} unless fn_nodes.any? { |fn| fn.respond_to?(:infer_permissions?) && fn.infer_permissions? }

          report = IAM::PolicyInferrer.infer_application(
            application,
            source_dir: src_dir.to_s,
            respect_auto_infer: true
          )
          report.inferred_statements_by_function
        end

        def resolve_reused_layers
          map = context[:reused_layers] || context['reused_layers']
          return {} unless map.is_a?(Hash)

          map.each_with_object({}) do |(k, v), memo|
            memo[k.to_s] = v.to_s
          end
        end

        def resolve_layer_compilation_context(layer, layer_name, fn_nodes)
          return context unless layer.respond_to?(:default_architecture?) && layer.default_architecture?

          ref_fns = fn_nodes.select do |fn|
            fn.respond_to?(:layers) && Array(fn.layers).map(&:to_s).include?(layer_name)
          end
          ref_archs = ref_fns.map { |fn| fn.respond_to?(:architecture) ? fn.architecture : nil }.compact.uniq

          inferred = if ref_archs.any?
                       ref_archs
                     elsif application.respond_to?(:architecture) && application.architecture
                       [application.architecture]
                     end
          return context unless inferred && !inferred.empty?

          context.merge(compatible_architectures: inferred)
        end

        def freeze_hash(hash)
          return {}.freeze if hash.nil?

          hash.each_with_object({}) do |(k, v), memo|
            memo[k.to_s] = v
          end.freeze
        end

        def extract_vpc_id_from_sg(sg)
          if sg.respond_to?(:vpc_id)
            sg.vpc_id
          elsif sg.is_a?(Hash)
            sg[:vpc_id] || sg['vpc_id']
          end
        end

        def resolve_vpc_param_key(v_id)
          if v_id.is_a?(Hash) && v_id['Ref']
            v_id['Ref'].to_s
          elsif v_id.respond_to?(:name) || v_id.is_a?(Symbol)
            name = v_id.respond_to?(:name) ? v_id.name : v_id
            LogicalId.pascalize(name)
          elsif v_id.is_a?(String) && !v_id.start_with?('vpc-')
            v_id
          end
        end

        def resolve_sns_topic_param_key(action)
          return nil if action.nil?

          if action.is_a?(Hash)
            return action['Ref'].to_s if action['Ref']
            return LogicalId.pascalize(action[:ref] || action['ref']) if action[:ref] || action['ref']

            nil
          elsif action.respond_to?(:name) || action.is_a?(Symbol)
            name = action.respond_to?(:name) ? action.name : action
            LogicalId.pascalize(name)
          elsif action.is_a?(String)
            str = action.strip
            return nil if str.start_with?('arn:')

            str
          end
        end

        def resolve_kms_key_param_key(kms_key)
          return nil if kms_key.nil?

          if kms_key.is_a?(Hash)
            return kms_key['Ref'].to_s if kms_key['Ref']
            return kms_key[:Ref].to_s if kms_key[:Ref]
            return LogicalId.pascalize(kms_key[:ref] || kms_key['ref']) if kms_key[:ref] || kms_key['ref']

            nil
          elsif kms_key.respond_to?(:name) || kms_key.is_a?(Symbol)
            name = kms_key.respond_to?(:name) ? kms_key.name : kms_key
            LogicalId.pascalize(name)
          end
        end

        def resolve_s3_bucket_param_key(bucket)
          return nil if bucket.nil?

          if bucket.is_a?(Hash)
            return bucket['Ref'].to_s if bucket['Ref']
            return bucket[:Ref].to_s if bucket[:Ref]
            return LogicalId.pascalize(bucket[:ref] || bucket['ref']) if bucket[:ref] || bucket['ref']

            nil
          elsif !bucket.is_a?(Symbol) && bucket.respond_to?(:name)
            LogicalId.pascalize(bucket.name)
          end
        end

        def resolve_subscription_destination_param_key(dest)
          return nil if dest.nil?

          if dest.is_a?(Hash) && dest['Ref']
            dest['Ref'].to_s
          elsif dest.is_a?(String)
            str = dest.strip
            return nil if str.start_with?('arn:aws:')

            str
          end
        end

        def resolve_subscription_role_param_key(role)
          return nil if role.nil?

          if role.is_a?(Hash) && role['Ref']
            role['Ref'].to_s
          elsif role.respond_to?(:name) || role.is_a?(Symbol)
            name = role.respond_to?(:name) ? role.name : role
            LogicalId.pascalize(name)
          elsif role.is_a?(String)
            str = role.strip
            return nil if str.start_with?('arn:aws:')

            str
          end
        end

        def resolve_async_destination_param_key(dest)
          return nil if dest.nil?

          case dest
          when Hash
            if dest['Ref']
              dest['Ref'].to_s
            elsif dest[:ref] || dest['ref']
              LogicalId.pascalize(dest[:ref] || dest['ref'])
            end
          when Symbol
            key = LogicalId.pascalize(dest)
            key.end_with?('Arn') ? key : "#{key}Arn"
          when String
            str = dest.strip
            return nil if str.start_with?('arn:aws:')

            str
          end
        end

        def register_deployment_preference_parameters(pref, params)
          role_param = resolve_s3_bucket_param_key(pref.role)
          if role_param && !params.key?(role_param)
            params[role_param] = {
              'Description' => "CodeDeploy service role ARN for #{role_param}",
              'Type' => 'String'
            }
          end

          Array(pref.alarms).each do |alarm_ref|
            next unless !alarm_ref.is_a?(Symbol) && alarm_ref.respond_to?(:name)

            alarm_param = LogicalId.pascalize(alarm_ref.name)
            next if alarm_param.empty? || params.key?(alarm_param)

            params[alarm_param] = {
              'Description' => "CloudWatch Alarm name for #{alarm_param}",
              'Type' => 'String'
            }
          end
        end

        def register_stack_export_parameters(params)
          return unless application.respond_to?(:stack_exports) && application.stack_exports

          Array(application.stack_exports).each do |exp|
            val = exp.value
            next unless !val.is_a?(Symbol) && !val.is_a?(Hash) && val.respond_to?(:name)

            param_key = LogicalId.pascalize(val.name)
            next if param_key.empty? || params.key?(param_key)

            params[param_key] = {
              'Description' => exp.description || "Parameter for exported value #{exp.output_key}",
              'Type' => 'String'
            }
          end
        end

        def append_stack_exports(outputs)
          return unless application.respond_to?(:stack_exports) && application.stack_exports

          Array(application.stack_exports).each do |exp|
            out_key = exp.output_key
            entry = {
              'Value' => format_stack_export_value(exp.value),
              'Export' => { 'Name' => exp.resolved_export_name_cfn }
            }
            entry['Description'] = exp.description if exp.description
            outputs[out_key] = entry
          end
        end

        def format_stack_export_value(val)
          if val.is_a?(Hash) || val.respond_to?(:resolve_export_name)
            val
          elsif !val.is_a?(Symbol) && val.respond_to?(:name)
            { 'Ref' => LogicalId.pascalize(val.name) }
          elsif val.is_a?(Symbol)
            { 'Ref' => LogicalId.pascalize(val) }
          else
            val.to_s
          end
        end

        def resolve_cross_stack_refs(obj)
          stack_map = application.respond_to?(:parent_stacks_map) ? (application.parent_stacks_map || {}) : {}
          transform_cross_stack_refs(obj, stack_map)
        end

        def transform_cross_stack_refs(obj, stack_map)
          if obj.respond_to?(:to_cfn) && obj.respond_to?(:resolve_export_name)
            obj.to_cfn(application: application, stack_map: stack_map)
          elsif obj.is_a?(Hash)
            obj.transform_values { |v| transform_cross_stack_refs(v, stack_map) }
          elsif obj.is_a?(Array)
            obj.map { |item| transform_cross_stack_refs(item, stack_map) }
          else
            obj
          end
        end
      end
    end
  end
end
