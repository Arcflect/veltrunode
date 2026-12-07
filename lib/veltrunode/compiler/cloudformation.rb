# frozen_string_literal: true

require_relative 'logical_id'
require_relative 'cloudformation/function_compiler'
require_relative 'cloudformation/layer_version_compiler'
require_relative 'cloudformation/log_group_compiler'
require_relative 'cloudformation/queue_compiler'
require_relative 'cloudformation/dlq_alarm_compiler'
require_relative 'cloudformation/file_system_compiler'
require_relative 'cloudformation/mount_target_compiler'
require_relative 'cloudformation/replication_compiler'
require_relative 'cloudformation/backup_compiler'
require_relative 'cloudformation/efs_alarm_compiler'
require_relative 'cloudformation/access_point_compiler'
require_relative 'cloudformation/role_compiler'
require_relative 'cloudformation/schedule_compiler'
require_relative 'cloudformation/event_source_mapping_compiler'
require_relative 'cloudformation/sns_subscription_compiler'
require_relative 'cloudformation/s3_notification_compiler'
require_relative 'cloudformation/event_rule_compiler'
require_relative 'cloudformation/http_api_compiler'
require_relative 'cloudformation/rest_api_compiler'
require_relative 'cloudformation/function_url_compiler'
require_relative 'cloudformation/alias_compiler'
require_relative 'cloudformation/code_deploy_compiler'
require_relative 'cloudformation/template_compiler'

module Veltrunode
  module Compiler
    module CloudFormation
      class << self
        def compile(application, **)
          TemplateCompiler.compile(application, **)
        end

        def to_yaml(application, **)
          TemplateCompiler.to_yaml(application, **)
        end

        def generate(application, output_path: 'build/template.yml', **)
          TemplateCompiler.generate(application, output_path: output_path, **)
        end

        def compile_stacks(application, **)
          TemplateCompiler.compile_stacks(application, **)
        end
      end
    end
  end
end
