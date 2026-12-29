# frozen_string_literal: true

require_relative 'base_template'

module Veltrunode
  module Scaffold
    # EFS 大容量データ / 機械学習推論ワークロード向けプロジェクトテンプレート。
    class EfsHeavyTemplate < BaseTemplate
      def template_name
        'efs-heavy'
      end

      def description
        'EFS-backed ML inference & large dataset processing with atomic EFS storage, high memory, and RSpec suite'
      end

      private

      def template_files
        {
          'Veltrunodefile' => veltrunodefile_content,
          'lib/model_storage.rb' => model_storage_content,
          'functions/inference.rb' => inference_handler_content,
          'functions/dataset_loader.rb' => dataset_loader_handler_content,
          'events/inference_request.json' => inference_event_json,
          'events/dataset_sync.json' => dataset_sync_event_json,
          'spec/functions/inference_spec.rb' => inference_spec_content,
          'spec/functions/dataset_loader_spec.rb' => dataset_loader_spec_content,
          'spec/scaffold_smoke_spec.rb' => smoke_spec_content
        }
      end

      def template_next_steps
        [
          'veltrunode local efs start  # Optional: start local Docker NFS server for EFS testing',
          'veltrunode invoke local dataset_loader --event events/dataset_sync.json',
          'veltrunode invoke local inference --event events/inference_request.json'
        ]
      end

      def env_example_content
        <<~ENVFILE
          STAGE=dev
          LOG_LEVEL=info
          MODEL_DIR=.veltrunode/efs/model_store
          BATCH_SIZE=32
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

            efs_mount :model_store do
              existing_access_point arn: 'arn:aws:elasticfilesystem:#{@region}:123456789012:access-point/fsap-0123456789abcdef0'
              local_path '/mnt/models'
              expect_posix uid: 1000, gid: 1000
              lifecycle_policies transition_to_ia: 'AFTER_30_DAYS'
              alarms true
            end

            function :inference do
              handler 'functions/inference.predict'
              memory 3008
              timeout 120
              ephemeral_storage 2048
              vpc_reference(
                subnet_ids: %w[subnet-0123456789abcdef0 subnet-0123456789abcdef1],
                security_group_ids: ['sg-0123456789abcdef0']
              )
              mount :model_store
              env MODEL_DIR: '/mnt/models', BATCH_SIZE: '32'
            end

            function :dataset_loader do
              handler 'functions/dataset_loader.sync_dataset'
              memory 1024
              timeout 300
              ephemeral_storage 2048
              vpc_reference(
                subnet_ids: %w[subnet-0123456789abcdef0 subnet-0123456789abcdef1],
                security_group_ids: ['sg-0123456789abcdef0']
              )
              mount :model_store
              env MODEL_DIR: '/mnt/models'
            end
          end
        RUBY
      end

      def model_storage_content
        <<~RUBY
          # frozen_string_literal: true

          require 'digest'
          require 'fileutils'
          require 'json'

          module EfsSupport
            # EFS マウント領域（本番 /mnt/models、ローカル開発時は VELTRUNODE_EFS_LOCAL_DIR / MODEL_DIR）へ
            # アトミック書き込みとチェックサム検証付きでモデル・データセットを保存・読み込みするヘルパー。
            class ModelStorage
              class ModelNotFoundError < StandardError; end

              attr_reader :base_dir

              def initialize(base_dir: nil)
                @base_dir = base_dir ||
                            ENV.fetch('VELTRUNODE_EFS_LOCAL_DIR', nil) ||
                            ENV.fetch('MODEL_DIR', '/mnt/models')
              end

              def model_path(model_name)
                safe_name = model_name.to_s.gsub(/[^a-zA-Z0-9._-]/, '_')
                File.join(@base_dir, "\#{safe_name}.json")
              end

              # EFS 上での部分書き込み破損を防ぐため、一時ファイルへ書き込み後に atomic rename する
              def write_model(model_name, model_data)
                FileUtils.mkdir_p(@base_dir)
                target = model_path(model_name)
                tmp = "\#{target}.tmp.\#{Process.pid}.\#{Time.now.to_i}"
                serialized = JSON.pretty_generate(model_data)

                File.write(tmp, serialized)
                File.rename(tmp, target)

                {
                  'path' => target,
                  'bytes' => serialized.bytesize,
                  'sha256' => Digest::SHA256.hexdigest(serialized)
                }
              ensure
                FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
              end

              def read_model(model_name)
                target = model_path(model_name)
                raise ModelNotFoundError, "Model '\#{model_name}' not found at \#{target}" unless File.file?(target)

                JSON.parse(File.read(target))
              end
            end
          end
        RUBY
      end

      def inference_handler_content
        <<~RUBY
          # frozen_string_literal: true

          require_relative '../lib/model_storage'

          module InferenceHandler
            module_function

            def call(event:, context: nil, storage: EfsSupport::ModelStorage.new) # rubocop:disable Lint/UnusedMethodArgument
              model_name = (event['model'] || 'default-linear').to_s
              features = Array(event['features']).map(&:to_f)
              model = storage.read_model(model_name)

              weights = Array(model['weights']).map(&:to_f)
              bias = model['bias'].to_f
              score = weights.zip(features).sum { |w, x| w * x.to_f } + bias

              {
                'status' => 'ok',
                'model' => model_name,
                'score' => score.round(6),
                'batch_size' => ENV.fetch('BATCH_SIZE', '32').to_i
              }
            rescue EfsSupport::ModelStorage::ModelNotFoundError => e
              { 'status' => 'not_found', 'error' => e.message }
            end
          end

          def predict(event:, context:)
            InferenceHandler.call(event: event, context: context)
          end
        RUBY
      end

      def dataset_loader_handler_content
        <<~RUBY
          # frozen_string_literal: true

          require_relative '../lib/model_storage'

          module DatasetLoaderHandler
            module_function

            def call(event:, context: nil, storage: EfsSupport::ModelStorage.new) # rubocop:disable Lint/UnusedMethodArgument
              model_name = (event['model'] || 'default-linear').to_s
              model_data = {
                'version' => event['version'] || '1.0.0',
                'weights' => Array(event['weights'] || [0.5, 1.2, -0.3]).map(&:to_f),
                'bias' => (event['bias'] || 0.1).to_f
              }
              meta = storage.write_model(model_name, model_data)

              {
                'status' => 'synced',
                'model' => model_name,
                'version' => model_data['version'],
                'bytes' => meta['bytes'],
                'sha256' => meta['sha256']
              }
            end
          end

          def sync_dataset(event:, context:)
            DatasetLoaderHandler.call(event: event, context: context)
          end
        RUBY
      end

      def inference_event_json
        pretty_json(
          'model' => 'fraud-detector-v1',
          'features' => [2.0, 0.5, 1.0]
        )
      end

      def dataset_sync_event_json
        pretty_json(
          'model' => 'fraud-detector-v1',
          'version' => '1.0.0',
          'weights' => [0.5, 1.2, -0.3],
          'bias' => 0.1
        )
      end

      def inference_spec_content
        <<~RUBY
          # frozen_string_literal: true

          require 'spec_helper'
          require 'tmpdir'
          require_relative '../../functions/dataset_loader'
          require_relative '../../functions/inference'

          RSpec.describe InferenceHandler do
            it 'loads an EFS-persisted model and computes deterministic inference score' do
              Dir.mktmpdir do |efs_dir|
                storage = EfsSupport::ModelStorage.new(base_dir: efs_dir)
                sync_event = JSON.parse(File.read(File.expand_path('../../events/dataset_sync.json', __dir__)))
                DatasetLoaderHandler.call(event: sync_event, storage: storage)

                req_event = JSON.parse(File.read(File.expand_path('../../events/inference_request.json', __dir__)))
                res = described_class.call(event: req_event, storage: storage)

                expect(res['status']).to eq('ok')
                expect(res['model']).to eq('fraud-detector-v1')
                # 0.5*2.0 + 1.2*0.5 + (-0.3)*1.0 + 0.1 = 1.4
                expect(res['score']).to eq(1.4)
              end
            end

            it 'returns not_found when the requested model does not exist on EFS' do
              Dir.mktmpdir do |efs_dir|
                storage = EfsSupport::ModelStorage.new(base_dir: efs_dir)
                res = described_class.call(event: { 'model' => 'missing-model', 'features' => [1.0] }, storage: storage)
                expect(res['status']).to eq('not_found')
                expect(res['error']).to include('missing-model')
              end
            end
          end
        RUBY
      end

      def dataset_loader_spec_content
        <<~RUBY
          # frozen_string_literal: true

          require 'spec_helper'
          require 'tmpdir'
          require_relative '../../functions/dataset_loader'

          RSpec.describe DatasetLoaderHandler do
            it 'atomically writes model artifact JSON with SHA256 digest to EFS storage' do
              Dir.mktmpdir do |efs_dir|
                storage = EfsSupport::ModelStorage.new(base_dir: efs_dir)
                event = JSON.parse(File.read(File.expand_path('../../events/dataset_sync.json', __dir__)))
                res = described_class.call(event: event, storage: storage)

                expect(res['status']).to eq('synced')
                expect(res['bytes']).to be > 0
                expect(res['sha256']).to match(/\\A[0-9a-f]{64}\\z/)
                expect(File.file?(storage.model_path('fraud-detector-v1'))).to be(true)
              end
            end
          end
        RUBY
      end

      def smoke_spec_content
        <<~RUBY
          # frozen_string_literal: true

          require 'spec_helper'

          RSpec.describe 'EFS-heavy scaffold smoke check' do
            let(:project_root) { File.expand_path('..', __dir__) }

            it 'includes Veltrunodefile, Gemfile, EFS storage helper, handlers, and sample events' do
              %w[
                Veltrunodefile
                Gemfile
                lib/model_storage.rb
                functions/inference.rb
                functions/dataset_loader.rb
                events/inference_request.json
                events/dataset_sync.json
              ].each do |rel|
                expect(File.file?(File.join(project_root, rel))).to be(true), "Expected \#{rel} to exist"
              end

              vf_content = File.read(File.join(project_root, 'Veltrunodefile'))
              expect(vf_content).to include("Veltrunode.application '#{@app_name}'")
              expect(vf_content).to include('efs_mount :model_store')
              expect(vf_content).to include('memory 3008')
            end
          end
        RUBY
      end
    end
  end
end
