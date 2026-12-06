# frozen_string_literal: true

require 'json'
require 'open3'
require_relative '../diagnostics/diagnostic'

module Veltrunode
  module Deploy
    class HookExecutionResult
      attr_reader :event,
                  :name,
                  :command,
                  :exit_status,
                  :stdout,
                  :stderr,
                  :duration_ms,
                  :message,
                  :env_keys

      def initialize(
        event:,
        name:,
        success:,
        command: nil,
        exit_status: nil,
        stdout: '',
        stderr: '',
        duration_ms: 0,
        timed_out: false,
        message: nil,
        env_keys: []
      )
        @event = event.to_s.freeze
        @name = name.to_s.freeze
        @success = success ? true : false
        @command = command
        @exit_status = exit_status
        @stdout = stdout.to_s.freeze
        @stderr = stderr.to_s.freeze
        @duration_ms = duration_ms.to_i
        @timed_out = timed_out ? true : false
        @message = message&.to_s&.freeze
        @env_keys = Array(env_keys).map(&:to_s).sort.freeze
        freeze
      end

      def success?
        @success
      end

      def failed?
        !@success
      end

      def timed_out?
        @timed_out
      end

      def to_h
        data = {
          'event' => @event,
          'name' => @name,
          'success' => @success,
          'exit_status' => @exit_status,
          'duration_ms' => @duration_ms,
          'timed_out' => @timed_out,
          'message' => @message
        }
        data['command'] = @command if @command
        data['stdout'] = @stdout unless @stdout.empty?
        data['stderr'] = @stderr unless @stderr.empty?
        data['env_keys'] = @env_keys unless @env_keys.empty?
        data.compact
      end
    end

    class HookRunner
      RunOutcome = Struct.new(:success, :results, :diagnostics, :failed_hook, :failed_result, keyword_init: true) do
        def success?
          success ? true : false
        end

        def failed?
          !success?
        end
      end

      class << self
        def run_event(event, hooks:, application:, source_dir: Dir.pwd, context: {}, command_runner: nil, on_hook: nil)
          new(
            application: application,
            source_dir: source_dir,
            command_runner: command_runner,
            on_hook: on_hook
          ).run_event(event, hooks: hooks, context: context)
        end
      end

      attr_reader :application, :source_dir, :command_runner, :on_hook

      def initialize(application:, source_dir: Dir.pwd, command_runner: nil, on_hook: nil)
        @application = application
        @source_dir = source_dir ? File.expand_path(source_dir.to_s) : Dir.pwd
        @command_runner = command_runner
        @on_hook = on_hook
      end

      def run_event(event, hooks:, context: {})
        event_str = event.to_s
        target_hooks = select_hooks(hooks, event_str)
        return RunOutcome.new(success: true, results: [], diagnostics: []) if target_hooks.empty?

        results = []
        diagnostics = []

        target_hooks.each do |hook|
          @on_hook&.call(:start, hook, nil)
          result = execute_hook(hook, context)
          results << result
          @on_hook&.call(:complete, hook, result)

          next if result.success?

          if event_str == 'on_failure'
            diagnostics << build_warning_diagnostic(hook, result)
            next
          end

          if hook.continue_on_error?
            diagnostics << build_warning_diagnostic(hook, result)
            next
          end

          diagnostics << build_error_diagnostic(hook, result, context)
          return RunOutcome.new(
            success: false,
            results: results,
            diagnostics: diagnostics,
            failed_hook: hook,
            failed_result: result
          )
        end

        RunOutcome.new(success: true, results: results, diagnostics: diagnostics)
      end

      def build_env(hook:, context:)
        env = {
          'VELTRUNODE_APP' => @application.name.to_s,
          'VELTRUNODE_APPLICATION' => @application.name.to_s,
          'VELTRUNODE_STAGE' => @application.stage.to_s,
          'VELTRUNODE_REGION' => @application.region.to_s,
          'VELTRUNODE_HOOK_EVENT' => hook.event.to_s,
          'VELTRUNODE_HOOK_NAME' => hook.name.to_s,
          'VELTRUNODE_SOURCE_DIR' => @source_dir.to_s
        }

        if @application.respond_to?(:account_constraint) && @application.account_constraint
          env['VELTRUNODE_ACCOUNT'] = @application.account_constraint.to_s
        end

        assign_context_env(env, context)
        hook.env.each { |k, v| env[k.to_s] = v.to_s }
        env
      end

      private

      def select_hooks(hooks, event_str)
        return [] unless hooks

        list = hooks.respond_to?(:for) ? hooks.for(event_str) : Array(hooks)
        list.select { |h| h.applies_to_stage?(@application.stage) }
      end

      def assign_context_env(env, context)
        return unless context.is_a?(Hash)

        mapping = {
          stack_name: 'VELTRUNODE_STACK_NAME',
          change_set_name: 'VELTRUNODE_CHANGE_SET_NAME',
          template_path: 'VELTRUNODE_TEMPLATE_PATH',
          manifest_path: 'VELTRUNODE_MANIFEST_PATH',
          deploy_status: 'VELTRUNODE_DEPLOY_STATUS',
          failure_reason: 'VELTRUNODE_FAILURE_REASON',
          failed_step: 'VELTRUNODE_FAILED_STEP'
        }

        mapping.each do |ctx_key, env_key|
          val = context[ctx_key] || context[ctx_key.to_s]
          env[env_key] = val.to_s if val && !val.to_s.empty?
        end

        changes_count = context[:changes_count] || context['changes_count']
        env['VELTRUNODE_CHANGES_COUNT'] = changes_count.to_s unless changes_count.nil?

        outputs = context[:outputs] || context['outputs']
        env['VELTRUNODE_STACK_OUTPUTS_JSON'] = JSON.generate(outputs) if outputs.is_a?(Hash) && !outputs.empty?

        return unless context.key?(:rollback_performed) || context.key?('rollback_performed')

        rb = context.key?(:rollback_performed) ? context[:rollback_performed] : context['rollback_performed']
        env['VELTRUNODE_ROLLBACK_PERFORMED'] = rb ? 'true' : 'false'
      end

      def execute_hook(hook, context)
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        env = build_env(hook: hook, context: context)

        if hook.callable?
          execute_callable_hook(hook, env, context, started_at)
        else
          execute_shell_hook(hook, env, context, started_at)
        end
      end

      def execute_callable_hook(hook, env, context, started_at)
        ctx = context.merge(
          application: @application,
          event: hook.event,
          hook_name: hook.name,
          env: env,
          source_dir: @source_dir
        )

        outcome = hook.callable.call(ctx)
        elapsed_ms = elapsed_since(started_at)

        ok, msg = interpret_callable_outcome(outcome)
        HookExecutionResult.new(
          event: hook.event,
          name: hook.name,
          success: ok,
          exit_status: ok ? 0 : 1,
          duration_ms: elapsed_ms,
          message: msg,
          env_keys: env.keys
        )
      rescue StandardError => e
        HookExecutionResult.new(
          event: hook.event,
          name: hook.name,
          success: false,
          exit_status: 1,
          stderr: e.message,
          duration_ms: elapsed_since(started_at),
          message: "Hook '#{hook.name}' raised #{e.class}: #{e.message}",
          env_keys: env.keys
        )
      end

      def interpret_callable_outcome(outcome)
        if outcome.is_a?(Hash) && (outcome.key?(:ok) || outcome.key?('ok'))
          ok = outcome.key?(:ok) ? outcome[:ok] : outcome['ok']
          msg = outcome[:message] || outcome['message']
          return [ok ? true : false, msg || (ok ? 'Hook succeeded' : 'Hook returned ok: false')]
        end

        if outcome
          [true, 'Hook block succeeded']
        else
          [false, 'Hook block returned falsy value']
        end
      end

      def execute_shell_hook(hook, env, context, started_at)
        work_dir = resolve_working_dir(hook)
        stdout, stderr, exit_status, timed_out = if @command_runner
                                                   invoke_custom_runner(hook, env, work_dir, context)
                                                 else
                                                   run_subprocess(hook.command, env, work_dir, hook.timeout)
                                                 end
        elapsed_ms = elapsed_since(started_at)
        ok = !timed_out && exit_status.to_i.zero?

        msg = if timed_out
                "Hook '#{hook.name}' timed out after #{hook.timeout}s"
              elsif ok
                "Hook '#{hook.name}' exited with status 0"
              else
                err_detail = stderr.to_s.strip
                err_detail = stdout.to_s.strip if err_detail.empty?
                suffix = err_detail.empty? ? '' : ": #{err_detail}"
                "Hook '#{hook.name}' failed with exit status #{exit_status}#{suffix}"
              end

        HookExecutionResult.new(
          event: hook.event,
          name: hook.name,
          command: hook.command,
          success: ok,
          exit_status: exit_status,
          stdout: stdout,
          stderr: stderr,
          duration_ms: elapsed_ms,
          timed_out: timed_out,
          message: msg,
          env_keys: env.keys
        )
      rescue StandardError => e
        HookExecutionResult.new(
          event: hook.event,
          name: hook.name,
          command: hook.command,
          success: false,
          exit_status: 1,
          stderr: e.message,
          duration_ms: elapsed_since(started_at),
          message: "Hook '#{hook.name}' execution error: #{e.message}",
          env_keys: env.keys
        )
      end

      def resolve_working_dir(hook)
        return @source_dir unless hook.working_dir

        File.expand_path(hook.working_dir, @source_dir)
      end

      def invoke_custom_runner(hook, env, work_dir, context)
        res = @command_runner.call(
          command: hook.command,
          env: env,
          working_dir: work_dir,
          timeout: hook.timeout,
          hook: hook,
          context: context
        )
        normalize_runner_response(res)
      end

      def normalize_runner_response(res)
        if res.is_a?(Hash)
          [
            (res[:stdout] || res['stdout']).to_s,
            (res[:stderr] || res['stderr']).to_s,
            (res[:exit_status] || res['exit_status'] || 0).to_i,
            res[:timed_out] || res['timed_out'] ? true : false
          ]
        elsif res.is_a?(Array)
          [res[0].to_s, res[1].to_s, res[2].to_i, res[3] ? true : false]
        else
          ['', '', res ? 0 : 1, false]
        end
      end

      def run_subprocess(command, env, work_dir, timeout_seconds)
        spawn_args = command.is_a?(Array) ? command : [command.to_s]
        stdout_str = +''
        stderr_str = +''
        timed_out = false
        exit_status = 1

        Open3.popen3(env, *spawn_args, chdir: work_dir) do |stdin, stdout, stderr, wait_thr|
          stdin.close
          out_reader = Thread.new { stdout.read }
          err_reader = Thread.new { stderr.read }

          if wait_thr.join(timeout_seconds).nil?
            timed_out = true
            terminate_process(wait_thr.pid)
            wait_thr.join(2)
          else
            exit_status = wait_thr.value.exitstatus
          end

          stdout_str << out_reader.value.to_s
          stderr_str << err_reader.value.to_s
        end

        [stdout_str, stderr_str, exit_status, timed_out]
      end

      def terminate_process(pid)
        Process.kill('TERM', pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      def elapsed_since(started_at)
        ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round
      end

      def build_error_diagnostic(hook, result, context)
        Diagnostics::Diagnostic.new(
          code: 'VLT-CFN-HOOK-FAILED',
          severity: :error,
          summary: "Deploy hook '#{hook.name}' (#{hook.event}) failed: #{result.message}",
          suggested_action: "Inspect the #{hook.event} hook output and fix the underlying script or " \
                            'use `--skip-hooks` only when bypassing hooks intentionally.',
          evidence: {
            'event' => hook.event,
            'hook_name' => hook.name,
            'exit_status' => result.exit_status,
            'timed_out' => result.timed_out?,
            'stack_name' => context[:stack_name],
            'change_set_name' => context[:change_set_name]
          }.compact
        )
      end

      def build_warning_diagnostic(hook, result)
        Diagnostics::Diagnostic.new(
          code: 'VLT-CFN-HOOK-WARN',
          severity: :warning,
          summary: "Deploy hook '#{hook.name}' (#{hook.event}) failed (continuing): #{result.message}",
          suggested_action: "Check the #{hook.event} hook logs to verify whether manual follow-up is required.",
          evidence: {
            'event' => hook.event,
            'hook_name' => hook.name,
            'exit_status' => result.exit_status,
            'timed_out' => result.timed_out?
          }.compact
        )
      end
    end
  end
end
