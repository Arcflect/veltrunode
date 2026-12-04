# frozen_string_literal: true

require_relative 'base_builder'
require_relative '../model/blue_green'

module Veltrunode
  module DSL
    # Application レベルの blue_green ブロック用 DSL ビルダー
    class BlueGreenBuilder < BaseBuilder
      # health_check / smoke_test ブロック用ビルダー
      class HealthCheckBlockBuilder < BaseBuilder
        attr_reader :entries

        def initialize
          super
          @entries = []
        end

        def http(endpoint, method: 'GET', headers: {}, body: nil, expect_status: 200,
                 expect_body: nil, timeout: nil, retries: nil, interval: nil, name: nil)
          @entries << Model::BlueGreen::HealthCheck.new(
            type: :http,
            name: name,
            endpoint: endpoint,
            method: method,
            headers: headers,
            body: body,
            expect_status: expect_status,
            expect_body: expect_body,
            timeout: timeout,
            retries: retries,
            interval: interval
          )
        end
        alias get http

        def invoke(function_name, payload: nil, expect_status: nil, expect_body: nil,
                   timeout: nil, retries: nil, interval: nil, name: nil)
          @entries << Model::BlueGreen::HealthCheck.new(
            type: :lambda,
            name: name,
            function: function_name,
            payload: payload,
            expect_status: expect_status,
            expect_body: expect_body,
            timeout: timeout,
            retries: retries,
            interval: interval
          )
        end
        alias lambda_invoke invoke
        alias function invoke

        def command(cmd, expect_body: nil, timeout: nil, retries: nil, interval: nil, name: nil)
          @entries << Model::BlueGreen::HealthCheck.new(
            type: :command,
            name: name,
            command: cmd,
            expect_body: expect_body,
            timeout: timeout,
            retries: retries,
            interval: interval
          )
        end
        alias shell command
        alias run command

        def verify(name = nil, timeout: nil, retries: nil, interval: nil, &block)
          raise ValidationError, 'verify health_check requires a block' unless block_given?

          @entries << Model::BlueGreen::HealthCheck.new(
            type: :proc,
            name: name,
            callable: block,
            timeout: timeout,
            retries: retries,
            interval: interval
          )
        end
        alias custom verify
        alias check verify
      end

      # traffic_switch ブロック用ビルダー
      class TrafficSwitchBlockBuilder < BaseBuilder
        def initialize(initial_opts = {})
          super()
          @opts = initial_opts.transform_keys(&:to_sym)
        end

        def strategy(val)
          @opts[:strategy] = val
        end

        def target_alias(val)
          @opts[:target_alias] = val
        end
        alias alias_name target_alias

        def function(val)
          @opts[:function] = val
        end

        def hosted_zone_id(val)
          @opts[:hosted_zone_id] = val
        end

        def record_name(val)
          @opts[:record_name] = val
        end

        def api_gateway_stage(val)
          @opts[:api_gateway_stage] = val
        end

        def custom_domain(val)
          @opts[:custom_domain] = val
        end

        def handler(&block)
          @opts[:strategy] ||= :custom
          @opts[:callable] = block
        end
        alias on_switch handler

        def build
          Model::BlueGreen::TrafficSwitch.new(**@opts)
        end
      end

      def initialize(base_stage: nil, **initial_opts)
        super()
        opts = initial_opts.transform_keys(&:to_sym)
        @base_stage = opts[:stage_prefix] || opts[:base_stage] || base_stage
        @blue_stage = opts[:blue_stage] || opts[:blue]
        @green_stage = opts[:green_stage] || opts[:green]
        @active_stage = opts[:active_stage] || opts[:active]
        @health_checks = []
        @traffic_switch = opts[:traffic_switch]
        @auto_prune = resolve_initial_auto_prune(opts)
        @prune_delay_seconds = opts[:prune_delay_seconds] || opts[:prune_delay] || 0
        @rollback_on_failure = opts.key?(:rollback_on_failure) ? opts[:rollback_on_failure] : true
        @enabled = opts.key?(:enabled) ? opts[:enabled] : true

        ingest_initial_health_checks(opts[:health_checks] || opts[:health_check] || opts[:smoke_tests])
      end

      def stage_prefix(prefix)
        @base_stage = prefix
      end
      alias base_stage stage_prefix

      def blue_stage(name)
        @blue_stage = name
      end
      alias blue blue_stage

      def green_stage(name)
        @green_stage = name
      end
      alias green green_stage

      def active_stage(color_or_stage)
        @active_stage = color_or_stage
      end
      alias active active_stage

      def health_check(type_or_opts = nil, target = nil, **kwargs, &block)
        if block_given? && type_or_opts.nil? && target.nil? && kwargs.empty?
          if block.arity.zero?
            block_builder = HealthCheckBlockBuilder.new
            block_builder.instance_eval(&block)
            @health_checks.concat(block_builder.entries)
          else
            @health_checks << Model::BlueGreen::HealthCheck.new(type: :proc, callable: block)
          end
          return
        end

        if block_given? && (type_or_opts.is_a?(Symbol) || type_or_opts.is_a?(String)) &&
           !%w[http lambda invoke function command shell cmd exec].include?(type_or_opts.to_s.downcase)
          @health_checks << Model::BlueGreen::HealthCheck.new(
            type: :proc,
            name: type_or_opts,
            callable: block,
            **kwargs
          )
          return
        end

        @health_checks << build_single_health_check(type_or_opts, target, kwargs, block)
      end
      alias smoke_test health_check
      alias pre_switch_hook health_check
      alias before_switch health_check

      def traffic_switch(strategy_or_opts = nil, **kwargs, &block)
        opts = {}
        if strategy_or_opts.is_a?(Hash)
          opts.merge!(strategy_or_opts)
        elsif strategy_or_opts
          opts[:strategy] = strategy_or_opts
        end
        opts.merge!(kwargs) unless kwargs.empty?

        if block_given?
          if block.arity.zero?
            builder = TrafficSwitchBlockBuilder.new(opts)
            builder.instance_eval(&block)
            @traffic_switch = builder.build
          else
            opts[:strategy] ||= :custom
            opts[:callable] = block
            @traffic_switch = Model::BlueGreen::TrafficSwitch.new(**opts.transform_keys(&:to_sym))
          end
        else
          @traffic_switch = Model::BlueGreen::TrafficSwitch.new(**opts.transform_keys(&:to_sym))
        end
      end
      alias switch traffic_switch
      alias routing traffic_switch

      def auto_prune(val = true) # rubocop:disable Style/OptionalBooleanParameter
        @auto_prune = val ? true : false
      end
      alias prune auto_prune
      alias prune_old_environment auto_prune

      def retain_previous_stack(val = true) # rubocop:disable Style/OptionalBooleanParameter
        @auto_prune = !val
      end

      def prune_delay_seconds(seconds)
        @prune_delay_seconds = seconds
      end
      alias prune_delay prune_delay_seconds

      def rollback_on_failure(val = true) # rubocop:disable Style/OptionalBooleanParameter
        @rollback_on_failure = val ? true : false
      end

      def enabled(val = true) # rubocop:disable Style/OptionalBooleanParameter
        @enabled = val ? true : false
      end

      def build(default_base_stage: nil)
        Model::BlueGreen.new(
          blue_stage: @blue_stage,
          green_stage: @green_stage,
          base_stage: @base_stage || default_base_stage,
          active_stage: @active_stage,
          health_checks: @health_checks,
          traffic_switch: @traffic_switch,
          auto_prune: @auto_prune,
          prune_delay_seconds: @prune_delay_seconds,
          rollback_on_failure: @rollback_on_failure,
          enabled: @enabled
        )
      end

      private

      def resolve_initial_auto_prune(opts)
        return opts[:auto_prune] if opts.key?(:auto_prune)
        return !opts[:retain_previous_stack] if opts.key?(:retain_previous_stack)

        true
      end

      def ingest_initial_health_checks(raw)
        return if raw.nil?

        items = raw.is_a?(Array) ? raw : [raw]
        items.each do |entry|
          if entry.is_a?(Model::BlueGreen::HealthCheck)
            @health_checks << entry
          elsif entry.is_a?(Hash)
            @health_checks << build_health_check_from_hash(entry)
          end
        end
      end

      def build_single_health_check(type_or_opts, target, kwargs, block)
        return build_health_check_from_hash(type_or_opts.merge(kwargs), block) if type_or_opts.is_a?(Hash)

        type_str = type_or_opts.to_s.downcase
        opts = kwargs.transform_keys(&:to_sym)
        opts[:callable] = block if block

        case type_str
        when 'http'
          opts[:endpoint] ||= target if target
          Model::BlueGreen::HealthCheck.new(type: :http, **opts)
        when 'lambda', 'invoke', 'function'
          opts[:function] ||= target if target
          Model::BlueGreen::HealthCheck.new(type: :lambda, **opts)
        when 'command', 'shell', 'cmd', 'exec'
          opts[:command] ||= target if target
          Model::BlueGreen::HealthCheck.new(type: :command, **opts)
        when 'proc', 'custom', 'verify'
          opts[:name] ||= target if target
          Model::BlueGreen::HealthCheck.new(type: :proc, **opts)
        else
          # type_or_opts が文字列の URL/パスとして渡された場合（例: health_check "/health"）
          if type_or_opts.is_a?(String) && type_or_opts.start_with?('/', 'http://', 'https://')
            Model::BlueGreen::HealthCheck.new(type: :http, endpoint: type_or_opts, **opts)
          else
            Model::BlueGreen::HealthCheck.new(type: type_or_opts, **opts)
          end
        end
      end

      def build_health_check_from_hash(hash, block = nil)
        opts = hash.transform_keys(&:to_sym)
        opts[:callable] ||= block if block
        opts[:type] ||= infer_health_check_type(opts)

        Model::BlueGreen::HealthCheck.new(**opts)
      end

      def infer_health_check_type(opts)
        if opts.key?(:endpoint) || opts.key?(:url) || opts.key?(:path)
          :http
        elsif opts.key?(:function)
          :lambda
        elsif opts.key?(:command)
          :command
        elsif opts.key?(:callable)
          :proc
        else
          raise ValidationError, "Cannot infer health_check type from options: #{opts.keys.join(', ')}"
        end
      end
    end
  end
end
