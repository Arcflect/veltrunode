# frozen_string_literal: true

require 'json'
require 'socket'
require 'time'
require 'uri'
require_relative '../runner'
require_relative '../settings_loader'
require_relative 'environment_loader'
require_relative 'efs_local_mapper'
require_relative 'file_watcher'
require_relative 'router'

module Veltrunode
  module Dev
    # ソースコード変更を監視して高速ホットリロードしつつ、
    # ローカル HTTP エンドポイント（デフォルト: 127.0.0.1:3000）で
    # Lambda 関数・EFS ローカルディレクトリ・環境変数を即座に実行する開発サーバー
    class Server
      DEFAULT_HOST = '127.0.0.1'
      DEFAULT_PORT = 3000

      STATUS_PHRASES = {
        200 => 'OK',
        201 => 'Created',
        202 => 'Accepted',
        204 => 'No Content',
        301 => 'Moved Permanently',
        302 => 'Found',
        304 => 'Not Modified',
        400 => 'Bad Request',
        401 => 'Unauthorized',
        403 => 'Forbidden',
        404 => 'Not Found',
        405 => 'Method Not Allowed',
        409 => 'Conflict',
        422 => 'Unprocessable Entity',
        429 => 'Too Many Requests',
        500 => 'Internal Server Error',
        502 => 'Bad Gateway',
        503 => 'Service Unavailable',
        504 => 'Gateway Timeout'
      }.freeze

      attr_reader :application,
                  :source_dir,
                  :file_path,
                  :host,
                  :port,
                  :router,
                  :env_loader,
                  :efs_mapper,
                  :efs_mappings,
                  :watcher,
                  :reload_count,
                  :last_reload_at,
                  :last_changed_files

      def initialize(
        application:,
        source_dir: Dir.pwd,
        file_path: nil,
        host: DEFAULT_HOST,
        port: DEFAULT_PORT,
        watch: true,
        watch_interval: 0.25,
        efs_dir: nil,
        env_files: [],
        output: $stdout
      )
        @application = application
        @source_dir = File.expand_path(source_dir.to_s)
        @file_path = file_path ? File.expand_path(file_path.to_s) : File.join(@source_dir, 'Veltrunodefile')
        @host = host.to_s
        @port = port.to_i
        @watch = watch ? true : false
        @output = output
        @mutex = Mutex.new

        @reload_count = 0
        @last_reload_at = nil
        @last_changed_files = []
        @pending_ruby_reloads = []
        @running = false
        @tcp_server = nil

        @env_loader = EnvironmentLoader.new(
          source_dir: @source_dir,
          stage: application.respond_to?(:stage) ? application.stage : 'dev',
          extra_env_files: env_files
        )
        @efs_mapper = EfsLocalMapper.new(source_dir: @source_dir, base_dir: efs_dir)
        @efs_mappings = @efs_mapper.prepare_application(@application)
        @router = Router.new(@application)

        extra_watch = Array(env_files) + (@file_path ? [@file_path] : [])
        @watcher = FileWatcher.new(source_dir: @source_dir, interval: watch_interval, extra_files: extra_watch)
      end

      def start(blocking: true)
        @tcp_server = TCPServer.new(@host, @port)
        @port = @tcp_server.addr[1]
        @running = true

        print_startup_banner
        start_watcher if @watch

        if blocking
          install_signal_handlers
          accept_loop
        else
          @server_thread = Thread.new { accept_loop }
        end

        self
      end

      def stop
        @running = false
        @watcher.stop
        begin
          @tcp_server&.close
        rescue StandardError
          nil
        end
        @tcp_server = nil
        @server_thread&.join(1)
        @server_thread = nil
      end

      def running?
        @running
      end

      def bound_port
        @port
      end

      def base_url
        "http://#{@host}:#{@port}"
      end

      # 変更されたソースファイル・Veltrunodefile・.env ファイルを検知し即座にホットリロードする
      def reload_if_needed!
        @mutex.synchronize do
          changes = @watcher.poll_once
          return false if changes.empty?

          apply_hot_reload(changes)
          true
        end
      end

      # HTTP リクエスト 1 件を同期処理して { status:, headers:, body: } を返す
      def handle_http_request(method:, path:, query: '', headers: {}, body: '')
        reload_if_needed! if @watch

        req_method = method.to_s.strip.upcase
        clean_path = path.to_s.empty? ? '/' : path.to_s

        return handle_status_request if req_method == 'GET' && clean_path == '/__veltrunode/status'

        match_result = @mutex.synchronize { @router.match(req_method, clean_path) }
        unless match_result
          return {
            status: 404,
            headers: {
              'Content-Type' => 'application/json',
              'X-Veltrunode-Reload-Count' => @reload_count.to_s
            },
            body: JSON.generate(
              {
                'error' => 'Not Found',
                'message' => "No route matched #{req_method} #{clean_path}",
                'available_routes' => @router.routes.map(&:route_key)
              }
            )
          }
        end

        invoke_matched_function(
          match_result: match_result,
          method: req_method,
          path: clean_path,
          query: query,
          headers: headers,
          body: body
        )
      end

      def status_payload
        {
          'status' => 'running',
          'application' => @application.respond_to?(:name) ? @application.name : 'veltrunode',
          'stage' => @application.respond_to?(:stage) ? @application.stage : 'dev',
          'url' => base_url,
          'watch_enabled' => @watch,
          'reload_count' => @reload_count,
          'last_reload_at' => @last_reload_at&.iso8601,
          'last_changed_files' => @last_changed_files,
          'routes' => @router.routes.map(&:to_h),
          'efs_mounts' => @efs_mappings.map(&:to_h),
          'env_files' => @env_loader.relative_loaded_files,
          'env_keys' => @env_loader.dotenv_vars.keys.sort
        }
      end

      private

      def start_watcher
        @watcher.start do |changes|
          @mutex.synchronize { apply_hot_reload(changes) }
        end
      end

      def apply_hot_reload(changes)
        changed_paths = changes.all_changed
        rel_changed = changed_paths.map { |p| relative_path(p) }

        # 1. Veltrunodefile が変更された場合は Application / Router / EFS マッピングを再読み込み
        reload_application_config! if @file_path && changed_paths.include?(@file_path) && File.file?(@file_path)

        # 2. .env* ファイルが変更された場合は環境変数を再読み込み
        @env_loader.reload! if changed_paths.any? { |p| File.basename(p).start_with?('.env') }

        # 3. 変更された Ruby ファイルを次実行時のリロード対象キューへ登録
        ruby_files = changes.existing_changed.select { |p| p.end_with?('.rb') }
        @pending_ruby_reloads = (@pending_ruby_reloads + ruby_files).uniq

        @reload_count += 1
        @last_reload_at = Time.now.utc
        @last_changed_files = rel_changed
        log("[RELOAD ##{@reload_count}] Detected change(s): #{rel_changed.join(', ')}")
      end

      def reload_application_config!
        new_app = Veltrunode::SettingsLoader.load(file_path: @file_path)
        @application = new_app
        @router = Router.new(@application)
        @efs_mappings = @efs_mapper.prepare_application(@application)
        log("[RELOAD] Reloaded Veltrunodefile (#{@router.routes.size} route(s))")
      rescue StandardError => e
        log("[RELOAD ERROR] Failed to reload Veltrunodefile (keeping previous config): #{e.message}")
      end

      def invoke_matched_function(match_result:, method:, path:, query:, headers:, body:)
        fn = match_result.function
        event = @router.build_lambda_event(
          match_result: match_result,
          method: method,
          path: path,
          query: query,
          headers: headers,
          body: body,
          host: "#{@host}:#{@port}"
        )

        env_vars, efs_dirs, ruby_reloads = @mutex.synchronize do
          fn_env = @env_loader.environment_for(fn)
          efs_env = @efs_mapper.env_vars_for_function(fn, application: @application)
          efs_map = @efs_mapper.mappings_for_function(fn, application: @application)
                               .to_h { |m| [m.lambda_path, m.local_dir] }
          reloads = @pending_ruby_reloads.dup
          @pending_ruby_reloads.clear
          [fn_env.merge(efs_env), efs_map, reloads]
        end

        exec_result = Veltrunode::Runner.run(
          fn,
          event,
          application: @application,
          source_dir: @source_dir,
          extra_env: env_vars,
          efs_local_dirs: efs_dirs,
          reload_files: ruby_reloads
        )

        http_res = @router.format_lambda_response(exec_result.result)
        http_res[:headers]['X-Veltrunode-Function'] = fn.logical_name.to_s
        http_res[:headers]['X-Veltrunode-Reload-Count'] = @reload_count.to_s
        http_res[:headers]['X-Veltrunode-Duration-Ms'] = format('%.2f', exec_result.duration_ms)

        log("[DEV] #{method} #{path} -> #{fn.logical_name} " \
            "[#{http_res[:status]}] (#{format('%.2f', exec_result.duration_ms)}ms)")
        http_res
      rescue StandardError => e
        log("[DEV ERROR] #{method} #{path} -> #{fn.logical_name}: #{e.message}")
        {
          status: 500,
          headers: {
            'Content-Type' => 'application/json',
            'X-Veltrunode-Function' => fn.logical_name.to_s,
            'X-Veltrunode-Reload-Count' => @reload_count.to_s
          },
          body: JSON.generate(
            {
              'error' => 'InvocationError',
              'function' => fn.logical_name.to_s,
              'message' => e.message
            }
          )
        }
      end

      def handle_status_request
        {
          status: 200,
          headers: {
            'Content-Type' => 'application/json',
            'X-Veltrunode-Reload-Count' => @reload_count.to_s
          },
          body: JSON.pretty_generate(status_payload)
        }
      end

      def accept_loop
        while @running
          begin
            socket = @tcp_server.accept
          rescue IOError, Errno::EBADF, Errno::EINVAL
            break
          end

          handle_client_socket(socket)
        end
      end

      def handle_client_socket(socket)
        req = parse_http_request(socket)
        return unless req

        response = handle_http_request(
          method: req[:method],
          path: req[:path],
          query: req[:query],
          headers: req[:headers],
          body: req[:body]
        )
        write_http_response(socket, response)
      rescue StandardError => e
        begin
          write_http_response(
            socket,
            {
              status: 500,
              headers: { 'Content-Type' => 'application/json' },
              body: JSON.generate({ 'error' => 'ServerError', 'message' => e.message })
            }
          )
        rescue StandardError
          nil
        end
      ensure
        begin
          socket.close unless socket.closed?
        rescue StandardError
          nil
        end
      end

      def parse_http_request(socket)
        request_line = socket.gets
        return nil if request_line.nil? || request_line.strip.empty?

        parts = request_line.strip.split(' ', 3)
        return nil if parts.size < 2

        method = parts[0]
        raw_target = parts[1]
        path, query = raw_target.split('?', 2)

        headers = {}
        while (line = socket.gets)
          break if ["\r\n", "\n"].include?(line)

          k, v = line.split(':', 2)
          headers[k.strip.downcase] = v.to_s.strip if k
        end

        content_length = headers['content-length'].to_i
        body = content_length.positive? ? socket.read(content_length).to_s : ''

        {
          method: method,
          path: path || '/',
          query: query || '',
          headers: headers,
          body: body
        }
      end

      def write_http_response(socket, response)
        status = response[:status].to_i
        reason = STATUS_PHRASES[status] || 'OK'
        body = response[:body].to_s
        headers = (response[:headers] || {}).dup
        headers['Content-Length'] = body.bytesize.to_s
        headers['Connection'] = 'close'

        socket.write("HTTP/1.1 #{status} #{reason}\r\n")
        headers.each { |k, v| socket.write("#{k}: #{v}\r\n") }
        socket.write("\r\n")
        socket.write(body)
        socket.flush
      end

      def install_signal_handlers
        %w[INT TERM].each do |sig|
          Signal.trap(sig) do
            @running = false
            begin
              @tcp_server&.close
            rescue StandardError
              nil
            end
          end
        end
      rescue ArgumentError
        nil
      end

      def print_startup_banner
        log('=' * 72)
        log("  Veltrunode Local Dev Server — #{base_url}")
        log('=' * 72)
        log("Application: #{@application.name} (stage: #{@application.stage})")
        log("Hot Reload:  #{@watch ? 'enabled (watching source files, Veltrunodefile, .env*)' : 'disabled'}")

        env_files = @env_loader.relative_loaded_files
        env_label = env_files.empty? ? '(none)' : "#{env_files.join(', ')} (#{@env_loader.dotenv_vars.size} var(s))"
        log("Env Files:   #{env_label}")

        unless @efs_mappings.empty?
          log('EFS Local Mounts:')
          @efs_mappings.each do |m|
            log("  - #{m.name}: #{m.lambda_path} -> #{m.local_dir}")
          end
        end

        log('Routes:')
        @router.routes.each do |r|
          log("  - #{r.route_key.ljust(30)} -> #{r.target_function} (#{r.source})")
        end
        log("  - #{'GET /__veltrunode/status'.ljust(30)} -> dev server status")
        log('-' * 72)
        log('Press Ctrl+C to stop.')
      end

      def relative_path(abs_path)
        prefix = @source_dir.end_with?(File::SEPARATOR) ? @source_dir : "#{@source_dir}#{File::SEPARATOR}"
        abs_path.start_with?(prefix) ? abs_path.delete_prefix(prefix) : File.basename(abs_path)
      end

      def log(msg)
        @output&.puts(msg)
      end
    end
  end
end
