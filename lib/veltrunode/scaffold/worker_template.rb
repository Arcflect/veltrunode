# frozen_string_literal: true

require_relative 'base_template'

module Veltrunode
  module Scaffold
    # SQS / EventBridge 非同期ワーカー向けプロジェクトテンプレート。
    class WorkerTemplate < BaseTemplate
      def template_name
        'worker'
      end

      def description
        'Asynchronous worker (SQS partial batch failure + EventBridge Scheduler) with RSpec suite'
      end

      private

      def template_files
        {
          'Veltrunodefile' => veltrunodefile_content,
          'lib/job_processor.rb' => job_processor_content,
          'functions/queue_worker.rb' => queue_worker_content,
          'functions/scheduled_job.rb' => scheduled_job_content,
          'events/sqs_receive.json' => sqs_event_json,
          'events/scheduler_trigger.json' => scheduler_event_json,
          'spec/functions/queue_worker_spec.rb' => queue_worker_spec_content,
          'spec/functions/scheduled_job_spec.rb' => scheduled_job_spec_content,
          'spec/scaffold_smoke_spec.rb' => smoke_spec_content
        }
      end

      def template_next_steps
        [
          'veltrunode invoke local queue_worker --event events/sqs_receive.json',
          'veltrunode invoke local scheduled_job --event events/scheduler_trigger.json'
        ]
      end

      def env_example_content
        <<~ENVFILE
          STAGE=dev
          LOG_LEVEL=info
          QUEUE_NAME=#{@app_name}-tasks
        ENVFILE
      end

      def veltrunodefile_content
        <<~RUBY
          # frozen_string_literal: true

          Veltrunode.application '#{@app_name}' do
            aws region: '#{@region}'
            stage :dev
            runtime ruby: '#{@ruby_version}', architecture: :#{@architecture}

            defaults do
              logs retention_days: 14
            end

            function :queue_worker do
              handler 'functions/queue_worker.process_queue'
              memory 512
              timeout 60
              env QUEUE_NAME: '#{@app_name}-tasks', LOG_LEVEL: 'info'
              event_source sqs: 'arn:aws:sqs:#{@region}:123456789012:#{@app_name}-tasks',
                           batch_size: 10,
                           report_batch_item_failures: true
              alarms errors: 1
            end

            function :scheduled_job do
              handler 'functions/scheduled_job.run_schedule'
              memory 256
              timeout 120
              env LOG_LEVEL: 'info'
            end

            schedule :nightly_maintenance do
              target :scheduled_job
              cron '0 3 * * ? *'
            end
          end
        RUBY
      end

      def job_processor_content
        <<~RUBY
          # frozen_string_literal: true

          require 'json'

          module WorkerSupport
            class InvalidPayloadError < StandardError; end

            class JobProcessor
              def process_message(raw_body)
                payload = raw_body.is_a?(Hash) ? raw_body : JSON.parse(raw_body.to_s)
                job_type = payload['type'].to_s.strip
                raise InvalidPayloadError, 'Missing required field "type"' if job_type.empty?

                {
                  'status' => 'processed',
                  'type' => job_type,
                  'job_id' => payload['job_id'] || 'unknown'
                }
              rescue JSON::ParserError => e
                raise InvalidPayloadError, "Malformed JSON payload: \#{e.message}"
              end
            end
          end
        RUBY
      end

      def queue_worker_content
        <<~RUBY
          # frozen_string_literal: true

          require_relative '../lib/job_processor'

          module QueueWorker
            module_function

            # SQS ReportBatchItemFailures 形式に準拠し、失敗した messageId のみ再処理対象として返却する
            def call(event:, context: nil, processor: WorkerSupport::JobProcessor.new) # rubocop:disable Lint/UnusedMethodArgument
              failures = []

              Array(event['Records']).each do |record|
                processor.process_message(record['body'])
              rescue WorkerSupport::InvalidPayloadError, StandardError
                failures << { 'itemIdentifier' => record['messageId'].to_s }
              end

              { 'batchItemFailures' => failures }
            end
          end

          def process_queue(event:, context:)
            QueueWorker.call(event: event, context: context)
          end
        RUBY
      end

      def scheduled_job_content
        <<~RUBY
          # frozen_string_literal: true

          module ScheduledJob
            module_function

            def call(event:, context: nil) # rubocop:disable Lint/UnusedMethodArgument
              {
                'status' => 'completed',
                'source' => event['source'] || 'aws.scheduler',
                'detail_type' => event['detail-type'] || 'Scheduled Event',
                'detail' => event['detail'] || {}
              }
            end
          end

          def run_schedule(event:, context:)
            ScheduledJob.call(event: event, context: context)
          end
        RUBY
      end

      def sqs_event_json
        pretty_json(
          'Records' => [
            {
              'messageId' => 'msg-0001',
              'body' => JSON.generate('job_id' => 'job-101', 'type' => 'send_email'),
              'eventSource' => 'aws:sqs',
              'eventSourceARN' => "arn:aws:sqs:#{@region}:123456789012:#{@app_name}-tasks",
              'awsRegion' => @region
            }
          ]
        )
      end

      def scheduler_event_json
        pretty_json(
          'version' => '0',
          'id' => 'evt-nightly-001',
          'detail-type' => 'Scheduled Event',
          'source' => 'aws.scheduler',
          'account' => '123456789012',
          'time' => '2026-12-30T03:00:00Z',
          'region' => @region,
          'resources' => ["arn:aws:scheduler:#{@region}:123456789012:schedule/default/nightly_maintenance"],
          'detail' => { 'action' => 'cleanup', 'dry_run' => false }
        )
      end

      def queue_worker_spec_content
        <<~RUBY
          # frozen_string_literal: true

          require 'spec_helper'
          require_relative '../../functions/queue_worker'

          RSpec.describe QueueWorker do
            it 'processes valid SQS batch records with zero batchItemFailures' do
              event = JSON.parse(File.read(File.expand_path('../../events/sqs_receive.json', __dir__)))
              res = described_class.call(event: event, context: {})
              expect(res).to eq('batchItemFailures' => [])
            end

            it 'reports only failed messageIds in batchItemFailures for partial batch retry' do
              event = {
                'Records' => [
                  { 'messageId' => 'ok-1', 'body' => JSON.generate('job_id' => '1', 'type' => 'sync') },
                  { 'messageId' => 'bad-2', 'body' => '{invalid-json' },
                  { 'messageId' => 'bad-3', 'body' => JSON.generate('job_id' => '3') }
                ]
              }
              res = described_class.call(event: event, context: {})
              expect(res['batchItemFailures']).to eq([
                                                       { 'itemIdentifier' => 'bad-2' },
                                                       { 'itemIdentifier' => 'bad-3' }
                                                     ])
            end
          end
        RUBY
      end

      def scheduled_job_spec_content
        <<~RUBY
          # frozen_string_literal: true

          require 'spec_helper'
          require_relative '../../functions/scheduled_job'

          RSpec.describe ScheduledJob do
            it 'executes EventBridge Scheduler trigger payload cleanly' do
              event = JSON.parse(File.read(File.expand_path('../../events/scheduler_trigger.json', __dir__)))
              res = described_class.call(event: event, context: {})
              expect(res['status']).to eq('completed')
              expect(res['source']).to eq('aws.scheduler')
              expect(res['detail']).to eq('action' => 'cleanup', 'dry_run' => false)
            end
          end
        RUBY
      end

      def smoke_spec_content
        <<~RUBY
          # frozen_string_literal: true

          require 'spec_helper'

          RSpec.describe 'Worker scaffold smoke check' do
            let(:project_root) { File.expand_path('..', __dir__) }

            it 'includes Veltrunodefile, Gemfile, SQS/EventBridge handlers, and sample events' do
              %w[
                Veltrunodefile
                Gemfile
                lib/job_processor.rb
                functions/queue_worker.rb
                functions/scheduled_job.rb
                events/sqs_receive.json
                events/scheduler_trigger.json
              ].each do |rel|
                expect(File.file?(File.join(project_root, rel))).to be(true), "Expected \#{rel} to exist"
              end

              vf_content = File.read(File.join(project_root, 'Veltrunodefile'))
              expect(vf_content).to include("Veltrunode.application '#{@app_name}'")
              expect(vf_content).to include('event_source sqs:')
              expect(vf_content).to include('schedule :nightly_maintenance')
            end
          end
        RUBY
      end
    end
  end
end
