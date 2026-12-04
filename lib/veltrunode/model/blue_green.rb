# frozen_string_literal: true

require_relative '../validation'

module Veltrunode
  module Model
    class BlueGreen
      COLORS = %w[blue green].freeze
      HOOK_TYPES = %w[http lambda command proc].freeze
      TRAFFIC_SWITCH_STRATEGIES = %w[alias route53 api_gateway custom].freeze
      HTTP_METHODS = %w[GET POST PUT PATCH DELETE HEAD OPTIONS].freeze

      DEFAULT_BLUE_STAGE = 'blue'
      DEFAULT_GREEN_STAGE = 'green'
      DEFAULT_TRAFFIC_SWITCH_STRATEGY = 'alias'
      DEFAULT_TARGET_ALIAS = 'live'
      DEFAULT_HEALTH_CHECK_TIMEOUT = 30
      DEFAULT_HEALTH_CHECK_RETRIES = 0
      DEFAULT_HEALTH_CHECK_INTERVAL = 5

      class HealthCheck
        attr_reader :type,
                    :name,
                    :endpoint,
                    :method,
                    :headers,
                    :body,
                    :function,
                    :payload,
                    :command,
                    :callable,
                    :expect_status,
                    :expect_body,
                    :timeout,
                    :retries,
                    :interval

        def initialize(
          type:,
          name: nil,
          endpoint: nil,
          url: nil,
          path: nil,
          method: 'GET',
          headers: {},
          body: nil,
          function: nil,
          payload: nil,
          command: nil,
          callable: nil,
          expect_status: nil,
          expect_body: nil,
          timeout: DEFAULT_HEALTH_CHECK_TIMEOUT,
          retries: DEFAULT_HEALTH_CHECK_RETRIES,
          interval: DEFAULT_HEALTH_CHECK_INTERVAL
        )
          @type = normalize_type(type)
          @endpoint = normalize_string(endpoint || url || path)
          @method = normalize_http_method(method)
          @headers = freeze_headers(headers)
          @body = freeze_value(body)
          @function = normalize_string(function)
          @payload = freeze_value(payload)
          @command = normalize_command(command)
          @callable = callable
          @expect_status = normalize_expect_status(expect_status, @type)
          @expect_body = freeze_expect_body(expect_body)
          @timeout = timeout.nil? ? DEFAULT_HEALTH_CHECK_TIMEOUT : timeout.to_f
          @retries = retries.nil? ? DEFAULT_HEALTH_CHECK_RETRIES : retries.to_i
          @interval = interval.nil? ? DEFAULT_HEALTH_CHECK_INTERVAL : interval.to_f
          @name = (normalize_string(name) || default_name).freeze

          validate!
          freeze
        end

        def http?
          @type == 'http'
        end

        def lambda?
          @type == 'lambda'
        end

        def command?
          @type == 'command'
        end

        def proc?
          @type == 'proc'
        end

        def to_h
          data = {
            'name' => @name,
            'type' => @type,
            'timeout' => @timeout,
            'retries' => @retries,
            'interval' => @interval
          }
          data['endpoint'] = @endpoint if @endpoint
          data['method'] = @method if http?
          data['headers'] = @headers unless @headers.empty?
          data['body'] = @body unless @body.nil?
          data['function'] = @function if @function
          data['payload'] = @payload unless @payload.nil?
          data['command'] = @command if @command
          data['callable'] = '<Proc>' if @callable
          data['expect_status'] = serialize_expect_status(@expect_status) unless @expect_status.nil?
          data['expect_body'] = serialize_expect_body(@expect_body) unless @expect_body.nil?
          data
        end

        private

        def normalize_type(val)
          t = val.to_s.strip.downcase
          case t
          when 'invoke', 'function'
            'lambda'
          when 'shell', 'cmd', 'exec'
            'command'
          when 'verify', 'custom', 'block', 'ruby'
            'proc'
          else
            t
          end.freeze
        end

        def normalize_string(val)
          return nil if val.nil?

          str = val.to_s.strip
          str.empty? ? nil : str.freeze
        end

        def normalize_http_method(val)
          (val || 'GET').to_s.strip.upcase.freeze
        end

        def normalize_command(val)
          return nil if val.nil?

          if val.is_a?(Array)
            cleaned = val.map { |item| item.to_s.freeze }.freeze
            cleaned.empty? ? nil : cleaned
          else
            normalize_string(val)
          end
        end

        def normalize_expect_status(val, type)
          return 200 if val.nil? && type == 'http'
          return nil if val.nil?

          case val
          when Range
            val
          when Array
            val.map(&:to_i).freeze
          else
            val.to_i
          end
        end

        def freeze_headers(headers)
          return {}.freeze if headers.nil? || !headers.is_a?(Hash)

          headers.each_with_object({}) do |(k, v), memo|
            memo[k.to_s.freeze] = v.to_s.freeze
          end.freeze
        end

        def freeze_expect_body(val)
          return nil if val.nil?
          return val if val.is_a?(Regexp)

          freeze_value(val)
        end

        def freeze_value(val)
          case val
          when Hash
            val.each_with_object({}) do |(k, v), memo|
              memo[k.to_s.freeze] = freeze_value(v)
            end.freeze
          when Array
            val.map { |item| freeze_value(item) }.freeze
          when String
            val.dup.freeze
          else
            val.frozen? ? val : val.freeze
          end
        end

        def default_name
          case @type
          when 'http'
            "http:#{@method} #{@endpoint}"
          when 'lambda'
            "lambda:#{@function}"
          when 'command'
            cmd_label = @command.is_a?(Array) ? @command.join(' ') : @command.to_s
            "command:#{cmd_label}"
          when 'proc'
            'proc:custom_health_check'
          else
            @type
          end
        end

        def serialize_expect_status(status)
          status.is_a?(Range) ? "#{status.begin}..#{status.end}" : status
        end

        def serialize_expect_body(body)
          body.is_a?(Regexp) ? body.inspect : body
        end

        def validate!
          unless HOOK_TYPES.include?(@type)
            raise ValidationError,
                  "Invalid health_check type '#{@type}'. Must be one of: #{HOOK_TYPES.join(', ')}"
          end

          validate_type_requirements!
          validate_timing!
        end

        def validate_type_requirements!
          case @type
          when 'http'
            raise ValidationError, 'HTTP health_check requires an endpoint URL or path' if @endpoint.nil?
            return if HTTP_METHODS.include?(@method)

            raise ValidationError,
                  "Invalid HTTP method '#{@method}' for health_check. Must be one of: #{HTTP_METHODS.join(', ')}"
          when 'lambda'
            raise ValidationError, 'Lambda health_check requires a function name' if @function.nil?
          when 'command'
            raise ValidationError, 'Command health_check requires a command string or array' if @command.nil?
          when 'proc'
            return if @callable.respond_to?(:call)

            raise ValidationError, 'Proc health_check requires a callable block or Proc'
          end
        end

        def validate_timing!
          raise ValidationError, "health_check timeout must be > 0 (got #{@timeout})" if @timeout <= 0
          raise ValidationError, "health_check retries must be >= 0 (got #{@retries})" if @retries.negative?
          raise ValidationError, "health_check interval must be >= 0 (got #{@interval})" if @interval.negative?
        end
      end

      class TrafficSwitch
        attr_reader :strategy,
                    :target_alias,
                    :function,
                    :hosted_zone_id,
                    :record_name,
                    :api_gateway_stage,
                    :custom_domain,
                    :callable,
                    :options

        def initialize(
          strategy: DEFAULT_TRAFFIC_SWITCH_STRATEGY,
          target_alias: DEFAULT_TARGET_ALIAS,
          alias_name: nil,
          function: nil,
          hosted_zone_id: nil,
          record_name: nil,
          api_gateway_stage: nil,
          custom_domain: nil,
          callable: nil,
          options: {}
        )
          @strategy = normalize_strategy(strategy)
          @target_alias = normalize_string(alias_name || target_alias)
          @function = normalize_string(function)
          @hosted_zone_id = normalize_string(hosted_zone_id)
          @record_name = normalize_string(record_name)
          @api_gateway_stage = normalize_string(api_gateway_stage)
          @custom_domain = normalize_string(custom_domain)
          @callable = callable
          @options = freeze_hash(options)

          validate!
          freeze
        end

        def alias?
          @strategy == 'alias'
        end

        def route53?
          @strategy == 'route53'
        end

        def api_gateway?
          @strategy == 'api_gateway'
        end

        def custom?
          @strategy == 'custom'
        end

        def to_h
          data = { 'strategy' => @strategy }
          data['target_alias'] = @target_alias if alias? && @target_alias
          data['function'] = @function if @function
          data['hosted_zone_id'] = @hosted_zone_id if @hosted_zone_id
          data['record_name'] = @record_name if @record_name
          data['api_gateway_stage'] = @api_gateway_stage if @api_gateway_stage
          data['custom_domain'] = @custom_domain if @custom_domain
          data['callable'] = '<Proc>' if @callable
          data['options'] = @options unless @options.empty?
          data
        end

        private

        def normalize_strategy(val)
          s = (val || DEFAULT_TRAFFIC_SWITCH_STRATEGY).to_s.strip.downcase
          case s
          when 'lambda_alias', 'lambda'
            'alias'
          when 'dns', 'weighted_dns'
            'route53'
          when 'apigw', 'apigateway', 'http_api', 'rest_api'
            'api_gateway'
          else
            s
          end.freeze
        end

        def normalize_string(val)
          return nil if val.nil?

          str = val.to_s.strip
          str.empty? ? nil : str.freeze
        end

        def freeze_hash(hash)
          return {}.freeze unless hash.is_a?(Hash)

          hash.each_with_object({}) do |(k, v), memo|
            memo[k.to_s.freeze] = v.is_a?(String) ? v.dup.freeze : v
          end.freeze
        end

        def validate!
          unless TRAFFIC_SWITCH_STRATEGIES.include?(@strategy)
            raise ValidationError,
                  "Invalid traffic_switch strategy '#{@strategy}'. " \
                  "Must be one of: #{TRAFFIC_SWITCH_STRATEGIES.join(', ')}"
          end

          if alias? && @target_alias.nil?
            raise ValidationError, 'traffic_switch with strategy :alias requires target_alias'
          end

          return unless route53? && (@hosted_zone_id.nil? || @record_name.nil?)

          raise ValidationError, 'traffic_switch with strategy :route53 requires hosted_zone_id and record_name'
        end
      end

      attr_reader :blue_stage,
                  :green_stage,
                  :base_stage,
                  :active_stage,
                  :health_checks,
                  :traffic_switch,
                  :prune_delay_seconds

      def initialize(
        blue_stage: nil,
        green_stage: nil,
        base_stage: nil,
        active_stage: nil,
        health_checks: [],
        traffic_switch: nil,
        auto_prune: true,
        prune_delay_seconds: 0,
        rollback_on_failure: true,
        enabled: true
      )
        @enabled = enabled ? true : false
        @base_stage = normalize_string(base_stage)
        @blue_stage = resolve_stage_name(blue_stage, DEFAULT_BLUE_STAGE)
        @green_stage = resolve_stage_name(green_stage, DEFAULT_GREEN_STAGE)
        @active_stage = resolve_active_color(active_stage)
        @health_checks = normalize_health_checks(health_checks).freeze
        @traffic_switch = normalize_traffic_switch(traffic_switch)
        @auto_prune = auto_prune ? true : false
        @prune_delay_seconds = prune_delay_seconds.nil? ? 0.0 : prune_delay_seconds.to_f
        @rollback_on_failure = rollback_on_failure ? true : false

        validate!
        freeze
      end

      def enabled?
        @enabled
      end

      def auto_prune?
        @auto_prune
      end

      def retain_previous_stack?
        !@auto_prune
      end

      def rollback_on_failure?
        @rollback_on_failure
      end

      def health_checks?
        !@health_checks.empty?
      end

      def stage_name_for(color)
        case normalize_color!(color)
        when 'blue'
          @blue_stage
        when 'green'
          @green_stage
        end
      end

      def color_for_stage(stage_name)
        str = stage_name.to_s.strip
        return 'blue' if str == @blue_stage || str.downcase == 'blue'
        return 'green' if str == @green_stage || str.downcase == 'green'

        nil
      end

      def opposite_color(color)
        normalize_color!(color) == 'blue' ? 'green' : 'blue'
      end

      def stack_name_for(app_name, color)
        "#{app_name}-#{stage_name_for(color)}"
      end

      def resolve_target_color(detected_active_color = nil)
        active = if detected_active_color
                   color_for_stage(detected_active_color) || normalize_color!(detected_active_color)
                 else
                   @active_stage
                 end
        active ? opposite_color(active) : 'blue'
      end

      def to_h
        data = {
          'enabled' => @enabled,
          'blue_stage' => @blue_stage,
          'green_stage' => @green_stage,
          'auto_prune' => @auto_prune,
          'prune_delay_seconds' => @prune_delay_seconds,
          'rollback_on_failure' => @rollback_on_failure,
          'traffic_switch' => @traffic_switch.to_h,
          'health_checks' => @health_checks.map(&:to_h)
        }
        data['base_stage'] = @base_stage if @base_stage
        data['active_stage'] = @active_stage if @active_stage
        data
      end

      private

      def normalize_string(val)
        return nil if val.nil?

        str = val.to_s.strip
        str.empty? ? nil : str.freeze
      end

      def resolve_stage_name(explicit, color_default)
        cleaned = normalize_string(explicit)
        return cleaned if cleaned

        (@base_stage ? "#{@base_stage}-#{color_default}" : color_default).freeze
      end

      def resolve_active_color(val)
        return nil if val.nil?

        str = val.to_s.strip
        return nil if str.empty?

        mapped = color_for_stage(str)
        return mapped.freeze if mapped

        raise ValidationError,
              "Invalid active_stage '#{val}'. Must be :blue, :green, '#{@blue_stage}', or '#{@green_stage}'"
      end

      def normalize_color!(color)
        c = color.to_s.strip.downcase
        return c if COLORS.include?(c)

        raise ValidationError, "Invalid Blue/Green color '#{color}'. Must be 'blue' or 'green'"
      end

      def normalize_health_checks(items)
        Array(items).compact.map do |item|
          if item.is_a?(HealthCheck)
            item
          elsif item.is_a?(Hash)
            opts = item.transform_keys(&:to_sym)
            HealthCheck.new(**opts)
          else
            raise ValidationError, "Invalid health_check entry: #{item.inspect}"
          end
        end
      end

      def normalize_traffic_switch(val)
        return TrafficSwitch.new if val.nil?
        return val if val.is_a?(TrafficSwitch)

        if val.is_a?(Hash)
          TrafficSwitch.new(**val.transform_keys(&:to_sym))
        elsif val.is_a?(Symbol) || val.is_a?(String)
          TrafficSwitch.new(strategy: val)
        else
          raise ValidationError, "Invalid traffic_switch configuration: #{val.inspect}"
        end
      end

      def validate!
        raise ValidationError, 'blue_stage is required for Blue/Green configuration' if @blue_stage.nil?
        raise ValidationError, 'green_stage is required for Blue/Green configuration' if @green_stage.nil?

        if @blue_stage == @green_stage
          raise ValidationError,
                "blue_stage and green_stage must be distinct (both are '#{@blue_stage}')"
        end

        return unless @prune_delay_seconds.negative?

        raise ValidationError, "prune_delay_seconds must be >= 0 (got #{@prune_delay_seconds})"
      end
    end
  end
end
