# frozen_string_literal: true

require 'json'
require 'time'
require_relative '../diagnostics/diagnostic'

module Veltrunode
  module AWS
    # ロールバックの根本原因リソースおよびエラー情報を表す値オブジェクト
    class RollbackRootCause
      attr_reader :logical_resource_id,
                  :physical_resource_id,
                  :resource_type,
                  :resource_status,
                  :error_message,
                  :code,
                  :category,
                  :suggested_action,
                  :timestamp

      def initialize(
        logical_resource_id:,
        resource_type:,
        resource_status:,
        error_message:,
        code:,
        category:,
        suggested_action:,
        physical_resource_id: nil,
        timestamp: nil
      )
        @logical_resource_id = logical_resource_id.to_s.freeze
        @physical_resource_id = physical_resource_id&.to_s&.freeze
        @resource_type = resource_type.to_s.freeze
        @resource_status = resource_status.to_s.freeze
        @error_message = error_message.to_s.freeze
        @code = code.to_s.freeze
        @category = category.to_s.freeze
        @suggested_action = suggested_action.to_s.freeze
        @timestamp = timestamp
        freeze
      end

      def to_h
        {
          'logical_resource_id' => @logical_resource_id,
          'physical_resource_id' => @physical_resource_id,
          'resource_type' => @resource_type,
          'resource_status' => @resource_status,
          'error_message' => @error_message,
          'code' => @code,
          'category' => @category,
          'suggested_action' => @suggested_action,
          'timestamp' => @timestamp.respond_to?(:iso8601) ? @timestamp.iso8601 : @timestamp&.to_s
        }.compact
      end
    end

    # ロールバック診断結果および通知用ペイロード生成を担う構造化レポート
    class RollbackReport
      PAYLOAD_SCHEMA_VERSION = '1.0'
      EVENT_NAME = 'veltrunode.deploy.rollback'

      attr_reader :stack_name,
                  :application_name,
                  :stage,
                  :region,
                  :change_set_name,
                  :trigger,
                  :root_causes,
                  :diagnostics,
                  :events,
                  :logs_excerpt,
                  :occurred_at

      def initialize(
        stack_name:,
        root_causes: [],
        diagnostics: [],
        events: [],
        application_name: nil,
        stage: nil,
        region: nil,
        change_set_name: nil,
        trigger: 'cloudformation_rollback',
        logs_excerpt: nil,
        occurred_at: Time.now.utc
      )
        @stack_name = stack_name.to_s.freeze
        @application_name = application_name&.to_s&.freeze
        @stage = stage&.to_s&.freeze
        @region = region&.to_s&.freeze
        @change_set_name = change_set_name&.to_s&.freeze
        @trigger = trigger.to_s.freeze
        @root_causes = Array(root_causes).freeze
        @diagnostics = Array(diagnostics).freeze
        @events = Array(events).freeze
        @logs_excerpt = logs_excerpt&.to_s&.freeze
        @occurred_at = occurred_at.is_a?(Time) ? occurred_at.utc : Time.now.utc
        freeze
      end

      def primary_cause
        @root_causes.first
      end

      def summary
        if primary_cause
          "Stack '#{@stack_name}' rolled back: Resource '#{primary_cause.logical_resource_id}' " \
            "(#{primary_cause.resource_type}) failed: #{primary_cause.error_message}"
        elsif @diagnostics.first
          @diagnostics.first.summary
        else
          "Stack '#{@stack_name}' deployment failed and rolled back."
        end
      end

      # 通知チャネル向け構造化ペイロード（Hash）を生成します
      #
      # @param format [Symbol, String] :generic, :slack, :discord, :sns
      # @return [Hash]
      def to_notification_payload(format: :generic)
        case format.to_s.strip.downcase
        when 'slack'
          build_slack_payload
        when 'discord'
          build_discord_payload
        when 'sns'
          build_sns_payload
        else
          build_generic_payload
        end
      end

      def to_notification_json(format: :generic, pretty: false)
        payload = to_notification_payload(format: format)
        pretty ? JSON.pretty_generate(payload) : JSON.generate(payload)
      end

      def to_h
        build_generic_payload
      end

      private

      def build_generic_payload
        data = {
          'schema_version' => PAYLOAD_SCHEMA_VERSION,
          'event' => EVENT_NAME,
          'severity' => 'error',
          'occurred_at' => @occurred_at.iso8601,
          'application' => @application_name,
          'stage' => @stage,
          'region' => @region,
          'stack_name' => @stack_name,
          'change_set_name' => @change_set_name,
          'trigger' => @trigger,
          'summary' => summary,
          'root_cause' => primary_cause&.to_h,
          'root_causes' => @root_causes.map(&:to_h),
          'diagnostics' => @diagnostics.map { |d| d.respond_to?(:to_h) ? d.to_h : d },
          'recent_events' => @events.first(10).map { |e| e.respond_to?(:to_h) ? e.to_h : e }
        }
        data['logs_excerpt'] = @logs_excerpt if @logs_excerpt && !@logs_excerpt.empty?
        data.compact
      end

      def build_slack_payload
        cause = primary_cause
        fields = [
          { 'title' => 'Stack', 'value' => @stack_name, 'short' => true },
          { 'title' => 'Stage / Region', 'value' => "#{@stage || '-'} / #{@region || '-'}", 'short' => true }
        ]
        if cause
          fields << { 'title' => 'Root Cause Resource',
                      'value' => "#{cause.logical_resource_id} (#{cause.resource_type})", 'short' => true }
          fields << { 'title' => 'Error Code', 'value' => "#{cause.code} (#{cause.category})", 'short' => true }
          fields << { 'title' => 'Error Message', 'value' => cause.error_message, 'short' => false }
          fields << { 'title' => 'Suggested Action', 'value' => cause.suggested_action, 'short' => false }
        end
        if @logs_excerpt && !@logs_excerpt.empty?
          fields << { 'title' => 'Logs Excerpt', 'value' => "```#{@logs_excerpt[0, 1000]}```", 'short' => false }
        end

        {
          'text' => ":rotating_light: Veltrunode Rollback Alert — #{@stack_name}",
          'attachments' => [
            {
              'color' => 'danger',
              'title' => summary,
              'fields' => fields,
              'footer' => 'Veltrunode Rollback Diagnoser',
              'ts' => @occurred_at.to_i
            }
          ]
        }
      end

      def build_discord_payload
        cause = primary_cause
        fields = [
          { 'name' => 'Stack', 'value' => @stack_name, 'inline' => true },
          { 'name' => 'Stage / Region', 'value' => "#{@stage || '-'} / #{@region || '-'}", 'inline' => true }
        ]
        if cause
          fields << { 'name' => 'Root Cause Resource',
                      'value' => "#{cause.logical_resource_id} (#{cause.resource_type})", 'inline' => false }
          fields << { 'name' => 'Error Code', 'value' => "#{cause.code} (#{cause.category})", 'inline' => true }
          fields << { 'name' => 'Error Message', 'value' => cause.error_message[0, 1000], 'inline' => false }
          fields << { 'name' => 'Suggested Action', 'value' => cause.suggested_action[0, 1000], 'inline' => false }
        end

        {
          'content' => "Veltrunode Rollback Alert: #{@stack_name}",
          'embeds' => [
            {
              'title' => "Deployment Rolled Back: #{@stack_name}",
              'description' => summary[0, 2000],
              'color' => 15_158_332,
              'fields' => fields,
              'timestamp' => @occurred_at.iso8601
            }
          ]
        }
      end

      def build_sns_payload
        raw_subject = "[Veltrunode Rollback] #{@stack_name}"
        raw_subject = "#{raw_subject} (#{primary_cause.code})" if primary_cause
        subject = raw_subject.length > 100 ? "#{raw_subject[0, 97]}..." : raw_subject

        attrs = {
          'event' => { data_type: 'String', string_value: EVENT_NAME },
          'stack_name' => { data_type: 'String', string_value: @stack_name },
          'trigger' => { data_type: 'String', string_value: @trigger }
        }
        attrs['stage'] = { data_type: 'String', string_value: @stage } if @stage
        if primary_cause
          attrs['error_code'] = { data_type: 'String', string_value: primary_cause.code }
          attrs['category'] = { data_type: 'String', string_value: primary_cause.category }
        end

        {
          'subject' => subject,
          'message' => JSON.generate(build_generic_payload),
          'message_attributes' => attrs
        }
      end
    end

    # CloudFormation スタック更新失敗時のロールバック原因診断と対処方法提示を行うクラス
    class RollbackDiagnoser
      CATEGORY_IAM = 'iam_permission_denied'
      CATEGORY_LIMIT = 'resource_limit_exceeded'
      CATEGORY_EXISTS = 'resource_conflict'
      CATEGORY_CONFIG = 'invalid_configuration'
      CATEGORY_GENERAL = 'general_failure'

      CODE_IAM = 'VLT-CFN-ROLLBACK-IAM'
      CODE_LIMIT = 'VLT-CFN-ROLLBACK-LIMIT'
      CODE_EXISTS = 'VLT-CFN-ROLLBACK-EXISTS'
      CODE_CONFIG = 'VLT-CFN-ROLLBACK-CONFIG'
      CODE_GENERAL = 'VLT-CFN-ROLLBACK'

      IAM_KEYWORDS = [
        'is not authorized to perform',
        'AccessDenied',
        'Access Denied',
        'not authorized',
        'UnauthorizedOperation',
        'Missing permissions',
        'authorization error',
        'AccessDeniedException',
        'explicit deny'
      ].freeze
      IAM_PATTERN = Regexp.new(IAM_KEYWORDS.join('|'), Regexp::IGNORECASE)

      LIMIT_KEYWORDS = [
        'LimitExceeded',
        'ResourceLimitExceeded',
        'Limit exceeded',
        'Account limit exceeded',
        'QuotaExceeded',
        'TooManyRequestsException',
        'ServiceQuotaExceededException',
        'quota exceeded',
        'Rate exceeded',
        'maximum number of .* reached'
      ].freeze
      LIMIT_PATTERN = Regexp.new(LIMIT_KEYWORDS.join('|'), Regexp::IGNORECASE)

      EXISTS_KEYWORDS = [
        'already exists',
        'AlreadyExistsException',
        'ResourceConflictException',
        'ConflictException'
      ].freeze
      EXISTS_PATTERN = Regexp.new(EXISTS_KEYWORDS.join('|'), Regexp::IGNORECASE)

      CONFIG_KEYWORDS = [
        'InvalidParameterValue',
        'ValidationException',
        'InvalidParameter',
        'is not valid',
        'malformed',
        'InvalidRequestException'
      ].freeze
      CONFIG_PATTERN = Regexp.new(CONFIG_KEYWORDS.join('|'), Regexp::IGNORECASE)

      class << self
        # スタックイベントまたは CloudFormation クライアントからロールバック原因を診断します
        #
        # @param stack_name [String] 対象の CloudFormation スタック名
        # @param events [Array<StackEvent, Object>] 収集済みのスタックイベント配列
        # @param client [Aws::CloudFormation::Client, nil] CloudFormation クライアント（イベント再取得用）
        # @return [Array<Veltrunode::Diagnostics::Diagnostic>]
        def diagnose(stack_name:, events: [], client: nil)
          new(stack_name: stack_name, events: events, client: client).diagnose
        end

        # ロールバック原因を分析し、通知・コールバック向けの構造化 RollbackReport を生成します
        def analyze(stack_name:, events: [], client: nil, application: nil, change_set_name: nil,
                    trigger: 'cloudformation_rollback', logs_excerpt: nil)
          new(stack_name: stack_name, events: events, client: client).analyze(
            application: application,
            change_set_name: change_set_name,
            trigger: trigger,
            logs_excerpt: logs_excerpt
          )
        end
      end

      attr_reader :stack_name, :events, :client

      def initialize(stack_name:, events: [], client: nil)
        @stack_name = stack_name.to_s
        @events = Array(events)
        @client = client
      end

      # ロールバック原因を診断し、Diagnostic オブジェクトの配列を返します
      #
      # @return [Array<Veltrunode::Diagnostics::Diagnostic>]
      def diagnose
        all_events = resolve_events
        root_cause_events = find_root_cause_events(all_events)

        return [build_fallback_diagnostic] if root_cause_events.empty?

        root_cause_events.map do |event|
          build_diagnostic_for_event(event)
        end
      end

      # 根本原因リソース・エラーメッセージ・診断情報を含む構造化 RollbackReport を返します
      #
      # @return [RollbackReport]
      def analyze(application: nil, change_set_name: nil, trigger: 'cloudformation_rollback', logs_excerpt: nil)
        all_events = resolve_events
        root_cause_events = find_root_cause_events(all_events)

        diagnostics = if root_cause_events.empty?
                        [build_fallback_diagnostic]
                      else
                        root_cause_events.map { |ev| build_diagnostic_for_event(ev) }
                      end

        root_causes = if root_cause_events.empty?
                        [build_fallback_root_cause]
                      else
                        root_cause_events.map { |ev| build_root_cause_for_event(ev) }
                      end

        relevant_events = sort_events_chronologically(all_events).select do |ev|
          st = get_val(ev, :resource_status).to_s.upcase
          st.include?('FAILED') || st.include?('ROLLBACK')
        end

        RollbackReport.new(
          stack_name: @stack_name,
          application_name: application.respond_to?(:name) ? application.name : nil,
          stage: application.respond_to?(:stage) ? application.stage : nil,
          region: application.respond_to?(:region) ? application.region : nil,
          change_set_name: change_set_name,
          trigger: trigger,
          root_causes: root_causes,
          diagnostics: diagnostics,
          events: relevant_events,
          logs_excerpt: logs_excerpt
        )
      end

      private

      def resolve_events
        return @events unless @events.empty?
        return [] unless @client.respond_to?(:describe_stack_events)

        fetch_events_from_client
      rescue StandardError
        []
      end

      def fetch_events_from_client
        resp = @client.describe_stack_events(stack_name: @stack_name)
        raw_events = resp.respond_to?(:stack_events) ? Array(resp.stack_events) : []
        raw_events.map do |re|
          StackEvent.new(
            event_id: get_val(re, :event_id),
            logical_resource_id: get_val(re, :logical_resource_id),
            physical_resource_id: get_val(re, :physical_resource_id),
            resource_type: get_val(re, :resource_type),
            resource_status: get_val(re, :resource_status),
            resource_status_reason: get_val(re, :resource_status_reason),
            timestamp: get_val(re, :timestamp)
          )
        end
      rescue StandardError
        []
      end

      def find_root_cause_events(all_events)
        sorted_events = sort_events_chronologically(all_events)

        # 1. 直接失敗したリソースイベント（スタック自身およびキャンセルされたものを除く）
        resource_failures = sorted_events.select do |e|
          failed_status?(e) && !stack_resource?(e) && !cancelled_reason?(e)
        end

        return deduplicate_by_resource(resource_failures) unless resource_failures.empty?

        # 2. スタックイベントの理由文から原因リソースが特定できる場合
        stack_failure = sorted_events.reverse.find do |e|
          failed_status?(e) && stack_resource?(e) && !cancelled_reason?(e)
        end

        if stack_failure
          reason = get_val(stack_failure, :resource_status_reason).to_s
          target_resources = extract_failed_resource_names(reason)

          matched_events = sorted_events.select do |e|
            target_resources.include?(get_val(e, :logical_resource_id).to_s) && failed_status?(e)
          end

          return deduplicate_by_resource(matched_events) unless matched_events.empty?

          # スタック自身の失敗イベントを根本原因とする
          return [stack_failure]
        end

        # 3. その他何らかの失敗イベント
        any_failure = sorted_events.select { |e| failed_status?(e) }
        deduplicate_by_resource(any_failure)
      end

      def sort_events_chronologically(all_events)
        all_events.sort_by do |e|
          ts = get_val(e, :timestamp)
          if ts.respond_to?(:to_time)
            ts.to_time.to_f
          elsif ts.is_a?(Numeric)
            ts.to_f
          else
            0.0
          end
        end
      end

      def deduplicate_by_resource(events)
        seen = Set.new
        result = []
        events.each do |e|
          key = get_val(e, :logical_resource_id).to_s
          result << e if seen.add?(key)
        end
        result
      end

      def failed_status?(event)
        status = get_val(event, :resource_status).to_s.upcase
        status.end_with?('_FAILED')
      end

      def stack_resource?(event)
        type = get_val(event, :resource_type).to_s
        logical_id = get_val(event, :logical_resource_id).to_s
        type == 'AWS::CloudFormation::Stack' || logical_id == @stack_name
      end

      def cancelled_reason?(event)
        reason = get_val(event, :resource_status_reason).to_s.downcase
        reason.include?('cancelled') || reason.include?('canceled')
      end

      def extract_failed_resource_names(reason)
        # e.g., "The following resource(s) failed to create: [WorkerFunction, CacheTable]."
        # e.g., "The following resource(s) failed to update: [WorkerFunction]."
        match = reason.match(/failed to (?:create|update|delete):\s*\[([^\]]+)\]/i)
        return [] unless match

        match[1].split(',').map(&:strip)
      end

      def build_diagnostic_for_event(event)
        logical_id = get_val(event, :logical_resource_id).to_s
        physical_id = get_val(event, :physical_resource_id)&.to_s
        res_type = get_val(event, :resource_type).to_s
        status = get_val(event, :resource_status).to_s
        reason = get_val(event, :resource_status_reason).to_s

        code, category, suggested_action = analyze_failure(reason)

        summary = if reason.empty?
                    "Resource '#{logical_id}' (#{res_type}) failed with status '#{status}'"
                  else
                    "Resource '#{logical_id}' (#{res_type}) failed: #{reason}"
                  end

        evidence = {
          'logical_resource_id' => logical_id,
          'physical_resource_id' => physical_id,
          'resource_type' => res_type,
          'resource_status' => status,
          'status_reason' => reason,
          'stack_name' => @stack_name,
          'category' => category
        }.compact

        aws_resource_id = physical_id && !physical_id.empty? ? physical_id : logical_id

        Veltrunode::Diagnostics::Diagnostic.new(
          code: code,
          severity: :error,
          summary: summary,
          suggested_action: suggested_action,
          evidence: evidence,
          aws_resource_id: aws_resource_id
        )
      end

      def build_fallback_diagnostic
        Veltrunode::Diagnostics::Diagnostic.new(
          code: CODE_GENERAL,
          severity: :error,
          summary: "Stack '#{@stack_name}' update failed and rolled back.",
          suggested_action: 'Check the CloudFormation events in AWS Console or CLI for detailed failure reasons.',
          evidence: {
            'stack_name' => @stack_name,
            'category' => CATEGORY_GENERAL
          },
          aws_resource_id: @stack_name
        )
      end

      def build_root_cause_for_event(event)
        logical_id = get_val(event, :logical_resource_id).to_s
        physical_id = get_val(event, :physical_resource_id)&.to_s
        res_type = get_val(event, :resource_type).to_s
        status = get_val(event, :resource_status).to_s
        reason = get_val(event, :resource_status_reason).to_s
        timestamp = get_val(event, :timestamp)
        code, category, suggested_action = analyze_failure(reason)

        RollbackRootCause.new(
          logical_resource_id: logical_id,
          physical_resource_id: physical_id,
          resource_type: res_type,
          resource_status: status,
          error_message: reason.empty? ? "Failed with status '#{status}'" : reason,
          code: code,
          category: category,
          suggested_action: suggested_action,
          timestamp: timestamp
        )
      end

      def build_fallback_root_cause
        RollbackRootCause.new(
          logical_resource_id: @stack_name,
          resource_type: 'AWS::CloudFormation::Stack',
          resource_status: 'ROLLBACK_COMPLETE',
          error_message: "Stack '#{@stack_name}' update failed and rolled back.",
          code: CODE_GENERAL,
          category: CATEGORY_GENERAL,
          suggested_action: 'Check the CloudFormation events in AWS Console or CLI for detailed failure reasons.'
        )
      end

      def analyze_failure(reason)
        r = reason.to_s

        if IAM_PATTERN.match?(r)
          action_name = extract_iam_action(r)
          action_suffix = action_name ? " for '#{action_name}'" : ''
          suggested = "Ensure the deployment IAM role or user has the necessary permissions#{action_suffix}. " \
                      'Check identity-based and resource-based policies and retry.'
          [CODE_IAM, CATEGORY_IAM, suggested]
        elsif LIMIT_PATTERN.match?(r)
          suggested = 'Request a service quota increase via AWS Service Quotas or delete unused resources in the ' \
                      'target account/region to free up capacity, then retry.'
          [CODE_LIMIT, CATEGORY_LIMIT, suggested]
        elsif EXISTS_PATTERN.match?(r)
          suggested = 'The resource already exists. Delete or rename the conflicting resource in AWS, ' \
                      'or update the logical resource configuration in Veltrunodefile, then retry.'
          [CODE_EXISTS, CATEGORY_EXISTS, suggested]
        elsif CONFIG_PATTERN.match?(r)
          suggested = 'Review the resource configuration and parameter values in Veltrunodefile, ' \
                      'correct any invalid properties or references, and retry.'
          [CODE_CONFIG, CATEGORY_CONFIG, suggested]
        else
          suggested = 'Inspect the CloudFormation event details and error message, ' \
                      'fix the underlying resource definition, and retry.'
          [CODE_GENERAL, CATEGORY_GENERAL, suggested]
        end
      end

      def extract_iam_action(reason)
        match = reason.match(/(?:perform|action):\s*([a-zA-Z0-9:-]+)/i) ||
                reason.match(/action\s*['"]?([a-zA-Z0-9:-]+)['"]?/i)
        match ? match[1] : nil
      end

      def get_val(obj, key)
        if obj.respond_to?(key)
          obj.public_send(key)
        elsif obj.is_a?(Hash)
          obj[key.to_s] || obj[key.to_sym]
        end
      end
    end
  end
end
