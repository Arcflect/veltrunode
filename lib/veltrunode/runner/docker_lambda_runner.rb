# frozen_string_literal: true

require 'json'
require 'open3'
require_relative '../build/container_runner'

module Veltrunode
  class Runner
    # 起動中のローカル NFS サーバーコンテナ（Veltrunode::Local::EfsNfsServer）と連携し、
    # Docker 内の Lambda 実行コンテナへ指定マウントパス（例: /mnt/shared）および
    # POSIX UID/GID を自動バインドして関数を実行するランナー。
    class DockerLambdaRunner
      LAMBDA_IMAGE_MAP = {
        'ruby3.4' => 'public.ecr.aws/lambda/ruby:3.4',
        'ruby3.3' => 'public.ecr.aws/lambda/ruby:3.3',
        'ruby3.2' => 'public.ecr.aws/lambda/ruby:3.2',
        'ruby' => 'public.ecr.aws/lambda/ruby:3.3',
        'python3.13' => 'public.ecr.aws/lambda/python:3.13',
        'python3.12' => 'public.ecr.aws/lambda/python:3.12',
        'python3.11' => 'public.ecr.aws/lambda/python:3.11',
        'python3.10' => 'public.ecr.aws/lambda/python:3.10',
        'python' => 'public.ecr.aws/lambda/python:3.12',
        'nodejs22.x' => 'public.ecr.aws/lambda/nodejs:22',
        'nodejs20.x' => 'public.ecr.aws/lambda/nodejs:20',
        'nodejs18.x' => 'public.ecr.aws/lambda/nodejs:18',
        'node' => 'public.ecr.aws/lambda/nodejs:20'
      }.freeze

      attr_reader :function, :event_data, :context, :env_vars, :source_dir,
                  :nfs_state, :bound_mounts, :runtime, :image

      def initialize(
        function:,
        event_data:,
        context:,
        env_vars:,
        source_dir:,
        nfs_state:,
        bound_mounts:,
        runtime: nil,
        image: nil,
        command_runner: nil
      )
        @function = function
        @event_data = event_data || {}
        @context = context
        @env_vars = env_vars || {}
        @source_dir = File.expand_path(source_dir.to_s)
        @nfs_state = nfs_state
        @bound_mounts = Array(bound_mounts)
        @runtime = (runtime || @function.runtime || 'ruby3.3').to_s
        @image = image || self.class.image_for_runtime(@runtime)
        @command_runner = command_runner || method(:default_capture3)
      end

      class << self
        def image_for_runtime(runtime)
          key = runtime.to_s.strip.downcase
          return LAMBDA_IMAGE_MAP[key] if LAMBDA_IMAGE_MAP.key?(key)
          return 'public.ecr.aws/lambda/ruby:3.3' if key.start_with?('ruby')
          return 'public.ecr.aws/lambda/python:3.12' if key.start_with?('python')
          return 'public.ecr.aws/lambda/nodejs:20' if key.start_with?('node')

          raise Veltrunode::Error, "Unsupported runtime for Docker Lambda execution: #{runtime}"
        end

        # 対象関数の mounts 定義と稼働中ローカル NFS 状態からバインド対象 MountEntry 一覧を解決する
        def resolve_bound_mounts(function, nfs_state, application: nil)
          return [] unless nfs_state && function.respond_to?(:mounts) && !Array(function.mounts).empty?

          app_mounts = application.respond_to?(:mounts) ? Array(application.mounts) : []
          app_lookup = app_mounts.each_with_object({}) do |m, memo|
            memo[m.symbolic_name.to_s] = m if m.respond_to?(:symbolic_name)
          end

          resolved = []
          Array(function.mounts).each do |raw|
            name, explicit_path = extract_mount_ref(raw, app_lookup)
            entry = nfs_state.mount_for_name(name) ||
                    (explicit_path ? nfs_state.mount_for_lambda_path(explicit_path) : nil)
            next unless entry

            if explicit_path && explicit_path != entry.lambda_path
              entry = entry.dup
              entry.lambda_path = explicit_path
            end
            resolved << entry
          end

          resolved.uniq(&:lambda_path)
        end

        private

        def extract_mount_ref(raw, app_lookup)
          case raw
          when Hash
            name = (raw[:name] || raw['name'] || raw[:symbolic_name] || raw['symbolic_name'] ||
                    raw[:mount] || raw['mount']).to_s.strip
            path = raw[:local_path] || raw['local_path'] || raw[:path] || raw['path']
            app_m = app_lookup[name]
            [name, (path || (app_m.respond_to?(:local_path) ? app_m.local_path : nil))&.to_s]
          else
            str = raw.respond_to?(:symbolic_name) ? raw.symbolic_name.to_s : raw.to_s
            name, explicit = str.include?(':') ? str.split(':', 2) : [str, nil]
            app_m = app_lookup[name]
            [name.strip, (explicit || (app_m.respond_to?(:local_path) ? app_m.local_path : nil))&.to_s]
          end
        end
      end

      def executable
        exe = @nfs_state&.runtime_executable
        return exe if exe && !exe.empty?

        Build::ContainerRunner.detect_executable || 'docker'
      end

      def primary_posix
        @bound_mounts.first&.posix
      end

      def build_docker_command
        file_part, _sep, method_name = @function.handler.to_s.strip.rpartition('.')
        arch = @function.respond_to?(:architecture) && @function.architecture ? @function.architecture : 'x86_64'
        platform = Build::ContainerRunner.platform_for(arch)

        cmd = [executable, 'run', '--rm', '--platform', platform]
        net = @nfs_state&.network_name
        cmd.push('--network', net) if net && !net.empty?

        if (posix = primary_posix)
          cmd.push('--user', "#{posix.uid}:#{posix.gid}")
          Array(posix.secondary_gids).each { |sgid| cmd.push('--group-add', sgid.to_s) }
        end

        cmd.push('-v', "#{@source_dir}:/var/task:ro", '-w', '/var/task')

        # 指定マウントパス（例: /mnt/shared）へローカル NFS ボリュームを自動バインド
        @bound_mounts.each do |entry|
          if entry.volume_name && !entry.volume_name.empty?
            cmd.push('--mount', "type=volume,source=#{entry.volume_name},target=#{entry.lambda_path}")
          else
            cmd.push('-v', "#{entry.host_dir}:#{entry.lambda_path}")
          end
        end

        container_env = build_container_environment
        container_env.each { |k, v| cmd.push('-e', "#{k}=#{v}") }

        entrypoint_cmd = build_runtime_entrypoint(file_part, method_name)
        cmd.push('--entrypoint', entrypoint_cmd.first, @image)
        cmd.concat(entrypoint_cmd[1..])
        cmd
      end

      def execute
        cmd = build_docker_command
        stdout, stderr, ok = @command_runner.call(*cmd)
        unless ok
          err_msg = stderr.strip.empty? ? stdout.strip : stderr.strip
          raise Veltrunode::Error, "Docker Lambda execution with local EFS failed: #{err_msg}"
        end

        parse_output(stdout)
      end

      private

      def build_container_environment
        env = @env_vars.transform_keys(&:to_s).transform_values(&:to_s)
        env['LAMBDA_TASK_ROOT'] = '/var/task'
        env['VELTRUNODE_LOCAL_EFS_ACTIVE'] = 'true'
        env['VELTRUNODE_EFS_MOUNTS_JSON'] = JSON.generate(
          @bound_mounts.to_h { |m| [m.name, m.lambda_path] }
        )
        env
      end

      def build_runtime_entrypoint(file_part, method_name)
        event_json = JSON.generate(@event_data)
        context_json = JSON.generate(@context.to_h)

        if @runtime.start_with?('ruby')
          ['ruby', '-e', ruby_bootstrap_script, file_part, method_name, event_json, context_json]
        elsif @runtime.start_with?('python')
          ['python3', '-c', python_bootstrap_script, file_part.tr('/', '.'), method_name, event_json, context_json]
        elsif @runtime.start_with?('node')
          ['node', '-e', node_bootstrap_script, file_part, method_name, event_json, context_json]
        else
          raise Veltrunode::Error, "Unsupported runtime for Docker Lambda execution: #{@runtime}"
        end
      end

      def ruby_bootstrap_script
        <<~RUBY
          require 'json'
          file_part, method_name, event_json, ctx_json = ARGV
          load File.expand_path("\#{file_part}.rb", '/var/task')
          event = JSON.parse(event_json)
          context = JSON.parse(ctx_json)
          m = method(method_name.to_sym)
          params = m.parameters
          res = if params.any? { |t, _| %i[key keyreq keyrest].include?(t) }
                  kw = {}
                  keys = params.filter_map { |t, n| n if %i[key keyreq].include?(t) }
                  has_rest = params.any? { |t, _| t == :keyrest }
                  kw[:event] = event if has_rest || keys.include?(:event)
                  kw[:context] = context if has_rest || keys.include?(:context)
                  m.call(**kw)
                elsif params.count { |t, _| %i[req opt].include?(t) } >= 2 || params.any? { |t, _| t == :rest }
                  m.call(event, context)
                elsif params.count { |t, _| %i[req opt].include?(t) } == 1
                  m.call(event)
                else
                  m.call
                end
          puts JSON.generate(res)
        RUBY
      end

      def python_bootstrap_script
        <<~PYTHON
          import importlib, json, sys
          sys.path.insert(0, '/var/task')
          mod = importlib.import_module(sys.argv[1])
          fn = getattr(mod, sys.argv[2])
          res = fn(json.loads(sys.argv[3]), json.loads(sys.argv[4]))
          print(json.dumps(res))
        PYTHON
      end

      def node_bootstrap_script
        <<~JS
          const path = require('path');
          const mod = require(path.resolve('/var/task', process.argv[1]));
          const fn = mod[process.argv[2]];
          Promise.resolve(fn(JSON.parse(process.argv[3]), JSON.parse(process.argv[4]))).then(res => {
            console.log(JSON.stringify(res));
          });
        JS
      end

      def parse_output(stdout)
        text = stdout.to_s.strip
        return nil if text.empty?

        JSON.parse(text)
      rescue JSON::ParserError
        last_line = text.lines.last.to_s.strip
        begin
          JSON.parse(last_line)
        rescue JSON::ParserError
          text
        end
      end

      def default_capture3(*cmd)
        stdout, stderr, status = Open3.capture3(*cmd)
        [stdout, stderr, status.success?]
      end
    end
  end
end
