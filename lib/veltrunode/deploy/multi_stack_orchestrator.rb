# frozen_string_literal: true

require_relative '../graph/stack_graph'
require_relative 'pipeline'

module Veltrunode
  module Deploy
    class MultiStackDeployResult
      attr_reader :status,
                  :exit_code,
                  :message,
                  :stack_name,
                  :change_set_name,
                  :summary,
                  :changes,
                  :events,
                  :diagnostics,
                  :no_changes,
                  :outputs,
                  :dashboard_url,
                  :hook_results,
                  :rollback_performed,
                  :rollback_details,
                  :deploy_order,
                  :stack_results,
                  :failed_stack

      def initialize(
        status:,
        exit_code: 0,
        message: nil,
        deploy_order: [],
        stack_results: {},
        failed_stack: nil,
        diagnostics: []
      )
        @status = status
        @exit_code = exit_code
        @message = message
        @deploy_order = Array(deploy_order).map(&:to_s).freeze
        @stack_results = (stack_results || {}).dup.freeze
        @failed_stack = failed_stack&.to_s&.freeze
        @diagnostics = Array(diagnostics).uniq.freeze

        results_list = @stack_results.values
        @stack_name = results_list.map(&:stack_name).compact.join(', ')
        @change_set_name = results_list.last&.change_set_name
        @summary = aggregate_summary(results_list)
        @changes = results_list.flat_map { |r| Array(r.changes) }.freeze
        @events = results_list.flat_map { |r| Array(r.events) }.freeze
        @no_changes = !results_list.empty? && results_list.all?(&:no_changes?)
        @outputs = aggregate_outputs(@stack_results)
        @dashboard_url = results_list.map(&:dashboard_url).compact.first
        @hook_results = results_list.flat_map { |r| r.respond_to?(:hook_results) ? Array(r.hook_results) : [] }.freeze
        @rollback_performed = results_list.any? { |r| r.respond_to?(:rollback_performed?) && r.rollback_performed? }
        rb_res = results_list.find { |r| r.respond_to?(:rollback_details) && r.rollback_details }
        @rollback_details = rb_res&.rollback_details
        freeze
      end

      def success?
        @status == :success
      end

      def no_changes?
        @no_changes
      end

      def rollback_performed?
        @rollback_performed
      end

      def multi_stack_summary
        {
          'mode' => 'deploy',
          'deploy_order' => @deploy_order,
          'failed_stack' => @failed_stack,
          'stacks' => @stack_results.transform_values do |res|
            {
              'status' => res.status.to_s,
              'exit_code' => res.exit_code,
              'stack_name' => res.stack_name,
              'no_changes' => res.no_changes?,
              'message' => res.message
            }.compact
          end
        }.compact
      end

      def to_h
        data = {
          'status' => @status.to_s,
          'exit_code' => @exit_code,
          'message' => @message,
          'stack_name' => @stack_name,
          'summary' => @summary.transform_keys(&:to_s),
          'events' => @events.map { |e| e.respond_to?(:to_h) ? e.to_h : e },
          'diagnostics' => @diagnostics.map { |d| d.respond_to?(:to_h) ? d.to_h : d },
          'no_changes' => @no_changes,
          'outputs' => @outputs,
          'multi_stack' => multi_stack_summary
        }
        data['dashboard_url'] = @dashboard_url if @dashboard_url
        data['hook_results'] = @hook_results.map(&:to_h) unless @hook_results.empty?
        data['rollback_performed'] = true if @rollback_performed
        data.compact
      end

      private

      def aggregate_summary(results_list)
        totals = { add: 0, modify: 0, replace: 0, remove: 0 }
        results_list.each do |res|
          next unless res.summary.is_a?(Hash)

          totals.each_key do |k|
            totals[k] += (res.summary[k] || res.summary[k.to_s] || 0).to_i
          end
        end
        totals.freeze
      end

      def aggregate_outputs(results_hash)
        results_hash.each_with_object({}) do |(stack_key, res), memo|
          memo[stack_key.to_s] = res.outputs if res.respond_to?(:outputs) && res.outputs && !res.outputs.empty?
        end.freeze
      end
    end

    class MultiStackOrchestrator
      class << self
        def execute(application, source_dir: nil, options: {}, on_progress: nil, on_plan: nil,
                    prompter: nil, on_hook: nil, on_stack: nil, on_rollback: nil)
          new(
            application,
            source_dir: source_dir,
            options: options,
            on_progress: on_progress,
            on_plan: on_plan,
            prompter: prompter,
            on_hook: on_hook,
            on_stack: on_stack,
            on_rollback: on_rollback
          ).execute
        end
      end

      attr_reader :application, :source_dir, :options, :on_progress, :on_plan,
                  :prompter, :on_hook, :on_stack, :on_rollback

      def initialize(application, source_dir: nil, options: {}, on_progress: nil, on_plan: nil,
                     prompter: nil, on_hook: nil, on_stack: nil, on_rollback: nil)
        @application = application
        @source_dir = source_dir ? File.expand_path(source_dir.to_s) : Dir.pwd
        @options = options || {}
        @on_progress = on_progress
        @on_plan = on_plan
        @prompter = prompter
        @on_hook = on_hook
        @on_stack = on_stack
        @on_rollback = on_rollback
      end

      def execute
        graph = Graph::StackGraph.build(@application, validate: true)
        ordered_stacks = resolve_target_stacks(graph)
        deploy_order = ordered_stacks.map(&:name)
        stack_results = {}
        all_diagnostics = []

        ordered_stacks.each do |stack|
          stack_app = stack.to_application(@application)
          @on_stack&.call(:start, stack, nil)
          res = deploy_single_stack(stack, stack_app)
          stack_results[stack.name] = res
          all_diagnostics.concat(Array(res.diagnostics))
          @on_stack&.call(:complete, stack, res)

          next if res.success?

          return MultiStackDeployResult.new(
            status: :error,
            exit_code: res.exit_code,
            message: "Multi-stack deployment aborted at stack '#{stack.name}' " \
                     "(#{stack_app.effective_stack_name}): #{res.message}",
            deploy_order: deploy_order,
            stack_results: stack_results,
            failed_stack: stack.name,
            diagnostics: all_diagnostics
          )
        end

        MultiStackDeployResult.new(
          status: :success,
          exit_code: Pipeline::EXIT_SUCCESS,
          message: "Multi-stack deployment succeeded for #{deploy_order.size} stack(s): #{deploy_order.join(' -> ')}.",
          deploy_order: deploy_order,
          stack_results: stack_results,
          diagnostics: all_diagnostics
        )
      rescue Veltrunode::ValidationError => e
        MultiStackDeployResult.new(
          status: :error,
          exit_code: Pipeline::EXIT_VALIDATION_FAILED,
          message: e.message,
          diagnostics: e.diagnostics
        )
      end

      private

      def resolve_target_stacks(graph)
        target = @options[:stack]
        return graph.deploy_order unless target && !target.to_s.strip.empty?

        include_deps = !@options[:only_stack]
        graph.deploy_order_for(target, include_dependencies: include_deps)
      end

      def deploy_single_stack(stack, stack_app)
        sub_options = @options.merge(stack_sub_deploy: true)
        deployer = @options[:stack_deployer]
        if deployer
          return deployer.call(stack_app) if deployer.respond_to?(:arity) && deployer.arity == 1

          return deployer.call(stack_app, stack: stack, source_dir: @source_dir, options: sub_options)
        end

        Pipeline.execute(
          stack_app,
          source_dir: @source_dir,
          options: sub_options,
          on_progress: @on_progress,
          on_plan: @on_plan,
          prompter: @prompter,
          on_hook: @on_hook,
          on_rollback: @on_rollback
        )
      end
    end
  end
end
