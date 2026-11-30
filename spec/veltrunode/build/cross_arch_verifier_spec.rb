# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'veltrunode/build/cross_arch_verifier'

RSpec.describe Veltrunode::Build::CrossArchVerifier do
  let(:tmpdir) { Dir.mktmpdir('veltrunode-cross-arch-spec-') }

  after do
    FileUtils.rm_rf(tmpdir)
  end

  describe '.cross_compile? and .select_build_environment' do
    it 'automatically detects mismatch between Apple Silicon (arm64) host and x86_64 target' do
      expect(described_class.cross_compile?('x86_64', host_architecture: 'arm64')).to be(true)
      expect(described_class.cross_compile?('arm64', host_architecture: 'x86_64')).to be(true)
      expect(described_class.cross_compile?('arm64', host_architecture: 'aarch64')).to be(false)
      expect(described_class.cross_compile?('x86_64', host_architecture: 'x86_64')).to be(false)

      env = described_class.select_build_environment(
        target_architecture: :x86_64,
        host_architecture: 'arm64',
        use_buildx: true
      )
      expect(env[:host_architecture]).to eq('arm64')
      expect(env[:target_architecture]).to eq('x86_64')
      expect(env[:cross_compile]).to be(true)
      expect(env[:platform]).to eq('linux/amd64')
      expect(env[:emulation]).to eq('qemu')
      expect(env[:builder]).to eq('docker-buildx')
      expect(env[:qemu_binfmt_command]).to include('multiarch/qemu-user-static')
      expect(env[:diagnostics].first.code).to eq('VLT-BUILD-CROSS-ARCH')
    end
  end

  describe 'ELF header generation, parsing, and architecture verification' do
    it 'verifies matching x86_64 (EM_X86_64 = 0x3E) and arm64 (EM_AARCH64 = 0xB7) ELF headers' do
      x86_so = File.join(tmpdir, 'native_x86.so')
      arm_so = File.join(tmpdir, 'native_arm.so')
      File.binwrite(x86_so, described_class.build_elf_header(:x86_64))
      File.binwrite(arm_so, described_class.build_elf_header(:arm64))

      x86_res = described_class.verify_file!(x86_so, expected_architecture: :x86_64, strict_elf: true)
      expect(x86_res[:valid]).to be(true)
      expect(x86_res[:actual_architecture]).to eq('x86_64')
      expect(x86_res[:machine_code]).to eq(0x3E)

      arm_res = described_class.verify_file!(arm_so, expected_architecture: :arm64, strict_elf: true)
      expect(arm_res[:valid]).to be(true)
      expect(arm_res[:actual_architecture]).to eq('arm64')
      expect(arm_res[:machine_code]).to eq(0xB7)
    end

    it 'raises ValidationError with VLT-BUILD-ARCH-MISMATCH when ELF header architecture does not match target' do
      arm_so = File.join(tmpdir, 'nokogiri.so')
      File.binwrite(arm_so, described_class.build_elf_header(:arm64))

      expect do
        described_class.verify_file!(arm_so, expected_architecture: :x86_64)
      end.to(raise_error(Veltrunode::ValidationError) do |err|
        diag = err.diagnostics.first
        expect(diag.code).to eq('VLT-BUILD-ARCH-MISMATCH')
        expect(diag.summary).to include("expected 'x86_64', but binary is compiled for 'arm64'")
        expect(diag.evidence['e_machine']).to eq(0xB7)
      end)
    end

    it 'detects and rejects macOS Mach-O binaries packaged for Linux Lambda targets' do
      mach_o_so = File.join(tmpdir, 'macos_ext.bundle')
      File.binwrite(mach_o_so, "\xCF\xFA\xED\xFE".b + ("\x00".b * 28))

      expect do
        described_class.verify_file!(mach_o_so, expected_architecture: :arm64)
      end.to(raise_error(Veltrunode::ValidationError) do |err|
        diag = err.diagnostics.first
        expect(diag.code).to eq('VLT-BUILD-ARCH-MISMATCH')
        expect(diag.summary).to include('Non-Linux Mach-O binary detected')
      end)
    end

    it 'scans directories recursively and verifies all .so, .bundle, and bootstrap ELF binaries' do
      gem_ext_dir = File.join(tmpdir, 'ruby', '3.3.0', 'gems', 'pg-1.5.6', 'lib')
      FileUtils.mkdir_p(gem_ext_dir)
      File.binwrite(File.join(gem_ext_dir, 'pg_ext.so'), described_class.build_elf_header(:arm64))

      ok_res = described_class.verify_directory!(tmpdir, expected_architecture: :arm64)
      expect(ok_res[:valid]).to be(true)
      expect(ok_res[:verified_files].size).to eq(1)

      expect do
        described_class.verify_directory!(tmpdir, expected_architecture: :x86_64)
      end.to raise_error(Veltrunode::ValidationError, /ELF architecture mismatch in 'pg_ext.so'/)
    end
  end

  describe 'integration with ImageBuilder (Docker buildx), NativeBuilder, and CustomRuntimeBuilder' do
    it 'runs docker buildx build --platform linux/amd64 --load when buildx is enabled on ImageBuilder' do
      require 'veltrunode/build/image_builder'
      require 'veltrunode/model/function'

      dockerfile = File.join(tmpdir, 'Dockerfile')
      File.write(dockerfile, "FROM public.ecr.aws/lambda/ruby:3.3\nCMD [\"app.handler\"]\n")

      fn = Veltrunode::Model::Function.new(
        logical_name: 'cross_img_fn',
        architecture: :x86_64,
        image: {
          dockerfile: './Dockerfile',
          tag: 'v1.0.0',
          buildx: true
        }
      )

      executed = []
      runner = lambda do |cmd|
        executed << cmd
        ['Built with buildx', '', instance_double(Process::Status, success?: true, exitstatus: 0)]
      end

      builder = Veltrunode::Build::ImageBuilder.new(
        function: fn,
        source_dir: tmpdir,
        runner_executable: 'docker',
        command_runner: runner,
        host_architecture: 'arm64'
      )

      expect(builder.cross_compile?).to be(true)
      expect(builder.use_buildx?).to be(true)
      builder.build

      expect(executed.first).to eq(
        [
          'docker', 'buildx', 'build',
          '--platform', 'linux/amd64',
          '--load',
          '-f', dockerfile,
          '-t', 'cross_img_fn:v1.0.0',
          tmpdir
        ]
      )
    end

    it 'verifies ELF headers in NativeBuilder and raises VLT-BUILD-ARCH-MISMATCH on wrong-arch .so' do
      require 'veltrunode/build/native_builder'

      mock_runner = class_double(Veltrunode::Build::ContainerRunner)
      output_dir = File.join(tmpdir, 'vendor', 'bundle')

      allow(mock_runner).to receive(:run) do
        ext_dir = File.join(output_dir, 'ruby', '3.3.0', 'gems', 'oj-3.16.0')
        FileUtils.mkdir_p(ext_dir)
        # Write an arm64 ELF binary when target is x86_64
        File.binwrite(File.join(ext_dir, 'oj.so'), described_class.build_elf_header(:arm64))
        { executable: 'docker', status: 0 }
      end

      expect do
        Veltrunode::Build::NativeBuilder.build(
          source_dir: tmpdir,
          output_dir: output_dir,
          runtime: 'ruby3.3',
          architecture: :x86_64,
          host_architecture: 'arm64',
          container_runner: mock_runner
        )
      end.to(raise_error(Veltrunode::ValidationError) do |err|
        expect(err.diagnostics.first.code).to eq('VLT-BUILD-ARCH-MISMATCH')
      end)
    end

    it 'verifies bootstrap ELF header in CustomRuntimeBuilder and rejects mismatched architecture' do
      require 'veltrunode/build/custom_runtime_builder'
      require 'veltrunode/model/function'

      # Write an x86_64 ELF bootstrap binary for an arm64 function
      File.binwrite(File.join(tmpdir, 'bootstrap'), described_class.build_elf_header(:x86_64))

      fn = Veltrunode::Model::Function.new(
        logical_name: 'rust_fn',
        runtime: 'provided.al2023',
        handler: 'bootstrap',
        architecture: :arm64
      )

      expect do
        Veltrunode::Build::CustomRuntimeBuilder.build(
          function: fn,
          source_dir: tmpdir,
          output_dir: File.join(tmpdir, 'out'),
          no_cache: true
        )
      end.to(raise_error(Veltrunode::ValidationError) do |err|
        expect(err.diagnostics.first.code).to eq('VLT-BUILD-ARCH-MISMATCH')
      end)
    end
  end
end
