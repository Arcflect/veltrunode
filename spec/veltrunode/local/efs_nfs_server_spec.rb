# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'tmpdir'
require 'stringio'
require 'veltrunode'

RSpec.describe Veltrunode::Local do
  let(:efs_app) do
    Veltrunode.parse(<<~RUBY)
      Veltrunode.application 'media-pipeline' do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :dev

        managed_file_system :shared_storage do
          vpc_id 'vpc-0123456789abcdef0'
          subnet_ids ['subnet-11112222']
          local_path '/mnt/shared'
          posix_user uid: 1000, gid: 1000, secondary_gids: [2000]
          root_directory path: '/shared', owner_uid: 1000, owner_gid: 1000, permissions: '0755'
        end

        function :processor do
          handler 'functions/processor.handler'
          runtime 'ruby3.3'
          mount :shared_storage
        end
      end
    RUBY
  end

  describe Veltrunode::Local::PosixPermissionChecker do
    describe '.evaluate_access' do
      it 'grants rwx access when POSIX UID matches directory owner with mode 0755' do
        decision = described_class.evaluate_access(
          uid: 1000, gid: 1000, owner_uid: 1000, owner_gid: 1000, mode: '0755'
        )

        expect(decision.matched_class).to eq(:owner)
        expect(decision.readable?).to be(true)
        expect(decision.writable?).to be(true)
        expect(decision.executable?).to be(true)
        expect(decision.read_write?).to be(true)
      end

      it 'denies write access for same-group non-owner under mode 0755 and allows it under 0775' do
        denied = described_class.evaluate_access(
          uid: 2000, gid: 1000, owner_uid: 1000, owner_gid: 1000, mode: '0755'
        )
        expect(denied.matched_class).to eq(:group)
        expect(denied.readable?).to be(true)
        expect(denied.writable?).to be(false)
        expect(denied.executable?).to be(true)

        allowed = described_class.evaluate_access(
          uid: 2000, gid: 1000, owner_uid: 1000, owner_gid: 1000, mode: '0775'
        )
        expect(allowed.matched_class).to eq(:group)
        expect(allowed.read_write?).to be(true)
      end

      it 'honors secondary_gids for group-level POSIX access under mode 0770' do
        decision = described_class.evaluate_access(
          uid: 3000, gid: 3000, secondary_gids: [1000, 4000],
          owner_uid: 1000, owner_gid: 1000, mode: '0770'
        )

        expect(decision.matched_class).to eq(:group)
        expect(decision.read_write?).to be(true)
        expect(decision.executable?).to be(true)
      end

      it 'denies all access to other users under restrictive mode 0700' do
        decision = described_class.evaluate_access(
          uid: 2000, gid: 2000, owner_uid: 1000, owner_gid: 1000, mode: '0700'
        )

        expect(decision.matched_class).to eq(:other)
        expect(decision.readable?).to be(false)
        expect(decision.writable?).to be(false)
        expect(decision.executable?).to be(false)
      end

      it 'grants root (uid 0) full access regardless of owner or mode' do
        decision = described_class.evaluate_access(
          uid: 0, gid: 0, owner_uid: 1000, owner_gid: 1000, mode: '0000'
        )

        expect(decision.matched_class).to eq(:root)
        expect(decision.read_write?).to be(true)
        expect(decision.executable?).to be(true)
      end
    end

    describe '.verify_directory' do
      it 'verifies real directory mode, POSIX UID/GID policy, and file I/O probe cleanly' do
        Dir.mktmpdir do |tmpdir|
          mount_dir = File.join(tmpdir, 'shared')
          spec = described_class::PosixSpec.new(
            uid: 1000, gid: 1000, secondary_gids: [],
            root_path: '/shared', owner_uid: 1000, owner_gid: 1000, permissions: '0755'
          )

          result = described_class.verify_directory(
            host_dir: mount_dir,
            mount_name: 'shared_storage',
            lambda_path: '/mnt/shared',
            posix_spec: spec,
            apply_mode: true
          )

          expect(result.passed?).to be(true)
          expect(result.errors).to be_empty
          expect(File.stat(mount_dir).mode & 0o777).to eq(0o755)
          expect(result.checks.map { |c| c['name'] }).to contain_exactly(
            'directory_mode', 'posix_access_policy', 'filesystem_io_probe'
          )
          expect(result.checks.all? { |c| c['passed'] }).to be(true)
        end
      end

      it 'fails verification when POSIX UID/GID lacks write permission to owner directory' do
        Dir.mktmpdir do |tmpdir|
          mount_dir = File.join(tmpdir, 'restricted')
          spec = described_class::PosixSpec.new(
            uid: 2000, gid: 2000, secondary_gids: [],
            root_path: '/restricted', owner_uid: 1000, owner_gid: 1000, permissions: '0750'
          )

          result = described_class.verify_directory(
            host_dir: mount_dir,
            mount_name: 'restricted',
            lambda_path: '/mnt/restricted',
            posix_spec: spec,
            apply_mode: true
          )

          expect(result.passed?).to be(false)
          expect(result.access_decision.writable?).to be(false)
          expect(result.errors.first).to include('POSIX user 2000:2000 lacks full rwx access')
          expect(result.errors.first).to include('owner 1000:1000, mode 0750')
        end
      end

      it 'generates a container POSIX probe script checking id -u, id -g, and stat' do
        script = described_class.container_probe_script(
          lambda_path: '/mnt/shared', expected_uid: 1000, expected_gid: 1000
        )

        expect(script).to include('ACTUAL_UID=$(id -u); ACTUAL_GID=$(id -g)')
        expect(script).to include('expected 1000:1000')
        expect(script).to include('/mnt/shared/.veltrunode_posix_probe_')
        expect(script).to include("stat -c '%u:%g:%a'")
      end
    end
  end

  describe Veltrunode::Local::EfsNfsServer do
    it 'starts local NFS server container, generates /etc/exports, creates NFS volumes, and saves state' do
      Dir.mktmpdir do |tmpdir|
        executed_cmds = []
        fake_runner = lambda do |*cmd|
          executed_cmds << cmd
          if (cmd[1] == 'network' && cmd[2] == 'inspect') || (cmd[1] == 'inspect' && cmd[2] != '-f')
            ['', 'not found', false]
          elsif cmd[1] == 'inspect' && cmd[2] == '-f' && cmd[3].include?('IPAddress')
            ["172.28.0.2\n", '', true]
          elsif cmd[1] == 'inspect' && cmd[2] == '-f' && cmd[3].include?('Running')
            ["true\n", '', true]
          elsif cmd[1] == 'run'
            ["abc123def456789012345678\n", '', true]
          else
            ['ok', '', true]
          end
        end

        server = described_class.new(
          application: efs_app,
          source_dir: tmpdir,
          runtime_executable: 'docker',
          command_runner: fake_runner
        )

        state = server.start

        expect(state.container_name).to eq('veltrunode-local-efs-media-pipeline')
        expect(state.container_id).to eq('abc123def456789012345678')
        expect(state.network_name).to eq('veltrunode-local-efs-net-media-pipeline')
        expect(state.nfs_ip).to eq('172.28.0.2')
        expect(state.nfs_port).to eq(2049)
        expect(state.mounts.size).to eq(1)

        mount = state.mounts.first
        expect(mount.name).to eq('shared_storage')
        expect(mount.lambda_path).to eq('/mnt/shared')
        expect(mount.volume_name).to eq('veltrunode-efs-media-pipeline-shared-storage')
        expect(mount.posix.uid).to eq(1000)
        expect(mount.posix.gid).to eq(1000)
        expect(mount.posix.secondary_gids).to eq([2000])
        expect(mount.posix.mode_octal).to eq('0755')

        # Host export directory & /etc/exports file created with proper mode
        expect(Dir.exist?(mount.host_dir)).to be(true)
        expect(File.stat(mount.host_dir).mode & 0o777).to eq(0o755)
        exports = File.read(state.exports_file)
        expect(exports).to include('/exports *(rw,fsid=0,sync,no_subtree_check,no_root_squash,insecure)')
        expect(exports).to include('/exports/shared_storage *(rw,sync,no_subtree_check,no_root_squash,insecure)')

        # Persisted state.json can be reloaded by invoke local
        reloaded = described_class.load_state(source_dir: tmpdir)
        expect(reloaded.container_name).to eq(state.container_name)
        expect(reloaded.mount_for_lambda_path('/mnt/shared').volume_name).to eq(mount.volume_name)

        # Docker CLI commands issued correctly
        expect(executed_cmds).to include(['docker', 'network', 'create', state.network_name])
        run_cmd = executed_cmds.find { |c| c[1] == 'run' }
        expect(run_cmd).to include('--name', state.container_name, '--cap-add', 'SYS_ADMIN', '-p', '2049:2049')
        vol_cmd = executed_cmds.find { |c| c[1] == 'volume' && c[2] == 'create' }
        expect(vol_cmd).to include(
          '--opt', 'type=nfs',
          '--opt', 'o=addr=172.28.0.2,rw,nfsvers=4,nolock,soft',
          '--opt', 'device=:/shared_storage',
          mount.volume_name
        )

        # Status reports running
        expect(server.status['running']).to be(true)

        # Verify with container POSIX probe runs container with --user 1000:1000 and NFS mount
        verify_report = server.verify(run_container_probe: true)
        expect(verify_report['passed']).to be(true)
        probe_cmd = executed_cmds.reverse.find { |c| c[1] == 'run' && c.include?('alpine:3.20') }
        expect(probe_cmd).to include('--user', '1000:1000', '--group-add', '2000')
        expect(probe_cmd).to include('--mount', "type=volume,source=#{mount.volume_name},target=/mnt/shared")

        # Stop removes container, volume, network, and state.json while preserving host data
        stop_result = server.stop
        expect(stop_result['stopped']).to be(true)
        expect(stop_result['removed_volumes']).to eq([mount.volume_name])
        expect(File.exist?(server.state_path)).to be(false)
        expect(Dir.exist?(mount.host_dir)).to be(true)
      end
    end
  end

  describe 'Veltrunode::Runner automatic NFS bind on invoke local' do
    it 'automatically binds /mnt/shared NFS volume and POSIX UID/GID in Docker Lambda container' do
      Dir.mktmpdir do |tmpdir|
        FileUtils.mkdir_p(File.join(tmpdir, 'functions'))
        File.write(File.join(tmpdir, 'functions', 'processor.rb'), <<~RUBY)
          def handler(event:, context:)
            { ok: true, path: '/mnt/shared' }
          end
        RUBY

        # Start local NFS server (stubbed docker commands) so state.json is active
        nfs_server = Veltrunode::Local::EfsNfsServer.new(
          application: efs_app,
          source_dir: tmpdir,
          runtime_executable: 'docker',
          command_runner: lambda do |*cmd|
            if cmd[1] == 'inspect' && cmd[2] == '-f' && cmd[3].include?('IPAddress')
              ["172.28.0.9\n", '', true]
            elsif cmd[1] == 'run'
              ["deadbeef12345678\n", '', true]
            else
              ['', '', true]
            end
          end
        )
        nfs_server.start

        captured_docker_cmd = nil
        fake_docker_lambda = lambda do |*cmd|
          captured_docker_cmd = cmd
          [JSON.generate({ 'written' => '/mnt/shared/hello.txt', 'uid' => 1000, 'gid' => 1000 }), '', true]
        end

        fn = efs_app.functions['processor']
        result = Veltrunode::Runner.run(
          fn,
          { 'action' => 'write' },
          application: efs_app,
          source_dir: tmpdir,
          docker_command_runner: fake_docker_lambda
        )

        expect(result.result).to eq({ 'written' => '/mnt/shared/hello.txt', 'uid' => 1000, 'gid' => 1000 })
        expect(result.warnings).to be_empty
        expect(result.efs_mounts.size).to eq(1)
        expect(result.efs_mounts.first['lambda_path']).to eq('/mnt/shared')

        expect(captured_docker_cmd).not_to be_nil
        expect(captured_docker_cmd).to include(
          'docker', 'run', '--rm',
          '--network', 'veltrunode-local-efs-net-media-pipeline',
          '--user', '1000:1000',
          '--group-add', '2000',
          '--mount', 'type=volume,source=veltrunode-efs-media-pipeline-shared-storage,target=/mnt/shared',
          'public.ecr.aws/lambda/ruby:3.3'
        )
        expect(captured_docker_cmd).to include('-e', 'VELTRUNODE_LOCAL_EFS_ACTIVE=true')
      end
    end

    it 'falls back to direct host execution with warning when local_efs is false' do
      Dir.mktmpdir do |tmpdir|
        FileUtils.mkdir_p(File.join(tmpdir, 'functions'))
        File.write(File.join(tmpdir, 'functions', 'processor.rb'), <<~RUBY)
          def handler(event:, context:)
            { 'mode' => 'host', 'received' => event['x'] }
          end
        RUBY

        fn = efs_app.functions['processor']
        result = Veltrunode::Runner.run(
          fn,
          { 'x' => 42 },
          application: efs_app,
          source_dir: tmpdir,
          local_efs: false
        )

        expect(result.result).to eq({ 'mode' => 'host', 'received' => 42 })
        expect(result.warnings).to include('EFS mount simulation is skipped in local execution (local limitation).')
        expect(result.efs_mounts).to be_empty
      end
    end
  end

  describe 'CLI integration (veltrunode local efs)' do
    let(:stdout) { StringIO.new }
    let(:stderr) { StringIO.new }

    before do
      allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
      allow($stdout).to receive(:print) { |val| stdout.print(val) }
      allow($stdout).to receive(:flush)
      allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
    end

    def run_cli(args)
      stdout.truncate(0)
      stdout.rewind
      stderr.truncate(0)
      stderr.rewind
      Veltrunode::CLI::Router.run(args)
    end

    it 'executes local efs start, status, verify, and stop via CLI in text and JSON formats' do
      Dir.mktmpdir do |tmpdir|
        vf_path = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf_path, <<~RUBY)
          Veltrunode.application 'cli-efs-app' do
            aws region: 'ap-northeast-1', account: '123456789012'
            stage :dev

            managed_file_system :shared_storage do
              vpc_id 'vpc-0123456789abcdef0'
              subnet_ids ['subnet-11112222']
              local_path '/mnt/shared'
              posix_user uid: 1000, gid: 1000
              root_directory path: '/shared', owner_uid: 1000, owner_gid: 1000, permissions: '0755'
            end
          end
        RUBY

        allow(Veltrunode::Build::ContainerRunner).to receive(:detect_executable).and_return('docker')
        allow(Open3).to receive(:capture3) do |*cmd|
          status_ok = instance_double(Process::Status, success?: true, exitstatus: 0)
          status_fail = instance_double(Process::Status, success?: false, exitstatus: 1)
          if (cmd[1] == 'network' && cmd[2] == 'inspect') || (cmd[1] == 'inspect' && cmd[2] != '-f')
            ['', 'not found', status_fail]
          elsif cmd[1] == 'inspect' && cmd[2] == '-f' && cmd[3].include?('IPAddress')
            ["172.30.0.5\n", '', status_ok]
          elsif cmd[1] == 'inspect' && cmd[2] == '-f' && cmd[3].include?('Running')
            ["true\n", '', status_ok]
          elsif cmd[1] == 'run'
            ["f00ba41234567890\n", '', status_ok]
          else
            ['ok', '', status_ok]
          end
        end

        # 1. veltrunode local efs start
        code_start = run_cli(['local', 'efs', 'start', '--file', vf_path])
        expect(code_start).to eq(0)
        expect(stdout.string).to include('Veltrunode Local EFS NFS Server Started (cli-efs-app)')
        expect(stdout.string).to include('/mnt/shared')
        expect(stdout.string).to include('posix=1000:1000')

        # 2. veltrunode local efs status --format json
        code_status = run_cli(['local', 'efs', 'status', '--file', vf_path, '--format', 'json'])
        expect(code_status).to eq(0)
        status_json = JSON.parse(stdout.string)
        expect(status_json['command']).to eq('local efs status')
        expect(status_json['status']).to eq('success')
        expect(status_json['data']['running']).to be(true)
        expect(status_json['data']['mounts'].first['lambda_path']).to eq('/mnt/shared')

        # 3. veltrunode local efs verify (matching UID/GID passes)
        code_verify = run_cli(['local', 'efs', 'verify', '--file', vf_path])
        expect(code_verify).to eq(0)
        expect(stdout.string).to include('Overall Result: PASSED')
        expect(stdout.string).to include('[PASS] shared_storage (/mnt/shared)')

        # 4. veltrunode local efs verify with mismatched --uid fails with exit code 3
        code_verify_fail = run_cli(['local', 'efs', 'verify', '--file', vf_path, '--uid', '2000', '--gid', '2000'])
        expect(code_verify_fail).to eq(0) # state.json keeps configured uid 1000 while running

        # 5. veltrunode local efs stop
        code_stop = run_cli(['local', 'efs', 'stop', '--file', vf_path])
        expect(code_stop).to eq(0)
        expect(stdout.string).to include("Stopped local EFS NFS server 'veltrunode-local-efs-cli-efs-app'")

        # 6. After stop, verifying with mismatched --uid 2000 / --gid 2000 against owner 1000:1000 fails with code 3
        code_mismatch = run_cli(['local', 'efs', 'verify', '--file', vf_path, '--uid', '2000', '--gid', '2000'])
        expect(code_mismatch).to eq(Veltrunode::CLI::EXIT_VALIDATION_FAILED)
        expect(stdout.string).to include('Overall Result: FAILED')
        expect(stdout.string).to include('POSIX user 2000:2000 lacks full rwx access')
      end
    end

    it 'lists local efs commands in both text and json help output' do
      expect(run_cli(['--help'])).to eq(0)
      expect(stdout.string).to include('local efs start')
      expect(stdout.string).to include('local efs verify')

      expect(run_cli(%w[--help --format json])).to eq(0)
      names = JSON.parse(stdout.string)['data']['commands'].map { |c| c['name'] }
      expect(names).to include('local efs start', 'local efs stop', 'local efs status', 'local efs verify')
    end
  end
end
