# frozen_string_literal: true

require 'fileutils'
require 'securerandom'

module Veltrunode
  module Local
    # EFS Access Point の POSIX UID/GID・ルートディレクトリパーミッション設定の抽出と、
    # ローカル環境／NFS コンテナにおけるファイルパーミッション動作を検証するチェッカー。
    class PosixPermissionChecker
      DEFAULT_UID = 1000
      DEFAULT_GID = 1000
      DEFAULT_PERMISSIONS = '0755'

      # 単一 EFS マウントの POSIX 仕様を表す不変データ構造
      PosixSpec = Struct.new(
        :uid,
        :gid,
        :secondary_gids,
        :root_path,
        :owner_uid,
        :owner_gid,
        :permissions,
        keyword_init: true
      ) do
        def mode_int
          PosixPermissionChecker.parse_mode(permissions)
        end

        def mode_octal
          format('%<mode>04o', mode: mode_int)
        end

        def to_h
          {
            'uid' => uid,
            'gid' => gid,
            'secondary_gids' => Array(secondary_gids),
            'root_path' => root_path,
            'owner_uid' => owner_uid,
            'owner_gid' => owner_gid,
            'permissions' => mode_octal
          }
        end
      end

      # POSIX アクセス評価結果（標準 Unix パーミッション判定）
      AccessDecision = Struct.new(
        :readable,
        :writable,
        :executable,
        :matched_class,
        :effective_bits,
        :uid,
        :gid,
        :owner_uid,
        :owner_gid,
        :mode,
        keyword_init: true
      ) do
        def readable?
          readable
        end

        def writable?
          writable
        end

        def executable?
          executable
        end

        def read_write?
          readable && writable
        end

        def to_h
          {
            'readable' => readable,
            'writable' => writable,
            'executable' => executable,
            'matched_class' => matched_class.to_s,
            'effective_bits' => effective_bits,
            'uid' => uid,
            'gid' => gid,
            'owner_uid' => owner_uid,
            'owner_gid' => owner_gid,
            'mode' => format('%<mode>04o', mode: mode)
          }
        end
      end

      # ディレクトリ／マウント検証結果
      VerificationResult = Struct.new(
        :mount_name,
        :lambda_path,
        :host_dir,
        :posix_spec,
        :access_decision,
        :checks,
        :passed,
        :errors,
        :warnings,
        keyword_init: true
      ) do
        def passed?
          passed
        end

        def to_h
          {
            'mount_name' => mount_name,
            'lambda_path' => lambda_path,
            'host_dir' => host_dir,
            'posix' => posix_spec.to_h,
            'access' => access_decision.to_h,
            'checks' => checks,
            'passed' => passed,
            'errors' => errors,
            'warnings' => warnings
          }
        end
      end

      class << self
        # EfsMount / ManagedAccessPoint / Hash から PosixSpec を抽出する
        def extract_spec(mount, override_uid: nil, override_gid: nil)
          map = mount.respond_to?(:managed_access_point) ? mount.managed_access_point : nil
          raw_posix = mount.respond_to?(:posix_expectations) ? mount.posix_expectations : nil
          posix_exp = raw_posix.is_a?(Hash) ? raw_posix : {}

          posix_user = extract_posix_user(map, posix_exp)
          creation = extract_creation_info(map, posix_exp)

          uid = normalize_int(override_uid) || posix_user[:uid] || DEFAULT_UID
          gid = normalize_int(override_gid) || posix_user[:gid] || DEFAULT_GID
          secondary_gids = Array(posix_user[:secondary_gids]).map(&:to_i).uniq

          owner_uid = creation[:owner_uid] || uid
          owner_gid = creation[:owner_gid] || gid
          permissions = normalize_permissions(creation[:permissions] || DEFAULT_PERMISSIONS)
          root_path = extract_root_path(map, mount)

          PosixSpec.new(
            uid: uid,
            gid: gid,
            secondary_gids: secondary_gids.freeze,
            root_path: root_path.freeze,
            owner_uid: owner_uid,
            owner_gid: owner_gid,
            permissions: permissions.freeze
          )
        end

        # 8進文字列または整数をパーミッション整数 (0o000..0o7777) へ変換
        def parse_mode(value)
          return value.to_i & 0o7777 if value.is_a?(Integer)

          str = value.to_s.strip
          return 0o755 if str.empty?

          Integer(str, 8) & 0o7777
        rescue ArgumentError
          raise ArgumentError, "Invalid POSIX permissions mode '#{value}'. Expected octal string (e.g. '0755')."
        end

        # 標準 POSIX パーミッション規則に基づき、指定ユーザーが対象パスへアクセス可能かを判定
        def evaluate_access(uid:, gid:, owner_uid:, owner_gid:, mode:, secondary_gids: [])
          u = uid.to_i
          g = gid.to_i
          sec = Array(secondary_gids).map(&:to_i)
          o_uid = owner_uid.to_i
          o_gid = owner_gid.to_i
          m = parse_mode(mode)

          if u.zero?
            return AccessDecision.new(
              readable: true,
              writable: true,
              executable: true,
              matched_class: :root,
              effective_bits: 7,
              uid: u,
              gid: g,
              owner_uid: o_uid,
              owner_gid: o_gid,
              mode: m
            )
          end

          matched_class, bits = if u == o_uid
                                  [:owner, (m >> 6) & 0o7]
                                elsif g == o_gid || sec.include?(o_gid)
                                  [:group, (m >> 3) & 0o7]
                                else
                                  [:other, m & 0o7]
                                end

          AccessDecision.new(
            readable: (bits & 0o4).nonzero? ? true : false,
            writable: (bits & 0o2).nonzero? ? true : false,
            executable: (bits & 0o1).nonzero? ? true : false,
            matched_class: matched_class,
            effective_bits: bits,
            uid: u,
            gid: g,
            owner_uid: o_uid,
            owner_gid: o_gid,
            mode: m
          )
        end

        # ローカルディレクトリに対してパーミッション適用・読み書き・モード整合性を検証する
        def verify_directory(host_dir:, mount_name:, lambda_path:, posix_spec:, apply_mode: false)
          checks = []
          errors = []
          warnings = []

          FileUtils.mkdir_p(host_dir)
          File.chmod(posix_spec.mode_int, host_dir) if apply_mode

          decision = evaluate_access(
            uid: posix_spec.uid,
            gid: posix_spec.gid,
            secondary_gids: posix_spec.secondary_gids,
            owner_uid: posix_spec.owner_uid,
            owner_gid: posix_spec.owner_gid,
            mode: posix_spec.mode_int
          )

          # 1. ディレクトリ存在とパーミッションモード確認
          stat = File.stat(host_dir)
          actual_mode = stat.mode & 0o777
          expected_mode = posix_spec.mode_int & 0o777
          mode_ok = actual_mode == expected_mode
          checks << {
            'name' => 'directory_mode',
            'passed' => mode_ok,
            'expected' => format('%<mode>04o', mode: expected_mode),
            'actual' => format('%<mode>04o', mode: actual_mode)
          }
          unless mode_ok
            warnings << "Directory mode is #{format('%<mode>04o', mode: actual_mode)} " \
                        "(expected #{format('%<mode>04o', mode: expected_mode)})."
          end

          # 2. POSIX UID/GID 権限モデルによるアクセス可否チェック
          posix_rw_ok = decision.readable? && decision.writable? && decision.executable?
          checks << {
            'name' => 'posix_access_policy',
            'passed' => posix_rw_ok,
            'matched_class' => decision.matched_class.to_s,
            'uid' => posix_spec.uid,
            'gid' => posix_spec.gid,
            'owner_uid' => posix_spec.owner_uid,
            'owner_gid' => posix_spec.owner_gid,
            'readable' => decision.readable?,
            'writable' => decision.writable?,
            'executable' => decision.executable?
          }
          unless posix_rw_ok
            errors << "POSIX user #{posix_spec.uid}:#{posix_spec.gid} lacks full rwx access to " \
                      "#{lambda_path} (owner #{posix_spec.owner_uid}:#{posix_spec.owner_gid}, " \
                      "mode #{posix_spec.mode_octal}, class=#{decision.matched_class})."
          end

          # 3. 実ファイルシステムでの作成・読み込み・パーミッション変更・削除テスト
          io_ok, io_error = run_filesystem_probe(host_dir, expected_writable: decision.writable?)
          checks << {
            'name' => 'filesystem_io_probe',
            'passed' => io_ok,
            'detail' => io_error || 'Created, verified, and removed probe file cleanly.'
          }
          errors << io_error unless io_ok

          VerificationResult.new(
            mount_name: mount_name.to_s,
            lambda_path: lambda_path.to_s,
            host_dir: host_dir.to_s,
            posix_spec: posix_spec,
            access_decision: decision,
            checks: checks,
            passed: errors.empty?,
            errors: errors,
            warnings: warnings
          )
        end

        # Docker コンテナ内で指定 POSIX UID/GID による NFS マウント I/O 検証を実行するためのシェルコマンドを生成
        def container_probe_script(lambda_path:, expected_uid:, expected_gid:)
          probe_file = "#{lambda_path}/.veltrunode_posix_probe_$$"
          [
            'set -e',
            'ACTUAL_UID=$(id -u); ACTUAL_GID=$(id -g)',
            "if [ \"$ACTUAL_UID\" != \"#{expected_uid}\" ] || [ \"$ACTUAL_GID\" != \"#{expected_gid}\" ]; then " \
            'echo "UID/GID mismatch: got ${ACTUAL_UID}:${ACTUAL_GID}, expected ' \
            "#{expected_uid}:#{expected_gid}\" >&2; " \
            'exit 1; fi',
            "printf 'veltrunode-posix-ok' > #{probe_file}",
            "STAT_INFO=$(stat -c '%u:%g:%a' #{probe_file})",
            "CONTENT=$(cat #{probe_file})",
            "rm -f #{probe_file}",
            "printf '{\"uid\":%s,\"gid\":%s,\"stat\":\"%s\",\"content\":\"%s\"}\\n' " \
            '"$ACTUAL_UID" "$ACTUAL_GID" "$STAT_INFO" "$CONTENT"'
          ].join('; ')
        end

        private

        def extract_posix_user(map, posix_exp)
          src = if map.respond_to?(:posix_user) && map.posix_user.is_a?(Hash) && !map.posix_user.empty?
                  map.posix_user
                else
                  posix_exp
                end
          {
            uid: normalize_int(src[:uid] || src['uid'] || src['Uid']),
            gid: normalize_int(src[:gid] || src['gid'] || src['Gid']),
            secondary_gids: src[:secondary_gids] || src['secondary_gids'] || src['SecondaryGids'] || []
          }
        end

        def extract_creation_info(map, posix_exp)
          src = if map.respond_to?(:creation_info) && map.creation_info.is_a?(Hash) && !map.creation_info.empty?
                  map.creation_info
                else
                  posix_exp
                end
          {
            owner_uid: normalize_int(src[:owner_uid] || src['owner_uid'] || src['OwnerUid']),
            owner_gid: normalize_int(src[:owner_gid] || src['owner_gid'] || src['OwnerGid']),
            permissions: src[:permissions] || src['permissions'] || src['Permissions']
          }
        end

        def extract_root_path(map, mount)
          if map.respond_to?(:root_directory_path) && map.root_directory_path && !map.root_directory_path.to_s.empty?
            return map.root_directory_path.to_s
          end

          name = mount.respond_to?(:symbolic_name) ? mount.symbolic_name.to_s : 'shared'
          "/#{name.gsub(/[^a-zA-Z0-9._-]/, '_')}"
        end

        def normalize_int(value)
          return nil if value.nil? || value.to_s.strip.empty?

          Integer(value.to_s.strip, 10)
        rescue ArgumentError
          nil
        end

        def normalize_permissions(value)
          format('%<mode>04o', mode: parse_mode(value))
        end

        def run_filesystem_probe(host_dir, expected_writable:)
          probe_path = File.join(host_dir, ".veltrunode_posix_probe_#{SecureRandom.hex(6)}")
          if expected_writable
            File.write(probe_path, 'veltrunode-posix-probe')
            content = File.read(probe_path)
            File.delete(probe_path)
            return [true, nil] if content == 'veltrunode-posix-probe'

            [false, "Probe file content mismatch in #{host_dir}."]
          else
            # 読み取り専用権限を期待している場合はディレクトリが stat / entries できるかを確認
            Dir.exist?(host_dir) ? [true, nil] : [false, "Mount directory does not exist: #{host_dir}"]
          end
        rescue Errno::EACCES => e
          expected_writable ? [false, "Permission denied writing to #{host_dir}: #{e.message}"] : [true, nil]
        rescue StandardError => e
          [false, "Filesystem probe failed in #{host_dir}: #{e.message}"]
        ensure
          File.delete(probe_path) if probe_path && File.exist?(probe_path)
        end
      end
    end
  end
end
