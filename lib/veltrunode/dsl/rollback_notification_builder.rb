# frozen_string_literal: true

require_relative 'base_builder'
require_relative '../model/rollback_notification'

module Veltrunode
  module DSL
    # Application レベルの on_rollback ブロック用 DSL ビルダー
    class RollbackNotificationBuilder < BaseBuilder
      def initialize(**initial_opts)
        super()
        @targets = []
        ingest_initial_options(initial_opts)
      end

      def webhook(url, format: nil, headers: {}, timeout: nil, name: nil, stages: nil, only: nil, except: nil)
        @targets << Model::RollbackNotification::Target.new(
          type: :webhook,
          name: name,
          url: url,
          format: format,
          headers: headers,
          timeout: timeout,
          stages: stages,
          only: only,
          except: except
        )
      end

      def slack(url, headers: {}, timeout: nil, name: nil, stages: nil, only: nil, except: nil)
        webhook(url, format: :slack, headers: headers, timeout: timeout, name: name,
                     stages: stages, only: only, except: except)
      end

      def discord(url, headers: {}, timeout: nil, name: nil, stages: nil, only: nil, except: nil)
        webhook(url, format: :discord, headers: headers, timeout: timeout, name: name,
                     stages: stages, only: only, except: except)
      end

      def sns(topic_arn, subject: nil, timeout: nil, name: nil, stages: nil, only: nil, except: nil)
        @targets << Model::RollbackNotification::Target.new(
          type: :sns,
          name: name,
          topic_arn: topic_arn,
          subject: subject,
          timeout: timeout,
          stages: stages,
          only: only,
          except: except
        )
      end

      def command(cmd, timeout: nil, name: nil, stages: nil, only: nil, except: nil)
        @targets << Model::RollbackNotification::Target.new(
          type: :command,
          name: name,
          command: cmd,
          timeout: timeout,
          stages: stages,
          only: only,
          except: except
        )
      end
      alias shell command

      def notify(name = nil, stages: nil, only: nil, except: nil, &block)
        raise ValidationError, 'notify callback in on_rollback requires a block' unless block_given?

        @targets << Model::RollbackNotification::Target.new(
          type: :callback,
          name: name,
          callable: block,
          stages: stages,
          only: only,
          except: except
        )
      end
      alias callback notify
      alias handler notify

      def build
        Model::RollbackNotification.new(targets: @targets)
      end

      private

      def ingest_initial_options(raw_opts)
        opts = raw_opts.transform_keys(&:to_sym)
        if opts[:webhook]
          webhook_val = opts[:webhook]
          if webhook_val.is_a?(Hash)
            wh_opts = webhook_val.transform_keys(&:to_sym)
            webhook(wh_opts.delete(:url), **wh_opts)
          else
            webhook(
              webhook_val,
              format: opts[:format],
              headers: opts[:headers] || {},
              timeout: opts[:timeout],
              name: opts[:name],
              stages: opts[:stages] || opts[:only],
              except: opts[:except]
            )
          end
        end

        if opts[:slack]
          slack(opts[:slack], headers: opts[:headers] || {}, timeout: opts[:timeout], name: opts[:name],
                              stages: opts[:stages] || opts[:only], except: opts[:except])
        end

        if opts[:discord]
          discord(opts[:discord], headers: opts[:headers] || {}, timeout: opts[:timeout], name: opts[:name],
                                  stages: opts[:stages] || opts[:only], except: opts[:except])
        end

        if opts[:sns] || opts[:topic_arn]
          sns_val = opts[:sns] || opts[:topic_arn]
          if sns_val.is_a?(Hash)
            sns_opts = sns_val.transform_keys(&:to_sym)
            sns(sns_opts.delete(:topic_arn) || sns_opts.delete(:topic), **sns_opts)
          else
            sns(
              sns_val,
              subject: opts[:subject],
              timeout: opts[:timeout],
              name: opts[:name],
              stages: opts[:stages] || opts[:only],
              except: opts[:except]
            )
          end
        end

        return unless opts[:command]

        command(
          opts[:command],
          timeout: opts[:timeout],
          name: opts[:name],
          stages: opts[:stages] || opts[:only],
          except: opts[:except]
        )
      end
    end
  end
end
