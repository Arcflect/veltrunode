# frozen_string_literal: true

require 'timeout'
require_relative '../diagnostics/diagnostic'
require_relative '../compiler/cloudformation'
require_relative 'inspectors/efs_inspector'

module Veltrunode
  module AWS
    # マルチ AZ 構成における EFS マウントターゲット健全性確認、
    # AZ 障害シミュレーション、および接続再試行（リトライ）ロジックを提供するモジュール
    class EfsFailoverSimulator
      RECOMMENDED_MIN_AZS = 2

      # 一時的な AZ / NFS / EFS マウント障害として再試行対象とする例外クラス群
      RETRYABLE_ERROR_CLASSES = [
        Errno::ESTALE,
        Errno::ETIMEDOUT,
        Errno::EIO,
        Errno::EHOSTUNREACH,
        Errno::ENETUNREACH,
        Errno::ECONNRESET,
        Errno::ECONNREFUSED,
        Errno::ENOTCONN,
        Errno::EAGAIN,
        Timeout::Error,
        IOError
      ].freeze

      # 即座に失敗させるべき恒久エラー（パーミッション・パス不備・引数不正等）
      NON_RETRYABLE_ERROR_CLASSES = [
        Errno::EACCES,
        Errno::EPERM,
        Errno::ENOENT,
        Errno::ENOSPC,
        Errno::EROFS,
        ArgumentError,
        TypeError,
        NameError
      ].freeze

      # AWS Lambda / EFS API が返す一時的なマウント障害エラー名パターン
      RETRYABLE_MESSAGE_PATTERNS = [
        /EFSMountFailureException/i,
        /EFSMountTimeoutException/i,
        /EFSMountConnectivityException/i,
        /EFSIOException/i,
        /TooManyRequestsException/i,
        /ServiceException/i,
        /Stale file handle/i,
        /Transport endpoint is not connected/i,
        /Connection timed out/i,
        /Host is unreachable/i
      ].freeze

      # 指数バックオフ＋ジッターを備えた接続リトライポリシー
      class RetryPolicy
        VALID_JITTER_MODES = %i[none equal full].freeze

        attr_reader :max_attempts, :base_delay, :max_delay, :backoff_multiplier, :jitter, :max_elapsed_time,
                    :sleeper, :clock

        def initialize(
          max_attempts: 4,
          base_delay: 0.2,
          max_delay: 5.0,
          backoff_multiplier: 2.0,
          jitter: :full,
          max_elapsed_time: nil,
          random_source: nil,
          sleeper: nil,
          clock: nil
        )
          raise ArgumentError, 'max_attempts must be >= 1' unless max_attempts.to_i >= 1
          raise ArgumentError, 'base_delay must be >= 0' if base_delay.to_f.negative?
          raise ArgumentError, 'max_delay must be >= 0' if max_delay.to_f.negative?
          raise ArgumentError, 'backoff_multiplier must be >= 1' if backoff_multiplier.to_f < 1.0

          unless jitter.respond_to?(:call) || VALID_JITTER_MODES.include?(jitter.to_sym)
            raise ArgumentError, "Invalid jitter mode: #{jitter.inspect}"
          end

          @max_attempts = max_attempts.to_i
          @base_delay = base_delay.to_f
          @max_delay = max_delay.to_f
          @backoff_multiplier = backoff_multiplier.to_f
          @jitter = jitter.respond_to?(:call) ? jitter : jitter.to_sym
          @max_elapsed_time = max_elapsed_time&.to_f
          @random_source = random_source || method(:rand)
          @sleeper = sleeper
          @clock = clock
          freeze
        end

        def retryable?(error)
          return false if error.nil?
          return false if NON_RETRYABLE_ERROR_CLASSES.any? { |klass| error.is_a?(klass) }
          return true if RETRYABLE_ERROR_CLASSES.any? { |klass| error.is_a?(klass) }

          msg = "#{error.class.name}: #{error.message}"
          RETRYABLE_MESSAGE_PATTERNS.any? { |pattern| pattern.match?(msg) }
        end

        # attempt (1-indexed: 1回目失敗後の待機を計算) に対するバックオフ秒数を算出
        def delay_for_attempt(attempt)
          exp = @base_delay * (@backoff_multiplier**(attempt - 1))
          capped = [exp, @max_delay].min

          return @jitter.call(capped, attempt).to_f.clamp(0.0, @max_delay) if @jitter.respond_to?(:call)

          case @jitter
          when :none
            capped
          when :equal
            half = capped / 2.0
            half + (@random_source.call.to_f * half)
          when :full
            @random_source.call.to_f * capped
          end
        end
        alias compute_delay delay_for_attempt
      end

      # 単一試行の記録
      class AttemptRecord
        attr_reader :attempt, :az, :mount_target_id, :subnet_id, :status,
                    :error_class, :error_message, :retryable, :delay_before_retry, :elapsed_ms

        def initialize(
          attempt:,
          status:,
          az: nil,
          mount_target_id: nil,
          subnet_id: nil,
          error_class: nil,
          error_message: nil,
          retryable: false,
          delay_before_retry: 0.0,
          elapsed_ms: 0.0
        )
          @attempt = attempt.to_i
          @az = az&.to_s&.freeze
          @mount_target_id = mount_target_id&.to_s&.freeze
          @subnet_id = subnet_id&.to_s&.freeze
          @status = status.to_sym
          @error_class = error_class&.to_s&.freeze
          @error_message = error_message&.to_s&.freeze
          @retryable = retryable ? true : false
          @delay_before_retry = delay_before_retry.to_f
          @elapsed_ms = elapsed_ms.to_f
          freeze
        end

        def succeeded?
          @status == :succeeded
        end

        def failed?
          @status == :failed
        end

        def to_h
          h = {
            'attempt' => @attempt,
            'status' => @status.to_s,
            'elapsed_ms' => @elapsed_ms.round(3)
          }
          h['az'] = @az if @az
          h['mount_target_id'] = @mount_target_id if @mount_target_id
          h['subnet_id'] = @subnet_id if @subnet_id
          h['error_class'] = @error_class if @error_class
          h['error_message'] = @error_message if @error_message
          h['retryable'] = @retryable if failed?
          h['delay_before_retry'] = @delay_before_retry.round(4) if @delay_before_retry.positive?
          h
        end
      end

      # 接続再試行・フェイルオーバー実行結果
      class RetryResult
        attr_reader :value, :attempts, :failed_azs, :recovered_az, :final_error, :exhausted_reason

        def initialize(
          succeeded:,
          attempts:,
          value: nil,
          failed_azs: [],
          recovered_az: nil,
          final_error: nil,
          exhausted_reason: :none
        )
          @succeeded = succeeded ? true : false
          @value = value
          @attempts = attempts.dup.freeze
          @failed_azs = failed_azs.map(&:to_s).uniq.freeze
          @recovered_az = recovered_az&.to_s&.freeze
          @final_error = final_error
          @exhausted_reason = exhausted_reason.to_sym
          freeze
        end

        def succeeded?
          @succeeded
        end

        def failed?
          !@succeeded
        end

        def retry_count
          [@attempts.size - 1, 0].max
        end

        def total_backoff_seconds
          @attempts.sum(&:delay_before_retry)
        end

        def failover_occurred?
          @succeeded && !@failed_azs.empty? && !@recovered_az.nil? && !@failed_azs.include?(@recovered_az)
        end
        alias failed_over? failover_occurred?

        def to_h
          {
            'succeeded' => @succeeded,
            'retry_count' => retry_count,
            'total_attempts' => @attempts.size,
            'failed_azs' => @failed_azs,
            'recovered_az' => @recovered_az,
            'failover_occurred' => failover_occurred?,
            'total_backoff_seconds' => total_backoff_seconds.round(4),
            'exhausted_reason' => @exhausted_reason.to_s,
            'final_error' => @final_error ? "#{@final_error.class}: #{@final_error.message}" : nil,
            'attempts' => @attempts.map(&:to_h)
          }
        end
      end

      # AZ を跨いだ接続再試行・フェイルオーバー実行エンジン
      class ConnectionRetry
        attr_reader :policy

        def initialize(policy: RetryPolicy.new, sleeper: nil, clock: nil)
          @policy = policy
          @sleeper = sleeper || policy.sleeper || method(:sleep)
          @clock = clock || policy.clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        end

        # マルチ AZ マウントターゲット群に対して接続を試行し、
        # 一時障害時に障害 AZ を回避して健全 AZ へフェイルオーバーしながらリトライします。
        def execute(targets:, initial_az: nil)
          ordered_targets = order_targets(Array(targets), initial_az)
          if ordered_targets.empty?
            return RetryResult.new(
              succeeded: false,
              attempts: [],
              exhausted_reason: :no_healthy_az
            )
          end

          attempts = []
          failed_azs = []
          started_at = @clock.call
          last_error = nil

          @policy.max_attempts.times do |idx|
            attempt_no = idx + 1
            target = select_next_target(ordered_targets, failed_azs, idx)
            attempt_started = @clock.call

            begin
              val = yield(target, attempt_no)
              elapsed_ms = (@clock.call - attempt_started) * 1000.0
              attempts << AttemptRecord.new(
                attempt: attempt_no,
                status: :succeeded,
                az: target&.availability_zone,
                mount_target_id: target&.mount_target_id,
                subnet_id: target&.subnet_id,
                elapsed_ms: elapsed_ms
              )
              return RetryResult.new(
                succeeded: true,
                value: val,
                attempts: attempts,
                failed_azs: failed_azs,
                recovered_az: target&.availability_zone,
                exhausted_reason: :none
              )
            rescue StandardError => e
              elapsed_ms = (@clock.call - attempt_started) * 1000.0
              last_error = e
              is_retryable = @policy.retryable?(e)
              failed_azs << target.availability_zone if target&.availability_zone

              delay = 0.0
              exhausted_reason = nil

              if !is_retryable
                exhausted_reason = :non_retryable
              elsif attempt_no >= @policy.max_attempts
                exhausted_reason = :max_attempts
              else
                candidate_delay = @policy.delay_for_attempt(attempt_no)
                if exceeds_timeout_budget?(started_at, candidate_delay)
                  exhausted_reason = :timeout_budget
                else
                  delay = candidate_delay
                end
              end

              attempts << AttemptRecord.new(
                attempt: attempt_no,
                status: :failed,
                az: target&.availability_zone,
                mount_target_id: target&.mount_target_id,
                subnet_id: target&.subnet_id,
                error_class: e.class.name,
                error_message: e.message,
                retryable: is_retryable,
                delay_before_retry: delay,
                elapsed_ms: elapsed_ms
              )

              if exhausted_reason
                return RetryResult.new(
                  succeeded: false,
                  attempts: attempts,
                  failed_azs: failed_azs,
                  final_error: last_error,
                  exhausted_reason: exhausted_reason
                )
              end

              @sleeper.call(delay) if delay.positive?
            end
          end

          RetryResult.new(
            succeeded: false,
            attempts: attempts,
            failed_azs: failed_azs,
            final_error: last_error,
            exhausted_reason: :max_attempts
          )
        end

        # 単一操作（ターゲットリストなし）に対する汎用リトライ実行
        def retry_operation
          placeholder = MountTargetEndpoint.new(
            mount_target_id: 'default',
            subnet_id: 'default',
            availability_zone: 'default'
          )
          execute(targets: [placeholder]) { |_target, attempt_no| yield(attempt_no) }
        end

        private

        def order_targets(targets, initial_az)
          return targets if initial_az.nil? || initial_az.to_s.strip.empty?

          preferred, rest = targets.partition { |t| t.availability_zone == initial_az.to_s }
          preferred + rest
        end

        def select_next_target(ordered_targets, failed_azs, idx)
          untried_healthy = ordered_targets.reject { |t| failed_azs.include?(t.availability_zone) }
          return untried_healthy.first unless untried_healthy.empty?

          ordered_targets[idx % ordered_targets.size]
        end

        def exceeds_timeout_budget?(started_at, next_delay)
          return false if @policy.max_elapsed_time.nil?

          elapsed = @clock.call - started_at
          (elapsed + next_delay) > @policy.max_elapsed_time
        end
      end

      # EFS マウントターゲットのエンドポイント表現
      class MountTargetEndpoint
        attr_reader :mount_target_id, :subnet_id, :availability_zone, :vpc_id,
                    :life_cycle_state, :ip_address, :security_groups

        def initialize(
          mount_target_id:,
          subnet_id:,
          availability_zone:,
          vpc_id: nil,
          life_cycle_state: 'available',
          ip_address: nil,
          security_groups: []
        )
          @mount_target_id = mount_target_id.to_s.freeze
          @subnet_id = subnet_id.to_s.freeze
          @availability_zone = availability_zone.to_s.freeze
          @vpc_id = vpc_id&.to_s&.freeze
          @life_cycle_state = life_cycle_state.to_s.freeze
          @ip_address = ip_address&.to_s&.freeze
          @security_groups = Array(security_groups).map(&:to_s).freeze
          freeze
        end

        def healthy?
          @life_cycle_state == 'available'
        end

        def to_h
          {
            'mount_target_id' => @mount_target_id,
            'subnet_id' => @subnet_id,
            'availability_zone' => @availability_zone,
            'vpc_id' => @vpc_id,
            'life_cycle_state' => @life_cycle_state,
            'healthy' => healthy?,
            'ip_address' => @ip_address,
            'security_groups' => @security_groups
          }.compact
        end
      end

      # マルチ AZ マウントターゲット構成検証レポート
      class TopologyReport
        attr_reader :mount_name, :file_system_id, :vpc_id, :lambda_subnets, :lambda_azs,
                    :mount_targets, :covered_azs, :missing_azs, :unavailable_mount_targets,
                    :lambda_depends_on_mount_targets, :diagnostics

        alias lambda_depends_on_all_mount_targets lambda_depends_on_mount_targets

        def initialize(
          mount_name:,
          mount_targets: [],
          lambda_subnets: [],
          lambda_azs: [],
          covered_azs: [],
          missing_azs: [],
          unavailable_mount_targets: [],
          file_system_id: nil,
          vpc_id: nil,
          lambda_depends_on_mount_targets: true,
          diagnostics: []
        )
          @mount_name = mount_name.to_s.freeze
          @file_system_id = file_system_id&.to_s&.freeze
          @vpc_id = vpc_id&.to_s&.freeze
          @lambda_subnets = Array(lambda_subnets).map(&:to_s).uniq.freeze
          @lambda_azs = Array(lambda_azs).map(&:to_s).uniq.sort.freeze
          @mount_targets = Array(mount_targets).dup.freeze
          @covered_azs = Array(covered_azs).map(&:to_s).uniq.sort.freeze
          @missing_azs = Array(missing_azs).map(&:to_s).uniq.sort.freeze
          @unavailable_mount_targets = Array(unavailable_mount_targets).dup.freeze
          @lambda_depends_on_mount_targets = lambda_depends_on_mount_targets ? true : false
          @diagnostics = Array(diagnostics).dup.freeze
          freeze
        end

        def multi_az?
          @covered_azs.size >= RECOMMENDED_MIN_AZS
        end

        def all_lambda_azs_covered?
          @missing_azs.empty? && !@covered_azs.empty?
        end

        def healthy?
          @diagnostics.none? { |d| d.severity == :error }
        end

        def warnings?
          @diagnostics.any? { |d| d.severity == :warning }
        end

        def redundancy_level
          case @covered_azs.size
          when 0 then :none
          when 1 then :single_az
          when 2 then :multi_az_dual
          else :multi_az_3plus
          end
        end

        def to_h
          {
            'mount_name' => @mount_name,
            'file_system_id' => @file_system_id,
            'vpc_id' => @vpc_id,
            'multi_az' => multi_az?,
            'all_lambda_azs_covered' => all_lambda_azs_covered?,
            'redundancy_level' => redundancy_level.to_s,
            'lambda_subnets' => @lambda_subnets,
            'lambda_azs' => @lambda_azs,
            'covered_azs' => @covered_azs,
            'missing_azs' => @missing_azs,
            'lambda_depends_on_mount_targets' => @lambda_depends_on_mount_targets,
            'mount_targets' => @mount_targets.map(&:to_h),
            'unavailable_mount_targets' => @unavailable_mount_targets.map(&:to_h),
            'diagnostics' => @diagnostics.map(&:to_h)
          }
        end
      end

      # AZ 障害シミュレーション結果レポート
      class OutageSimulationReport
        attr_reader :impaired_azs, :surviving_azs, :surviving_mount_targets,
                    :retry_result, :diagnostics, :recovery_recommendations

        def initialize(
          impaired_azs:,
          surviving_azs:,
          surviving_mount_targets:,
          retry_result:,
          data_integrity_verified: false,
          diagnostics: [],
          recovery_recommendations: []
        )
          @impaired_azs = Array(impaired_azs).map(&:to_s).uniq.sort.freeze
          @surviving_azs = Array(surviving_azs).map(&:to_s).uniq.sort.freeze
          @surviving_mount_targets = Array(surviving_mount_targets).dup.freeze
          @retry_result = retry_result
          @data_integrity_verified = data_integrity_verified ? true : false
          @diagnostics = Array(diagnostics).dup.freeze
          @recovery_recommendations = Array(recovery_recommendations).map(&:to_s).freeze
          freeze
        end

        def failover_capable?
          !@surviving_azs.empty?
        end

        def failover_succeeded?
          @retry_result.succeeded?
        end

        def data_integrity_verified?
          @data_integrity_verified
        end

        def to_h
          {
            'impaired_azs' => @impaired_azs,
            'surviving_azs' => @surviving_azs,
            'failover_capable' => failover_capable?,
            'failover_succeeded' => failover_succeeded?,
            'data_integrity_verified' => data_integrity_verified?,
            'surviving_mount_targets' => @surviving_mount_targets.map(&:to_h),
            'retry_result' => @retry_result.to_h,
            'diagnostics' => @diagnostics.map(&:to_h),
            'recovery_recommendations' => @recovery_recommendations
          }
        end
      end

      class << self
        # CloudFormation テンプレート上のマルチ AZ マウントターゲット展開と Lambda 配線を検証します
        def verify_template_multi_az(application, mount_name: nil, subnet_az_map: {})
          new.verify_template_multi_az(application, mount_name: mount_name, subnet_az_map: subnet_az_map)
        end

        # 実 AWS (またはモック SDK) の EFS マウントターゲット・サブネット構成からマルチ AZ 健全性を検証します
        def verify_aws_topology(application, target_name: nil, efs_client: nil, ec2_client: nil, iam_client: nil)
          new.verify_aws_topology(
            application,
            target_name: target_name,
            efs_client: efs_client,
            ec2_client: ec2_client,
            iam_client: iam_client
          )
        end

        # 指定 AZ に障害を注入し、健全 AZ マウントターゲットへのフェイルオーバーと接続リトライを検証します
        def simulate_az_outage(
          mount_targets:,
          impaired_azs:,
          retry_policy: nil,
          initial_az: nil,
          fault_error: nil,
          failure_error_factory: nil,
          sleeper: nil,
          clock: nil,
          &operation
        )
          new.simulate_az_outage(
            mount_targets: mount_targets,
            impaired_azs: impaired_azs,
            retry_policy: retry_policy,
            initial_az: initial_az,
            fault_error: fault_error,
            failure_error_factory: failure_error_factory,
            sleeper: sleeper,
            clock: clock,
            &operation
          )
        end
      end

      def verify_template_multi_az(application, mount_name: nil, subnet_az_map: {})
        template = Compiler::CloudFormation.compile(application)
        resources = template['Resources'] || {}
        target_mount = resolve_mount(application, mount_name)
        diagnostics = []

        unless target_mount
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-NOT-FOUND',
            severity: :error,
            summary: 'No EFS mount found in application for Multi-AZ verification.',
            suggested_action: 'Define a managed_file_system or efs_mount in Veltrunodefile.'
          )
          return TopologyReport.new(mount_name: mount_name || 'none', diagnostics: diagnostics)
        end

        m_name = target_mount.symbolic_name.to_s
        mt_resources = resources.select { |_id, res| res['Type'] == 'AWS::EFS::MountTarget' }
        az_lookup = subnet_az_map.transform_keys(&:to_s).transform_values(&:to_s)

        endpoints = mt_resources.map do |logical_id, res|
          props = res['Properties'] || {}
          sub = extract_cfn_value(props['SubnetId'])
          az = az_lookup[sub] || "az-for-#{sub}"
          MountTargetEndpoint.new(
            mount_target_id: logical_id,
            subnet_id: sub,
            availability_zone: az,
            security_groups: Array(props['SecurityGroups']).map { |sg| extract_cfn_value(sg) }
          )
        end

        fn_resources = resources.select { |_id, res| res['Type'] == 'AWS::Lambda::Function' }
        lambda_subnets = []
        depends_ok = true

        fn_resources.each_value do |fn_res|
          props = fn_res['Properties'] || {}
          next if Array(props['FileSystemConfigs']).empty?

          vpc_subs = Array(props.dig('VpcConfig', 'SubnetIds')).map { |s| extract_cfn_value(s) }
          lambda_subnets.concat(vpc_subs)

          deps = Array(fn_res['DependsOn']).map(&:to_s)
          mt_resources.each_key do |mt_id|
            depends_ok = false unless deps.include?(mt_id)
          end
        end

        lambda_subnets.uniq!
        lambda_azs = lambda_subnets.map { |s| az_lookup[s] || "az-for-#{s}" }.uniq.sort
        covered_azs = endpoints.map(&:availability_zone).uniq.sort
        missing_azs = lambda_azs - covered_azs

        if endpoints.empty?
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-MOUNT-TARGET',
            severity: :error,
            summary: "No AWS::EFS::MountTarget resources generated for EFS mount '#{m_name}'.",
            suggested_action: 'Specify at least two subnet_ids spanning distinct Availability Zones.',
            evidence: { 'mount_name' => m_name }
          )
        elsif covered_azs.size < RECOMMENDED_MIN_AZS
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-SINGLE-AZ',
            severity: :warning,
            summary: "EFS mount '#{m_name}' only deploys mount targets in #{covered_azs.size} " \
                     "Availability Zone (#{covered_azs.join(', ')}). A single-AZ outage will disrupt EFS access.",
            suggested_action: 'Configure subnet_ids across at least 2 (recommended 3) distinct Availability Zones.',
            evidence: {
              'mount_name' => m_name,
              'covered_azs' => covered_azs,
              'subnet_count' => endpoints.size,
              'recommended_min_azs' => RECOMMENDED_MIN_AZS
            }
          )
        end

        unless missing_azs.empty?
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-MOUNT-TARGET',
            severity: :warning,
            summary: "Lambda subnets span AZs without EFS mount targets: #{missing_azs.join(', ')}.",
            suggested_action: 'Deploy AWS::EFS::MountTarget resources in every AZ where Lambda subnets reside.',
            evidence: { 'lambda_azs' => lambda_azs, 'covered_azs' => covered_azs, 'missing_azs' => missing_azs }
          )
        end

        unless depends_ok
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-MOUNT-TARGET',
            severity: :warning,
            summary: 'One or more Lambda functions are missing CloudFormation DependsOn ' \
                     'references to EFS MountTargets.',
            suggested_action: 'Ensure Lambda functions depend on all AWS::EFS::MountTarget ' \
                              'resources before deployment.',
            evidence: { 'mount_target_logical_ids' => mt_resources.keys }
          )
        end

        TopologyReport.new(
          mount_name: m_name,
          file_system_id: resources.keys.find { |k| resources[k]['Type'] == 'AWS::EFS::FileSystem' },
          mount_targets: endpoints,
          lambda_subnets: lambda_subnets,
          lambda_azs: lambda_azs,
          covered_azs: covered_azs,
          missing_azs: missing_azs,
          lambda_depends_on_mount_targets: depends_ok,
          diagnostics: diagnostics
        )
      end

      def verify_aws_topology(application, target_name: nil, efs_client: nil, ec2_client: nil, iam_client: nil)
        inspector = Inspectors::EfsInspector.new(
          application,
          target_name: target_name,
          efs_client: efs_client,
          ec2_client: ec2_client,
          iam_client: iam_client
        )
        inspector_report = inspector.inspect

        diagnostics = inspector_report.diagnostics.dup
        fs_id = inspector_report.file_system_id
        target_mount = resolve_mount(application, target_name || inspector_report.target_name)
        target_fn = resolve_function(application, target_mount, inspector_report.function_name)

        resolved_efs = efs_client || inspector.send(:resolve_efs_client)
        resolved_ec2 = ec2_client || inspector.send(:resolve_ec2_client)

        raw_mts = fs_id && resolved_efs ? fetch_raw_mount_targets(resolved_efs, fs_id) : []
        raw_subnets = target_fn && resolved_ec2 ? fetch_raw_subnets(resolved_ec2, target_fn) : []

        endpoints = raw_mts.map do |mt|
          MountTargetEndpoint.new(
            mount_target_id: mt.mount_target_id,
            subnet_id: mt.subnet_id,
            availability_zone: mt.availability_zone_name || mt.availability_zone_id || 'unknown',
            vpc_id: mt.vpc_id,
            life_cycle_state: mt.life_cycle_state,
            ip_address: mt.respond_to?(:ip_address) ? mt.ip_address : nil
          )
        end

        healthy_mts, unavailable_mts = endpoints.partition(&:healthy?)

        lambda_subnets = raw_subnets.map(&:subnet_id).compact.uniq
        lambda_azs = raw_subnets.map { |s| s.availability_zone || s.availability_zone_name }.compact.uniq.sort
        healthy_azs = healthy_mts.map(&:availability_zone).uniq.sort
        covered_azs = lambda_azs.empty? ? healthy_azs : (lambda_azs & healthy_azs)
        missing_azs = lambda_azs - covered_azs

        if !unavailable_mts.empty? && !covered_azs.empty?
          impaired = unavailable_mts.map(&:availability_zone).uniq.sort
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-AZ-DEGRADED',
            severity: :warning,
            summary: "EFS mount target degradation detected in AZ(s) #{impaired.join(', ')}; " \
                     "healthy failover AZ(s) remain available: #{covered_azs.join(', ')}.",
            suggested_action: 'Monitor impaired AZ mount targets and route Lambda retries to surviving healthy AZs.',
            evidence: {
              'file_system_id' => fs_id,
              'impaired_azs' => impaired,
              'surviving_azs' => covered_azs,
              'unavailable_mount_target_ids' => unavailable_mts.map(&:mount_target_id)
            }
          )
        elsif !endpoints.empty? && covered_azs.empty?
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-AZ-OUTAGE',
            severity: :error,
            summary: "All EFS mount targets for file system '#{fs_id}' are unavailable across Lambda AZs " \
                     "(#{lambda_azs.join(', ')}).",
            suggested_action: 'Verify AWS Health Dashboard, recreate failed mount targets, or fail over to DR region.',
            evidence: {
              'file_system_id' => fs_id,
              'lambda_azs' => lambda_azs,
              'unavailable_mount_target_ids' => unavailable_mts.map(&:mount_target_id)
            }
          )
        end

        if covered_azs.size == 1 && diagnostics.none? { |d| d.code == 'VLT-EFS-SINGLE-AZ' }
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-SINGLE-AZ',
            severity: :warning,
            summary: "Only 1 healthy Availability Zone (#{covered_azs.first}) has an available EFS mount target.",
            suggested_action: 'Deploy Lambda subnets and EFS mount targets across at least 2 distinct AZs.',
            evidence: { 'file_system_id' => fs_id, 'covered_azs' => covered_azs }
          )
        end

        TopologyReport.new(
          mount_name: inspector_report.target_name,
          file_system_id: fs_id,
          vpc_id: raw_subnets.first&.vpc_id || endpoints.first&.vpc_id,
          mount_targets: endpoints,
          lambda_subnets: lambda_subnets,
          lambda_azs: lambda_azs,
          covered_azs: covered_azs,
          missing_azs: missing_azs,
          unavailable_mount_targets: unavailable_mts,
          diagnostics: diagnostics.uniq { |d| [d.code, d.severity, d.summary] }
        )
      end

      def simulate_az_outage(
        mount_targets:,
        impaired_azs:,
        retry_policy: nil,
        initial_az: nil,
        fault_error: nil,
        failure_error_factory: nil,
        sleeper: nil,
        clock: nil,
        &operation
      )
        endpoints = Array(mount_targets).map { |mt| coerce_endpoint(mt) }
        impaired_set = Array(impaired_azs).map(&:to_s).uniq
        configured_azs = endpoints.map(&:availability_zone).uniq.sort
        surviving_mts = endpoints.select { |mt| mt.healthy? && !impaired_set.include?(mt.availability_zone) }
        surviving_azs = surviving_mts.map(&:availability_zone).uniq.sort

        simulated_endpoints = endpoints.map do |mt|
          if impaired_set.include?(mt.availability_zone) && mt.healthy?
            MountTargetEndpoint.new(
              mount_target_id: mt.mount_target_id,
              subnet_id: mt.subnet_id,
              availability_zone: mt.availability_zone,
              vpc_id: mt.vpc_id,
              life_cycle_state: 'impaired',
              ip_address: mt.ip_address,
              security_groups: mt.security_groups
            )
          else
            mt
          end
        end

        policy = retry_policy || RetryPolicy.new(max_attempts: [endpoints.size + 1, 3].max, jitter: :none)
        effective_sleeper = sleeper || policy.sleeper || ->(_sec) {}
        runner = ConnectionRetry.new(policy: policy, sleeper: effective_sleeper, clock: clock || policy.clock)

        shared_store = {}
        start_az = initial_az&.to_s || impaired_set.first || configured_azs.first

        retry_result = runner.execute(targets: simulated_endpoints, initial_az: start_az) do |target, attempt_no|
          is_impaired = !target.healthy? || impaired_set.include?(target.availability_zone)

          if operation
            if operation.arity == 3
              operation.call(target, attempt_no, is_impaired)
            else
              operation.call(target, attempt_no)
            end
          else
            resolved_err = failure_error_factory ? failure_error_factory.call(target) : fault_error
            default_efs_failover_probe(target, is_impaired, shared_store, resolved_err)
          end
        end

        data_ok = if retry_result.succeeded? && retry_result.value.is_a?(Hash) &&
                     retry_result.value.key?(:integrity_verified)
                    retry_result.value[:integrity_verified] ? true : false
                  else
                    retry_result.succeeded?
                  end

        diagnostics = build_outage_diagnostics(
          configured_azs: configured_azs,
          impaired_azs: impaired_set,
          surviving_azs: surviving_azs,
          retry_result: retry_result
        )
        recommendations = build_recovery_recommendations(
          configured_azs: configured_azs,
          impaired_azs: impaired_set,
          surviving_azs: surviving_azs,
          retry_result: retry_result
        )

        OutageSimulationReport.new(
          impaired_azs: impaired_set,
          surviving_azs: surviving_azs,
          surviving_mount_targets: surviving_mts,
          retry_result: retry_result,
          data_integrity_verified: data_ok,
          diagnostics: diagnostics,
          recovery_recommendations: recommendations
        )
      end

      private

      def default_efs_failover_probe(target, is_impaired, shared_store, custom_error)
        if is_impaired
          err = custom_error || Errno::ESTALE.new(
            "Mount target #{target.mount_target_id} in impaired AZ #{target.availability_zone} is unreachable"
          )
          raise err
        end

        probe_key = 'failover_probe'
        payload = "verified-on-#{target.availability_zone}-#{target.mount_target_id}"
        shared_store[probe_key] = payload
        read_back = shared_store[probe_key]

        {
          az: target.availability_zone,
          mount_target_id: target.mount_target_id,
          subnet_id: target.subnet_id,
          written: payload,
          read: read_back,
          integrity_verified: read_back == payload
        }
      end

      def build_outage_diagnostics(configured_azs:, impaired_azs:, surviving_azs:, retry_result:)
        diagnostics = []

        if configured_azs.size < RECOMMENDED_MIN_AZS
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-SINGLE-AZ',
            severity: :warning,
            summary: "EFS configuration only covers #{configured_azs.size} AZ (#{configured_azs.join(', ')}); " \
                     'cannot withstand a single-AZ outage.',
            suggested_action: 'Deploy EFS mount targets and Lambda subnets across at least 2 (recommended 3) AZs.',
            evidence: { 'configured_azs' => configured_azs }
          )
        end

        if retry_result.succeeded? && !impaired_azs.empty?
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-AZ-DEGRADED',
            severity: :warning,
            summary: "AZ outage in #{impaired_azs.join(', ')} handled via failover to " \
                     "#{retry_result.recovered_az} after #{retry_result.retry_count} retry(ies).",
            suggested_action: 'Monitor AWS Health for impaired AZ recovery and keep remaining healthy AZs active.',
            evidence: {
              'impaired_azs' => impaired_azs,
              'surviving_azs' => surviving_azs,
              'recovered_az' => retry_result.recovered_az,
              'retry_count' => retry_result.retry_count
            }
          )
        elsif retry_result.failed?
          diagnostics << Diagnostics::Diagnostic.new(
            code: 'VLT-EFS-AZ-OUTAGE',
            severity: :error,
            summary: "EFS failover failed during outage in #{impaired_azs.join(', ')} " \
                     "(reason: #{retry_result.exhausted_reason}, attempts: #{retry_result.attempts.size}).",
            suggested_action: 'Verify surviving AZ mount targets, review retry budget/Lambda timeout, ' \
                              'or activate cross-region EFS DR replication.',
            evidence: {
              'impaired_azs' => impaired_azs,
              'surviving_azs' => surviving_azs,
              'exhausted_reason' => retry_result.exhausted_reason.to_s,
              'attempts' => retry_result.attempts.size
            }
          )
        end

        diagnostics
      end

      def build_recovery_recommendations(configured_azs:, impaired_azs:, surviving_azs:, retry_result:)
        recs = []
        if configured_azs.size < 3
          recs << 'Deploy Lambda subnets and EFS mount targets across 3 AZs for optimal single-AZ failover headroom.'
        end
        if retry_result.failed? && retry_result.exhausted_reason == :non_retryable
          recs << 'Inspect POSIX permissions (UID/GID), Access Point RootDirectory, and IAM policy; ' \
                  'non-retryable errors must not be masked by retries.'
        elsif retry_result.failed? && retry_result.exhausted_reason == :timeout_budget
          recs << 'Increase Lambda timeout or tune retry base_delay/max_delay so failover completes within timeout.'
        elsif retry_result.failed? && surviving_azs.empty?
          recs << 'All configured AZ mount targets are unavailable. Activate cross-region EFS replication DR failover.'
        elsif retry_result.failover_occurred?
          recs << "Failover to #{retry_result.recovered_az} succeeded; exclude impaired AZ(s) " \
                  "(#{impaired_azs.join(', ')}) from Lambda VpcConfig if the AZ outage is prolonged."
        end
        if retry_result.failed? && surviving_azs.empty? && retry_result.exhausted_reason == :timeout_budget
          recs << 'All configured AZ mount targets are unavailable. Activate cross-region EFS replication DR failover.'
        end
        recs << 'Use atomic write-then-rename (temp file + File.rename) on EFS ' \
                'so retried Lambda executions stay idempotent.'
        recs
      end

      def resolve_mount(application, mount_name)
        mounts = application.respond_to?(:mounts) ? Array(application.mounts) : []
        return mounts.first if mount_name.nil? || mount_name.to_s.strip.empty?

        mounts.find { |m| m.symbolic_name.to_s == mount_name.to_s }
      end

      def resolve_function(application, mount, function_name)
        functions = application.respond_to?(:functions) ? Array(application.functions) : []
        if function_name && !function_name.to_s.strip.empty?
          found = functions.find { |f| f.logical_name.to_s == function_name.to_s }
          return found if found
        end
        return nil unless mount

        functions.find { |f| Array(f.mounts).map(&:to_s).include?(mount.symbolic_name.to_s) }
      end

      def fetch_raw_mount_targets(efs_client, fs_id)
        efs_client.describe_mount_targets(file_system_id: fs_id).mount_targets || []
      rescue StandardError
        []
      end

      def fetch_raw_subnets(ec2_client, function)
        vpc_ref = function.respond_to?(:vpc_reference) ? function.vpc_reference : nil
        return [] unless vpc_ref.is_a?(Hash)

        sub_ids = vpc_ref[:subnet_ids] || vpc_ref['subnet_ids'] || []
        return [] if sub_ids.empty?

        ec2_client.describe_subnets(subnet_ids: sub_ids).subnets || []
      rescue StandardError
        []
      end

      def coerce_endpoint(mt)
        return mt if mt.is_a?(MountTargetEndpoint)

        if mt.is_a?(Hash)
          MountTargetEndpoint.new(
            mount_target_id: mt[:mount_target_id] || mt['mount_target_id'] || 'fsmt-unknown',
            subnet_id: mt[:subnet_id] || mt['subnet_id'] || 'subnet-unknown',
            availability_zone: mt[:availability_zone] || mt['availability_zone'] ||
                               mt[:availability_zone_name] || mt['availability_zone_name'] || 'unknown',
            vpc_id: mt[:vpc_id] || mt['vpc_id'],
            life_cycle_state: mt[:life_cycle_state] || mt['life_cycle_state'] || 'available',
            ip_address: mt[:ip_address] || mt['ip_address'],
            security_groups: mt[:security_groups] || mt['security_groups'] || []
          )
        else
          az_name = mt.respond_to?(:availability_zone_name) ? mt.availability_zone_name : mt.availability_zone
          MountTargetEndpoint.new(
            mount_target_id: mt.mount_target_id,
            subnet_id: mt.subnet_id,
            availability_zone: az_name,
            vpc_id: mt.respond_to?(:vpc_id) ? mt.vpc_id : nil,
            life_cycle_state: mt.respond_to?(:life_cycle_state) ? mt.life_cycle_state : 'available'
          )
        end
      end

      def extract_cfn_value(val)
        if val.is_a?(Hash) && val['Ref']
          val['Ref'].to_s
        else
          val.to_s
        end
      end
    end
  end
end
