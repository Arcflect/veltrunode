# frozen_string_literal: true

module Veltrunode
  module Model
    # AWS CodeDeploy による Lambda カナリア / リニアデプロイ設定モデル
    class DeploymentPreference
      PRESET_TYPES = {
        'canary10percent5minutes' => 'Canary10Percent5Minutes',
        'canary_10_percent_5_minutes' => 'Canary10Percent5Minutes',
        'canary10percent10minutes' => 'Canary10Percent10Minutes',
        'canary_10_percent_10_minutes' => 'Canary10Percent10Minutes',
        'canary10percent15minutes' => 'Canary10Percent15Minutes',
        'canary_10_percent_15_minutes' => 'Canary10Percent15Minutes',
        'canary10percent30minutes' => 'Canary10Percent30Minutes',
        'canary_10_percent_30_minutes' => 'Canary10Percent30Minutes',
        'linear10percentevery1minute' => 'Linear10PercentEvery1Minute',
        'linear_10_percent_every_1_minute' => 'Linear10PercentEvery1Minute',
        'linear10percentevery2minutes' => 'Linear10PercentEvery2Minutes',
        'linear_10_percent_every_2_minutes' => 'Linear10PercentEvery2Minutes',
        'linear10percentevery3minutes' => 'Linear10PercentEvery3Minutes',
        'linear_10_percent_every_3_minutes' => 'Linear10PercentEvery3Minutes',
        'linear10percentevery10minutes' => 'Linear10PercentEvery10Minutes',
        'linear_10_percent_every_10_minutes' => 'Linear10PercentEvery10Minutes',
        'allatonce' => 'AllAtOnce',
        'all_at_once' => 'AllAtOnce'
      }.freeze

      VALID_ROLLBACK_EVENTS = %w[
        DEPLOYMENT_FAILURE
        DEPLOYMENT_STOP_ON_ALARM
        DEPLOYMENT_STOP_ON_REQUEST
      ].freeze

      DEFAULT_ALIAS_NAME = 'live'
      CODEDEPLOY_LAMBDA_PREFIX = 'CodeDeployDefault.Lambda'

      attr_reader :type,
                  :alias_name,
                  :alarms,
                  :hooks,
                  :role,
                  :auto_rollback,
                  :rollback_events,
                  :ignore_poll_alarm_failure,
                  :trigger_configurations,
                  :enabled

      def self.from(val)
        return nil if val.nil? || val == false
        return val if val.is_a?(self)

        case val
        when String, Symbol
          new(type: val)
        when Hash
          return nil if val[:enabled] == false || val['enabled'] == false

          kwargs = val.each_with_object({}) { |(k, v), memo| memo[k.to_sym] = v }
          new(**kwargs)
        else
          raise ValidationError, "Invalid deployment_preference configuration: #{val.class}"
        end
      end

      def initialize(
        type:,
        alias_name: nil,
        alias: nil,
        alarms: [],
        hooks: {},
        pre_traffic: nil,
        post_traffic: nil,
        role: nil,
        auto_rollback: true,
        rollback_events: nil,
        ignore_poll_alarm_failure: false,
        trigger_configurations: [],
        enabled: true
      )
        @enabled = enabled ? true : false
        @type = normalize_type(type)
        raw_alias = alias_name || binding.local_variable_get(:alias) || DEFAULT_ALIAS_NAME
        @alias_name = normalize_alias_name(raw_alias)
        @alarms = normalize_alarms(alarms)
        @hooks = normalize_hooks(hooks, pre_traffic: pre_traffic, post_traffic: post_traffic)
        @role = freeze_value(role)
        @auto_rollback = auto_rollback ? true : false
        @rollback_events = normalize_rollback_events(rollback_events)
        @ignore_poll_alarm_failure = ignore_poll_alarm_failure ? true : false
        @trigger_configurations = freeze_array(trigger_configurations)

        freeze
      end

      def enabled?
        @enabled
      end

      def auto_rollback?
        @auto_rollback
      end

      def alarms?
        !@alarms.empty?
      end

      def hooks?
        !@hooks.empty?
      end

      def pre_traffic_hook
        @hooks['pre_traffic']
      end

      def post_traffic_hook
        @hooks['post_traffic']
      end

      def deployment_config_name
        return @type if @type.start_with?('CodeDeployDefault.')

        if PRESET_TYPES.value?(@type)
          "#{CODEDEPLOY_LAMBDA_PREFIX}#{@type}"
        else
          @type
        end
      end

      def canary?
        @type.include?('Canary')
      end

      def linear?
        @type.include?('Linear')
      end

      def all_at_once?
        @type == 'AllAtOnce' || @type == "#{CODEDEPLOY_LAMBDA_PREFIX}AllAtOnce"
      end

      def effective_rollback_events
        return [] unless @auto_rollback
        return @rollback_events unless @rollback_events.empty?

        if alarms?
          %w[DEPLOYMENT_FAILURE DEPLOYMENT_STOP_ON_ALARM DEPLOYMENT_STOP_ON_REQUEST].freeze
        else
          %w[DEPLOYMENT_FAILURE DEPLOYMENT_STOP_ON_REQUEST].freeze
        end
      end

      private

      def normalize_type(raw_type)
        str = raw_type.to_s.strip
        raise ValidationError, 'deployment_preference type is required' if str.empty?

        return str.freeze if str.start_with?('CodeDeployDefault.')

        preset = PRESET_TYPES[str.downcase]
        return preset.freeze if preset

        str.freeze
      end

      def normalize_alias_name(raw_alias)
        str = raw_alias.to_s.strip
        raise ValidationError, 'deployment_preference alias_name cannot be empty' if str.empty?

        str.freeze
      end

      def normalize_alarms(raw_alarms)
        Array(raw_alarms).compact.map { |a| freeze_value(a) }.freeze
      end

      def normalize_hooks(raw_hooks, pre_traffic: nil, post_traffic: nil)
        result = {}
        if raw_hooks.is_a?(Hash)
          pre = raw_hooks[:pre_traffic] || raw_hooks['pre_traffic'] ||
                raw_hooks[:PreTraffic] || raw_hooks['PreTraffic']
          post = raw_hooks[:post_traffic] || raw_hooks['post_traffic'] ||
                 raw_hooks[:PostTraffic] || raw_hooks['PostTraffic']
          result['pre_traffic'] = freeze_value(pre) if pre
          result['post_traffic'] = freeze_value(post) if post
        end
        result['pre_traffic'] = freeze_value(pre_traffic) if pre_traffic
        result['post_traffic'] = freeze_value(post_traffic) if post_traffic
        result.freeze
      end

      def normalize_rollback_events(raw_events)
        return [].freeze if raw_events.nil?

        events = Array(raw_events).map { |e| e.to_s.strip.upcase }.reject(&:empty?).uniq
        invalid = events - VALID_ROLLBACK_EVENTS
        unless invalid.empty?
          raise ValidationError,
                "Invalid rollback event(s): #{invalid.join(', ')}. " \
                "Valid events are #{VALID_ROLLBACK_EVENTS.join(', ')}"
        end

        events.map(&:freeze).freeze
      end

      def freeze_value(val)
        case val
        when Hash
          val.each_with_object({}) { |(k, v), memo| memo[k.to_s.freeze] = freeze_value(v) }.freeze
        when Array
          val.map { |item| freeze_value(item) }.freeze
        when String
          val.dup.freeze
        else
          val.frozen? ? val : val.freeze
        end
      end

      def freeze_array(arr)
        Array(arr).map { |item| freeze_value(item) }.freeze
      end
    end
  end
end
