# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'time'
require_relative 'posix_permission_checker'
require_relative '../build/container_runner'

module Veltrunode
  module Local
    # ローカル環境で NFS サーバーコンテナおよび Docker NFS ボリュームを管理し、
    # Lambda コンテナから EFS と同等のマウントパス（例: /mnt/shared）および POSIX UID/GID を
    # 透過的にエミュレートするマネージャ。
    class EfsNfsServer
      DEFAULT_NFS_IMAGE = ENV.fetch('VELTRUNODE_LOCAL_NFS_IMAGE', 'erichough/nfs-server:latest')
      DEFAULT_NFS_PORT = 2049
      DEFAULT_RELATIVE_DATA_DIR = File.join('.veltrunode', 'local-efs')
      STATE_FILENAME = 'state.json'
      EXPORTS_FILENAME = 'exports.conf'

      MountEntry = Struct.new(
        :name,
        :lambda_path,
        :export_subpath,
        :host_dir,
        :volume_name,
        :posix,
        keyword_init: true
      ) do
        def to_h
          {
            'name' => name,
            'lambda_path' => lambda_path,
            'export_subpath' => export_subpath,
            'host_dir' => host_dir,
            'volume_name' => volume_name,
            'posix' => posix.respond_to?(:to_h) ? posix.to_h : posix
          }
        end

        def self.from_h(hash)
          posix_h = hash['posix'] || {}
          spec = PosixPermissionChecker::PosixSpec.new(
            uid: (posix_h['uid'] || PosixPermissionChecker::DEFAULT_UID).to_i,
            gid: (posix_h['gid'] || PosixPermissionChecker::DEFAULT_GID).to_i,
            secondary_gids: Array(posix_h['secondary_gids']).map(&:to_i),
            root_path: (posix_h['root_path'] || '/').to_s,
            owner_uid: (posix_h['owner_uid'] || posix_h['uid'] || PosixPermissionChecker::DEFAULT_UID).to_i,
            owner_gid: (posix_h['owner_gid'] || posix_h['gid'] || PosixPermissionChecker::DEFAULT_GID).to_i,
            permissions: (posix_h['permissions'] || PosixPermissionChecker::DEFAULT_PERMISSIONS).to_s
          )
          new(
            name: hash['name'].to_s,
            lambda_path: hash['lambda_path'].to_s,
            export_subpath: hash['export_subpath'].to_s,
            host_dir: hash['host_dir'].to_s,
            volume_name: hash['volume_name'].to_s,
            posix: spec
          )
        end
      end

      State = Struct.new(
        :application_name,
        :container_name,
        :container_id,
        :network_name,
        :nfs_ip,
        :nfs_port,
        :nfs_image,
        :runtime_executable,
        :data_dir,
        :exports_file,
        :mounts,
        :started_at,
        keyword_init: true
      ) do
        def mount_for_name(name)
          mounts.find { |m| m.name == name.to_s }
        end

        def mount_for_lambda_path(path)
          mounts.find { |m| m.lambda_path == path.to_s }
        end

        def to_h
          {
            'application_name' => application_name,
            'container_name' => container_name,
            'container_id' => container_id,
            'network_name' => network_name,
            'nfs_ip' => nfs_ip,
            'nfs_port' => nfs_port,
            'nfs_image' => nfs_image,
            'runtime_executable' => runtime_executable,
            'data_dir' => data_dir,
            'exports_file' => exports_file,
            'mounts' => mounts.map(&:to_h),
            'started_at' => started_at
          }
        end

        def self.from_h(hash)
          new(
            application_name: hash['application_name'].to_s,
            container_name: hash['container_name'].to_s,
            container_id: hash['container_id'].to_s,
            network_name: hash['network_name'].to_s,
            nfs_ip: hash['nfs_ip'].to_s,
            nfs_port: (hash['nfs_port'] || DEFAULT_NFS_PORT).to_i,
            nfs_image: hash['nfs_image'].to_s,
            runtime_executable: hash['runtime_executable'].to_s,
            data_dir: hash['data_dir'].to_s,
            exports_file: hash['exports_file'].to_s,
            mounts: Array(hash['mounts']).map { |m| MountEntry.from_h(m) },
            started_at: hash['started_at'].to_s
          )
        end
      end

      attr_reader :application, :source_dir, :data_dir, :nfs_image, :nfs_port, :executable

      class << self
        def state_file_path(source_dir:, data_dir: nil)
          base = resolve_data_dir(source_dir: source_dir, data_dir: data_dir)
          File.join(base, STATE_FILENAME)
        end

        def load_state(source_dir:, data_dir: nil)
          path = state_file_path(source_dir: source_dir, data_dir: data_dir)
          return nil unless File.file?(path)

          State.from_h(JSON.parse(File.read(path)))
        rescue StandardError
          nil
        end

        def resolve_data_dir(source_dir:, data_dir: nil)
          src = File.expand_path(source_dir.to_s)
          return File.expand_path(data_dir.to_s, src) if data_dir && !data_dir.to_s.strip.empty?

          File.join(src, DEFAULT_RELATIVE_DATA_DIR)
        end

        def sanitize_slug(value)
          slug = value.to_s.downcase.gsub(/[^a-z0-9-]+/, '-').gsub(/\A-+|-+\z/, '')
          slug.empty? ? 'app' : slug[0, 36]
        end
      end

      def initialize(
        application: nil,
        source_dir: Dir.pwd,
        data_dir: nil,
        nfs_image: nil,
        nfs_port: DEFAULT_NFS_PORT,
        override_uid: nil,
        override_gid: nil,
        runtime_executable: nil,
        command_runner: nil
      )
        @application = application
        @source_dir = File.expand_path(source_dir.to_s)
        @data_dir = self.class.resolve_data_dir(source_dir: @source_dir, data_dir: data_dir)
        @nfs_image = nfs_image && !nfs_image.to_s.strip.empty? ? nfs_image.to_s.strip : DEFAULT_NFS_IMAGE
        @nfs_port = normalize_port(nfs_port)
        @override_uid = override_uid
        @override_gid = override_gid
        @explicit_executable = runtime_executable
        @command_runner = command_runner || method(:default_capture3)
      end

      def app_name
        if @application.respond_to?(:name) && @application.name && !@application.name.to_s.empty?
          @application.name.to_s
        else
          File.basename(@source_dir)
        end
      end

      def app_slug
        self.class.sanitize_slug(app_name)
      end

      def container_name
        "veltrunode-local-efs-#{app_slug}"
      end

      def network_name
        "veltrunode-local-efs-net-#{app_slug}"
      end

      def state_path
        File.join(@data_dir, STATE_FILENAME)
      end

      def exports_file_path
        File.join(@data_dir, EXPORTS_FILENAME)
      end

      def exports_root_dir
        File.join(@data_dir, 'exports')
      end

      # ローカル NFS サーバーコンテナおよび各マウント用 Docker NFS ボリュームを起動する
      def start
        exe = resolve_executable!
        mounts = resolve_mount_entries
        prepare_host_directories_and_exports(mounts)

        ensure_network!(exe)
        remove_existing_container_if_present(exe)

        run_cmd = build_nfs_container_run_command(exe)
        stdout, stderr, ok = run_command(*run_cmd)
        unless ok
          err_detail = stderr.strip.empty? ? stdout.strip : stderr.strip
          raise Veltrunode::Error, "Failed to start local NFS container '#{container_name}': #{err_detail}"
        end

        container_id = stdout.strip.lines.last.to_s.strip
        nfs_ip = inspect_container_ip(exe) || container_name

        mounts.each do |entry|
          ensure_nfs_volume!(exe, entry, nfs_ip)
        end

        state = State.new(
          application_name: app_name,
          container_name: container_name,
          container_id: container_id,
          network_name: network_name,
          nfs_ip: nfs_ip,
          nfs_port: @nfs_port,
          nfs_image: @nfs_image,
          runtime_executable: exe,
          data_dir: @data_dir,
          exports_file: exports_file_path,
          mounts: mounts,
          started_at: Time.now.utc.iso8601
        )
        write_state(state)
        state
      end

      # 起動中のローカル NFS サーバーコンテナ・NFS ボリューム・ネットワークを停止・削除する
      def stop
        existing = self.class.load_state(source_dir: @source_dir, data_dir: @data_dir)
        exe = @explicit_executable || existing&.runtime_executable ||
              Build::ContainerRunner.detect_executable || 'docker'
        target_container = existing&.container_name || container_name
        target_network = existing&.network_name || network_name
        target_volumes = existing ? existing.mounts.map(&:volume_name).uniq : []

        run_command(exe, 'rm', '-f', target_container)
        target_volumes.each do |vol|
          run_command(exe, 'volume', 'rm', '-f', vol)
        end
        run_command(exe, 'network', 'rm', target_network)
        FileUtils.rm_f(state_path)

        {
          'stopped' => true,
          'container_name' => target_container,
          'network_name' => target_network,
          'removed_volumes' => target_volumes,
          'data_preserved_at' => exports_root_dir
        }
      end

      # 現在のローカル NFS サーバーの状態を確認して返す
      def status
        state = self.class.load_state(source_dir: @source_dir, data_dir: @data_dir)
        unless state
          return {
            'running' => false,
            'container_name' => container_name,
            'mounts' => []
          }
        end

        running = container_running?(state.runtime_executable, state.container_name)
        state.to_h.merge('running' => running)
      end

      def running?
        status['running'] == true
      end

      # 全マウントの POSIX UID/GID・パーミッション・読み書き動作を検証する
      def verify(run_container_probe: false)
        state = self.class.load_state(source_dir: @source_dir, data_dir: @data_dir)
        mounts = state ? state.mounts : resolve_mount_entries

        results = mounts.map do |entry|
          res = PosixPermissionChecker.verify_directory(
            host_dir: entry.host_dir,
            mount_name: entry.name,
            lambda_path: entry.lambda_path,
            posix_spec: entry.posix,
            apply_mode: false
          )

          if run_container_probe && state && container_running?(state.runtime_executable, state.container_name)
            res = augment_with_container_probe(res, state, entry)
          end

          res
        end

        {
          'application_name' => app_name,
          'nfs_running' => state ? container_running?(state.runtime_executable, state.container_name) : false,
          'passed' => results.all?(&:passed?),
          'mounts' => results.map(&:to_h)
        }
      end

      # /etc/exports の内容を決定論的に生成する
      def build_exports_content(mounts)
        lines = [
          '# Generated by Veltrunode Local EFS NFS Emulator',
          '/exports *(rw,fsid=0,sync,no_subtree_check,no_root_squash,insecure)'
        ]
        mounts.each do |entry|
          lines << "/exports/#{entry.export_subpath} *(rw,sync,no_subtree_check,no_root_squash,insecure)"
        end
        "#{lines.join("\n")}\n"
      end

      def build_nfs_container_run_command(exe)
        [
          exe, 'run', '-d',
          '--name', container_name,
          '--network', network_name,
          '--cap-add', 'SYS_ADMIN',
          '--cap-add', 'SETPCAP',
          '-p', "#{@nfs_port}:2049",
          '-v', "#{exports_root_dir}:/exports",
          '-v', "#{exports_file_path}:/etc/exports:ro",
          '-e', 'NFS_DISABLE_VERSION_3=1',
          @nfs_image
        ]
      end

      def build_nfs_volume_create_command(exe, entry, nfs_addr)
        [
          exe, 'volume', 'create',
          '--driver', 'local',
          '--opt', 'type=nfs',
          '--opt', "o=addr=#{nfs_addr},rw,nfsvers=4,nolock,soft",
          '--opt', "device=:/#{entry.export_subpath}",
          entry.volume_name
        ]
      end

      def resolve_mount_entries
        app_mounts = @application.respond_to?(:mounts) ? Array(@application.mounts) : []
        mount_lookup = app_mounts.each_with_object({}) do |m, memo|
          memo[m.symbolic_name.to_s] = m if m.respond_to?(:symbolic_name)
        end

        entries = {}
        app_mounts.each do |m|
          name = m.symbolic_name.to_s
          lambda_path = m.respond_to?(:local_path) && m.local_path ? m.local_path.to_s : "/mnt/#{name}"
          spec = PosixPermissionChecker.extract_spec(m, override_uid: @override_uid, override_gid: @override_gid)
          entries[name] = build_mount_entry(name, lambda_path, spec)
        end

        Array(@application.respond_to?(:functions) ? @application.functions : []).each do |fn|
          next unless fn.respond_to?(:mounts) && !Array(fn.mounts).empty?

          Array(fn.mounts).each do |raw_mount|
            name, lambda_path = extract_function_mount_info(raw_mount, mount_lookup)
            next if name.nil? || name.empty? || entries.key?(name)

            spec = PosixPermissionChecker.extract_spec(
              mount_lookup[name] || raw_mount,
              override_uid: @override_uid,
              override_gid: @override_gid
            )
            entries[name] = build_mount_entry(name, lambda_path || "/mnt/#{name}", spec)
          end
        end

        if entries.empty?
          default_spec = PosixPermissionChecker.extract_spec(
            nil,
            override_uid: @override_uid,
            override_gid: @override_gid
          )
          entries['shared'] = build_mount_entry('shared', '/mnt/shared', default_spec)
        end

        entries.values.sort_by(&:name)
      end

      private

      def build_mount_entry(name, lambda_path, posix_spec)
        safe_sub = name.gsub(/[^a-zA-Z0-9._-]/, '_')
        vol_slug = self.class.sanitize_slug(name)
        MountEntry.new(
          name: name,
          lambda_path: lambda_path,
          export_subpath: safe_sub,
          host_dir: File.join(exports_root_dir, safe_sub),
          volume_name: "veltrunode-efs-#{app_slug}-#{vol_slug}",
          posix: posix_spec
        )
      end

      def extract_function_mount_info(entry, lookup)
        case entry
        when Hash
          name = (entry[:name] || entry['name'] || entry[:symbolic_name] || entry['symbolic_name'] ||
                  entry[:mount] || entry['mount']).to_s.strip
          explicit = entry[:local_path] || entry['local_path'] || entry[:path] || entry['path']
          app_m = lookup[name]
          [name, (explicit || (app_m.respond_to?(:local_path) ? app_m.local_path : nil))&.to_s]
        else
          raw = entry.respond_to?(:symbolic_name) ? entry.symbolic_name.to_s : entry.to_s
          name, explicit = raw.include?(':') ? raw.split(':', 2) : [raw, nil]
          app_m = lookup[name]
          [name.strip, (explicit || (app_m.respond_to?(:local_path) ? app_m.local_path : nil))&.to_s]
        end
      end

      def prepare_host_directories_and_exports(mounts)
        FileUtils.mkdir_p(exports_root_dir)
        mounts.each do |entry|
          FileUtils.mkdir_p(entry.host_dir)
          File.chmod(entry.posix.mode_int, entry.host_dir)
        end
        File.write(exports_file_path, build_exports_content(mounts))
      end

      def resolve_executable!
        return @explicit_executable if @explicit_executable && !@explicit_executable.to_s.strip.empty?

        exe = Build::ContainerRunner.detect_executable
        return exe if exe

        raise Veltrunode::Error,
              'Docker (or Podman) is required for local EFS NFS emulation. ' \
              'Install Docker and ensure it is running.'
      end

      def ensure_network!(exe)
        _out, _err, ok = run_command(exe, 'network', 'inspect', network_name)
        return if ok

        out, err, created = run_command(exe, 'network', 'create', network_name)
        return if created

        raise Veltrunode::Error,
              "Failed to create Docker network '#{network_name}': #{err.strip.empty? ? out.strip : err.strip}"
      end

      def remove_existing_container_if_present(exe)
        _out, _err, exists = run_command(exe, 'inspect', container_name)
        run_command(exe, 'rm', '-f', container_name) if exists
      end

      def inspect_container_ip(exe)
        out, _err, ok = run_command(
          exe, 'inspect', '-f',
          "{{with index .NetworkSettings.Networks \"#{network_name}\"}}{{.IPAddress}}{{end}}",
          container_name
        )
        ip = out.strip
        ok && !ip.empty? ? ip : nil
      end

      def ensure_nfs_volume!(exe, entry, nfs_addr)
        run_command(exe, 'volume', 'rm', '-f', entry.volume_name)
        out, err, ok = run_command(*build_nfs_volume_create_command(exe, entry, nfs_addr))
        return if ok

        raise Veltrunode::Error,
              "Failed to create Docker NFS volume '#{entry.volume_name}': #{err.strip.empty? ? out.strip : err.strip}"
      end

      def container_running?(exe, target_container)
        return false if exe.nil? || exe.empty? || target_container.nil? || target_container.empty?

        out, _err, ok = run_command(exe, 'inspect', '-f', '{{.State.Running}}', target_container)
        ok && out.strip == 'true'
      end

      def augment_with_container_probe(result, state, entry)
        script = PosixPermissionChecker.container_probe_script(
          lambda_path: entry.lambda_path,
          expected_uid: entry.posix.uid,
          expected_gid: entry.posix.gid
        )
        cmd = [
          state.runtime_executable, 'run', '--rm',
          '--network', state.network_name,
          '--user', "#{entry.posix.uid}:#{entry.posix.gid}"
        ]
        entry.posix.secondary_gids.each { |sgid| cmd.push('--group-add', sgid.to_s) }
        cmd.push(
          '--mount', "type=volume,source=#{entry.volume_name},target=#{entry.lambda_path}",
          'alpine:3.20', 'sh', '-c', script
        )

        out, err, ok = run_command(*cmd)
        checks = result.checks + [
          {
            'name' => 'container_nfs_posix_probe',
            'passed' => ok,
            'output' => ok ? out.strip : err.strip
          }
        ]
        errors = result.errors.dup
        errors << "Container NFS POSIX probe failed for #{entry.lambda_path}: #{err.strip}" unless ok

        PosixPermissionChecker::VerificationResult.new(
          mount_name: result.mount_name,
          lambda_path: result.lambda_path,
          host_dir: result.host_dir,
          posix_spec: result.posix_spec,
          access_decision: result.access_decision,
          checks: checks,
          passed: errors.empty?,
          errors: errors,
          warnings: result.warnings
        )
      end

      def write_state(state)
        FileUtils.mkdir_p(@data_dir)
        File.write(state_path, "#{JSON.pretty_generate(state.to_h)}\n")
      end

      def normalize_port(value)
        port = Integer(value)
        raise ArgumentError, "Invalid --nfs-port #{port}. Must be between 1 and 65535." unless port.between?(1, 65_535)

        port
      rescue TypeError, ArgumentError => e
        raise e if e.message.include?('Invalid --nfs-port')

        raise ArgumentError, "Invalid --nfs-port '#{value}'. Expected integer port number."
      end

      def run_command(*cmd)
        @command_runner.call(*cmd)
      end

      def default_capture3(*cmd)
        stdout, stderr, status = Open3.capture3(*cmd)
        [stdout, stderr, status.success?]
      end
    end
  end
end
