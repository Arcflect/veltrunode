# frozen_string_literal: true

require 'json'
require 'net/http'
require 'open3'
require 'uri'
require_relative '../diagnostics/diagnostic'
require_relative '../destroy/pipeline'
require_relative 'pipeline'

module Veltrunode
  module Deploy
    class HealthCheckResult
      attr_reader :name, :type, :attempts, :message, :details, :duration_ms

      def initialize(name:, type:, passed:, attempts: 1, message: nil, details: {}, duration_ms: 0)
        @name = name.to_s.freeze
        @type = type.to_s.freeze
        @passed = passed ? true : false
        @attempts = attempts.to_i
        @message = message&.to_s&.freeze
        @details = (details || {}).dup.freeze
        @duration_ms = duration_ms.to_i
        freeze
      end

      def passed?
        @passed
      end

      def failed?
        !@passed
      end

      def to_h
        {
          'name' => @name,
          'type' => @type,
          'passed' => @passed,
          'attempts' => @attempts,
          'message' => @message,
          'details' => @details,
          'duration_ms' => @duration_ms
        }.compact
      end
    end

    class BlueGreenResult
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
                  :previous_color,
                  :previous_stage,
                  :previous_stack_name,
                  :target_color,
                  :target_stage,
                  :target_stack_name,
                  :health_check_results,
                  :traffic_switch_details,
                  :pruned_stage,
                  :pruned_stack_name,
                  :prune_result,
                  :deploy_result,
                  :phase_failed

      def initialize(
        status:,
        exit_code: 0,
        message: nil,
        previous_color: nil,
        previous_stage: nil,
        previous_stack_name: nil,
        target_color: nil,
        target_stage: nil,
        target_stack_name: nil,
        deploy_result: nil,
        health_check_results: [],
        traffic_switched: false,
        traffic_switch_details: {},
        pruned: false,
        pruned_stage: nil,
        pruned_stack_name: nil,
        prune_result: nil,
        diagnostics: [],
        phase_failed: nil
      )
        @status = status
        @exit_code = exit_code
        @message = message
        @previous_color = previous_color
        @previous_stage = previous_stage
        @previous_stack_name = previous_stack_name
        @target_color = target_color
        @target_stage = target_stage
        @target_stack_name = target_stack_name
        @deploy_result = deploy_result
        @stack_name = target_stack_name || deploy_result&.stack_name
        @change_set_name = deploy_result&.change_set_name
        @summary = deploy_result ? deploy_result.summary : {}
        @changes = Array(deploy_result&.changes).freeze
        @events = Array(deploy_result&.events).freeze
        @no_changes = deploy_result ? deploy_result.no_changes? : false
        @outputs = (deploy_result&.outputs || {}).dup.freeze
        @dashboard_url = deploy_result&.dashboard_url
        @health_check_results = Array(health_check_results).freeze
        @traffic_switched = traffic_switched ? true : false
        @traffic_switch_details = (traffic_switch_details || {}).dup.freeze
        @pruned = pruned ? true : false
        @pruned_stage = pruned_stage
        @pruned_stack_name = pruned_stack_name
        @prune_result = prune_result
        @diagnostics = Array(diagnostics).freeze
        @phase_failed = phase_failed
        freeze
      end

      def success?
        @status == :success
      end

      def no_changes?
        @no_changes
      end

      def health_checks_passed?
        @health_check_results.all?(&:passed?)
      end

      def traffic_switched?
        @traffic_switched
      end

      def pruned?
        @pruned
      end

      def blue_green_summary
        {
          'previous_color' => @previous_color,
          'previous_stage' => @previous_stage,
          'previous_stack_name' => @previous_stack_name,
          'target_color' => @target_color,
          'target_stage' => @target_stage,
          'target_stack_name' => @target_stack_name,
          'health_checks' => @health_check_results.map(&:to_h),
          'health_checks_passed' => health_checks_passed?,
          'traffic_switched' => @traffic_switched,
          'traffic_switch_details' => @traffic_switch_details,
          'pruned' => @pruned,
          'pruned_stage' => @pruned_stage,
          'pruned_stack_name' => @pruned_stack_name,
          'phase_failed' => @phase_failed&.to_s
        }.compact
      end

      def to_h
        {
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
          'dashboard_url' => @dashboard_url,
          'blue_green' => blue_green_summary
        }.compact
      end
    end

    class BlueGreenOrchestrator
      ENDPOINT_OUTPUT_KEYS = %w[
        ApiEndpoint
        HttpApiEndpoint
        RestApiEndpoint
        EndpointUrl
        ServiceEndpoint
      ].freeze

      class << self
        def execute(application, source_dir: nil, options: {}, on_progress: nil, on_plan: nil,
                    prompter: nil, on_phase: nil)
          new(
            application,
            source_dir: source_dir,
            options: options,
            on_progress: on_progress,
            on_plan: on_plan,
            prompter: prompter,
            on_phase: on_phase
          ).execute
        end
      end

      attr_reader :application, :blue_green, :source_dir, :options,
                  :on_progress, :on_plan, :prompter, :on_phase

      def initialize(application, source_dir: nil, options: {}, on_progress: nil, on_plan: nil,
                     prompter: nil, on_phase: nil)
        @application = application
        @blue_green = application.blue_green
        @source_dir = source_dir ? File.expand_path(source_dir.to_s) : Dir.pwd
        @options = options || {}
        @on_progress = on_progress
        @on_plan = on_plan
        @prompter = prompter
        @on_phase = on_phase
      end

      def execute
        unless @blue_green&.enabled?
          return Pipeline.execute(
            @application,
            source_dir: @source_dir,
            options: @options.merge(blue_green_sub_deploy: true),
            on_progress: @on_progress,
            on_plan: @on_plan,
            prompter: @prompter
          )
        end

        env = resolve_environments
        diagnostics = []

        # 1. Standby 環境の並行デプロイ（Active 環境は無傷のまま維持）
        notify_phase(:deploy_standby, env)
        target_app = build_stage_application(env[:target_stage], env[:target_color])
        deploy_result = step_deploy_standby(target_app)
        diagnostics.concat(Array(deploy_result.diagnostics))

        unless deploy_result.success?
          return build_result(
            status: :error,
            exit_code: deploy_result.exit_code,
            message: "Blue/Green standby deployment failed for '#{env[:target_stack_name]}': #{deploy_result.message}",
            env: env,
            deploy_result: deploy_result,
            diagnostics: diagnostics,
            phase_failed: :deploy
          )
        end

        context = build_context(env, target_app, deploy_result)

        # 2. 切り替え前健全性確認フック（スモークテスト）の実行
        notify_phase(:health_check, context)
        hc_results, hc_diags = step_run_health_checks(context)
        diagnostics.concat(hc_diags)

        if hc_results.any?(&:failed?)
          failed_names = hc_results.select(&:failed?).map(&:name).join(', ')
          return build_result(
            status: :error,
            exit_code: Pipeline::EXIT_DEPLOY_FAILED,
            message: "Blue/Green pre-switch health check failed (#{failed_names}). " \
                     "Traffic switch aborted; active environment '#{env[:previous_stack_name] || 'none'}' preserved.",
            env: env,
            deploy_result: deploy_result,
            health_check_results: hc_results,
            diagnostics: diagnostics,
            phase_failed: :health_check
          )
        end

        # 3. トラフィック切り替え
        notify_phase(:traffic_switch, context)
        switch_ok, switch_details, switch_diags = step_switch_traffic(context)
        diagnostics.concat(switch_diags)

        unless switch_ok
          return build_result(
            status: :error,
            exit_code: Pipeline::EXIT_DEPLOY_FAILED,
            message: "Blue/Green traffic switch failed for '#{env[:target_stack_name]}'. " \
                     'Previous environment was not pruned.',
            env: env,
            deploy_result: deploy_result,
            health_check_results: hc_results,
            traffic_switched: false,
            traffic_switch_details: switch_details,
            diagnostics: diagnostics,
            phase_failed: :traffic_switch
          )
        end

        # 4. トラフィック切り替え後の旧環境自動クリーンアップ（Prune）
        prune_outcome = step_prune_previous(env, context)
        diagnostics.concat(prune_outcome[:diagnostics])

        unless prune_outcome[:ok]
          return build_result(
            status: :error,
            exit_code: Pipeline::EXIT_DEPLOY_FAILED,
            message: "Traffic switched to '#{env[:target_stack_name]}', " \
                     "but pruning previous environment '#{env[:previous_stack_name]}' failed: " \
                     "#{prune_outcome[:error_message]}",
            env: env,
            deploy_result: deploy_result,
            health_check_results: hc_results,
            traffic_switched: true,
            traffic_switch_details: switch_details,
            pruned: false,
            prune_result: prune_outcome[:result],
            diagnostics: diagnostics,
            phase_failed: :prune
          )
        end

        notify_phase(:complete, context.merge(pruned: prune_outcome[:pruned]))

        build_result(
          status: :success,
          exit_code: Pipeline::EXIT_SUCCESS,
          message: build_success_message(env, prune_outcome),
          env: env,
          deploy_result: deploy_result,
          health_check_results: hc_results,
          traffic_switched: true,
          traffic_switch_details: switch_details,
          pruned: prune_outcome[:pruned],
          pruned_stage: prune_outcome[:pruned] ? env[:previous_stage] : nil,
          pruned_stack_name: prune_outcome[:pruned] ? env[:previous_stack_name] : nil,
          prune_result: prune_outcome[:result],
          diagnostics: diagnostics
        )
      end

      private

      def resolve_environments
        previous_color = detect_active_color
        target_color = @blue_green.resolve_target_color(previous_color)
        target_stage = @blue_green.stage_name_for(target_color)
        target_stack_name = @blue_green.stack_name_for(@application.name, target_color)
        previous_stage = previous_color ? @blue_green.stage_name_for(previous_color) : nil
        previous_stack_name = previous_color ? @blue_green.stack_name_for(@application.name, previous_color) : nil

        {
          previous_color: previous_color,
          previous_stage: previous_stage,
          previous_stack_name: previous_stack_name,
          target_color: target_color,
          target_stage: target_stage,
          target_stack_name: target_stack_name
        }
      end

      def detect_active_color
        explicit = @options[:active_stage] || @options[:active_color]
        return normalize_detected_color(explicit) if explicit

        if @options[:state_resolver]
          resolved = @options[:state_resolver].call(@application, @blue_green)
          return normalize_detected_color(resolved) if resolved
        end

        return @blue_green.active_stage if @blue_green.active_stage

        detect_active_color_from_stacks
      end

      def normalize_detected_color(val)
        return nil if val.nil?

        @blue_green.color_for_stage(val) || val.to_s.strip.downcase
      end

      def detect_active_color_from_stacks
        inspector = @options[:stack_inspector]
        return nil unless inspector

        blue_stack = @blue_green.stack_name_for(@application.name, 'blue')
        green_stack = @blue_green.stack_name_for(@application.name, 'green')
        blue_exists = stack_present?(inspector, blue_stack)
        green_exists = stack_present?(inspector, green_stack)

        return 'blue' if blue_exists && !green_exists
        return 'green' if green_exists && !blue_exists

        nil
      rescue StandardError
        nil
      end

      def stack_present?(inspector, stack_name)
        if inspector.respond_to?(:stack_exists?)
          inspector.stack_exists?(stack_name)
        elsif inspector.respond_to?(:call)
          inspector.call(stack_name)
        else
          false
        end
      end

      def build_stage_application(stage_name, color)
        extra_tags = {
          'veltrunode:blue_green:color' => color.to_s,
          'veltrunode:blue_green:base_stage' => @application.stage.to_s
        }
        @application.with_stage(stage_name, extra_tags: extra_tags)
      end

      def step_deploy_standby(target_app)
        sub_options = @options.merge(blue_green_sub_deploy: true)
        deployer = @options[:deployer]

        if deployer
          invoke_deployer(deployer, target_app, sub_options)
        else
          Pipeline.execute(
            target_app,
            source_dir: @source_dir,
            options: sub_options,
            on_progress: @on_progress,
            on_plan: @on_plan,
            prompter: @prompter
          )
        end
      end

      def invoke_deployer(deployer, target_app, sub_options)
        if deployer.respond_to?(:arity) && deployer.arity == 1
          deployer.call(target_app)
        else
          deployer.call(target_app, source_dir: @source_dir, options: sub_options)
        end
      end

      def build_context(env, target_app, deploy_result)
        {
          application: @application,
          target_application: target_app,
          target_color: env[:target_color],
          target_stage: env[:target_stage],
          target_stack_name: env[:target_stack_name],
          previous_color: env[:previous_color],
          previous_stage: env[:previous_stage],
          previous_stack_name: env[:previous_stack_name],
          outputs: deploy_result.outputs || {},
          deploy_result: deploy_result
        }
      end

      def step_run_health_checks(context)
        results = []
        diagnostics = []

        @blue_green.health_checks.each do |hc|
          result = execute_health_check_with_retries(hc, context)
          results << result
          next if result.passed?

          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-CFN-BG-HEALTHCHECK',
            severity: :error,
            summary: "Blue/Green pre-switch health check '#{hc.name}' failed " \
                     "after #{result.attempts} attempt(s): #{result.message}",
            suggested_action: "Inspect the standby environment '#{context[:target_stack_name]}' logs and " \
                              'fix the health check failure before retrying deployment.',
            evidence: {
              'health_check' => hc.name,
              'type' => hc.type,
              'attempts' => result.attempts,
              'target_stage' => context[:target_stage],
              'target_stack_name' => context[:target_stack_name],
              'details' => result.details
            }
          )
          break
        end

        [results, diagnostics]
      end

      def execute_health_check_with_retries(hc, context)
        max_attempts = hc.retries + 1
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        last_message = nil
        last_details = {}

        max_attempts.times do |idx|
          attempt = idx + 1
          ok, msg, details = run_single_health_check(hc, context)
          elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round

          if ok
            return HealthCheckResult.new(
              name: hc.name,
              type: hc.type,
              passed: true,
              attempts: attempt,
              message: msg || 'Health check passed',
              details: details || {},
              duration_ms: elapsed_ms
            )
          end

          last_message = msg
          last_details = details || {}
          sleep_interval(hc.interval) if attempt < max_attempts && hc.interval.positive?
        end

        elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round
        HealthCheckResult.new(
          name: hc.name,
          type: hc.type,
          passed: false,
          attempts: max_attempts,
          message: last_message || 'Health check failed',
          details: last_details,
          duration_ms: elapsed_ms
        )
      end

      def run_single_health_check(hc, context)
        case hc.type
        when 'http'
          run_http_health_check(hc, context)
        when 'lambda'
          run_lambda_health_check(hc, context)
        when 'command'
          run_command_health_check(hc, context)
        when 'proc'
          run_proc_health_check(hc, context)
        else
          [false, "Unsupported health check type '#{hc.type}'", {}]
        end
      rescue StandardError => e
        [false, "#{e.class}: #{e.message}", { 'exception' => e.class.name }]
      end

      def run_http_health_check(hc, context)
        url = resolve_http_url(hc.endpoint, context[:outputs])
        return [false, "Cannot resolve base URL for relative path '#{hc.endpoint}' from stack outputs", {}] unless url

        response = perform_http_request(hc, url, context)
        status = response[:status].to_i
        body = response[:body].to_s
        details = { 'url' => url, 'status' => status }

        unless status_matches?(hc.expect_status, status)
          return [false, "Expected HTTP status #{hc.expect_status}, got #{status}", details]
        end

        unless body_matches?(hc.expect_body, body)
          return [false, "HTTP response body did not match expectation (#{hc.expect_body.inspect})", details]
        end

        [true, "HTTP #{hc.method} #{url} returned #{status}", details]
      end

      def resolve_http_url(endpoint, outputs)
        return endpoint if endpoint.start_with?('http://', 'https://')

        base = find_base_endpoint_url(outputs)
        return nil unless base

        "#{base.sub(%r{/+\z}, '')}/#{endpoint.sub(%r{\A/+}, '')}"
      end

      def find_base_endpoint_url(outputs)
        return nil unless outputs.is_a?(Hash)

        ENDPOINT_OUTPUT_KEYS.each do |key|
          val = outputs[key] || outputs[key.to_sym]
          return val.to_s if val && !val.to_s.strip.empty?
        end

        url_entry = outputs.find do |k, v|
          (k.to_s.end_with?('Url', 'Endpoint') || v.to_s.start_with?('http://', 'https://')) &&
            !k.to_s.include?('Dashboard')
        end
        url_entry ? url_entry[1].to_s : nil
      end

      def perform_http_request(hc, url, context)
        client = @options[:http_client]
        if client
          res = client.call(
            url: url,
            method: hc.method,
            headers: hc.headers,
            body: hc.body,
            timeout: hc.timeout,
            health_check: hc,
            context: context
          )
          return normalize_http_response(res)
        end

        uri = URI.parse(url)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == 'https'
        http.open_timeout = hc.timeout
        http.read_timeout = hc.timeout

        req_class = Net::HTTP.const_get(hc.method.capitalize)
        request = req_class.new(uri.request_uri, hc.headers)
        if hc.body
          request.body = hc.body.is_a?(String) ? hc.body : JSON.generate(hc.body)
        end
        raw = http.request(request)
        { status: raw.code.to_i, body: raw.body.to_s }
      end

      def normalize_http_response(res)
        if res.is_a?(Hash)
          {
            status: (res[:status] || res['status'] || res[:code] || res['code']).to_i,
            body: (res[:body] || res['body']).to_s
          }
        elsif res.respond_to?(:code)
          { status: res.code.to_i, body: res.respond_to?(:body) ? res.body.to_s : '' }
        else
          { status: res.to_i, body: '' }
        end
      end

      def run_lambda_health_check(hc, context)
        function_ref = resolve_target_function_ref(hc.function, context)
        payload_json = hc.payload.is_a?(String) ? hc.payload : JSON.generate(hc.payload || {})

        invoker = @options[:lambda_invoker]
        raw = if invoker
                invoker.call(function_name: function_ref, payload: payload_json, health_check: hc, context: context)
              else
                client = resolve_lambda_client
                client.invoke(function_name: function_ref, payload: payload_json)
              end

        parsed = normalize_lambda_response(raw)
        details = { 'function' => function_ref, 'status_code' => parsed[:status_code] }

        if parsed[:function_error]
          return [false, "Lambda function error (#{parsed[:function_error]}): #{parsed[:body]}", details]
        end

        effective_status = extract_lambda_status(parsed)
        if hc.expect_status && !status_matches?(hc.expect_status, effective_status)
          return [false, "Expected Lambda status #{hc.expect_status}, got #{effective_status}", details]
        end

        unless body_matches?(hc.expect_body, parsed[:body])
          return [false, "Lambda response body did not match expectation (#{hc.expect_body.inspect})", details]
        end

        [true, "Lambda '#{function_ref}' invocation succeeded", details]
      end

      def resolve_target_function_ref(logical_name, context)
        outputs = context[:outputs] || {}
        camel = logical_name.to_s.split(/[_-]/).map(&:capitalize).join
        candidates = [
          "#{camel}FunctionArn",
          "#{camel}FunctionName",
          "#{logical_name}_arn",
          logical_name.to_s
        ]
        candidates.each do |key|
          val = outputs[key] || outputs[key.to_sym]
          return val.to_s if val && !val.to_s.strip.empty?
        end

        "#{context[:target_stack_name]}-#{logical_name}"
      end

      def normalize_lambda_response(raw)
        if raw.is_a?(Hash)
          {
            status_code: (raw[:status_code] || raw['status_code'] || 200).to_i,
            function_error: raw[:function_error] || raw['function_error'],
            body: extract_payload_string(raw[:payload] || raw['payload'] || raw[:body] || raw['body'])
          }
        else
          {
            status_code: raw.respond_to?(:status_code) ? raw.status_code.to_i : 200,
            function_error: raw.respond_to?(:function_error) ? raw.function_error : nil,
            body: raw.respond_to?(:payload) ? extract_payload_string(raw.payload) : raw.to_s
          }
        end
      end

      def extract_payload_string(payload)
        return '' if payload.nil?
        return payload.read.to_s if payload.respond_to?(:read)
        return JSON.generate(payload) if payload.is_a?(Hash) || payload.is_a?(Array)

        payload.to_s
      end

      def extract_lambda_status(parsed)
        body_json = JSON.parse(parsed[:body])
        if body_json.is_a?(Hash) && (body_json.key?('statusCode') || body_json.key?('status'))
          return (body_json['statusCode'] || body_json['status']).to_i
        end

        parsed[:status_code]
      rescue JSON::ParserError
        parsed[:status_code]
      end

      def run_command_health_check(hc, context)
        env_vars = {
          'VELTRUNODE_TARGET_COLOR' => context[:target_color].to_s,
          'VELTRUNODE_TARGET_STAGE' => context[:target_stage].to_s,
          'VELTRUNODE_TARGET_STACK' => context[:target_stack_name].to_s,
          'VELTRUNODE_OUTPUTS_JSON' => JSON.generate(context[:outputs] || {})
        }

        runner = @options[:command_runner]
        stdout, stderr, exit_status = if runner
                                        invoke_command_runner(runner, hc.command, env_vars, context)
                                      else
                                        run_system_command(hc.command, env_vars)
                                      end

        details = { 'exit_status' => exit_status, 'stdout' => stdout.to_s.strip }
        details['stderr'] = stderr.to_s.strip unless stderr.to_s.strip.empty?

        unless exit_status.zero?
          err_msg = stderr.to_s.strip
          err_msg = stdout.to_s.strip if err_msg.empty?
          return [false, "Command exited with status #{exit_status}: #{err_msg}", details]
        end

        unless body_matches?(hc.expect_body, stdout.to_s)
          return [false, "Command output did not match expectation (#{hc.expect_body.inspect})", details]
        end

        [true, 'Command health check exited with status 0', details]
      end

      def invoke_command_runner(runner, command, env_vars, context)
        res = runner.call(command: command, env: env_vars, context: context)
        if res.is_a?(Hash)
          [
            res[:stdout] || res['stdout'] || '',
            res[:stderr] || res['stderr'] || '',
            (res[:exit_status] || res['exit_status'] || 0).to_i
          ]
        elsif res.is_a?(Array)
          [res[0].to_s, res[1].to_s, res[2].to_i]
        else
          ['', '', res ? 0 : 1]
        end
      end

      def run_system_command(command, env_vars)
        stdout, stderr, status = if command.is_a?(Array)
                                   Open3.capture3(env_vars, *command, chdir: @source_dir)
                                 else
                                   Open3.capture3(env_vars, command.to_s, chdir: @source_dir)
                                 end
        [stdout, stderr, status.exitstatus]
      end

      def run_proc_health_check(hc, context)
        result = hc.callable.call(context)
        if result.is_a?(Hash)
          ok = result.key?(:ok) ? result[:ok] : result['ok']
          msg = result[:message] || result['message']
          return [ok ? true : false, msg || (ok ? 'Custom check passed' : 'Custom check failed'), result]
        end

        if result
          [true, 'Custom health check passed', {}]
        else
          [false, 'Custom health check returned falsy value', {}]
        end
      end

      def status_matches?(expected, actual)
        return true if expected.nil?

        case expected
        when Range
          expected.cover?(actual)
        when Array
          expected.include?(actual)
        else
          expected.to_i == actual.to_i
        end
      end

      def body_matches?(expected, actual_body)
        return true if expected.nil?

        case expected
        when Regexp
          expected.match?(actual_body.to_s)
        when Hash
          parsed = JSON.parse(actual_body.to_s)
          return false unless parsed.is_a?(Hash)

          expected.all? { |k, v| parsed[k.to_s] == v }
        else
          actual_body.to_s.include?(expected.to_s)
        end
      rescue JSON::ParserError
        false
      end

      def step_switch_traffic(context)
        sw = @blue_green.traffic_switch
        switcher = @options[:traffic_switcher]

        details = if switcher
                    invoke_traffic_switcher(switcher, sw, context)
                  else
                    execute_builtin_traffic_switch(sw, context)
                  end

        normalized = details.is_a?(Hash) ? details.transform_keys(&:to_s) : { 'result' => details }
        normalized['strategy'] ||= sw.strategy
        normalized['target_stage'] ||= context[:target_stage]
        normalized['target_color'] ||= context[:target_color]
        [true, normalized, []]
      rescue StandardError => e
        diag = Diagnostics::Diagnostic.new(
          code: 'VLT-AWS-BG-SWITCH',
          severity: :error,
          summary: "Blue/Green traffic switch (#{sw.strategy}) failed: #{e.message}",
          suggested_action: 'Verify AWS routing permissions and target alias/DNS/API Gateway resources. ' \
                            'The previous environment remains intact.',
          evidence: {
            'strategy' => sw.strategy,
            'target_stage' => context[:target_stage],
            'previous_stage' => context[:previous_stage],
            'error' => e.message
          }
        )
        [false, { 'strategy' => sw.strategy, 'error' => e.message }, [diag]]
      end

      def invoke_traffic_switcher(switcher, sw, context)
        if switcher.respond_to?(:arity) && switcher.arity == 1
          switcher.call(context)
        else
          switcher.call(context, traffic_switch: sw)
        end
      end

      def execute_builtin_traffic_switch(sw, context)
        case sw.strategy
        when 'custom'
          raise 'Custom traffic_switch strategy requires a callable handler' unless sw.callable.respond_to?(:call)

          sw.callable.call(context)
        when 'alias'
          switch_lambda_alias(sw, context)
        when 'route53'
          switch_route53(sw, context)
        when 'api_gateway'
          switch_api_gateway(sw, context)
        else
          raise "Unsupported traffic_switch strategy: #{sw.strategy}"
        end
      end

      def switch_lambda_alias(sw, context)
        client = resolve_lambda_client
        target_fn = resolve_switch_function_name(sw, context)
        version = context[:outputs]['PublishedVersion'] || context[:outputs][:PublishedVersion] || '$LATEST'

        client.update_alias(
          function_name: target_fn,
          name: sw.target_alias,
          function_version: version.to_s
        )
        {
          'strategy' => 'alias',
          'function_name' => target_fn,
          'target_alias' => sw.target_alias,
          'function_version' => version.to_s
        }
      end

      def resolve_switch_function_name(sw, context)
        fn = sw.function || @application.functions.first&.logical_name
        return context[:target_stack_name] unless fn

        resolve_target_function_ref(fn, context)
      end

      def switch_route53(sw, context)
        client = @options[:route53_client] || build_aws_client('aws-sdk-route53', 'Aws::Route53::Client')
        target_endpoint = find_base_endpoint_url(context[:outputs]) || context[:target_stack_name]
        target_host = extract_hostname(target_endpoint)

        client.change_resource_record_sets(
          hosted_zone_id: sw.hosted_zone_id,
          change_batch: {
            comment: "Veltrunode Blue/Green switch to #{context[:target_stage]}",
            changes: [
              {
                action: 'UPSERT',
                resource_record_set: {
                  name: sw.record_name,
                  type: 'CNAME',
                  ttl: 60,
                  resource_records: [{ value: target_host }]
                }
              }
            ]
          }
        )
        {
          'strategy' => 'route53',
          'hosted_zone_id' => sw.hosted_zone_id,
          'record_name' => sw.record_name,
          'target' => target_host
        }
      end

      def extract_hostname(url_or_host)
        uri = URI.parse(url_or_host.to_s)
        uri.host || url_or_host.to_s
      rescue URI::InvalidURIError
        url_or_host.to_s
      end

      def switch_api_gateway(sw, context)
        client = @options[:apigateway_client] ||
                 build_aws_client('aws-sdk-apigatewayv2', 'Aws::ApiGatewayV2::Client')
        api_id = context[:outputs]['HttpApiId'] || context[:outputs]['RestApiId'] || sw.options['api_id']
        stage_name = sw.api_gateway_stage || '$default'

        client.update_stage(
          api_id: api_id,
          stage_name: stage_name,
          stage_variables: {
            'veltrunodeActiveColor' => context[:target_color].to_s,
            'veltrunodeActiveStage' => context[:target_stage].to_s
          }
        )
        {
          'strategy' => 'api_gateway',
          'api_id' => api_id,
          'stage_name' => stage_name
        }
      end

      def step_prune_previous(env, context)
        return { ok: true, pruned: false, result: nil, diagnostics: [] } unless env[:previous_stage]
        return { ok: true, pruned: false, result: nil, diagnostics: [] } unless should_prune_previous?

        notify_phase(:prune_previous, context)
        sleep_interval(@blue_green.prune_delay_seconds) if @blue_green.prune_delay_seconds.positive?

        previous_app = build_stage_application(env[:previous_stage], env[:previous_color])
        prune_result = invoke_pruner(previous_app, env)

        if prune_succeeded?(prune_result)
          { ok: true, pruned: true, result: prune_result, diagnostics: [] }
        else
          err_msg = prune_result.respond_to?(:message) ? prune_result.message : prune_result.to_s
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-CFN-BG-PRUNE',
            severity: :error,
            summary: "Failed to prune previous Blue/Green stack '#{env[:previous_stack_name]}': #{err_msg}",
            suggested_action: "Traffic is already serving from '#{env[:target_stack_name]}'. " \
                              "Manually clean up '#{env[:previous_stack_name]}' using `veltrunode destroy`.",
            evidence: {
              'previous_stage' => env[:previous_stage],
              'previous_stack_name' => env[:previous_stack_name],
              'target_stage' => env[:target_stage]
            }
          )
          { ok: false, pruned: false, result: prune_result, error_message: err_msg, diagnostics: [diag] }
        end
      rescue StandardError => e
        diag = Diagnostics::Diagnostic.new(
          code: 'VLT-CFN-BG-PRUNE',
          severity: :error,
          summary: "Failed to prune previous Blue/Green stack '#{env[:previous_stack_name]}': #{e.message}",
          suggested_action: "Manually remove stack '#{env[:previous_stack_name]}' after verifying live traffic.",
          evidence: {
            'previous_stage' => env[:previous_stage],
            'previous_stack_name' => env[:previous_stack_name],
            'error' => e.message
          }
        )
        { ok: false, pruned: false, result: nil, error_message: e.message, diagnostics: [diag] }
      end

      def should_prune_previous?
        return false if @options[:no_prune] || @options[:keep_old]
        return @options[:auto_prune] ? true : false if @options.key?(:auto_prune)

        @blue_green.auto_prune?
      end

      def invoke_pruner(previous_app, env)
        pruner = @options[:pruner]
        if pruner
          return pruner.call(previous_app) if pruner.respond_to?(:arity) && pruner.arity == 1

          return pruner.call(previous_app, stack_name: env[:previous_stack_name], source_dir: @source_dir)
        end

        prune_options = { yes: true }
        prune_options[:stack_destroyer] = @options[:stack_destroyer] if @options[:stack_destroyer]

        Veltrunode::Destroy::Pipeline.execute(
          previous_app,
          source_dir: @source_dir,
          options: prune_options,
          on_progress: @on_progress,
          prompter: ->(*_) { true }
        )
      end

      def prune_succeeded?(prune_result)
        return prune_result.success? if prune_result.respond_to?(:success?)
        return prune_result[:success] != false if prune_result.is_a?(Hash) && prune_result.key?(:success)

        prune_result ? true : false
      end

      def resolve_lambda_client
        @options[:lambda_client] || build_aws_client('aws-sdk-lambda', 'Aws::Lambda::Client')
      end

      def build_aws_client(gem_name, const_name)
        require gem_name
        klass = const_name.split('::').inject(Object) { |mod, name| mod.const_get(name) }
        klass.new(region: @application.region)
      end

      def sleep_interval(seconds)
        sleeper = @options[:sleeper]
        if sleeper
          sleeper.call(seconds)
        else
          Kernel.sleep(seconds)
        end
      end

      def notify_phase(phase, payload)
        @on_phase&.call(phase, payload)
      end

      def build_success_message(env, prune_outcome)
        base = "Blue/Green deployment succeeded: traffic switched to '#{env[:target_stack_name]}' " \
               "(#{env[:target_color]})."
        if prune_outcome[:pruned]
          "#{base} Previous environment '#{env[:previous_stack_name]}' was automatically pruned."
        elsif env[:previous_stack_name]
          "#{base} Previous environment '#{env[:previous_stack_name]}' was retained."
        else
          base
        end
      end

      def build_result(status:, exit_code:, message:, env:, deploy_result: nil, health_check_results: [],
                       traffic_switched: false, traffic_switch_details: {}, pruned: false,
                       pruned_stage: nil, pruned_stack_name: nil, prune_result: nil,
                       diagnostics: [], phase_failed: nil)
        BlueGreenResult.new(
          status: status,
          exit_code: exit_code,
          message: message,
          previous_color: env[:previous_color],
          previous_stage: env[:previous_stage],
          previous_stack_name: env[:previous_stack_name],
          target_color: env[:target_color],
          target_stage: env[:target_stage],
          target_stack_name: env[:target_stack_name],
          deploy_result: deploy_result,
          health_check_results: health_check_results,
          traffic_switched: traffic_switched,
          traffic_switch_details: traffic_switch_details,
          pruned: pruned,
          pruned_stage: pruned_stage,
          pruned_stack_name: pruned_stack_name,
          prune_result: prune_result,
          diagnostics: diagnostics.uniq,
          phase_failed: phase_failed
        )
      end
    end
  end
end
