# frozen_string_literal: true

require 'json'
require 'net/http'
require 'open3'
require 'uri'
require_relative '../diagnostics/diagnostic'
require_relative '../model/rollback_notification'
require_relative 'rollback_diagnoser'

module Veltrunode
  module AWS
    # ロールバック通知チャネルごとの配信結果を表す値オブジェクト
    class NotificationDeliveryResult
      attr_reader :target_type,
                  :target_name,
                  :status_code,
                  :message_id,
                  :message,
                  :duration_ms

      def initialize(
        target_type:,
        target_name:,
        success:,
        status_code: nil,
        message_id: nil,
        message: nil,
        duration_ms: 0
      )
        @target_type = target_type.to_s.freeze
        @target_name = target_name.to_s.freeze
        @success = success ? true : false
        @status_code = status_code
        @message_id = message_id&.to_s&.freeze
        @message = message&.to_s&.freeze
        @duration_ms = duration_ms.to_i
        freeze
      end

      def success?
        @success
      end

      def failed?
        !@success
      end

      def to_h
        {
          'target_type' => @target_type,
          'target_name' => @target_name,
          'success' => @success,
          'status_code' => @status_code,
          'message_id' => @message_id,
          'message' => @message,
          'duration_ms' => @duration_ms
        }.compact
      end
    end

    # ロールバック診断レポートを Webhook / SNS / コールバック / コマンドへ配信するディスパッチャー
    class RollbackNotifier
      NotifyOutcome = Struct.new(:results, :diagnostics, keyword_init: true) do
        def all_succeeded?
          results.all?(&:success?)
        end

        def any_failed?
          results.any?(&:failed?)
        end
      end

      class << self
        def notify(report:, notification: nil, on_rollback: nil, stage: nil, source_dir: Dir.pwd, options: {})
          new(
            report: report,
            notification: notification,
            on_rollback: on_rollback,
            stage: stage,
            source_dir: source_dir,
            options: options
          ).notify
        end
      end

      attr_reader :report, :notification, :on_rollback, :stage, :source_dir, :options

      def initialize(report:, notification: nil, on_rollback: nil, stage: nil, source_dir: Dir.pwd, options: {})
        @report = report
        @notification = notification
        @on_rollback = on_rollback || options[:on_rollback]
        @stage = stage || report.stage
        @source_dir = source_dir ? File.expand_path(source_dir.to_s) : Dir.pwd
        @options = options || {}
      end

      def notify
        targets = collect_targets
        return NotifyOutcome.new(results: [], diagnostics: []) if targets.empty?

        results = []
        diagnostics = []

        targets.each do |target|
          res = deliver_target(target)
          results << res
          diagnostics << build_failure_diagnostic(target, res) if res.failed?
        end

        NotifyOutcome.new(results: results.freeze, diagnostics: diagnostics.freeze)
      end

      private

      def collect_targets
        list = []
        list.concat(@notification.targets_for_stage(@stage)) if @notification.respond_to?(:targets_for_stage)

        if @options[:rollback_webhook] && !@options[:rollback_webhook].to_s.strip.empty?
          list << Model::RollbackNotification::Target.new(
            type: :webhook,
            name: 'cli:webhook',
            url: @options[:rollback_webhook].to_s.strip
          )
        end

        if @options[:rollback_sns] && !@options[:rollback_sns].to_s.strip.empty?
          list << Model::RollbackNotification::Target.new(
            type: :sns,
            name: 'cli:sns',
            topic_arn: @options[:rollback_sns].to_s.strip
          )
        end

        if @on_rollback.respond_to?(:call)
          list << Model::RollbackNotification::Target.new(
            type: :callback,
            name: 'callback:on_rollback',
            callable: @on_rollback
          )
        end

        list
      end

      def deliver_target(target)
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        case target.type
        when 'webhook'
          deliver_webhook(target, started_at)
        when 'sns'
          deliver_sns(target, started_at)
        when 'callback'
          deliver_callback(target, started_at)
        when 'command'
          deliver_command(target, started_at)
        else
          NotificationDeliveryResult.new(
            target_type: target.type,
            target_name: target.name,
            success: false,
            message: "Unsupported notification target type '#{target.type}'",
            duration_ms: elapsed_since(started_at)
          )
        end
      rescue StandardError => e
        NotificationDeliveryResult.new(
          target_type: target.type,
          target_name: target.name,
          success: false,
          message: "#{e.class}: #{e.message}",
          duration_ms: elapsed_since(started_at)
        )
      end

      def deliver_webhook(target, started_at)
        payload = @report.to_notification_payload(format: target.format)
        body_json = JSON.generate(payload)
        resolved_headers = resolve_headers(target.headers)

        response = perform_http_post(
          url: target.url,
          body: body_json,
          headers: resolved_headers,
          timeout: target.timeout,
          target: target,
          payload: payload
        )
        code = response[:status].to_i
        ok = code >= 200 && code < 300

        NotificationDeliveryResult.new(
          target_type: 'webhook',
          target_name: target.name,
          success: ok,
          status_code: code,
          message: ok ? "Webhook delivered (HTTP #{code})" : "Webhook returned HTTP #{code}: #{response[:body]}",
          duration_ms: elapsed_since(started_at)
        )
      end

      def perform_http_post(url:, body:, headers:, timeout:, target:, payload:)
        client = @options[:http_client]
        if client
          res = client.call(
            url: url,
            method: 'POST',
            headers: headers,
            body: body,
            payload: payload,
            timeout: timeout,
            target: target
          )
          return normalize_http_response(res)
        end

        uri = URI.parse(url)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == 'https'
        http.open_timeout = timeout
        http.read_timeout = timeout

        request = Net::HTTP::Post.new(uri.request_uri, headers)
        request.body = body
        raw = http.request(request)
        { status: raw.code.to_i, body: raw.body.to_s }
      end

      def normalize_http_response(res)
        if res.is_a?(Hash)
          {
            status: (res[:status] || res['status'] || res[:code] || res['code'] || 200).to_i,
            body: (res[:body] || res['body']).to_s
          }
        elsif res.respond_to?(:code)
          { status: res.code.to_i, body: res.respond_to?(:body) ? res.body.to_s : '' }
        else
          { status: res ? 200 : 500, body: '' }
        end
      end

      def resolve_headers(raw_headers)
        headers = { 'Content-Type' => 'application/json' }
        raw_headers.each do |k, v|
          val = v.respond_to?(:raw_value) ? v.raw_value : v
          headers[k.to_s] = val.to_s unless val.nil?
        end
        headers
      end

      def deliver_sns(target, started_at)
        sns_payload = @report.to_notification_payload(format: :sns)
        subject = target.subject || sns_payload['subject']
        subject = "#{subject[0, 97]}..." if subject.length > 100

        sns_client = resolve_sns_client
        resp = sns_client.publish(
          topic_arn: target.topic_arn,
          subject: subject,
          message: sns_payload['message'],
          message_attributes: sns_payload['message_attributes']
        )
        msg_id = resp.respond_to?(:message_id) ? resp.message_id : resp[:message_id] || resp['message_id']

        NotificationDeliveryResult.new(
          target_type: 'sns',
          target_name: target.name,
          success: true,
          message_id: msg_id,
          message: "Published rollback alert to SNS topic '#{target.topic_arn}'",
          duration_ms: elapsed_since(started_at)
        )
      end

      def resolve_sns_client
        return @options[:sns_client] if @options[:sns_client]

        require 'aws-sdk-sns' unless defined?(::Aws::SNS::Client)
        region = @report.region || ENV.fetch('AWS_REGION', nil) || 'ap-northeast-1'
        ::Aws::SNS::Client.new(region: region)
      end

      def deliver_callback(target, started_at)
        payload = @report.to_notification_payload(format: :generic)
        cb = target.callable
        if cb.respond_to?(:arity) && cb.arity == 1
          cb.call(@report)
        else
          cb.call(@report, payload)
        end

        NotificationDeliveryResult.new(
          target_type: 'callback',
          target_name: target.name,
          success: true,
          message: "Executed on_rollback callback '#{target.name}'",
          duration_ms: elapsed_since(started_at)
        )
      end

      def deliver_command(target, started_at)
        payload_json = @report.to_notification_json(format: :generic)
        cause = @report.primary_cause
        env_vars = {
          'VELTRUNODE_STACK_NAME' => @report.stack_name.to_s,
          'VELTRUNODE_STAGE' => @report.stage.to_s,
          'VELTRUNODE_REGION' => @report.region.to_s,
          'VELTRUNODE_ROLLBACK_TRIGGER' => @report.trigger.to_s,
          'VELTRUNODE_ROLLBACK_SUMMARY' => @report.summary.to_s,
          'VELTRUNODE_ROLLBACK_PAYLOAD_JSON' => payload_json
        }
        if cause
          env_vars['VELTRUNODE_ROLLBACK_ROOT_CAUSE_RESOURCE'] = cause.logical_resource_id.to_s
          env_vars['VELTRUNODE_ROLLBACK_ERROR_CODE'] = cause.code.to_s
          env_vars['VELTRUNODE_ROLLBACK_ERROR_MESSAGE'] = cause.error_message.to_s
          env_vars['VELTRUNODE_ROLLBACK_CATEGORY'] = cause.category.to_s
        end

        runner = @options[:command_runner]
        stdout, stderr, exit_status = if runner
                                        invoke_command_runner(runner, target.command, env_vars)
                                      else
                                        run_command(target.command, env_vars)
                                      end

        ok = exit_status.zero?
        err_detail = stderr.to_s.strip
        err_detail = stdout.to_s.strip if err_detail.empty?

        msg = ok ? "Command '#{target.name}' exited with status 0" : "Command exited #{exit_status}: #{err_detail}"

        NotificationDeliveryResult.new(
          target_type: 'command',
          target_name: target.name,
          success: ok,
          status_code: exit_status,
          message: msg,
          duration_ms: elapsed_since(started_at)
        )
      end

      def invoke_command_runner(runner, command, env_vars)
        res = runner.call(command: command, env: env_vars, report: @report)
        if res.is_a?(Hash)
          [
            (res[:stdout] || res['stdout']).to_s,
            (res[:stderr] || res['stderr']).to_s,
            (res[:exit_status] || res['exit_status'] || 0).to_i
          ]
        elsif res.is_a?(Array)
          [res[0].to_s, res[1].to_s, res[2].to_i]
        else
          ['', '', res ? 0 : 1]
        end
      end

      def run_command(command, env_vars)
        stdout, stderr, status = if command.is_a?(Array)
                                   Open3.capture3(env_vars, *command, chdir: @source_dir)
                                 else
                                   Open3.capture3(env_vars, command.to_s, chdir: @source_dir)
                                 end
        [stdout, stderr, status.exitstatus]
      end

      def build_failure_diagnostic(target, result)
        Diagnostics::Diagnostic.new(
          code: 'VLT-CFN-ROLLBACK-NOTIFY-FAILED',
          severity: :warning,
          summary: "Failed to deliver rollback notification via #{target.type} '#{target.name}': #{result.message}",
          suggested_action: 'Verify the rollback webhook URL, SNS topic ARN/IAM permissions, or callback handler.',
          evidence: {
            'target_type' => target.type,
            'target_name' => target.name,
            'stack_name' => @report.stack_name,
            'error' => result.message
          }.compact
        )
      end

      def elapsed_since(started_at)
        ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round
      end
    end
  end
end
