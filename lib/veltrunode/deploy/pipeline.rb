# frozen_string_literal: true

require_relative '../validation'
require_relative '../build'
require_relative '../aws'
require_relative '../aws/account_region_guard'
require_relative '../aws/change_set_manager'
require_relative '../aws/s3_uploader'
require_relative '../aws/ecr_pusher'
require_relative '../aws/rollback_diagnoser'
require_relative '../aws/rollback_notifier'
require_relative '../compiler/logical_id'
require_relative 'hook_runner'

module Veltrunode
  module Deploy
    class DeployError < Veltrunode::Error
      attr_reader :exit_code, :diagnostics, :failed_step, :rollback_performed,
                  :rollback_details, :rollback_report

      def initialize(
        message,
        exit_code: Pipeline::EXIT_DEPLOY_FAILED,
        diagnostics: [],
        failed_step: nil,
        rollback_performed: false,
        rollback_details: nil,
        rollback_report: nil
      )
        super(message)
        @exit_code = exit_code
        @diagnostics = Array(diagnostics)
        @failed_step = failed_step
        @rollback_performed = rollback_performed ? true : false
        @rollback_details = rollback_details
        @rollback_report = rollback_report
      end
    end

    class DeployResult
      attr_reader :status, :exit_code, :message, :stack_name, :change_set_name,
                  :summary, :changes, :events, :diagnostics, :no_changes,
                  :outputs, :dashboard_url, :hook_results, :rollback_performed,
                  :rollback_details, :rollback_report, :rollback_notifications

      def initialize(
        status:,
        exit_code: 0,
        message: nil,
        stack_name: nil,
        change_set_name: nil,
        summary: {},
        changes: [],
        events: [],
        diagnostics: [],
        no_changes: false,
        outputs: {},
        dashboard_url: nil,
        hook_results: [],
        rollback_performed: false,
        rollback_details: nil,
        rollback_report: nil,
        rollback_notifications: []
      )
        @status = status
        @exit_code = exit_code
        @message = message
        @stack_name = stack_name
        @change_set_name = change_set_name
        @summary = summary
        @changes = Array(changes).freeze
        @events = Array(events).freeze
        @diagnostics = Array(diagnostics).freeze
        @no_changes = no_changes
        @outputs = (outputs || {}).dup.freeze
        @dashboard_url = (dashboard_url || @outputs['DashboardUrl'] || @outputs[:DashboardUrl])&.freeze
        @hook_results = Array(hook_results).freeze
        @rollback_performed = rollback_performed ? true : false
        @rollback_details = rollback_details&.dup&.freeze
        @rollback_report = rollback_report
        @rollback_notifications = Array(rollback_notifications).freeze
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

      def to_h
        data = {
          'status' => @status.to_s,
          'exit_code' => @exit_code,
          'message' => @message,
          'stack_name' => @stack_name,
          'change_set_name' => @change_set_name,
          'summary' => @summary.transform_keys(&:to_s),
          'changes' => @changes.map { |c| c.respond_to?(:to_h) ? c.to_h : c },
          'events' => @events.map { |e| e.respond_to?(:to_h) ? e.to_h : e },
          'diagnostics' => @diagnostics.map { |d| d.respond_to?(:to_h) ? d.to_h : d },
          'no_changes' => @no_changes,
          'outputs' => @outputs,
          'dashboard_url' => @dashboard_url
        }
        data['hook_results'] = @hook_results.map { |h| h.respond_to?(:to_h) ? h.to_h : h } unless @hook_results.empty?
        if @rollback_performed
          data['rollback_performed'] = true
          data['rollback_details'] = @rollback_details if @rollback_details
        end
        data['rollback_report'] = @rollback_report.to_h if @rollback_report.respond_to?(:to_h)
        unless @rollback_notifications.empty?
          data['rollback_notifications'] = @rollback_notifications.map do |n|
            n.respond_to?(:to_h) ? n.to_h : n
          end
        end
        data.compact
      end
    end

    class Pipeline
      EXIT_SUCCESS = 0
      EXIT_INVALID_INPUT = 2
      EXIT_VALIDATION_FAILED = 3
      EXIT_AWS_AUTH_FAILED = 4
      EXIT_BUILD_FAILED = 5
      EXIT_PLAN_FAILED = 6
      EXIT_DEPLOY_FAILED = 7
      EXIT_POLICY_VIOLATION = 8

      PROTECTED_STAGES = %w[prod production staging].freeze

      class << self
        def execute(application, source_dir: nil, options: {}, on_progress: nil, on_plan: nil,
                    prompter: nil, on_hook: nil, on_rollback: nil)
          new(
            application,
            source_dir: source_dir,
            options: options,
            on_progress: on_progress,
            on_plan: on_plan,
            prompter: prompter,
            on_hook: on_hook,
            on_rollback: on_rollback
          ).execute
        end
      end

      attr_reader :application, :source_dir, :options, :on_progress, :on_plan, :prompter, :on_hook, :on_rollback

      def initialize(application, source_dir: nil, options: {}, on_progress: nil, on_plan: nil,
                     prompter: nil, on_hook: nil, on_rollback: nil)
        @application = application
        @source_dir = source_dir ? File.expand_path(source_dir.to_s) : Dir.pwd
        @options = options || {}
        @on_progress = on_progress
        @on_plan = on_plan
        @prompter = prompter
        @on_hook = on_hook
        @on_rollback = on_rollback
      end

      def execute
        if multi_stack_enabled?
          return MultiStackOrchestrator.execute(
            application,
            source_dir: source_dir,
            options: options,
            on_progress: on_progress,
            on_plan: on_plan,
            prompter: prompter,
            on_hook: on_hook,
            on_rollback: on_rollback
          )
        end

        if blue_green_enabled?
          return BlueGreenOrchestrator.execute(
            application,
            source_dir: source_dir,
            options: options,
            on_progress: on_progress,
            on_plan: on_plan,
            prompter: prompter
          )
        end

        guard_diags = []
        hook_results = []
        hook_diagnostics = []
        build_result = nil
        cs_result = nil
        outputs = {}
        current_step = :validate

        # 1. バリデーション
        step_validate!

        # 2. ビルド
        current_step = :build
        build_result = step_build!

        # 3. AWS アカウント・リージョンガード
        current_step = :aws_guard
        guard_diags = step_aws_guard!

        # 4. S3 アップロードおよび ECR コンテナイメージプッシュ
        current_step = :upload_artifacts
        step_s3_upload!(build_result)
        step_ecr_push!(build_result)

        # 5. Change Set 作成・差分表示
        current_step = :plan
        manager = resolve_change_set_manager
        cs_result = step_plan!(manager, build_result)

        if cs_result.changes.empty?
          outputs, dashboard_url = resolve_deploy_outputs(manager, cs_result.stack_name, build_result)
          return DeployResult.new(
            status: :success,
            exit_code: EXIT_SUCCESS,
            message: "No changes detected for stack '#{cs_result.stack_name}'. Stack is up to date.",
            stack_name: cs_result.stack_name,
            change_set_name: cs_result.change_set_name,
            summary: cs_result.summary,
            changes: [],
            diagnostics: guard_diags,
            no_changes: true,
            outputs: outputs,
            dashboard_url: dashboard_url
          )
        end

        # 6. 保護ステージの場合の承認確認
        current_step = :approval
        step_approval!(cs_result)

        # 7. pre_deploy フックの実行（失敗時は Change Set を実行せず中断）
        current_step = :pre_deploy
        step_run_pre_deploy_hooks!(cs_result, build_result, manager, hook_results, hook_diagnostics)

        # post_deploy 失敗時のロールバック用に直前テンプレートを取得
        previous_template = capture_previous_template_if_needed(manager, cs_result.stack_name)

        # 8. Change Set の実行
        current_step = :execute_change_set
        step_execute_change_set!(manager, cs_result)

        # 9. スタック更新完了待機
        current_step = :wait_stack
        events = step_wait_stack!(manager, cs_result)

        outputs, dashboard_url = resolve_deploy_outputs(manager, cs_result.stack_name, build_result)

        # 10. post_deploy フックの実行（失敗時は自動ロールバック）
        current_step = :post_deploy
        step_run_post_deploy_hooks!(
          cs_result,
          build_result,
          outputs,
          manager,
          previous_template,
          hook_results,
          hook_diagnostics
        )

        DeployResult.new(
          status: :success,
          exit_code: EXIT_SUCCESS,
          message: "Deployment successful for stack '#{cs_result.stack_name}'.",
          stack_name: cs_result.stack_name,
          change_set_name: cs_result.change_set_name,
          summary: cs_result.summary,
          changes: cs_result.changes,
          events: events,
          diagnostics: (guard_diags + hook_diagnostics).uniq,
          outputs: outputs,
          dashboard_url: dashboard_url,
          hook_results: hook_results
        )
      rescue DeployError => e
        failed_step = e.failed_step || current_step
        rollback_performed = e.rollback_performed
        rollback_details = e.rollback_details
        rollback_report = e.rollback_report

        notify_results, notify_diags = step_notify_rollback(rollback_report)

        on_fail_diags = step_run_on_failure_hooks(
          error: e,
          failed_step: failed_step,
          cs_result: cs_result,
          build_result: build_result,
          outputs: outputs,
          rollback_performed: rollback_performed,
          hook_results: hook_results
        )

        all_diags = (Array(guard_diags) + Array(hook_diagnostics) + Array(e.diagnostics) +
                     Array(notify_diags) + Array(on_fail_diags)).uniq
        DeployResult.new(
          status: :error,
          exit_code: e.exit_code,
          message: e.message,
          stack_name: cs_result&.stack_name,
          change_set_name: cs_result&.change_set_name,
          diagnostics: all_diags,
          hook_results: hook_results,
          rollback_performed: rollback_performed,
          rollback_details: rollback_details,
          rollback_report: rollback_report,
          rollback_notifications: notify_results
        )
      end

      def protected_stage?
        stage = application.stage.to_s.downcase
        return true if PROTECTED_STAGES.include?(stage)

        has_policy = application.respond_to?(:policies) && Array(application.policies).any? do |p|
          p.applies_to?(application.stage)
        end
        return true if has_policy

        false
      end

      private

      def multi_stack_enabled?
        return false if options[:stack_sub_deploy]

        application.respond_to?(:multi_stack?) && application.multi_stack?
      end

      def blue_green_enabled?
        return false if options[:blue_green_sub_deploy] || options[:blue_green] == false

        application.respond_to?(:blue_green?) && application.blue_green?
      end

      def hooks_enabled?
        return false if options[:skip_hooks] || options[:no_hooks]

        application.respond_to?(:hooks?) && application.hooks?
      end

      def build_hook_runner
        HookRunner.new(
          application: application,
          source_dir: source_dir,
          command_runner: options[:hook_command_runner],
          on_hook: on_hook
        )
      end

      def build_hook_context(cs_result:, build_result:, outputs:, deploy_status:, extra: {})
        default_name = if application.respond_to?(:effective_stack_name)
                         application.effective_stack_name
                       else
                         "#{application.name}-#{application.stage}"
                       end
        ctx = {
          stack_name: cs_result&.stack_name || default_name,
          change_set_name: cs_result&.change_set_name,
          changes_count: cs_result&.changes&.size,
          template_path: build_result.respond_to?(:template_path) ? build_result.template_path : nil,
          manifest_path: build_result.respond_to?(:manifest_path) ? build_result.manifest_path : nil,
          outputs: outputs || {},
          deploy_status: deploy_status
        }
        ctx.merge(extra || {})
      end

      def step_run_pre_deploy_hooks!(cs_result, build_result, manager, hook_results, hook_diagnostics)
        return unless hooks_enabled? && application.hooks.pre_deploy?

        ctx = build_hook_context(
          cs_result: cs_result,
          build_result: build_result,
          outputs: {},
          deploy_status: 'deploying'
        )
        outcome = build_hook_runner.run_event(:pre_deploy, hooks: application.hooks, context: ctx)
        hook_results.concat(outcome.results)
        hook_diagnostics.concat(outcome.diagnostics)
        return if outcome.success?

        safe_delete_change_set(manager, cs_result)
        raise DeployError.new(
          "Deployment aborted: pre_deploy hook '#{outcome.failed_hook.name}' failed: " \
          "#{outcome.failed_result.message}",
          exit_code: EXIT_DEPLOY_FAILED,
          diagnostics: outcome.diagnostics,
          failed_step: :pre_deploy
        )
      end

      def safe_delete_change_set(manager, cs_result)
        return unless cs_result && manager.respond_to?(:delete_change_set)

        manager.delete_change_set(
          stack_name: cs_result.stack_name,
          change_set_name: cs_result.change_set_name
        )
      rescue StandardError
        # Change Set のクリーンアップ失敗で元のフック失敗を隠蔽しない
        nil
      end

      def capture_previous_template_if_needed(manager, stack_name)
        return nil unless hooks_enabled? && application.hooks.post_deploy?
        return nil unless application.hooks.rollback_on_post_deploy_failure?
        return nil if options[:no_rollback]
        return nil unless manager.respond_to?(:fetch_stack_template)

        manager.fetch_stack_template(stack_name)
      rescue StandardError
        nil
      end

      def step_run_post_deploy_hooks!(cs_result, build_result, outputs, manager, previous_template,
                                      hook_results, hook_diagnostics)
        return unless hooks_enabled? && application.hooks.post_deploy?

        ctx = build_hook_context(
          cs_result: cs_result,
          build_result: build_result,
          outputs: outputs,
          deploy_status: 'succeeded'
        )
        outcome = build_hook_runner.run_event(:post_deploy, hooks: application.hooks, context: ctx)
        hook_results.concat(outcome.results)
        hook_diagnostics.concat(outcome.diagnostics)
        return if outcome.success?

        rollback_performed = false
        rollback_details = nil
        if should_rollback_on_post_deploy_failure?(outcome.failed_hook)
          rollback_performed, rollback_details = step_rollback_after_hook_failure!(
            manager,
            cs_result,
            previous_template,
            hook_diagnostics
          )
        end

        rb_report = if rollback_performed
                      build_hook_rollback_report(cs_result, outcome.failed_hook, outcome.failed_result,
                                                 outcome.diagnostics)
                    end

        rb_suffix = rollback_performed ? " Stack '#{cs_result.stack_name}' was rolled back." : ''
        raise DeployError.new(
          "Deployment failed: post_deploy hook '#{outcome.failed_hook.name}' failed: " \
          "#{outcome.failed_result.message}.#{rb_suffix}",
          exit_code: EXIT_DEPLOY_FAILED,
          diagnostics: outcome.diagnostics,
          failed_step: :post_deploy,
          rollback_performed: rollback_performed,
          rollback_details: rollback_details,
          rollback_report: rb_report
        )
      end

      def build_hook_rollback_report(cs_result, failed_hook, failed_result, hook_diags)
        cause = Veltrunode::AWS::RollbackRootCause.new(
          logical_resource_id: failed_hook.name,
          resource_type: 'Veltrunode::DeployHook',
          resource_status: 'HOOK_FAILED',
          error_message: failed_result.message,
          code: 'VLT-CFN-HOOK-FAILED',
          category: 'post_deploy_hook_failure',
          suggested_action: "Inspect the post_deploy hook '#{failed_hook.name}' logs and fix the root cause."
        )
        Veltrunode::AWS::RollbackReport.new(
          stack_name: cs_result.stack_name,
          application_name: application.name,
          stage: application.stage,
          region: application.region,
          change_set_name: cs_result.change_set_name,
          trigger: 'post_deploy_hook_rollback',
          root_causes: [cause],
          diagnostics: hook_diags,
          logs_excerpt: failed_result.stderr
        )
      end

      def step_notify_rollback(rollback_report)
        return [[], []] unless rollback_report

        notification = application.respond_to?(:rollback_notification) ? application.rollback_notification : nil
        outcome = Veltrunode::AWS::RollbackNotifier.notify(
          report: rollback_report,
          notification: notification,
          on_rollback: on_rollback,
          stage: application.stage,
          source_dir: source_dir,
          options: options
        )
        [outcome.results, outcome.diagnostics]
      rescue StandardError => e
        diag = Diagnostics::Diagnostic.new(
          code: 'VLT-CFN-ROLLBACK-NOTIFY-FAILED',
          severity: :warning,
          summary: "Rollback notification dispatch failed unexpectedly: #{e.message}",
          suggested_action: 'Check the on_rollback notification configuration.'
        )
        [[], [diag]]
      end

      def should_rollback_on_post_deploy_failure?(failed_hook)
        return false if options[:no_rollback]
        return false unless application.hooks.rollback_on_post_deploy_failure?

        failed_hook.nil? || failed_hook.rollback_on_failure?
      end

      def step_rollback_after_hook_failure!(manager, cs_result, previous_template, hook_diagnostics)
        rollback_handler = options[:rollback_handler]
        details = if rollback_handler
                    invoke_rollback_handler(rollback_handler, cs_result, previous_template)
                  elsif manager.respond_to?(:rollback_stack)
                    manager.rollback_stack(
                      stack_name: cs_result.stack_name,
                      previous_template: previous_template
                    ) { |ev| on_progress&.call(ev) }
                  else
                    return [false, { 'skipped' => true, 'reason' => 'rollback_stack not supported by manager' }]
                  end

        normalized = details.is_a?(Hash) ? details.transform_keys(&:to_s) : { 'result' => details }
        normalized['stack_name'] ||= cs_result.stack_name
        [true, normalized]
      rescue StandardError => e
        hook_diagnostics << Diagnostics::Diagnostic.new(
          code: 'VLT-CFN-HOOK-ROLLBACK',
          severity: :error,
          summary: "Automatic rollback for stack '#{cs_result.stack_name}' after post_deploy hook failure " \
                   "failed: #{e.message}",
          suggested_action: "Inspect CloudFormation stack '#{cs_result.stack_name}' and manually roll back " \
                            'or redeploy a known-good version.',
          evidence: {
            'stack_name' => cs_result.stack_name,
            'change_set_name' => cs_result.change_set_name,
            'error' => e.message
          }.compact
        )
        [false, { 'stack_name' => cs_result.stack_name, 'error' => e.message }]
      end

      def invoke_rollback_handler(handler, cs_result, previous_template)
        if handler.respond_to?(:arity) && handler.arity == 1
          handler.call(cs_result.stack_name)
        else
          handler.call(
            stack_name: cs_result.stack_name,
            change_set_name: cs_result.change_set_name,
            previous_template: previous_template
          )
        end
      end

      def step_run_on_failure_hooks(error:, failed_step:, cs_result:, build_result:, outputs:,
                                    rollback_performed:, hook_results:)
        return [] unless hooks_enabled? && application.hooks.on_failure?

        ctx = build_hook_context(
          cs_result: cs_result,
          build_result: build_result,
          outputs: outputs,
          deploy_status: 'failed',
          extra: {
            failure_reason: error.message,
            failed_step: failed_step.to_s,
            rollback_performed: rollback_performed,
            error: error
          }
        )
        outcome = build_hook_runner.run_event(:on_failure, hooks: application.hooks, context: ctx)
        hook_results.concat(outcome.results)
        outcome.diagnostics
      rescue StandardError => e
        [
          Diagnostics::Diagnostic.new(
            code: 'VLT-CFN-HOOK-WARN',
            severity: :warning,
            summary: "on_failure hook execution encountered an unexpected error: #{e.message}",
            suggested_action: 'Check the on_failure hook definition and logs.'
          )
        ]
      end

      def step_validate!
        val_opts = { source_dir: source_dir }
        val_opts[:guardrails_path] = options[:guardrails] if options[:guardrails]
        diagnostics = Veltrunode::Validation::Engine.run(application, **val_opts)
        errors = diagnostics.select { |d| d.severity == :error }
        return if errors.empty?

        is_policy_violation = errors.any? do |d|
          d.code == 'VLT-IAM-001' || (d.evidence.is_a?(Hash) && d.evidence['policy_violation'])
        end
        exit_code = is_policy_violation ? EXIT_POLICY_VIOLATION : EXIT_VALIDATION_FAILED
        raise DeployError.new("Validation failed with #{errors.size} error(s).",
                              exit_code: exit_code,
                              diagnostics: diagnostics)
      end

      def step_build!
        no_cache = options[:no_cache] || false
        build_opts = { source_dir: source_dir, no_cache: no_cache }
        build_opts[:no_docker] = true if options[:no_docker]
        build_opts[:guardrails_path] = options[:guardrails] if options[:guardrails]
        Veltrunode::Build::Pipeline.execute(application, **build_opts)
      rescue Veltrunode::ValidationError => e
        is_policy_violation = Array(e.diagnostics).any? do |d|
          d.code == 'VLT-IAM-001' || (d.evidence.is_a?(Hash) && d.evidence['policy_violation'])
        end
        exit_code = is_policy_violation ? EXIT_POLICY_VIOLATION : EXIT_VALIDATION_FAILED
        raise DeployError.new("Build validation failed: #{e.message}", exit_code: exit_code, diagnostics: e.diagnostics)
      rescue StandardError => e
        raise DeployError.new("Build failed: #{e.message}", exit_code: EXIT_BUILD_FAILED)
      end

      def step_aws_guard!
        guard_diags = Veltrunode::AWS::AccountRegionGuard.check(application)
        errors = guard_diags.select { |d| d.severity == :error }
        unless errors.empty?
          raise DeployError.new(
            "Deployment aborted: AWS verification failed with #{errors.size} error(s).",
            exit_code: EXIT_AWS_AUTH_FAILED,
            diagnostics: guard_diags
          )
        end

        guard_diags
      rescue DeployError
        raise
      rescue StandardError => e
        raise DeployError.new("AWS account/region verification failed: #{e.message}", exit_code: EXIT_AWS_AUTH_FAILED)
      end

      def step_s3_upload!(build_result)
        bucket = options[:bucket] || (application.respond_to?(:artifact_bucket) ? application.artifact_bucket : nil)
        return unless bucket && !bucket.to_s.strip.empty?

        uploader = options[:s3_uploader] || Veltrunode::AWS::S3Uploader.new(bucket: bucket, application: application)
        uploader.upload_and_update_template(build_result)
      rescue StandardError => e
        raise DeployError.new("S3 upload failed: #{e.message}", exit_code: EXIT_DEPLOY_FAILED)
      end

      def step_ecr_push!(build_result)
        has_dockerfile_images = application.respond_to?(:functions) && Array(application.functions).any? do |fn|
          fn.respond_to?(:image_dockerfile) && fn.image_dockerfile
        end
        return unless has_dockerfile_images

        pusher = options[:ecr_pusher] || Veltrunode::AWS::EcrPusher.new(application: application)
        pusher.push_and_update_template(build_result)
      rescue StandardError => e
        raise DeployError.new("ECR push failed: #{e.message}", exit_code: EXIT_DEPLOY_FAILED)
      end

      def step_plan!(manager, build_result)
        cs_result = manager.create_and_describe_change_set(build_result.template_path)
        on_plan&.call(cs_result)
        cs_result
      rescue StandardError => e
        raise DeployError.new("Plan failed: #{e.message}", exit_code: EXIT_DEPLOY_FAILED)
      end

      def step_approval!(cs_result)
        return unless protected_stage?
        return if options[:yes]

        approved = request_approval(cs_result)
        return if approved

        raise DeployError.new("Deployment to protected stage '#{application.stage}' cancelled by user.",
                              exit_code: EXIT_DEPLOY_FAILED)
      end

      def request_approval(cs_result)
        return prompter.call(application.stage, cs_result) if prompter

        return false unless $stdin.respond_to?(:tty?) && $stdin.tty?

        $stdout.print "Deploying to protected stage '#{application.stage}'. Are you sure? [y/N]: "
        $stdout.flush
        answer = $stdin.gets&.strip&.downcase
        %w[y yes].include?(answer)
      rescue StandardError
        false
      end

      def step_execute_change_set!(manager, cs_result)
        manager.execute_change_set(
          stack_name: cs_result.stack_name,
          change_set_name: cs_result.change_set_name
        )
      rescue StandardError => e
        raise DeployError.new("Failed to execute Change Set: #{e.message}", exit_code: EXIT_DEPLOY_FAILED)
      end

      def step_wait_stack!(manager, cs_result)
        manager.wait_for_stack_completion(cs_result.stack_name) do |event|
          on_progress&.call(event)
        end
      rescue Veltrunode::AWS::ChangeSetError => e
        events = if e.events && !e.events.empty?
                   e.events
                 elsif manager.respond_to?(:fetch_all_stack_events)
                   manager.fetch_all_stack_events(cs_result.stack_name)
                 else
                   []
                 end
        cfn_client = if manager.respond_to?(:client)
                       begin
                         manager.client
                       rescue StandardError
                         nil
                       end
                     end
        report = Veltrunode::AWS::RollbackDiagnoser.analyze(
          stack_name: cs_result.stack_name,
          events: events,
          client: cfn_client,
          application: application,
          change_set_name: cs_result.change_set_name
        )
        raise DeployError.new(
          "Stack update failed: #{e.message}",
          exit_code: EXIT_DEPLOY_FAILED,
          diagnostics: report.diagnostics,
          failed_step: :wait_stack,
          rollback_performed: true,
          rollback_report: report
        )
      rescue StandardError => e
        raise DeployError.new("Stack update failed: #{e.message}", exit_code: EXIT_DEPLOY_FAILED)
      end

      def resolve_change_set_manager
        options[:change_set_manager] || Veltrunode::AWS::ChangeSetManager.new(application: application)
      end

      def resolve_deploy_outputs(manager, stack_name, _build_result)
        outputs = {}

        if manager.respond_to?(:stack_outputs)
          outputs = manager.stack_outputs(stack_name) || {}
        elsif manager.respond_to?(:client)
          begin
            res = manager.client.describe_stacks(stack_name: stack_name)
            stack = res.stacks&.first
            outputs = stack.outputs.to_h { |o| [o.output_key, o.output_value] } if stack&.outputs
          rescue StandardError
            # ignore
          end
        end

        dashboard_url = outputs['DashboardUrl'] || outputs[:DashboardUrl]
        if dashboard_url.nil? && application.respond_to?(:dashboard) && application.dashboard&.enabled?
          region = application.respond_to?(:region) ? application.region : 'ap-northeast-1'
          dash_name = if application.dashboard.name && application.dashboard.name.to_s != 'default'
                        "#{stack_name}-#{Veltrunode::Compiler::LogicalId.for_dashboard(application.dashboard.name)}"
                      else
                        "#{stack_name}-Dashboard"
                      end
          dashboard_url = "https://#{region}.console.aws.amazon.com/cloudwatch/home?region=#{region}#dashboards/dashboard/#{dash_name}"
          outputs['DashboardUrl'] ||= dashboard_url
        end

        [outputs, dashboard_url]
      end
    end
  end
end

require_relative 'blue_green_orchestrator'
require_relative 'multi_stack_orchestrator'
