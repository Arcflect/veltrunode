# frozen_string_literal: true

require 'json'
require_relative '../diagnostics/diagnostic'

module Veltrunode
  module AWS
    # ドリフト検出処理に関するエラー
    class DriftDetectionError < Veltrunode::Error
      attr_reader :stack_name, :detection_id, :original_error, :exit_code

      def initialize(message, stack_name: nil, detection_id: nil, original_error: nil, exit_code: 4)
        super(message)
        @stack_name = stack_name
        @detection_id = detection_id
        @original_error = original_error
        @exit_code = exit_code
      end
    end

    # リソースプロパティ単位の差分を表す値オブジェクト
    class PropertyDifference
      attr_reader :property_path, :expected_value, :actual_value, :difference_type

      def initialize(property_path:, expected_value: nil, actual_value: nil, difference_type: 'NOT_EQUAL')
        @property_path = property_path.to_s.freeze
        @expected_value = expected_value&.to_s&.freeze
        @actual_value = actual_value&.to_s&.freeze
        @difference_type = difference_type.to_s.upcase.freeze
        freeze
      end

      def added?
        @difference_type == 'ADD'
      end

      def removed?
        @difference_type == 'REMOVE'
      end

      def modified?
        @difference_type == 'NOT_EQUAL'
      end

      def symbol_tag
        case @difference_type
        when 'ADD' then '+'
        when 'REMOVE' then '-'
        else '~'
        end
      end

      def to_h
        {
          'property_path' => @property_path,
          'difference_type' => @difference_type,
          'expected_value' => @expected_value,
          'actual_value' => @actual_value
        }.compact
      end
    end

    # 個別リソースのドリフト状態を表す値オブジェクト
    class ResourceDrift
      DRIFTED_STATUSES = %w[MODIFIED DELETED].freeze

      attr_reader :logical_resource_id,
                  :physical_resource_id,
                  :resource_type,
                  :stack_resource_drift_status,
                  :expected_properties,
                  :actual_properties,
                  :property_differences,
                  :timestamp

      def initialize(
        logical_resource_id:,
        resource_type:,
        stack_resource_drift_status:,
        physical_resource_id: nil,
        expected_properties: nil,
        actual_properties: nil,
        property_differences: [],
        timestamp: nil
      )
        @logical_resource_id = logical_resource_id.to_s.freeze
        @physical_resource_id = physical_resource_id&.to_s&.freeze
        @resource_type = resource_type.to_s.freeze
        @stack_resource_drift_status = stack_resource_drift_status.to_s.upcase.freeze
        @expected_properties = expected_properties&.to_s&.freeze
        @actual_properties = actual_properties&.to_s&.freeze
        @property_differences = Array(property_differences).freeze
        @timestamp = timestamp
        freeze
      end

      def drifted?
        DRIFTED_STATUSES.include?(@stack_resource_drift_status)
      end

      def modified?
        @stack_resource_drift_status == 'MODIFIED'
      end

      def deleted?
        @stack_resource_drift_status == 'DELETED'
      end

      def in_sync?
        @stack_resource_drift_status == 'IN_SYNC'
      end

      def not_checked?
        @stack_resource_drift_status == 'NOT_CHECKED'
      end

      def to_h
        {
          'logical_resource_id' => @logical_resource_id,
          'physical_resource_id' => @physical_resource_id,
          'resource_type' => @resource_type,
          'stack_resource_drift_status' => @stack_resource_drift_status,
          'property_differences' => @property_differences.map(&:to_h),
          'timestamp' => @timestamp.respond_to?(:iso8601) ? @timestamp.iso8601 : @timestamp&.to_s
        }.compact
      end
    end

    # 単一スタックのドリフト検出結果レポート
    class DriftReport
      attr_reader :stack_name,
                  :stack_drift_detection_id,
                  :stack_drift_status,
                  :detection_status,
                  :detection_status_reason,
                  :drifted_stack_resource_count,
                  :resource_drifts,
                  :timestamp,
                  :diagnostics

      def initialize(
        stack_name:,
        stack_drift_detection_id:,
        stack_drift_status:,
        detection_status:,
        detection_status_reason: nil,
        drifted_stack_resource_count: nil,
        resource_drifts: [],
        timestamp: nil,
        diagnostics: []
      )
        @stack_name = stack_name.to_s.freeze
        @stack_drift_detection_id = stack_drift_detection_id.to_s.freeze
        @stack_drift_status = stack_drift_status.to_s.upcase.freeze
        @detection_status = detection_status.to_s.upcase.freeze
        @detection_status_reason = detection_status_reason&.to_s&.freeze
        @resource_drifts = Array(resource_drifts).freeze
        @drifted_stack_resource_count = if drifted_stack_resource_count.nil?
                                          @resource_drifts.count(&:drifted?)
                                        else
                                          drifted_stack_resource_count.to_i
                                        end
        @timestamp = timestamp
        @diagnostics = Array(diagnostics).freeze
        freeze
      end

      def drifted_resources
        @resource_drifts.select(&:drifted?)
      end

      def drifted?
        @stack_drift_status == 'DRIFTED' || !drifted_resources.empty?
      end

      def in_sync?
        @stack_drift_status == 'IN_SYNC' && drifted_resources.empty?
      end

      def detection_failed?
        @detection_status == 'DETECTION_FAILED'
      end

      def to_h
        {
          'stack_name' => @stack_name,
          'stack_drift_detection_id' => @stack_drift_detection_id,
          'stack_drift_status' => @stack_drift_status,
          'detection_status' => @detection_status,
          'detection_status_reason' => @detection_status_reason,
          'drifted' => drifted?,
          'drifted_resource_count' => @drifted_stack_resource_count,
          'checked_resource_count' => @resource_drifts.size,
          'drifted_resources' => drifted_resources.map(&:to_h),
          'resource_drifts' => @resource_drifts.map(&:to_h),
          'timestamp' => @timestamp.respond_to?(:iso8601) ? @timestamp.iso8601 : @timestamp&.to_s
        }.compact
      end
    end

    # CloudFormation DetectStackDrift API の呼び出し・ポーリング・差分解析を担うアダプター
    class DriftDetector
      DEFAULT_POLL_INTERVAL = 2
      DEFAULT_MAX_POLLS = 60

      COMPLETE_DETECTION_STATUSES = %w[DETECTION_COMPLETE DETECTION_FAILED].freeze

      class << self
        def detect(application: nil, stack_name: nil, region: nil, logical_resource_ids: nil,
                   cfn_client: nil, poll_interval: DEFAULT_POLL_INTERVAL, max_polls: DEFAULT_MAX_POLLS,
                   sleeper: nil, on_poll: nil)
          new(
            application: application,
            stack_name: stack_name,
            region: region,
            logical_resource_ids: logical_resource_ids,
            cfn_client: cfn_client,
            poll_interval: poll_interval,
            max_polls: max_polls,
            sleeper: sleeper
          ).detect(on_poll: on_poll)
        end
      end

      attr_reader :application, :stack_name, :region, :logical_resource_ids, :poll_interval, :max_polls

      def initialize(application: nil, stack_name: nil, region: nil, logical_resource_ids: nil,
                     cfn_client: nil, poll_interval: DEFAULT_POLL_INTERVAL, max_polls: DEFAULT_MAX_POLLS,
                     sleeper: nil)
        @application = application
        @stack_name = resolve_stack_name(stack_name, application)
        @region = resolve_region(region, application)
        @logical_resource_ids = Array(logical_resource_ids).map(&:to_s).reject(&:empty?).freeze
        @cfn_client = cfn_client
        @poll_interval = poll_interval.to_f
        @max_polls = max_polls.to_i
        @sleeper = sleeper

        return unless @stack_name.nil? || @stack_name.empty?

        raise ArgumentError, 'Either stack_name or application must be provided'
      end

      # ドリフト検出を開始・完了待機し、リソースおよびプロパティの詳細差分レポートを返します
      #
      # @param on_poll [Proc, nil] ポーリング毎に進捗ステータスを受け取る任意コールバック
      # @return [DriftReport]
      def detect(on_poll: nil)
        detection_id = start_stack_drift_detection
        status_resp = poll_drift_detection_status(detection_id, on_poll: on_poll)

        detection_status = get_val(status_resp, :detection_status).to_s.upcase
        stack_drift_status = get_val(status_resp, :stack_drift_status).to_s.upcase
        status_reason = get_val(status_resp, :detection_status_reason)
        drifted_count = get_val(status_resp, :drifted_stack_resource_count)
        timestamp = get_val(status_resp, :timestamp)

        resource_drifts = fetch_resource_drifts

        if detection_status == 'DETECTION_FAILED' &&
           !%w[DRIFTED IN_SYNC].include?(stack_drift_status) &&
           resource_drifts.empty?
          reason_msg = status_reason && !status_reason.to_s.empty? ? ": #{status_reason}" : ''
          raise DriftDetectionError.new(
            "Stack drift detection failed for '#{@stack_name}'#{reason_msg}",
            stack_name: @stack_name,
            detection_id: detection_id
          )
        end

        diagnostics = build_diagnostics(
          stack_drift_status: stack_drift_status,
          detection_status: detection_status,
          status_reason: status_reason,
          resource_drifts: resource_drifts
        )

        resolved_drift_status = if stack_drift_status.empty?
                                  infer_stack_drift_status(resource_drifts)
                                else
                                  stack_drift_status
                                end

        DriftReport.new(
          stack_name: @stack_name,
          stack_drift_detection_id: detection_id,
          stack_drift_status: resolved_drift_status,
          detection_status: detection_status,
          detection_status_reason: status_reason,
          drifted_stack_resource_count: drifted_count,
          resource_drifts: resource_drifts,
          timestamp: timestamp,
          diagnostics: diagnostics
        )
      end

      private

      def start_stack_drift_detection
        params = { stack_name: @stack_name }
        params[:logical_resource_ids] = @logical_resource_ids unless @logical_resource_ids.empty?

        resp = client.detect_stack_drift(**params)
        detection_id = get_val(resp, :stack_drift_detection_id).to_s.strip
        if detection_id.empty?
          raise DriftDetectionError.new(
            "DetectStackDrift did not return a stack_drift_detection_id for stack '#{@stack_name}'.",
            stack_name: @stack_name
          )
        end

        detection_id
      rescue DriftDetectionError
        raise
      rescue StandardError => e
        raise DriftDetectionError.new(
          "Failed to start drift detection for stack '#{@stack_name}': #{e.message}",
          stack_name: @stack_name,
          original_error: e
        )
      end

      def poll_drift_detection_status(detection_id, on_poll: nil)
        @max_polls.times do |idx|
          resp = client.describe_stack_drift_detection_status(stack_drift_detection_id: detection_id)
          on_poll&.call(resp)

          status = get_val(resp, :detection_status).to_s.upcase
          return resp if COMPLETE_DETECTION_STATUSES.include?(status)

          sleep_interval(@poll_interval) if idx + 1 < @max_polls && @poll_interval.positive?
        end

        raise DriftDetectionError.new(
          "Timed out waiting for drift detection '#{detection_id}' on stack '#{@stack_name}'.",
          stack_name: @stack_name,
          detection_id: detection_id
        )
      rescue DriftDetectionError
        raise
      rescue StandardError => e
        raise DriftDetectionError.new(
          "Failed to poll drift detection status '#{detection_id}' for stack '#{@stack_name}': #{e.message}",
          stack_name: @stack_name,
          detection_id: detection_id,
          original_error: e
        )
      end

      def fetch_resource_drifts
        drifts = []
        next_token = nil

        loop do
          params = { stack_name: @stack_name }
          params[:next_token] = next_token if next_token

          resp = client.describe_stack_resource_drifts(**params)
          raw_list = Array(get_val(resp, :stack_resource_drifts))
          raw_list.each { |item| drifts << parse_resource_drift(item) }

          next_token = get_val(resp, :next_token)
          break if next_token.nil? || next_token.to_s.empty?
        end

        drifts
      rescue StandardError => e
        raise DriftDetectionError.new(
          "Failed to describe resource drifts for stack '#{@stack_name}': #{e.message}",
          stack_name: @stack_name,
          original_error: e
        )
      end

      def parse_resource_drift(raw)
        raw_diffs = Array(get_val(raw, :property_differences))
        prop_diffs = raw_diffs.map do |d|
          PropertyDifference.new(
            property_path: get_val(d, :property_path),
            expected_value: get_val(d, :expected_value),
            actual_value: get_val(d, :actual_value),
            difference_type: get_val(d, :difference_type) || 'NOT_EQUAL'
          )
        end

        ResourceDrift.new(
          logical_resource_id: get_val(raw, :logical_resource_id),
          physical_resource_id: get_val(raw, :physical_resource_id),
          resource_type: get_val(raw, :resource_type),
          stack_resource_drift_status: get_val(raw, :stack_resource_drift_status),
          expected_properties: get_val(raw, :expected_properties),
          actual_properties: get_val(raw, :actual_properties),
          property_differences: prop_diffs,
          timestamp: get_val(raw, :timestamp)
        )
      end

      def build_diagnostics(stack_drift_status:, detection_status:, status_reason:, resource_drifts:)
        diags = []
        drifted = resource_drifts.select(&:drifted?)

        if stack_drift_status == 'DRIFTED' || !drifted.empty?
          diags << Diagnostics::Diagnostic.new(
            code: 'VLT-CFN-DRIFT-DETECTED',
            severity: :warning,
            summary: "Drift detected on stack '#{@stack_name}': #{drifted.size} resource(s) diverged from template.",
            suggested_action: 'Review the resource property differences and reconcile via `veltrunode deploy` ' \
                              'or revert the manual AWS changes.',
            evidence: {
              'stack_name' => @stack_name,
              'drifted_resources' => drifted.map(&:logical_resource_id)
            }
          )
        end

        if detection_status == 'DETECTION_FAILED'
          diags << Diagnostics::Diagnostic.new(
            code: 'VLT-CFN-DRIFT-PARTIAL',
            severity: :warning,
            summary: "Drift detection completed with partial failures on stack '#{@stack_name}': #{status_reason}",
            suggested_action: 'Some resource types may not support drift detection; inspect the reason above.',
            evidence: {
              'stack_name' => @stack_name,
              'reason' => status_reason.to_s
            }
          )
        end

        diags
      end

      def infer_stack_drift_status(resource_drifts)
        resource_drifts.any?(&:drifted?) ? 'DRIFTED' : 'IN_SYNC'
      end

      def resolve_stack_name(explicit, application)
        return explicit.to_s.strip unless explicit.nil? || explicit.to_s.strip.empty?
        return nil unless application

        if application.respond_to?(:effective_stack_name)
          application.effective_stack_name
        else
          "#{application.name}-#{application.stage}"
        end
      end

      def resolve_region(explicit, application)
        return explicit.to_s.strip unless explicit.nil? || explicit.to_s.strip.empty?
        if application.respond_to?(:region) && !application.region.to_s.strip.empty?
          return application.region.to_s.strip
        end

        ENV.fetch('AWS_REGION', nil) || ENV.fetch('AWS_DEFAULT_REGION', nil) || 'ap-northeast-1'
      end

      def client
        @client ||= resolve_cfn_client
      end

      def resolve_cfn_client
        return @cfn_client if @cfn_client

        begin
          require 'aws-sdk-cloudformation' unless defined?(::Aws::CloudFormation::Client)
          ::Aws::CloudFormation::Client.new(region: @region)
        rescue LoadError => e
          raise DriftDetectionError.new(
            "AWS SDK (aws-sdk-cloudformation) is not available: #{e.message}. " \
            'Please install aws-sdk-cloudformation.',
            stack_name: @stack_name,
            original_error: e
          )
        rescue StandardError => e
          raise DriftDetectionError.new(
            "Failed to initialize CloudFormation client: #{e.message}",
            stack_name: @stack_name,
            original_error: e
          )
        end
      end

      def sleep_interval(seconds)
        if @sleeper
          @sleeper.call(seconds)
        else
          Kernel.sleep(seconds)
        end
      end

      def get_val(obj, key)
        if obj.respond_to?(key)
          obj.public_send(key)
        elsif obj.is_a?(Hash)
          obj[key] || obj[key.to_s]
        end
      end
    end
  end
end
