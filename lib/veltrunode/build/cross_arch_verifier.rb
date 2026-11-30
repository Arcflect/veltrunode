# frozen_string_literal: true

require 'rbconfig'
require 'zip'
require_relative '../validation'
require_relative '../diagnostics'

module Veltrunode
  module Build
    # ホスト CPU とターゲットアーキテクチャの不一致検知、QEMU / Docker buildx クロスビルド環境選択、
    # およびビルド生成物（.so, .bundle, bootstrap 等）の ELF ヘッダ（e_machine）自動検証を行うクラス
    class CrossArchVerifier
      ELF_MAGIC = "\x7FELF".b
      ELFCLASS32 = 1
      ELFCLASS64 = 2
      ELFDATA2LSB = 1
      ELFDATA2MSB = 2

      EM_386 = 0x0003     # 3
      EM_ARM = 0x0028     # 40
      EM_X86_64 = 0x003E  # 62
      EM_AARCH64 = 0x00B7 # 183

      MACHINE_TO_ARCH = {
        EM_X86_64 => 'x86_64',
        EM_AARCH64 => 'arm64',
        EM_386 => 'i386',
        EM_ARM => 'arm'
      }.freeze

      ARCH_TO_MACHINE = {
        'x86_64' => EM_X86_64,
        'arm64' => EM_AARCH64
      }.freeze

      MACH_O_MAGICS = [
        "\xFE\xED\xFA\xCE".b,
        "\xCE\xFA\xED\xFE".b,
        "\xFE\xED\xFA\xCF".b,
        "\xCF\xFA\xED\xFE".b,
        "\xCA\xFE\xBA\xBE".b
      ].freeze

      PLATFORM_MAP = {
        'x86_64' => 'linux/amd64',
        'arm64' => 'linux/arm64'
      }.freeze

      QEMU_BINFMT_MAP = {
        'x86_64' => 'qemu-x86_64',
        'arm64' => 'qemu-aarch64'
      }.freeze

      class << self
        def normalize_architecture(arch)
          case arch.to_s.strip.downcase
          when 'arm64', 'aarch64', 'armv8', 'armv8l', 'armv8b'
            'arm64'
          when 'x86_64', 'amd64', 'x64', 'i686', 'i386', ''
            'x86_64'
          else
            arch.to_s.strip.downcase
          end
        end

        def host_architecture(host_cpu: RbConfig::CONFIG['host_cpu'])
          normalize_architecture(host_cpu)
        end

        def cross_compile?(target_architecture, host_architecture: nil)
          resolved_host = host_architecture ? normalize_architecture(host_architecture) : self.host_architecture
          resolved_target = normalize_architecture(target_architecture)
          resolved_host != resolved_target
        end

        def select_build_environment(
          target_architecture:,
          host_architecture: nil,
          executable: 'docker',
          use_buildx: false
        )
          resolved_host = host_architecture ? normalize_architecture(host_architecture) : self.host_architecture
          resolved_target = normalize_architecture(target_architecture)
          is_cross = resolved_host != resolved_target
          platform = PLATFORM_MAP[resolved_target] || 'linux/amd64'

          emulation = is_cross ? 'qemu' : 'native'
          builder_mode = if use_buildx
                           'docker-buildx'
                         elsif is_cross
                           'container-qemu'
                         else
                           'container-native'
                         end

          qemu_cmd = if is_cross
                       [
                         executable.to_s, 'run', '--rm', '--privileged',
                         'multiarch/qemu-user-static', '--reset', '-p', 'yes'
                       ]
                     end

          diagnostics = []
          if is_cross
            diagnostics << Diagnostics::Diagnostic.new(
              code: 'VLT-BUILD-CROSS-ARCH',
              severity: :info,
              summary: "Host CPU (#{resolved_host}) differs from target architecture (#{resolved_target}); " \
                       "using #{builder_mode} (#{platform}) cross-compilation.",
              suggested_action: "Ensure QEMU binfmt_misc or Docker buildx is enabled for '#{platform}'.",
              evidence: {
                'host_architecture' => resolved_host,
                'target_architecture' => resolved_target,
                'platform' => platform,
                'emulation' => emulation,
                'builder' => builder_mode
              }
            )
          end

          {
            host_architecture: resolved_host,
            target_architecture: resolved_target,
            cross_compile: is_cross,
            platform: platform,
            emulation: emulation,
            builder: builder_mode,
            qemu_binarch: QEMU_BINFMT_MAP[resolved_target],
            qemu_binfmt_command: qemu_cmd,
            diagnostics: diagnostics
          }
        end

        # テストや検証用に指定アーキテクチャの最小 64-bit ELF ヘッダバイナリ（64 bytes）を生成する
        def build_elf_header(architecture, endian: :little, bit_class: 64)
          norm_arch = normalize_architecture(architecture)
          machine = ARCH_TO_MACHINE[norm_arch]
          raise ArgumentError, "Unsupported ELF architecture: #{architecture}" unless machine

          ei_class = bit_class == 32 ? ELFCLASS32 : ELFCLASS64
          ei_data = endian == :big ? ELFDATA2MSB : ELFDATA2LSB
          pack_fmt = endian == :big ? 'n' : 'v'

          ident = ELF_MAGIC + [ei_class, ei_data, 1, 0].pack('C4') + ("\x00".b * 8)
          # e_type (2 bytes: ET_DYN = 3) + e_machine (2 bytes) + e_version (4 bytes: 1)
          header_body = [3, machine].pack("#{pack_fmt}2") + [1].pack(endian == :big ? 'N' : 'V')
          padding = "\x00".b * (64 - ident.bytesize - header_body.bytesize)
          ident + header_body + padding
        end

        def parse_elf_header(bytes)
          raw = bytes.to_s.b
          return nil if raw.bytesize < 20 || !raw.start_with?(ELF_MAGIC)

          ei_class = raw.getbyte(4)
          ei_data = raw.getbyte(5)
          endian = ei_data == ELFDATA2MSB ? :big : :little
          bit_class = ei_class == ELFCLASS32 ? 32 : 64
          pack_fmt = endian == :big ? 'n' : 'v'

          e_type, e_machine = raw.byteslice(16, 4).unpack("#{pack_fmt}2")
          arch = MACHINE_TO_ARCH[e_machine] || "unknown(0x#{e_machine.to_s(16)})"

          {
            format: :elf,
            architecture: arch,
            machine_code: e_machine,
            elf_type: e_type,
            bit_class: bit_class,
            endian: endian
          }
        end

        def detect_binary_format(path_or_bytes, is_bytes: false)
          raw = if is_bytes
                  path_or_bytes.to_s.b
                else
                  unless File.file?(path_or_bytes.to_s)
                    return { format: :missing, architecture: nil, machine_code: nil }
                  end

                  File.binread(path_or_bytes.to_s, 64) || ''.b
                end

          if raw.start_with?(ELF_MAGIC) && raw.bytesize >= 20
            parse_elf_header(raw)
          elsif MACH_O_MAGICS.any? { |magic| raw.start_with?(magic) }
            {
              format: :mach_o,
              architecture: 'macos',
              machine_code: nil,
              bit_class: nil,
              endian: nil
            }
          else
            {
              format: :non_elf,
              architecture: nil,
              machine_code: nil,
              bit_class: nil,
              endian: nil
            }
          end
        end

        def verify_file(file_path, expected_architecture:, strict_elf: false)
          expected = normalize_architecture(expected_architecture)
          info = detect_binary_format(file_path)

          case info[:format]
          when :elf
            actual = info[:architecture]
            if actual == expected
              {
                valid: true,
                path: file_path.to_s,
                format: :elf,
                expected_architecture: expected,
                actual_architecture: actual,
                machine_code: info[:machine_code],
                diagnostics: []
              }
            else
              diag = build_arch_mismatch_diagnostic(
                file_path: file_path,
                expected: expected,
                actual: actual,
                machine_code: info[:machine_code]
              )
              {
                valid: false,
                path: file_path.to_s,
                format: :elf,
                expected_architecture: expected,
                actual_architecture: actual,
                machine_code: info[:machine_code],
                diagnostics: [diag]
              }
            end
          when :mach_o
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-BUILD-ARCH-MISMATCH',
              severity: :error,
              summary: "Non-Linux Mach-O binary detected in '#{File.basename(file_path.to_s)}': " \
                       "expected Linux ELF '#{expected}' binary for AWS Lambda.",
              suggested_action: "Compile native binaries inside a Linux '#{PLATFORM_MAP[expected]}' container " \
                                'using Docker / QEMU / buildx instead of host macOS toolchain.',
              evidence: {
                'file_path' => file_path.to_s,
                'format' => 'mach_o',
                'expected_architecture' => expected,
                'actual_architecture' => 'macos'
              }
            )
            {
              valid: false,
              path: file_path.to_s,
              format: :mach_o,
              expected_architecture: expected,
              actual_architecture: 'macos',
              machine_code: nil,
              diagnostics: [diag]
            }
          else
            if strict_elf
              diag = Diagnostics::Diagnostic.new(
                code: 'VLT-BUILD-ELF-INVALID',
                severity: :error,
                summary: "File '#{File.basename(file_path.to_s)}' is not a valid ELF binary " \
                         "(expected '#{expected}' ELF header).",
                suggested_action: "Ensure '#{file_path}' is compiled as a Linux ELF binary for '#{expected}'.",
                evidence: {
                  'file_path' => file_path.to_s,
                  'format' => info[:format].to_s,
                  'expected_architecture' => expected
                }
              )
              {
                valid: false,
                path: file_path.to_s,
                format: info[:format],
                expected_architecture: expected,
                actual_architecture: nil,
                machine_code: nil,
                diagnostics: [diag]
              }
            else
              {
                valid: true,
                skipped: true,
                path: file_path.to_s,
                format: info[:format],
                expected_architecture: expected,
                actual_architecture: nil,
                machine_code: nil,
                diagnostics: []
              }
            end
          end
        end

        def verify_file!(file_path, expected_architecture:, strict_elf: false)
          res = verify_file(file_path, expected_architecture: expected_architecture, strict_elf: strict_elf)
          unless res[:valid]
            diag = res[:diagnostics].first
            raise ValidationError.new(diag.summary, diagnostics: res[:diagnostics])
          end
          res
        end

        def verify_directory(directory_path, expected_architecture:, strict_elf: false)
          expected = normalize_architecture(expected_architecture)
          dir = directory_path.to_s
          unless File.directory?(dir)
            return { valid: true, expected_architecture: expected, verified_files: [], diagnostics: [] }
          end

          candidates = collect_binary_candidates(dir)
          verified_files = []
          diagnostics = []

          candidates.each do |file_path|
            res = verify_file(file_path, expected_architecture: expected, strict_elf: strict_elf)
            verified_files << res if res[:format] == :elf || res[:format] == :mach_o || !res[:valid]
            diagnostics.concat(res[:diagnostics]) unless res[:valid]
          end

          {
            valid: diagnostics.empty?,
            expected_architecture: expected,
            verified_files: verified_files,
            diagnostics: diagnostics
          }
        end

        def verify_directory!(directory_path, expected_architecture:, strict_elf: false)
          res = verify_directory(
            directory_path,
            expected_architecture: expected_architecture,
            strict_elf: strict_elf
          )
          unless res[:valid]
            first_diag = res[:diagnostics].first
            raise ValidationError.new(first_diag.summary, diagnostics: res[:diagnostics])
          end
          res
        end

        private

        def collect_binary_candidates(dir)
          patterns = [
            File.join(dir, '**', '*.{so,bundle,node}'),
            File.join(dir, '**', '*.so.*'),
            File.join(dir, 'bootstrap')
          ]
          patterns.flat_map { |pat| Dir.glob(pat) }.uniq.select { |f| File.file?(f) }.sort
        end

        def build_arch_mismatch_diagnostic(file_path:, expected:, actual:, machine_code:)
          target_platform = PLATFORM_MAP[expected] || "linux/#{expected}"
          Diagnostics::Diagnostic.new(
            code: 'VLT-BUILD-ARCH-MISMATCH',
            severity: :error,
            summary: "ELF architecture mismatch in '#{File.basename(file_path.to_s)}': " \
                     "expected '#{expected}', but binary is compiled for '#{actual}' " \
                     "(e_machine: 0x#{machine_code.to_i.to_s(16)}).",
            suggested_action: "Rebuild native extensions or bootstrap binary for '#{expected}' " \
                              "using Docker / QEMU / buildx (--platform #{target_platform}).",
            evidence: {
              'file_path' => file_path.to_s,
              'format' => 'elf',
              'expected_architecture' => expected,
              'actual_architecture' => actual,
              'e_machine' => machine_code
            }
          )
        end
      end
    end

    ElfVerifier = CrossArchVerifier
  end
end
