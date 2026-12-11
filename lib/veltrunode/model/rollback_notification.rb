# frozen_string_literal: true

require_relative '../validation'

module Veltrunode
  module Model
    # デプロイロールバック時の通知先・コールバック定義
    class RollbackNotification
      TARGET_TYPES = %w[webhook sns callback command].freeze
      WEBHOOK_FORMATS = %w[generic slack discord].freeze
      DEFAULT_TIMEOUT = 10.0

      class Target
        attr_reader :type,
                    :name,
                    :url,
                    :format,
                    :headers,
                    :topic_arn,
                    :subject,
                    :callable,
                    :command,
                    :timeout,
                    :stages,
                    :except_stages

        def initialize(
          type:,
          name: nil,
          url: nil,
          format: nil,
          headers: {},
          topic_arn: nil,
          topic: nil,
          subject: nil,
          callable: nil,
          command: nil,
          timeout: DEFAULT_TIMEOUT,
          stages: nil,
          only: nil,
          except: nil
        )
          @type = normalize_type(type)
          @url = normalize_string(url)
          @format = normalize_format(format, @url)
          @headers = freeze_headers(headers)
          @topic_arn = normalize_string(topic_arn || topic)
          @subject = normalize_string(subject)
          @callable = callable
          @command = normalize_command(command)
          @timeout = timeout.nil? ? DEFAULT_TIMEOUT : timeout.to_f
          @stages = normalize_stage_list(stages || only)
          @except_stages = normalize_stage_list(except)
          @name = (normalize_string(name) || default_name).freeze

          validate!
          freeze
        end

        def webhook?
          @type == 'webhook'
        end

        def sns?
          @type == 'sns'
        end

        def callback?
          @type == 'callback'
        end

        def command?
          @type == 'command'
        end

        def applies_to_stage?(stage)
          stage_str = stage.to_s.strip.downcase
          return false if !@stages.empty? && !@stages.include?(stage_str)
          return false if !@except_stages.empty? && @except_stages.include?(stage_str)

          true
        end

        def to_h
          data = {
            'type' => @type,
            'name' => @name,
            'timeout' => @timeout
          }
          data['url'] = sanitize_url(@url) if @url
          data['format'] = @format if webhook?
          data['header_keys'] = @headers.keys.sort unless @headers.empty?
          data['topic_arn'] = @topic_arn if @topic_arn
          data['subject'] = @subject if @subject
          data['callable'] = '<Proc>' if @callable
          data['command'] = @command if @command
          data['stages'] = @stages unless @stages.empty?
          data['except'] = @except_stages unless @except_stages.empty?
          data
        end

        private

        def normalize_type(val)
          t = val.to_s.strip.downcase
          case t
          when 'http', 'https', 'slack', 'discord'
            'webhook'
          when 'topic', 'aws_sns'
            'sns'
          when 'proc', 'block', 'notify', 'custom'
            'callback'
          when 'shell', 'cmd', 'exec'
            'command'
          else
            t
          end.freeze
        end

        def normalize_format(explicit, url)
          return explicit.to_s.strip.downcase.freeze unless explicit.nil? || explicit.to_s.strip.empty?

          url_str = url.to_s.downcase
          if url_str.include?('hooks.slack.com')
            'slack'
          elsif url_str.include?('discord.com/api/webhooks') || url_str.include?('discordapp.com/api/webhooks')
            'discord'
          else
            'generic'
          end.freeze
        end

        def normalize_string(val)
          return nil if val.nil?

          s = val.to_s.strip
          s.empty? ? nil : s.freeze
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

        def freeze_headers(headers)
          return {}.freeze unless headers.is_a?(Hash)

          headers.each_with_object({}) do |(k, v), memo|
            key = k.to_s.strip
            next if key.empty?

            memo[key.freeze] = v.frozen? ? v : v.freeze
          end.freeze
        end

        def normalize_stage_list(list)
          return [].freeze if list.nil?

          Array(list).map { |s| s.to_s.strip.downcase.freeze }.reject(&:empty?).uniq.freeze
        end

        def sanitize_url(raw_url)
          raw_url.to_s.sub(/\?.*\z/, '?[FILTERED]')
        end

        def default_name
          case @type
          when 'webhook'
            "webhook:#{@format}"
          when 'sns'
            topic_tail = @topic_arn.to_s.split(':').last || 'topic'
            "sns:#{topic_tail}"
          when 'command'
            cmd_str = @command.is_a?(Array) ? @command.join(' ') : @command.to_s
            "command:#{cmd_str[0, 40]}"
          else
            'callback:on_rollback'
          end
        end

        def validate!
          unless TARGET_TYPES.include?(@type)
            raise ValidationError,
                  "Invalid rollback notification target type '#{@type}'. Must be one of: #{TARGET_TYPES.join(', ')}"
          end

          validate_target_requirements!
          return unless @timeout <= 0

          raise ValidationError, "Rollback notification timeout must be > 0 (got #{@timeout})"
        end

        def validate_target_requirements!
          case @type
          when 'webhook'
            if @url.nil? || !@url.start_with?('http://', 'https://')
              raise ValidationError, 'Webhook rollback notification requires an http:// or https:// url'
            end
            return if WEBHOOK_FORMATS.include?(@format)

            raise ValidationError,
                  "Invalid webhook format '#{@format}'. Must be one of: #{WEBHOOK_FORMATS.join(', ')}"
          when 'sns'
            raise ValidationError, 'SNS rollback notification requires topic_arn' if @topic_arn.nil?
          when 'callback'
            return if @callable.respond_to?(:call)

            raise ValidationError, 'Callback rollback notification requires a callable block or Proc'
          when 'command'
            raise ValidationError, 'Command rollback notification requires a command string or array' if @command.nil?
          end
        end
      end

      attr_reader :targets

      def initialize(targets: [])
        @targets = normalize_targets(targets).freeze
        freeze
      end

      def empty?
        @targets.empty?
      end

      def any?
        !@targets.empty?
      end

      def enabled?
        any?
      end

      def targets_for_stage(stage)
        @targets.select { |t| t.applies_to_stage?(stage) }
      end

      def merge(other)
        return self if other.nil?

        self.class.new(targets: @targets + other.targets)
      end

      def to_h
        {
          'enabled' => enabled?,
          'targets' => @targets.map(&:to_h)
        }
      end

      private

      def normalize_targets(items)
        Array(items).compact.map do |item|
          if item.is_a?(Target)
            item
          elsif item.is_a?(Hash)
            Target.new(**item.transform_keys(&:to_sym))
          elsif item.respond_to?(:call)
            Target.new(type: :callback, callable: item)
          else
            raise ValidationError, "Invalid rollback notification target: #{item.inspect}"
          end
        end
      end
    end
  end
end
