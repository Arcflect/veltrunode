# frozen_string_literal: true

require_relative 'dsl/secret_value'
require_relative 'dsl/reference'
require_relative 'dsl/base_builder'
require_relative 'dsl/permit_builder'
require_relative 'dsl/layer_builder'
require_relative 'dsl/efs_mount_builder'
require_relative 'dsl/managed_access_point_builder'
require_relative 'dsl/security_group_helper_builder'
require_relative 'dsl/vpc_helper_builder'
require_relative 'dsl/function_builder'
require_relative 'dsl/schedule_builder'
require_relative 'dsl/event_source_builder'
require_relative 'dsl/http_api_builder'
require_relative 'dsl/rest_api_builder'
require_relative 'dsl/function_url_builder'
require_relative 'dsl/cache_builder'
require_relative 'dsl/blue_green_builder'
require_relative 'dsl/hooks_builder'
require_relative 'dsl/rollback_notification_builder'
require_relative 'dsl/application_builder'
require_relative 'dsl/stack_builder'

module Veltrunode
  module DSL
    class << self
      def application(name, **, &)
        builder = ApplicationBuilder.new(name, **)
        builder.instance_eval(&) if block_given?
        builder.build
      end

      alias evaluate application

      def parse(content, filename = 'Veltrunodefile')
        normalized_content = preprocess_dsl_keywords(content)
        context = Module.new do
          extend Veltrunode::DSL
        end
        context.module_eval(normalized_content, filename, 1)
      end

      def load_file(path)
        raise ValidationError, "File not found: #{path}" unless File.exist?(path)

        content = File.read(path)
        parse(content, path)
      end

      private

      def preprocess_dsl_keywords(content)
        # Ruby 3.4 reserves 'retry' as a keyword. Normalize standalone 'retry ' to 'retry_policy '
        content.gsub(/(?<=^|\s)retry(?=\s)/, 'retry_policy')
      end
    end
  end
end
