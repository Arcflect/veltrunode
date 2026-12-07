# frozen_string_literal: true

require_relative '../graph/stack_graph'
require_relative 'pipeline'

module Veltrunode
  module Destroy
    class MultiStackDestroyResult
      attr_reader :status,
                  :exit_code,
                  :message,
                  :stack_name,
                  :resources,
                  :events,
                  :diagnostics,
                  :stack_not_found,
                  :destroy_order,
                  :stack_results,
                  :failed_stack

      def initialize(
        status:,
        exit_code: 0,
        message: nil,
        destroy_order: [],
        stack_results: {},
        failed_stack: nil,
        diagnostics: []
      )
        @status = status
        @exit_code = exit_code
        @message = message
        @destroy_order = Array(destroy_order).map(&:to_s).freeze
        @stack_results = (stack_results || {}).dup.freeze
        @failed_stack = failed_stack&.to_s&.freeze
        @diagnostics = Array(diagnostics).uniq.freeze

        results_list = @stack_results.values
        @stack_name = results_list.map(&:stack_name).compact.join(', ')
        @resources = results_list.flat_map { |r| Array(r.resources) }.freeze
        @events = results_list.flat_map { |r| Array(r.events) }.freeze
        @stack_not_found = !results_list.empty? && results_list.all?(&:stack_not_found?)
        freeze
      end

      def success?
        @status == :success
      end

      def stack_not_found?
        @stack_not_found
      end

      def multi_stack_summary
        {
          'mode' => 'destroy',
          'destroy_order' => @destroy_order,
          'failed_stack' => @failed_stack,
          'stacks' => @stack_results.transform_values do |res|
            {
              'status' => res.status.to_s,
              'exit_code' => res.exit_code,
              'stack_name' => res.stack_name,
              'stack_not_found' => res.stack_not_found?,
              'message' => res.message
            }.compact
          end
        }.compact
      end

      def to_h
        {
          'status' => @status.to_s,
          'exit_code' => @exit_code,
          'message' => @message,
          'stack_name' => @stack_name,
          'resources' => @resources.map { |r| r.respond_to?(:to_h) ? r.to_h : r },
          'events' => @events.map { |e| e.respond_to?(:to_h) ? e.to_h : e },
          'diagnostics' => @diagnostics.map { |d| d.respond_to?(:to_h) ? d.to_h : d },
          'stack_not_found' => @stack_not_found,
          'multi_stack' => multi_stack_summary
        }.compact
      end
    end

    class MultiStackOrchestrator
      class << self
        def execute(application, source_dir: nil, options: {}, on_preview: nil, on_progress: nil,
                    prompter: nil, on_stack: nil)
          new(
            application,
            source_dir: source_dir,
            options: options,
            on_preview: on_preview,
            on_progress: on_progress,
            prompter: prompter,
            on_stack: on_stack
          ).execute
        end
      end

      attr_reader :application, :source_dir, :options, :on_preview, :on_progress, :prompter, :on_stack

      def initialize(application, source_dir: nil, options: {}, on_preview: nil, on_progress: nil,
                     prompter: nil, on_stack: nil)
        @application = application
        @source_dir = source_dir ? File.expand_path(source_dir.to_s) : Dir.pwd
        @options = options || {}
        @on_preview = on_preview
        @on_progress = on_progress
        @prompter = prompter
        @on_stack = on_stack
      end

      def execute
        graph = Graph::StackGraph.build(@application, validate: true)
        ordered_stacks = resolve_target_stacks(graph)
        destroy_order = ordered_stacks.map(&:name)
        stack_results = {}
        all_diagnostics = []

        ordered_stacks.each do |stack|
          stack_app = stack.to_application(@application)
          @on_stack&.call(:start, stack, nil)
          res = destroy_single_stack(stack, stack_app)
          stack_results[stack.name] = res
          all_diagnostics.concat(Array(res.diagnostics))
          @on_stack&.call(:complete, stack, res)

          next if res.success?

          return MultiStackDestroyResult.new(
            status: :error,
            exit_code: res.exit_code,
            message: "Multi-stack destroy aborted at stack '#{stack.name}' " \
                     "(#{stack_app.effective_stack_name}): #{res.message}",
            destroy_order: destroy_order,
            stack_results: stack_results,
            failed_stack: stack.name,
            diagnostics: all_diagnostics
          )
        end

        MultiStackDestroyResult.new(
          status: :success,
          exit_code: Pipeline::EXIT_SUCCESS,
          message: "Multi-stack destroy succeeded in reverse dependency order: #{destroy_order.join(' -> ')}.",
          destroy_order: destroy_order,
          stack_results: stack_results,
          diagnostics: all_diagnostics
        )
      rescue Veltrunode::ValidationError => e
        MultiStackDestroyResult.new(
          status: :error,
          exit_code: Pipeline::EXIT_INVALID_INPUT,
          message: e.message,
          diagnostics: e.diagnostics
        )
      end

      private

      def resolve_target_stacks(graph)
        target = @options[:stack]
        return graph.destroy_order unless target && !target.to_s.strip.empty?

        include_dependents = @options[:include_dependents] ? true : false
        graph.destroy_order_for(target, include_dependents: include_dependents)
      end

      def destroy_single_stack(stack, stack_app)
        sub_options = @options.merge(stack_sub_destroy: true)
        runner = @options[:stack_destroyer_runner]
        if runner
          return runner.call(stack_app) if runner.respond_to?(:arity) && runner.arity == 1

          return runner.call(stack_app, stack: stack, source_dir: @source_dir, options: sub_options)
        end

        Pipeline.execute(
          stack_app,
          source_dir: @source_dir,
          options: sub_options,
          on_preview: @on_preview,
          on_progress: @on_progress,
          prompter: @prompter
        )
      end
    end
  end
end
