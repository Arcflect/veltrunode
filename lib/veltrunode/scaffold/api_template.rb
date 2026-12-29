# frozen_string_literal: true

require_relative 'base_template'

module Veltrunode
  module Scaffold
    # HTTP API (API Gateway HTTP API v2) 向けプロジェクトテンプレート。
    class ApiTemplate < BaseTemplate
      def template_name
        'api'
      end

      def description
        'HTTP API (API Gateway v2) with health check, CRUD items handler, CORS, and RSpec suite'
      end

      private

      def template_files
        {
          'Veltrunodefile' => veltrunodefile_content,
          'lib/response_builder.rb' => response_builder_content,
          'functions/health.rb' => health_handler_content,
          'functions/items_api.rb' => items_api_handler_content,
          'events/apigw_get_items.json' => list_items_event_json,
          'events/apigw_create_item.json' => create_item_event_json,
          'spec/functions/health_spec.rb' => health_spec_content,
          'spec/functions/items_api_spec.rb' => items_api_spec_content,
          'spec/scaffold_smoke_spec.rb' => smoke_spec_content
        }
      end

      def template_next_steps
        [
          'veltrunode dev  # Start local HTTP server on http://127.0.0.1:3000',
          'veltrunode invoke local items_api --event events/apigw_get_items.json'
        ]
      end

      def env_example_content
        <<~ENVFILE
          STAGE=dev
          LOG_LEVEL=info
          APP_SERVICE_NAME=#{@app_name}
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

            http_api do
              cors allow_origins: ['*'],
                   allow_methods: %w[GET POST PUT DELETE OPTIONS],
                   allow_headers: %w[Content-Type Authorization]

              get '/health', to: :health
              get '/items', to: :items_api
              post '/items', to: :items_api
              get '/items/{id}', to: :items_api
            end

            function :health do
              handler 'functions/health.health_check'
              memory 256
              timeout 10
              env APP_SERVICE_NAME: '#{@app_name}'
            end

            function :items_api do
              handler 'functions/items_api.items_handler'
              memory 512
              timeout 30
              env APP_SERVICE_NAME: '#{@app_name}', LOG_LEVEL: 'info'
            end
          end
        RUBY
      end

      def response_builder_content
        <<~RUBY
          # frozen_string_literal: true

          require 'json'

          module ApiSupport
            module ResponseBuilder
              module_function

              def json(status_code, payload, headers: {})
                {
                  'statusCode' => status_code,
                  'headers' => { 'content-type' => 'application/json' }.merge(headers),
                  'body' => JSON.generate(payload)
                }
              end

              def ok(payload)
                json(200, payload)
              end

              def created(payload)
                json(201, payload)
              end

              def bad_request(message)
                json(400, { 'error' => 'BadRequest', 'message' => message })
              end

              def not_found(message)
                json(404, { 'error' => 'NotFound', 'message' => message })
              end
            end
          end
        RUBY
      end

      def health_handler_content
        <<~RUBY
          # frozen_string_literal: true

          require_relative '../lib/response_builder'

          module HealthHandler
            module_function

            def call(event: {}, context: nil) # rubocop:disable Lint/UnusedMethodArgument
              ApiSupport::ResponseBuilder.ok(
                'status' => 'ok',
                'service' => ENV.fetch('APP_SERVICE_NAME', '#{@app_name}'),
                'stage' => ENV.fetch('STAGE', 'dev')
              )
            end
          end

          def health_check(event:, context:)
            HealthHandler.call(event: event, context: context)
          end
        RUBY
      end

      def items_api_handler_content
        <<~RUBY
          # frozen_string_literal: true

          require 'json'
          require_relative '../lib/response_builder'

          module ItemsApi
            DEFAULT_ITEMS = [
              { 'id' => 'item-1', 'name' => 'Starter Widget', 'price' => 1200 },
              { 'id' => 'item-2', 'name' => 'Cloud Adapter', 'price' => 2400 }
            ].freeze

            module_function

            def call(event:, context: nil) # rubocop:disable Lint/UnusedMethodArgument
              method = (event.dig('requestContext', 'http', 'method') || 'GET').to_s.upcase
              path = (event['rawPath'] || '/items').to_s
              item_id = event.dig('pathParameters', 'id')

              if method == 'GET' && item_id
                found = DEFAULT_ITEMS.find { |item| item['id'] == item_id.to_s }
                return ApiSupport::ResponseBuilder.not_found("Item '\#{item_id}' not found") unless found

                return ApiSupport::ResponseBuilder.ok('item' => found)
              end

              if method == 'GET' && path == '/items'
                return ApiSupport::ResponseBuilder.ok('items' => DEFAULT_ITEMS, 'count' => DEFAULT_ITEMS.size)
              end

              if method == 'POST' && path == '/items'
                return handle_create(event['body'])
              end

              ApiSupport::ResponseBuilder.not_found("No route matched for \#{method} \#{path}")
            end

            def handle_create(raw_body)
              payload = raw_body.is_a?(String) && !raw_body.strip.empty? ? JSON.parse(raw_body) : {}
              name = payload['name'].to_s.strip
              return ApiSupport::ResponseBuilder.bad_request('Field "name" is required') if name.empty?

              item = { 'id' => 'item-created', 'name' => name, 'price' => payload['price'].to_i }
              ApiSupport::ResponseBuilder.created('item' => item)
            rescue JSON::ParserError => e
              ApiSupport::ResponseBuilder.bad_request("Invalid JSON body: \#{e.message}")
            end
          end

          def items_handler(event:, context:)
            ItemsApi.call(event: event, context: context)
          end
        RUBY
      end

      def list_items_event_json
        pretty_json(
          'version' => '2.0',
          'routeKey' => 'GET /items',
          'rawPath' => '/items',
          'rawQueryString' => '',
          'headers' => { 'accept' => 'application/json' },
          'requestContext' => {
            'http' => { 'method' => 'GET', 'path' => '/items', 'protocol' => 'HTTP/1.1' },
            'stage' => '$default'
          },
          'isBase64Encoded' => false
        )
      end

      def create_item_event_json
        pretty_json(
          'version' => '2.0',
          'routeKey' => 'POST /items',
          'rawPath' => '/items',
          'rawQueryString' => '',
          'headers' => { 'content-type' => 'application/json' },
          'requestContext' => {
            'http' => { 'method' => 'POST', 'path' => '/items', 'protocol' => 'HTTP/1.1' },
            'stage' => '$default'
          },
          'body' => JSON.generate('name' => 'Veltrunode Mug', 'price' => 1800),
          'isBase64Encoded' => false
        )
      end

      def health_spec_content
        <<~RUBY
          # frozen_string_literal: true

          require 'spec_helper'
          require_relative '../../functions/health'

          RSpec.describe HealthHandler do
            it 'returns HTTP 200 with ok status payload' do
              res = health_check(event: {}, context: {})
              expect(res['statusCode']).to eq(200)
              body = JSON.parse(res['body'])
              expect(body['status']).to eq('ok')
              expect(body['service']).to eq('#{@app_name}')
            end
          end
        RUBY
      end

      def items_api_spec_content
        <<~RUBY
          # frozen_string_literal: true

          require 'spec_helper'
          require_relative '../../functions/items_api'

          RSpec.describe ItemsApi do
            it 'lists items on GET /items' do
              event = JSON.parse(File.read(File.expand_path('../../events/apigw_get_items.json', __dir__)))
              res = described_class.call(event: event, context: {})
              expect(res['statusCode']).to eq(200)
              body = JSON.parse(res['body'])
              expect(body['count']).to eq(2)
            end

            it 'creates an item on POST /items and rejects missing name' do
              event = JSON.parse(File.read(File.expand_path('../../events/apigw_create_item.json', __dir__)))
              res = described_class.call(event: event, context: {})
              expect(res['statusCode']).to eq(201)
              expect(JSON.parse(res['body']).dig('item', 'name')).to eq('Veltrunode Mug')

              invalid = event.merge('body' => JSON.generate('price' => 500))
              bad_res = described_class.call(event: invalid, context: {})
              expect(bad_res['statusCode']).to eq(400)
            end

            it 'returns 404 when item id does not exist' do
              event = {
                'rawPath' => '/items/missing',
                'pathParameters' => { 'id' => 'missing' },
                'requestContext' => { 'http' => { 'method' => 'GET', 'path' => '/items/missing' } }
              }
              res = described_class.call(event: event, context: {})
              expect(res['statusCode']).to eq(404)
            end
          end
        RUBY
      end

      def smoke_spec_content
        <<~RUBY
          # frozen_string_literal: true

          require 'spec_helper'

          RSpec.describe 'API scaffold smoke check' do
            let(:project_root) { File.expand_path('..', __dir__) }

            it 'includes Veltrunodefile, Gemfile, sample events, and handlers' do
              %w[
                Veltrunodefile
                Gemfile
                lib/response_builder.rb
                functions/health.rb
                functions/items_api.rb
                events/apigw_get_items.json
                events/apigw_create_item.json
              ].each do |rel|
                expect(File.file?(File.join(project_root, rel))).to be(true), "Expected \#{rel} to exist"
              end

              vf_content = File.read(File.join(project_root, 'Veltrunodefile'))
              expect(vf_content).to include("Veltrunode.application '#{@app_name}'")
              expect(vf_content).to include('http_api')
            end
          end
        RUBY
      end
    end
  end
end
