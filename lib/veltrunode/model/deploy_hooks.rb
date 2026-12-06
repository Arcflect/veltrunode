# frozen_string_literal: true

require_relative '../validation'

module Veltrunode
  module Model
    class DeployHook
      EVENTS = %w[pre_deploy post_deploy on_failure].freeze
      DEFAULT_TIMEOUT = 300.0

      attr_reader :event,
                  :name,
                  :command,
                  :callable,
                  :timeout,
                  :working_dir,
                  :env,
                  :stages,
                  :except_stages

      def initialize(
        event:,
        command: nil,
        callable: nil,
        name: nil,
        timeout: DEFAULT_TIMEOUT,
        working_dir: nil,
        chdir: nil,
        cwd: nil,
        env: {},
        continue_on_error: false,
        rollback_on_failure: nil,
        stages: nil,
        only: nil,
        except: nil
      )
        @event = normalize_event(event)
        @command = normalize_command(command)
        @callable = callable
        @timeout = timeout.nil? ? DEFAULT_TIMEOUT : timeout.to_f
        @working_dir = normalize_string(working_dir || chdir || cwd)
        @env = freeze_env(env)
        @continue_on_error = continue_on_error ? true : false
        @rollback_on_failure = rollback_on_failure_enabled?(rollback_on_failure, @event)
        @stages = normalize_stage_list(stages || only)
        @except_stages = normalize_stage_list(except)
        @name = (normalize_string(name) || default_name).freeze

        validate!
        freeze
      end

      def shell?
        !@command.nil?
      end

      def callable?
        !@callable.nil?
      end

      def continue_on_error?
        @continue_on_error
      end

      def rollback_on_failure?
        @rollback_on_failure
      end

      def applies_to_stage?(stage)
        stage_str = stage.to_s.strip.downcase
        return false if !@stages.empty? && !@stages.include?(stage_str)
        return false if !@except_stages.empty? && @except_stages.include?(stage_str)

        true
      end

      def to_h
        data = {
          'event' => @event,
          'name' => @name,
          'timeout' => @timeout,
          'continue_on_error' => @continue_on_error,
          'rollback_on_failure' => @rollback_on_failure
        }
        data['command'] = @command if @command
        data['callable'] = '<Proc>' if @callable
        data['working_dir'] = @working_dir if @working_dir
        data['env_keys'] = @env.keys.sort unless @env.empty?
        data['stages'] = @stages unless @stages.empty?
        data['except'] = @except_stages unless @except_stages.empty?
        data
      end

      private

      def normalize_event(val)
        str = val.to_s.strip.downcase
        case str
        when 'before_deploy'
          'pre_deploy'
        when 'after_deploy'
          'post_deploy'
        when 'after_failure', 'on_error', 'failure'
          'on_failure'
        else
          str
        end.freeze
      end

      def normalize_command(val)
        return nil if val.nil?

        if val.is_a?(Array)
          parts = val.map { |item| item.to_s.freeze }.reject(&:empty?).freeze
          parts.empty? ? nil : parts
        else
          normalize_string(val)
        end
      end

      def normalize_string(val)
        return nil if val.nil?

        str = val.to_s.strip
        str.empty? ? nil : str.freeze
      end

      def freeze_env(hash)
        return {}.freeze unless hash.is_a?(Hash)

        hash.each_with_object({}) do |(k, v), memo|
          key = k.to_s.strip
          next if key.empty?

          memo[key.freeze] = v.to_s.freeze
        end.freeze
      end

      def normalize_stage_list(list)
        return [].freeze if list.nil?

        Array(list).map { |s| s.to_s.strip.downcase.freeze }.reject(&:empty?).uniq.freeze
      end

      def rollback_on_failure_enabled?(explicit, event)
        return explicit ? true : false unless explicit.nil?

        event == 'post_deploy'
      end

      def default_name
        if @command
          label = @command.is_a?(Array) ? @command.join(' ') : @command
          short = label.length > 48 ? "#{label[0, 45]}..." : label
          "#{@event}:#{short}"
        else
          "#{@event}:proc"
        end
      end

      def validate!
        unless EVENTS.include?(@event)
          raise ValidationError,
                "Invalid deploy hook event '#{@event}'. Must be one of: #{EVENTS.join(', ')}"
        end

        if @command.nil? && !@callable.respond_to?(:call)
          raise ValidationError,
                "Deploy hook '#{@event}' requires either a shell command or a callable block"
        end

        return unless @timeout <= 0

        raise ValidationError, "Deploy hook '#{@name}' timeout must be > 0 (got #{@timeout})"
      end
    end

    class DeployHooks
      attr_reader :pre_deploy, :post_deploy, :on_failure

      def initialize(
        pre_deploy: [],
        post_deploy: [],
        on_failure: [],
        rollback_on_post_deploy_failure: true
      )
        @pre_deploy = normalize_hooks(:pre_deploy, pre_deploy).freeze
        @post_deploy = normalize_hooks(:post_deploy, post_deploy).freeze
        @on_failure = normalize_hooks(:on_failure, on_failure).freeze
        @rollback_on_post_deploy_failure = rollback_on_post_deploy_failure ? true : false
        freeze
      end

      def rollback_on_post_deploy_failure?
        @rollback_on_post_deploy_failure
      end

      def for(event)
        case event.to_s.strip.downcase
        when 'pre_deploy', 'before_deploy'
          @pre_deploy
        when 'post_deploy', 'after_deploy'
          @post_deploy
        when 'on_failure', 'after_failure', 'on_error'
          @on_failure
        else
          raise ValidationError,
                "Unknown deploy hook event '#{event}'. Must be one of: #{DeployHook::EVENTS.join(', ')}"
        end
      end
      alias hooks_for for

      def pre_deploy?
        !@pre_deploy.empty?
      end

      def post_deploy?
        !@post_deploy.empty?
      end

      def on_failure?
        !@on_failure.empty?
      end

      def all
        (@pre_deploy + @post_deploy + @on_failure).freeze
      end

      def empty?
        @pre_deploy.empty? && @post_deploy.empty? && @on_failure.empty?
      end

      def any?
        !empty?
      end

      def merge(other)
        return self if other.nil?

        self.class.new(
          pre_deploy: @pre_deploy + other.pre_deploy,
          post_deploy: @post_deploy + other.post_deploy,
          on_failure: @on_failure + other.on_failure,
          rollback_on_post_deploy_failure: other.rollback_on_post_deploy_failure?
        )
      end

      def to_h
        data = {
          'rollback_on_post_deploy_failure' => @rollback_on_post_deploy_failure
        }
        data['pre_deploy'] = @pre_deploy.map(&:to_h) unless @pre_deploy.empty?
        data['post_deploy'] = @post_deploy.map(&:to_h) unless @post_deploy.empty?
        data['on_failure'] = @on_failure.map(&:to_h) unless @on_failure.empty?
        data
      end

      private

      def normalize_hooks(event, items)
        list = items.is_a?(Array) ? items : [items]
        list.compact.map do |item|
          if item.is_a?(DeployHook)
            item
          elsif item.is_a?(Hash)
            opts = item.transform_keys(&:to_sym)
            DeployHook.new(event: event, **opts)
          elsif item.is_a?(String)
            DeployHook.new(event: event, command: item)
          elsif item.respond_to?(:call)
            DeployHook.new(event: event, callable: item)
          else
            raise ValidationError, "Invalid #{event} hook definition: #{item.inspect}"
          end
        end
      end
    end
  end
end
