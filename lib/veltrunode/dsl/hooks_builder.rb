# frozen_string_literal: true

require_relative 'base_builder'
require_relative '../model/deploy_hooks'

module Veltrunode
  module DSL
    # Application レベルの hooks ブロック用 DSL ビルダー
    class HooksBuilder < BaseBuilder
      def initialize(**initial_opts)
        super()
        opts = initial_opts.transform_keys(&:to_sym)
        @pre_deploy = []
        @post_deploy = []
        @on_failure = []
        @rollback_on_post_deploy_failure = if opts.key?(:rollback_on_post_deploy_failure)
                                             opts[:rollback_on_post_deploy_failure] ? true : false
                                           else
                                             true
                                           end

        ingest_initial_entries(:pre_deploy, opts[:pre_deploy] || opts[:before_deploy])
        ingest_initial_entries(:post_deploy, opts[:post_deploy] || opts[:after_deploy])
        ingest_initial_entries(:on_failure, opts[:on_failure] || opts[:after_failure] || opts[:on_error])
      end

      def pre_deploy(command_or_name = nil, **kwargs, &block)
        register_hook(:pre_deploy, command_or_name, kwargs, block)
      end
      alias before_deploy pre_deploy

      def post_deploy(command_or_name = nil, **kwargs, &block)
        register_hook(:post_deploy, command_or_name, kwargs, block)
      end
      alias after_deploy post_deploy

      def on_failure(command_or_name = nil, **kwargs, &block)
        register_hook(:on_failure, command_or_name, kwargs, block)
      end
      alias after_failure on_failure
      alias on_error on_failure

      def rollback_on_post_deploy_failure(val = true) # rubocop:disable Style/OptionalBooleanParameter
        @rollback_on_post_deploy_failure = val ? true : false
      end

      def build
        Model::DeployHooks.new(
          pre_deploy: @pre_deploy,
          post_deploy: @post_deploy,
          on_failure: @on_failure,
          rollback_on_post_deploy_failure: @rollback_on_post_deploy_failure
        )
      end

      private

      def ingest_initial_entries(event, raw)
        return if raw.nil?

        entries = raw.is_a?(Array) ? raw : [raw]

        entries.each do |entry|
          if entry.is_a?(Model::DeployHook)
            target_list(event) << entry
          elsif entry.is_a?(Hash)
            register_hook(event, nil, entry, nil)
          elsif entry.is_a?(String)
            register_hook(event, entry, {}, nil)
          elsif entry.respond_to?(:call)
            register_hook(event, nil, {}, entry)
          end
        end
      end

      def register_hook(event, command_or_name, kwargs, block)
        opts = kwargs.transform_keys(&:to_sym)

        if command_or_name.is_a?(Hash)
          opts = command_or_name.transform_keys(&:to_sym).merge(opts)
          command_or_name = nil
        end

        if block
          opts[:callable] = block
          opts[:name] ||= command_or_name if command_or_name.is_a?(Symbol) || command_or_name.is_a?(String)
        elsif command_or_name.is_a?(Array) || command_or_name.is_a?(String)
          opts[:command] ||= command_or_name
        elsif command_or_name.is_a?(Symbol) && opts.key?(:command)
          opts[:name] ||= command_or_name
        elsif command_or_name
          opts[:command] ||= command_or_name.to_s
        end

        hook = Model::DeployHook.new(event: event, **opts)
        target_list(event) << hook
        hook
      end

      def target_list(event)
        case event
        when :pre_deploy then @pre_deploy
        when :post_deploy then @post_deploy
        when :on_failure then @on_failure
        end
      end
    end
  end
end
