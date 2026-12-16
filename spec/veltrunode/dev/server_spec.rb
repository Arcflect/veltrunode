# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'net/http'
require 'stringio'
require 'tmpdir'
require 'veltrunode'

RSpec.describe Veltrunode::Dev::Server do
  let(:tmp_dir) { Dir.mktmpdir('veltrunode_dev_server_') }

  after do
    FileUtils.rm_rf(tmp_dir)
  end

  def write_file(rel_path, content)
    abs = File.join(tmp_dir, rel_path)
    FileUtils.mkdir_p(File.dirname(abs))
    File.write(abs, content)
    abs
  end

  def build_sample_app
    Veltrunode::DSL.application('dev-demo') do
      aws region: 'ap-northeast-1', account: '123456789012'
      stage :dev

      efs_mount :shared_data do
        existing_access_point arn: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-12345'
        local_path '/mnt/shared'
      end

      function :users, env: {
        APP_GREETING: 'hello',
        DB_PASS: secret('/app/db/password')
      } do
        handler 'functions/users.handler'
        runtime 'ruby3.3'
        mount :shared_data
      end

      http_api :main do
        get '/users/{id}', to: :users
        post '/users', to: :users
      end
    end
  end

  describe 'default configuration, routing, EFS local directory, and .env auto-loading' do
    it 'defaults to 127.0.0.1:3000 and auto-loads .env files and EFS local directories' do
      write_file('.env', <<~ENV)
        # Comment line
        DB_PASS=local_secret_from_dotenv
        FEATURE_FLAG="enabled"
        export CUSTOM_TOKEN='tok-123'
      ENV
      write_file('.env.dev', "STAGE_SPECIFIC=dev_override\n")
      write_file('.veltrunode/efs/shared_data/note.txt', 'hello-from-local-efs')

      write_file('functions/users.rb', <<~RUBY)
        require 'json'

        def handler(event:, context:)
          efs_dir = ENV.fetch('VELTRUNODE_EFS_LOCAL_DIR')
          efs_content = File.read(File.join(efs_dir, 'note.txt'))
          mounts = JSON.parse(ENV.fetch('VELTRUNODE_EFS_MOUNTS_JSON'))
          {
            statusCode: 200,
            headers: { 'Content-Type' => 'application/json' },
            body: JSON.generate(
              id: event.dig('pathParameters', 'id'),
              role: event.dig('queryStringParameters', 'role'),
              greeting: ENV['APP_GREETING'],
              db_pass: ENV['DB_PASS'],
              feature_flag: ENV['FEATURE_FLAG'],
              custom_token: ENV['CUSTOM_TOKEN'],
              stage_specific: ENV['STAGE_SPECIFIC'],
              efs_content: efs_content,
              efs_mounts: mounts,
              efs_named_dir: ENV['VELTRUNODE_EFS_DIR_SHARED_DATA']
            )
          }
        end
      RUBY

      output = StringIO.new
      server = described_class.new(
        application: build_sample_app,
        source_dir: tmp_dir,
        output: output
      )

      expect(server.host).to eq('127.0.0.1')
      expect(server.port).to eq(3000)
      expect(server.efs_mappings.first.name).to eq('shared_data')
      expect(server.efs_mappings.first.lambda_path).to eq('/mnt/shared')
      expect(File.directory?(server.efs_mappings.first.local_dir)).to be true

      res = server.handle_http_request(
        method: 'GET',
        path: '/users/42',
        query: 'role=admin'
      )

      expect(res[:status]).to eq(200)
      expect(res[:headers]['X-Veltrunode-Function']).to eq('users')
      body = JSON.parse(res[:body])
      expect(body['id']).to eq('42')
      expect(body['role']).to eq('admin')
      expect(body['greeting']).to eq('hello')
      expect(body['db_pass']).to eq('local_secret_from_dotenv')
      expect(body['feature_flag']).to eq('enabled')
      expect(body['custom_token']).to eq('tok-123')
      expect(body['stage_specific']).to eq('dev_override')
      expect(body['efs_content']).to eq('hello-from-local-efs')
      expect(body['efs_mounts']['/mnt/shared']).to eq(File.join(tmp_dir, '.veltrunode', 'efs', 'shared_data'))
      expect(body['efs_named_dir']).to eq(File.join(tmp_dir, '.veltrunode', 'efs', 'shared_data'))
    end

    it 'serves GET /__veltrunode/status and returns 404 JSON on unknown routes' do
      write_file('functions/users.rb', "def handler(event:, context:); { ok: true }; end\n")
      server = described_class.new(application: build_sample_app, source_dir: tmp_dir, output: StringIO.new)

      status_res = server.handle_http_request(method: 'GET', path: '/__veltrunode/status')
      expect(status_res[:status]).to eq(200)
      status_data = JSON.parse(status_res[:body])
      expect(status_data['status']).to eq('running')
      expect(status_data['application']).to eq('dev-demo')
      expect(status_data['routes'].map { |r| "#{r['method']} #{r['path']}" }).to include('GET /users/{id}')

      not_found = server.handle_http_request(method: 'GET', path: '/does-not-exist')
      expect(not_found[:status]).to eq(404)
      expect(JSON.parse(not_found[:body])['error']).to eq('Not Found')
    end
  end

  describe 'fast hot reload on source code, helper module, .env, and Veltrunodefile changes' do
    it 'immediately reloads updated handler code, required helpers, and .env values without restarting' do
      write_file('.env', "MESSAGE=initial-env\n")
      write_file('functions/formatter.rb', <<~RUBY)
        module DevSpecFormatter
          def self.format(val)
            "v1:\#{val}"
          end
        end
      RUBY
      write_file('functions/users.rb', <<~RUBY)
        require_relative 'formatter'
        def handler(event:, context:)
          { version: 'v1', formatted: DevSpecFormatter.format(ENV['MESSAGE']) }
        end
      RUBY

      output = StringIO.new
      server = described_class.new(application: build_sample_app, source_dir: tmp_dir, output: output)

      first = JSON.parse(server.handle_http_request(method: 'GET', path: '/users/1')[:body])
      expect(first).to eq('version' => 'v1', 'formatted' => 'v1:initial-env')
      expect(server.reload_count).to eq(0)

      # Modify handler, required helper, and .env
      sleep 0.02
      write_file('.env', "MESSAGE=updated-env-value\n")
      write_file('functions/formatter.rb', <<~RUBY)
        module DevSpecFormatter
          def self.format(val)
            "v2:\#{val}"
          end
        end
      RUBY
      write_file('functions/users.rb', <<~RUBY)
        require_relative 'formatter'
        def handler(event:, context:)
          { version: 'v2-reloaded', formatted: DevSpecFormatter.format(ENV['MESSAGE']) }
        end
      RUBY

      second_res = server.handle_http_request(method: 'GET', path: '/users/1')
      second = JSON.parse(second_res[:body])
      expect(second).to eq('version' => 'v2-reloaded', 'formatted' => 'v2:updated-env-value')
      expect(server.reload_count).to eq(1)
      expect(second_res[:headers]['X-Veltrunode-Reload-Count']).to eq('1')
      expect(output.string).to include('[RELOAD #1]')
    end

    it 'reloads routes automatically when Veltrunodefile is edited' do
      write_file('functions/hello.rb', "def handler(event:, context:); { route: event['rawPath'] }; end\n")
      vf = write_file('Veltrunodefile', <<~RUBY)
        Veltrunode.application('live-routes') do
          aws region: 'ap-northeast-1'
          function :hello do
            handler 'functions/hello.handler'
            runtime 'ruby3.3'
          end
          http_api :api do
            get '/v1/ping', to: :hello
          end
        end
      RUBY

      app = Veltrunode::SettingsLoader.load(file_path: vf)
      server = described_class.new(application: app, source_dir: tmp_dir, file_path: vf, output: StringIO.new)

      expect(server.handle_http_request(method: 'GET', path: '/v1/ping')[:status]).to eq(200)
      expect(server.handle_http_request(method: 'GET', path: '/v2/ping')[:status]).to eq(404)

      sleep 0.02
      write_file('Veltrunodefile', <<~RUBY)
        Veltrunode.application('live-routes') do
          aws region: 'ap-northeast-1'
          function :hello do
            handler 'functions/hello.handler'
            runtime 'ruby3.3'
          end
          http_api :api do
            get '/v2/ping', to: :hello
          end
        end
      RUBY

      res = server.handle_http_request(method: 'GET', path: '/v2/ping')
      expect(res[:status]).to eq(200)
      expect(JSON.parse(res[:body])['route']).to eq('/v2/ping')
    end
  end

  describe 'real TCPServer HTTP/1.1 end-to-end serving' do
    it 'accepts real Net::HTTP requests over TCP and hot-reloads on the live server' do
      write_file('functions/echo.rb', <<~RUBY)
        def handler(event:, context:)
          { statusCode: 200, body: { echo: event['body'], version: 1 } }
        end
      RUBY

      app = Veltrunode::DSL.application('live-tcp-app') do
        aws region: 'ap-northeast-1'
        function :echo do
          handler 'functions/echo.handler'
          runtime 'ruby3.3'
        end
      end

      server = described_class.new(
        application: app,
        source_dir: tmp_dir,
        host: '127.0.0.1',
        port: 0,
        watch_interval: 0.05,
        output: StringIO.new
      )

      begin
        server.start(blocking: false)
        uri = URI("http://127.0.0.1:#{server.bound_port}/")
        req = Net::HTTP::Post.new(uri)
        req.body = 'ping-payload'
        res = Net::HTTP.start(uri.host, uri.port) { |http| http.request(req) }

        expect(res.code).to eq('200')
        expect(JSON.parse(res.body)).to eq('echo' => 'ping-payload', 'version' => 1)

        sleep 0.02
        write_file('functions/echo.rb', <<~RUBY)
          def handler(event:, context:)
            { statusCode: 200, body: { echo: event['body'], version: 2 } }
          end
        RUBY

        res2 = Net::HTTP.start(uri.host, uri.port) { |http| http.request(req) }
        expect(res2.code).to eq('200')
        expect(JSON.parse(res2.body)).to eq('echo' => 'ping-payload', 'version' => 2)
      ensure
        server.stop
      end
    end
  end

  describe 'CLI integration (veltrunode dev)' do
    it 'starts Veltrunode::Dev::Server on port 3000 by default and forwards --port, --host, --efs-dir, --env-file' do
      write_file('functions/app.rb', "def handler(event:, context:); { ok: true }; end\n")
      vf = write_file('Veltrunodefile', <<~RUBY)
        Veltrunode.application('cli-dev-app') do
          aws region: 'ap-northeast-1'
          function :app do
            handler 'functions/app.handler'
            runtime 'ruby3.3'
          end
        end
      RUBY

      captured_args = nil
      fake_server = double('DevServer', start: nil)
      allow(described_class).to receive(:new) do |**kwargs|
        captured_args = kwargs
        fake_server
      end

      code = Veltrunode::CLI::Router.run(['dev', '--file', vf])
      expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
      expect(captured_args[:port]).to eq(3000)
      expect(captured_args[:host]).to eq('127.0.0.1')
      expect(captured_args[:watch]).to be true

      code2 = Veltrunode::CLI::Router.run([
                                            'dev', '--file', vf,
                                            '--port', '4567',
                                            '--host', '0.0.0.0',
                                            '--efs-dir', '/tmp/custom-efs',
                                            '--env-file', '.env.custom',
                                            '--no-watch'
                                          ])
      expect(code2).to eq(Veltrunode::CLI::EXIT_SUCCESS)
      expect(captured_args[:port]).to eq(4567)
      expect(captured_args[:host]).to eq('0.0.0.0')
      expect(captured_args[:efs_dir]).to eq('/tmp/custom-efs')
      expect(captured_args[:env_files]).to eq(['.env.custom'])
      expect(captured_args[:watch]).to be false

      stdout = StringIO.new
      orig_out = $stdout
      begin
        $stdout = stdout
        Veltrunode::CLI::Router.run(['--help'])
      ensure
        $stdout = orig_out
      end
      expect(stdout.string).to include('dev')
      expect(stdout.string).to include('--port, -p <num>')
      expect(stdout.string).to include('--efs-dir <path>')
    end
  end
end
