# frozen_string_literal: true

require 'open3'
require_relative 'cross_arch_verifier'
require_relative '../validation'
require_relative '../diagnostics'

module Veltrunode
  module Build
    class ContainerRunner
      PLATFORM_MAP = {
        'x86_64' => 'linux/amd64',
        'amd64' => 'linux/amd64',
        'arm64' => 'linux/arm64',
        'aarch64' => 'linux/arm64'
      }.freeze

      ROOTLESS_EXECUTABLES = %w[podman nerdctl finch].freeze

      attr_reader :image, :command, :environment, :volume_mounts, :architecture, :host_architecture,
                  :workdir, :executable

      class << self
        def platform_for(architecture)
          PLATFORM_MAP[architecture.to_s.strip.downcase] || 'linux/amd64'
        end

        def host_architecture(host_cpu: RbConfig::CONFIG['host_cpu'])
          CrossArchVerifier.host_architecture(host_cpu: host_cpu)
        end

        def cross_architecture?(target_architecture, host_architecture: nil)
          CrossArchVerifier.cross_compile?(target_architecture, host_architecture: host_architecture)
        end

        def qemu_binfmt_command(executable: 'docker')
          [
            executable.to_s, 'run', '--rm', '--privileged',
            'multiarch/qemu-user-static', '--reset', '-p', 'yes'
          ]
        end

        def detect_executable
          %w[docker podman].find { |cmd| executable_in_path?(cmd) }
        end

        def detect_rootless_executable
          ROOTLESS_EXECUTABLES.find { |cmd| executable_in_path?(cmd) }
        end

        def daemon_available?(executable = nil)
          exe = executable || detect_executable
          return false unless exe
          return true if ROOTLESS_EXECUTABLES.include?(File.basename(exe.to_s))

          sock = ENV['DOCKER_HOST'] || '/var/run/docker.sock'
          sock_path = sock.sub(%r{\Aunix://}, '')
          File.exist?(sock_path)
        end

        def executable_in_path?(cmd)
          ENV['PATH'].to_s.split(File::PATH_SEPARATOR).any? do |path|
            exe = File.join(path, cmd)
            File.executable?(exe) && !File.directory?(exe)
          end
        end

        def validate_runtime_available!
          executable = detect_executable
          return executable if executable

          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-BUILD-DOCKER-NOT-FOUND',
            severity: :error,
            summary: 'Container runtime (docker or podman) not found in PATH.',
            suggested_action: 'Install Docker or Podman and ensure it is available ' \
                              'in your PATH to build native extensions.',
            evidence: { 'path' => ENV.fetch('PATH', nil) }
          )
          raise ValidationError.new(diag.summary, diagnostics: [diag])
        end

        def run(
          image:,
          command:,
          environment: {},
          volume_mounts: {},
          architecture: 'x86_64',
          host_architecture: nil,
          workdir: nil,
          runner_executable: nil
        )
          new(
            image: image,
            command: command,
            environment: environment,
            volume_mounts: volume_mounts,
            architecture: architecture,
            host_architecture: host_architecture,
            workdir: workdir,
            runner_executable: runner_executable
          ).run
        end
      end

      def initialize(
        image:,
        command:,
        environment: {},
        volume_mounts: {},
        architecture: 'x86_64',
        host_architecture: nil,
        workdir: nil,
        runner_executable: nil
      )
        @executable = runner_executable || self.class.validate_runtime_available!
        @image = image.to_s.freeze
        @command = Array(command).map(&:to_s).freeze
        @environment = environment.transform_keys(&:to_s).transform_values(&:to_s).freeze
        @volume_mounts = volume_mounts.transform_keys(&:to_s).transform_values(&:to_s).freeze
        @architecture = architecture.to_s.freeze
        resolved_host = if host_architecture
                          CrossArchVerifier.normalize_architecture(host_architecture)
                        else
                          self.class.host_architecture
                        end
        @host_architecture = resolved_host.freeze
        @workdir = workdir ? workdir.to_s.freeze : nil
        freeze
      end

      def platform
        self.class.platform_for(@architecture)
      end

      def cross_compile?
        self.class.cross_architecture?(@architecture, host_architecture: @host_architecture)
      end

      def build_cli_command
        cmd = [@executable, 'run', '--rm']

        cmd << '--platform' << platform

        cmd << '-w' << @workdir if @workdir

        @environment.each do |k, v|
          cmd << '-e' << "#{k}=#{v}"
        end

        @volume_mounts.each do |host_path, container_path|
          cmd << '-v' << "#{File.expand_path(host_path)}:#{container_path}"
        end

        cmd << @image
        cmd.concat(@command)
        cmd
      end

      def run
        cli_cmd = build_cli_command
        stdout_str, stderr_str, status = Open3.capture3(*cli_cmd)

        unless status.success?
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-BUILD-001',
            severity: :error,
            summary: "Native container build failed using #{@executable}: exit code #{status.exitstatus}",
            suggested_action: "Check container build logs or verify build environment for image '#{@image}'.",
            evidence: {
              'command' => cli_cmd.join(' '),
              'stdout' => stdout_str,
              'stderr' => stderr_str,
              'exitstatus' => status.exitstatus
            }
          )
          raise ValidationError.new(diag.summary, diagnostics: [diag])
        end

        {
          executable: @executable,
          command: cli_cmd,
          platform: platform,
          host_architecture: @host_architecture,
          target_architecture: CrossArchVerifier.normalize_architecture(@architecture),
          cross_compile: cross_compile?,
          stdout: stdout_str,
          stderr: stderr_str,
          status: status.exitstatus
        }
      end
    end
  end
end
