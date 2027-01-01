# frozen_string_literal: true

require 'json'
require_relative 'build'
require_relative 'compiler'
require_relative 'generator'
require_relative 'scaffold'
require_relative 'lsp'
require_relative 'runner'
require_relative 'local'
require_relative 'dev'
require_relative 'aws'
require_relative 'iam'
require_relative 'compliance'
require_relative 'security'
require_relative 'deploy'
require_relative 'destroy'
require_relative 'cli/json_formatter'
require_relative 'cli/completion_resolver'
require_relative 'cli/completion_generator'

module Veltrunode
  class CLI
    # 終了コード体系の定義
    EXIT_SUCCESS = 0
    EXIT_DRIFT_DETECTED = 1
    EXIT_INVALID_INPUT = 2
    EXIT_VALIDATION_FAILED = 3
    EXIT_AWS_AUTH_FAILED = 4
    EXIT_BUILD_FAILED = 5
    EXIT_PLAN_FAILED = 6
    EXIT_DEPLOY_FAILED = 7
    EXIT_POLICY_VIOLATION = 8

    def self.start(argv)
      exit_code = Router.run(argv)
      exit exit_code
    end

    class Router
      def self.run(argv)
        new(argv).run
      end

      def initialize(argv)
        @argv = argv.dup
        @options = {
          format: :text,
          file: 'Veltrunodefile',
          aws: false,
          runtime: 'ruby',
          count: 10,
          follow: true,
          period: '24h',
          color: ENV.fetch('NO_COLOR', '').empty?,
          context_lines: 3,
          port: 3000,
          host: '127.0.0.1',
          watch: true,
          env_files: [],
          oidc_branches: [],
          oidc_environments: [],
          oidc_tags: [],
          oidc_thumbprints: [],
          oidc_create_provider: true,
          mock_attrs: [],
          mock_queries: [],
          mock_path_params: [],
          mock_headers: [],
          mock_params: [],
          console_requires: []
        }
        @current_command = nil
      end

      def run
        parse_global_options!

        if @options[:version]
          print_version
          return EXIT_SUCCESS
        end

        if @options[:help] || @argv.empty?
          print_help
          return EXIT_SUCCESS
        end

        # コマンドのディスパッチ
        if match_command?('init')
          execute_init
        elsif match_command?('validate')
          execute_validate
        elsif match_command?('build')
          execute_build
        elsif match_command?('plan')
          execute_plan
        elsif match_command?('diff')
          execute_diff
        elsif match_command?('deploy')
          execute_deploy
        elsif match_command?('invoke local')
          execute_invoke_local
        elsif match_command?('dev')
          execute_dev
        elsif match_command?('destroy')
          execute_destroy
        elsif match_command?('efs verify')
          execute_efs_verify
        elsif match_command?('efs quota')
          execute_efs_quota
        elsif match_command?('efs bench')
          execute_efs_bench
        elsif match_command?('efs cost') || match_command?('efs simulate') || match_command?('efs lifecycle-cost')
          execute_efs_cost
        elsif match_command?('vpc verify') || match_command?('vpc check')
          execute_vpc_verify
        elsif match_command?('layer inspect')
          execute_layer_inspect
        elsif match_command?('layer tree')
          execute_layer_tree
        elsif match_command?('layer prune') || match_command?('layer cleanup')
          execute_layer_prune
        elsif match_command?('cache prune') || match_command?('cache clean')
          execute_cache_prune
        elsif match_command?('schedule preview')
          execute_schedule_preview
        elsif match_command?('tail')
          execute_tail
        elsif match_command?('metrics')
          execute_metrics
        elsif match_command?('drift detect') || match_command?('drift')
          execute_drift_detect
        elsif match_command?('iam infer') || match_command?('iam audit')
          execute_iam_infer
        elsif match_command?('guardrails check') || match_command?('scp check')
          execute_guardrails_check
        elsif match_command?('guardrails init') || match_command?('scp init')
          execute_guardrails_init
        elsif match_command?('oidc setup') || match_command?('oidc')
          execute_oidc_setup
        elsif match_command?('compliance report') || match_command?('compliance check') ||
              match_command?('compliance audit') || match_command?('compliance')
          execute_compliance
        elsif match_command?('local efs start')
          execute_local_efs_start
        elsif match_command?('local efs stop')
          execute_local_efs_stop
        elsif match_command?('local efs status')
          execute_local_efs_status
        elsif match_command?('local efs verify')
          execute_local_efs_verify
        elsif match_command?('tune')
          execute_tune
        elsif match_command?('bench arch') || match_command?('graviton compare') ||
              match_command?('graviton') || match_command?('compare arch')
          execute_graviton_compare
        elsif match_command?('__complete') || match_command?('completion candidates')
          execute_dynamic_complete
        elsif match_command?('completion')
          execute_completion
        elsif match_command?('cost estimate') || match_command?('cost diff') || match_command?('cost')
          execute_cost_estimate
        elsif match_command?('mock event') || match_command?('mock')
          execute_mock_event
        elsif match_command?('console') || match_command?('repl')
          execute_console
        elsif match_command?('scaffold')
          execute_scaffold
        elsif match_command?('lsp') || match_command?('language-server')
          execute_lsp
        elsif match_command?('scan')
          execute_scan
        else
          handle_unknown_command(@argv.join(' '))
        end
      rescue StandardError => e
        exit_code = e.respond_to?(:exit_code) ? e.exit_code : EXIT_INVALID_INPUT
        diags = e.respond_to?(:diagnostics) ? e.diagnostics : []
        handle_error(e.message, exit_code, diagnostics: diags)
      end

      private

      def parse_global_options!
        # --format オプションの抽出
        if (idx = @argv.index('--format'))
          if (val = @argv[idx + 1])
            @options[:format] = val.to_sym
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--format=') })
          @options[:format] = @argv[idx].split('=', 2)[1].to_sym
          @argv.delete_at(idx)
        end

        # --file オプションの抽出
        if (idx = @argv.index('--file'))
          if (val = @argv[idx + 1])
            @options[:file] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--file=') })
          @options[:file] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --no-cache フラグの抽出
        if @argv.include?('--no-cache')
          @options[:no_cache] = true
          @argv.delete('--no-cache')
        end

        # --no-docker フラグの抽出
        if @argv.include?('--no-docker')
          @options[:no_docker] = true
          @argv.delete('--no-docker')
        end

        # --aws フラグの抽出
        if @argv.include?('--aws')
          @options[:aws] = true
          @argv.delete('--aws')
        end

        # --event オプションの抽出
        if (idx = @argv.index('--event'))
          if (val = @argv[idx + 1])
            @options[:event] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--event=') })
          @options[:event] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --runtime オプションの抽出
        if (idx = @argv.index('--runtime'))
          if (val = @argv[idx + 1])
            @options[:runtime] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--runtime=') })
          @options[:runtime] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --bucket オプションの抽出
        if (idx = @argv.index('--bucket'))
          if (val = @argv[idx + 1])
            @options[:bucket] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--bucket=') })
          @options[:bucket] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --count オプションの抽出
        if (idx = @argv.index('--count'))
          if (val = @argv[idx + 1])
            @options[:count] = val
            @options[:count_explicit] = true
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--count=') })
          @options[:count] = @argv[idx].split('=', 2)[1]
          @options[:count_explicit] = true
          @argv.delete_at(idx)
        end

        # --yes フラグの抽出
        if @argv.include?('--yes') || @argv.include?('-y')
          @options[:yes] = true
          @options[:confirm] = true
          @argv.delete('--yes')
          @argv.delete('-y')
        end

        # --confirm フラグの抽出
        if @argv.include?('--confirm')
          @options[:confirm] = true
          @argv.delete('--confirm')
        end

        # --dry-run フラグの抽出
        if @argv.include?('--dry-run')
          @options[:dry_run] = true
          @argv.delete('--dry-run')
        end

        # --retain オプションの抽出
        if (idx = @argv.index('--retain'))
          if (val = @argv[idx + 1])
            @options[:retain] = val.to_i
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--retain=') })
          @options[:retain] = @argv[idx].split('=', 2)[1].to_i
          @argv.delete_at(idx)
        end

        # --max-size-mb オプションの抽出
        if (idx = @argv.index('--max-size-mb'))
          if (val = @argv[idx + 1])
            @options[:max_size_mb] = val.to_f
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--max-size-mb=') })
          @options[:max_size_mb] = @argv[idx].split('=', 2)[1].to_f
          @argv.delete_at(idx)
        end

        # --prune-after-days / --days オプションの抽出
        if (idx = @argv.index('--prune-after-days') || @argv.index('--days'))
          if (val = @argv[idx + 1])
            @options[:prune_after_days] = val.to_f
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--prune-after-days=', '--days=') })
          @options[:prune_after_days] = @argv[idx].split('=', 2)[1].to_f
          @argv.delete_at(idx)
        end

        # --filter-pattern オプションの抽出
        if (idx = @argv.index('--filter-pattern'))
          if (val = @argv[idx + 1])
            @options[:filter_pattern] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--filter-pattern=') })
          @options[:filter_pattern] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --since オプションの抽出
        if (idx = @argv.index('--since'))
          if (val = @argv[idx + 1])
            @options[:since] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--since=') })
          @options[:since] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --follow / --no-follow フラグの抽出
        if @argv.include?('--no-follow')
          @options[:follow] = false
          @argv.delete('--no-follow')
        elsif @argv.include?('--follow')
          @options[:follow] = true
          @argv.delete('--follow')
        end

        # --region オプションの抽出
        if (idx = @argv.index('--region'))
          if (val = @argv[idx + 1])
            @options[:region] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--region=') })
          @options[:region] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --stage オプションの抽出
        if (idx = @argv.index('--stage'))
          if (val = @argv[idx + 1])
            @options[:stage] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--stage=') })
          @options[:stage] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --active-stage オプションの抽出 (Blue/Green)
        if (idx = @argv.index('--active-stage'))
          if (val = @argv[idx + 1])
            @options[:active_stage] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--active-stage=') })
          @options[:active_stage] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --no-prune / --keep-old フラグの抽出 (Blue/Green)
        if @argv.include?('--no-prune') || @argv.include?('--keep-old')
          @options[:no_prune] = true
          @argv.delete('--no-prune')
          @argv.delete('--keep-old')
        end

        # --skip-hooks / --no-hooks フラグの抽出 (Deploy Hooks)
        if @argv.include?('--skip-hooks') || @argv.include?('--no-hooks')
          @options[:skip_hooks] = true
          @argv.delete('--skip-hooks')
          @argv.delete('--no-hooks')
        end

        # --no-rollback フラグの抽出 (Deploy Hooks)
        if @argv.include?('--no-rollback')
          @options[:no_rollback] = true
          @argv.delete('--no-rollback')
        end

        # --rollback-webhook オプションの抽出 (Rollback Alerting)
        if (idx = @argv.index('--rollback-webhook'))
          if (val = @argv[idx + 1])
            @options[:rollback_webhook] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--rollback-webhook=') })
          @options[:rollback_webhook] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --rollback-sns オプションの抽出 (Rollback Alerting)
        if (idx = @argv.index('--rollback-sns'))
          if (val = @argv[idx + 1])
            @options[:rollback_sns] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--rollback-sns=') })
          @options[:rollback_sns] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --stack オプションの抽出 (Multi-Stack)
        if (idx = @argv.index('--stack'))
          if (val = @argv[idx + 1])
            @options[:stack] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--stack=') })
          @options[:stack] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --fail-on-drift フラグの抽出 (Drift Detection)
        if @argv.include?('--fail-on-drift')
          @options[:fail_on_drift] = true
          @argv.delete('--fail-on-drift')
        end

        # --policy-only / --strict フラグの抽出 (IAM Least-Privilege Inference)
        if @argv.include?('--policy-only')
          @options[:policy_only] = true
          @argv.delete('--policy-only')
        end

        if @argv.include?('--strict')
          @options[:strict] = true
          @argv.delete('--strict')
        end

        # --guardrails / --scp オプションの抽出 (Organization SCP Guardrails)
        %w[--guardrails --scp].each do |flag|
          if (idx = @argv.index(flag))
            if (val = @argv[idx + 1])
              @options[:guardrails] = val
              @argv.delete_at(idx + 1)
            end
            @argv.delete_at(idx)
          elsif (idx = @argv.find_index { |arg| arg.start_with?("#{flag}=") })
            @options[:guardrails] = @argv[idx].split('=', 2)[1]
            @argv.delete_at(idx)
          end
        end

        # --color / --no-color フラグの抽出 (Diff)
        if @argv.include?('--no-color')
          @options[:color] = false
          @argv.delete('--no-color')
        elsif @argv.include?('--color')
          @options[:color] = true
          @argv.delete('--color')
        end

        # --context オプションの抽出 (Diff)
        if (idx = @argv.index('--context'))
          if (val = @argv[idx + 1])
            @options[:context_lines] = val.to_i
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--context=') })
          @options[:context_lines] = @argv[idx].split('=', 2)[1].to_i
          @argv.delete_at(idx)
        end

        # --period オプションの抽出
        if (idx = @argv.index('--period'))
          if (val = @argv[idx + 1])
            @options[:period] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--period=') })
          @options[:period] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --port / -p オプションの抽出 (Dev Server)
        %w[--port -p].each do |flag|
          if (idx = @argv.index(flag))
            if (val = @argv[idx + 1])
              @options[:port] = val.to_i
              @argv.delete_at(idx + 1)
            end
            @argv.delete_at(idx)
          elsif (idx = @argv.find_index { |arg| arg.start_with?("#{flag}=") })
            @options[:port] = @argv[idx].split('=', 2)[1].to_i
            @argv.delete_at(idx)
          end
        end

        # --host オプションの抽出 (Dev Server / Mock Event)
        if (idx = @argv.index('--host'))
          if (val = @argv[idx + 1])
            @options[:host] = val
            @options[:host_explicit] = true
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--host=') })
          @options[:host] = @argv[idx].split('=', 2)[1]
          @options[:host_explicit] = true
          @argv.delete_at(idx)
        end

        # --efs-dir オプションの抽出 (Dev Server)
        if (idx = @argv.index('--efs-dir'))
          if (val = @argv[idx + 1])
            @options[:efs_dir] = val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        elsif (idx = @argv.find_index { |arg| arg.start_with?('--efs-dir=') })
          @options[:efs_dir] = @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --env-file オプションの抽出 (Dev Server)
        while (idx = @argv.index('--env-file'))
          if (val = @argv[idx + 1])
            @options[:env_files] << val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        end
        while (idx = @argv.find_index { |arg| arg.start_with?('--env-file=') })
          @options[:env_files] << @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end

        # --no-watch フラグの抽出 (Dev Server)
        if @argv.include?('--no-watch')
          @options[:watch] = false
          @argv.delete('--no-watch')
        end

        parse_oidc_options!
        parse_compliance_options!
        parse_local_efs_options!
        parse_tune_options!
        parse_efs_cost_options!
        parse_graviton_options!
        parse_cost_estimate_options!
        parse_mock_event_options!
        parse_console_options!
        parse_scaffold_options!
        parse_lsp_options!
        parse_scan_options!

        # ヘルプフラグの抽出
        if @argv.include?('--help') || @argv.include?('-h') || @argv.include?('help')
          @options[:help] = true
          @argv.delete('--help')
          @argv.delete('-h')
          @argv.delete('help')
        end

        # バージョンフラグの抽出
        return unless @argv.include?('--version') || @argv.include?('-v') || @argv.include?('version')

        @options[:version] = true
        @argv.delete('--version')
        @argv.delete('-v')
        @argv.delete('version')
      end

      def match_command?(prefix)
        prefix_words = prefix.split
        return false if @argv.length < prefix_words.length

        prefix_words.each_with_index do |word, idx|
          return false if @argv[idx] != word
        end

        @argv.shift(prefix_words.length)
        @current_command = prefix
        true
      end

      # 各種サブコマンドのスタブ実装

      def execute_init
        target_dir = @argv.first || '.'
        runtime = @options[:runtime] || 'ruby'
        result = Veltrunode::Generator.run(target_dir, runtime: runtime)

        if @options[:format] == :json
          output_json_success({
                                'message' => 'Project initialized successfully.',
                                'created_files' => result.created_files,
                                'skipped_files' => result.skipped_files,
                                'target_dir' => result.target_dir
                              })
        else
          $stdout.puts 'Project initialized successfully.'
          unless result.created_files.empty?
            $stdout.puts 'Created files:'
            result.created_files.each { |f| $stdout.puts "  - #{f}" }
          end
          unless result.skipped_files.empty?
            $stdout.puts 'Skipped files (already exists):'
            result.skipped_files.each { |f| $stdout.puts "  - #{f}" }
          end
        end

        EXIT_SUCCESS
      end

      def execute_validate
        application = load_application!
        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        val_opts = { source_dir: source_dir }
        val_opts[:guardrails_path] = @options[:guardrails] if @options[:guardrails]
        diagnostics = Veltrunode::Validation::Engine.run(application, **val_opts)

        if @options[:aws]
          require_relative 'aws/inspectors'
          aws_diags = Veltrunode::AWS::Inspectors::ConnectionInspector.inspect(application)
          diagnostics.concat(aws_diags)
        end

        errors = diagnostics.select { |d| d.severity == :error }

        return handle_validation_error(diagnostics) unless errors.empty?

        if @options[:format] == :json
          output_json_success(
            {
              'errors_count' => 0,
              'warnings_count' => diagnostics.count { |d| d.severity == :warning }
            },
            diagnostics
          )
        else
          diagnostics.each do |diag|
            prefix = diag.severity == :error ? '[ERROR]' : '[WARN]'
            $stdout.puts "#{prefix} [#{diag.code}] #{diag.summary}"
            if diag.suggested_action && !diag.suggested_action.empty?
              $stdout.puts "  Suggested action: #{diag.suggested_action}"
            end
          end
          $stdout.puts 'Validation successful.'
        end

        EXIT_SUCCESS
      end

      def execute_build
        application = load_application!
        no_cache = @options[:no_cache] || false
        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        begin
          build_opts = {
            source_dir: source_dir,
            no_cache: no_cache
          }
          build_opts[:no_docker] = true if @options[:no_docker]
          build_opts[:guardrails_path] = @options[:guardrails] if @options[:guardrails]
          result = Veltrunode::Build::Pipeline.execute(
            application,
            **build_opts
          )
        rescue Veltrunode::ValidationError => e
          return handle_validation_error(e.diagnostics)
        rescue StandardError => e
          return handle_error(e.message, EXIT_BUILD_FAILED)
        end

        bucket = @options[:bucket] || (application.respond_to?(:artifact_bucket) ? application.artifact_bucket : nil)
        if bucket && !bucket.to_s.strip.empty?
          begin
            uploader = AWS::S3Uploader.new(bucket: bucket, application: application)
            uploader.upload_and_update_template(result)
          rescue AWS::S3UploadError, StandardError => e
            return handle_error("S3 upload failed: #{e.message}", EXIT_BUILD_FAILED)
          end
        end

        output_build_success(result)
      end

      def handle_validation_error(diagnostics)
        errors = diagnostics.select { |d| d.severity == :error }
        is_policy_violation = errors.any? do |d|
          d.code == 'VLT-IAM-001' || (d.evidence.is_a?(Hash) && d.evidence['policy_violation'])
        end
        exit_code = is_policy_violation ? EXIT_POLICY_VIOLATION : EXIT_VALIDATION_FAILED

        if @options[:format] == :json
          output_json_error(
            "Validation failed with #{errors.size} error(s).",
            exit_code,
            diagnostics,
            data: {
              'errors_count' => errors.size,
              'warnings_count' => diagnostics.count { |d| d.severity == :warning }
            }
          )
        else
          diagnostics.each do |diag|
            prefix = diag.severity == :error ? '[ERROR]' : '[WARN]'
            $stdout.puts "#{prefix} [#{diag.code}] #{diag.summary}"
            if diag.suggested_action && !diag.suggested_action.empty?
              $stdout.puts "  Suggested action: #{diag.suggested_action}"
            end
          end
          # rubocop:disable-next Style/StderrPuts
          $stderr.puts "Validation failed with #{errors.size} error(s)."
        end

        exit_code
      end

      def output_build_success(result)
        if @options[:format] == :json
          output_json_success(result.to_h)
        else
          if result.respond_to?(:diagnostics)
            Array(result.diagnostics).select { |d| d.severity == :warning }.each do |diag|
              $stdout.puts "[WARN] [#{diag.code}] #{diag.summary}"
            end
          end
          $stdout.puts 'Build successful.'
          $stdout.puts 'Generated artifacts:'

          unless result.function_results.empty?
            $stdout.puts '  Functions:'
            result.function_results.each do |fn_res|
              $stdout.puts "    - #{fn_res.function_name}: #{fn_res.zip_path} " \
                           "(SHA-256: #{fn_res.sha256}, #{fn_res.bytesize} bytes)"
            end
          end

          unless result.layer_results.empty?
            $stdout.puts '  Layers:'
            result.layer_results.each do |layer_res|
              if layer_res.respond_to?(:reused?) && layer_res.reused?
                $stdout.puts "    - #{layer_res.layer_name}: [REUSED] #{layer_res.layer_version_arn} " \
                             "(Content-Hash: #{layer_res.content_hash})"
              else
                $stdout.puts "    - #{layer_res.layer_name}: #{layer_res.zip_path} " \
                             "(SHA-256: #{layer_res.sha256}, #{layer_res.bytesize} bytes)"
              end
            end
          end

          $stdout.puts "  Template:\n    - #{result.template_path}"
          $stdout.puts "  Manifest:\n    - #{result.manifest_path}"

          if result.respond_to?(:size_diagnostics) && result.size_diagnostics
            $stdout.puts ''
            $stdout.puts result.size_diagnostics.to_text
          end
        end

        EXIT_SUCCESS
      end

      def execute_plan
        application = load_application!
        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        val_opts = { source_dir: source_dir }
        val_opts[:guardrails_path] = @options[:guardrails] if @options[:guardrails]
        diagnostics = Veltrunode::Validation::Engine.run(application, **val_opts)
        errors = diagnostics.select { |d| d.severity == :error }
        return handle_validation_error(diagnostics) unless errors.empty?

        no_cache = @options[:no_cache] || false
        begin
          build_opts = {
            source_dir: source_dir,
            no_cache: no_cache
          }
          build_opts[:no_docker] = true if @options[:no_docker]
          build_opts[:guardrails_path] = @options[:guardrails] if @options[:guardrails]
          build_result = Veltrunode::Build::Pipeline.execute(
            application,
            **build_opts
          )
        rescue Veltrunode::ValidationError => e
          return handle_validation_error(e.diagnostics)
        rescue StandardError => e
          return handle_error("Plan failed during build: #{e.message}", EXIT_PLAN_FAILED)
        end

        bucket = @options[:bucket] || (application.respond_to?(:artifact_bucket) ? application.artifact_bucket : nil)
        if bucket && !bucket.to_s.strip.empty?
          begin
            uploader = AWS::S3Uploader.new(bucket: bucket, application: application)
            uploader.upload_and_update_template(build_result)
          rescue AWS::S3UploadError, StandardError => e
            return handle_error("S3 upload failed: #{e.message}", EXIT_PLAN_FAILED)
          end
        end

        begin
          manager = AWS::ChangeSetManager.new(application: application)
          cs_result = manager.create_and_describe_change_set(build_result.template_path)
        rescue AWS::ChangeSetError, StandardError => e
          return handle_error("Plan failed: #{e.message}", EXIT_PLAN_FAILED)
        end

        manifest_data = Veltrunode::Compiler::Manifest.build_data(application: application)
        iam_caps = manifest_data['iam_capabilities'] || {}
        warning_notice = 'Plan preview cannot eliminate all execution risks.'

        if @options[:format] == :json
          output_json_success({
                                'message' => "Plan generated for application '#{application.name}'.",
                                'stack_name' => cs_result.stack_name,
                                'change_set_name' => cs_result.change_set_name,
                                'summary' => cs_result.summary.transform_keys(&:to_s),
                                'changes' => cs_result.changes.map(&:to_h),
                                'iam_capabilities' => iam_caps,
                                'functions_count' => application.functions.size,
                                'schedules_count' => application.schedules.size,
                                'warning' => warning_notice
                              })
        else
          $stdout.puts "Plan generated for application '#{application.name}' " \
                       "(Stack: #{cs_result.stack_name}, Change Set: #{cs_result.change_set_name})."
          $stdout.puts "[NOTE] #{warning_notice}"
          $stdout.puts ''
          summary = cs_result.summary
          $stdout.puts "Resource Changes (Add: #{summary[:add]}, Modify: #{summary[:modify]}, " \
                       "Replace: #{summary[:replace]}, Remove: #{summary[:remove]}):"

          if cs_result.changes.empty?
            $stdout.puts '  (No resource changes detected)'
          else
            action_tags = {
              add: '[ADD]',
              modify: '[MODIFY]',
              remove: '[REMOVE]',
              replace: '[REPLACE *** EMPHASIS ***]'
            }.freeze

            cs_result.changes.each do |change|
              tag = action_tags[change.display_action]
              phys_str = change.physical_resource_id ? " (#{change.physical_resource_id})" : ''
              repl_str = change.replace? ? " [Replacement: #{change.replacement || 'Yes'}]" : ''
              $stdout.puts "  #{tag} #{change.logical_resource_id} [#{change.resource_type}]#{phys_str}#{repl_str}"
            end
          end

          $stdout.puts ''
          unless iam_caps.empty?
            $stdout.puts 'IAM Capabilities Expansion:'
            iam_caps.each do |fn_name, stmts|
              $stdout.puts "  Function '#{fn_name}':"
              if stmts.empty?
                $stdout.puts '    (none)'
              else
                stmts.each do |stmt|
                  actions = Array(stmt['Action']).join(', ')
                  resources = Array(stmt['Resource']).join(', ')
                  $stdout.puts "    - Effect: #{stmt['Effect']}, Action: [#{actions}], Resource: [#{resources}]"
                end
              end
            end
          end
        end

        EXIT_SUCCESS
      end

      def execute_deploy
        application = load_application!
        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        on_plan = lambda do |cs_result|
          next if @options[:format] == :json

          $stdout.puts "Plan generated for application '#{application.name}' " \
                       "(Stack: #{cs_result.stack_name}, Change Set: #{cs_result.change_set_name})."
          summary = cs_result.summary
          $stdout.puts "Resource Changes (Add: #{summary[:add]}, Modify: #{summary[:modify]}, " \
                       "Replace: #{summary[:replace]}, Remove: #{summary[:remove]}):"

          action_tags = {
            add: '[ADD]',
            modify: '[MODIFY]',
            remove: '[REMOVE]',
            replace: '[REPLACE *** EMPHASIS ***]'
          }.freeze

          cs_result.changes.each do |change|
            tag = action_tags[change.display_action]
            phys_str = change.physical_resource_id ? " (#{change.physical_resource_id})" : ''
            repl_str = change.replace? ? " [Replacement: #{change.replacement || 'Yes'}]" : ''
            $stdout.puts "  #{tag} #{change.logical_resource_id} [#{change.resource_type}]#{phys_str}#{repl_str}"
          end
        end

        on_progress = lambda do |event|
          next if @options[:format] == :json

          reason = event.resource_status_reason ? " (#{event.resource_status_reason})" : ''
          $stdout.puts "[PROGRESS] #{event.logical_resource_id} [#{event.resource_type}] " \
                       "#{event.resource_status}#{reason}"
        end

        on_hook = lambda do |phase, hook, hook_result|
          next if @options[:format] == :json

          if phase == :start
            $stdout.puts "[HOOK] [#{hook.event}] Running '#{hook.name}'..."
          elsif hook_result
            mark = hook_result.success? ? 'PASS' : 'FAIL'
            $stdout.puts "[HOOK] [#{hook.event}] [#{mark}] #{hook.name} (#{hook_result.duration_ms}ms): " \
                         "#{hook_result.message}"
          end
        end

        result = Veltrunode::Deploy::Pipeline.execute(
          application,
          source_dir: source_dir,
          options: @options,
          on_plan: on_plan,
          on_progress: on_progress,
          on_hook: on_hook
        )

        handle_deploy_result(result)
      end

      def handle_deploy_result(result)
        if result.success?
          warnings = result.diagnostics.select { |d| d.severity == :warning }
          dashboard_url = extract_dashboard_url(result)
          if @options[:format] == :json
            data = {
              'message' => result.message,
              'stack_name' => result.stack_name,
              'change_set_name' => result.change_set_name,
              'summary' => result.summary,
              'events' => result.events.map(&:to_h)
            }
            data['dashboard_url'] = dashboard_url if dashboard_url
            data['outputs'] = result.outputs if result.respond_to?(:outputs) && result.outputs && !result.outputs.empty?
            data['blue_green'] = result.blue_green_summary if result.respond_to?(:blue_green_summary)
            data['multi_stack'] = result.multi_stack_summary if result.respond_to?(:multi_stack_summary)
            attach_hook_json_data(data, result)
            data['warnings_count'] = warnings.size unless warnings.empty?
            output_json_success(data, warnings)
          else
            output_deploy_diagnostics(result.diagnostics)
            output_blue_green_summary(result) if result.respond_to?(:blue_green_summary)
            output_multi_stack_summary(result) if result.respond_to?(:multi_stack_summary)
            output_deploy_hooks_summary(result)
            $stdout.puts result.message
            $stdout.puts "Dashboard URL: #{dashboard_url}" if dashboard_url
          end
          EXIT_SUCCESS
        else
          errors = result.diagnostics.select { |d| d.severity == :error }
          if @options[:format] == :json
            err_data = {
              'errors_count' => errors.size,
              'warnings_count' => result.diagnostics.count { |d| d.severity == :warning }
            }
            err_data['blue_green'] = result.blue_green_summary if result.respond_to?(:blue_green_summary)
            err_data['multi_stack'] = result.multi_stack_summary if result.respond_to?(:multi_stack_summary)
            attach_hook_json_data(err_data, result)
            attach_rollback_json_data(err_data, result)
            output_json_error(
              result.message,
              result.exit_code,
              result.diagnostics,
              data: err_data
            )
          else
            result.diagnostics.each do |diag|
              prefix = diag.severity == :error ? '[ERROR]' : '[WARN]'
              $stdout.puts "#{prefix} [#{diag.code}] #{diag.summary}"
              if diag.suggested_action && !diag.suggested_action.empty?
                $stdout.puts "  Suggested action: #{diag.suggested_action}"
              end
            end
            output_blue_green_summary(result) if result.respond_to?(:blue_green_summary)
            output_multi_stack_summary(result) if result.respond_to?(:multi_stack_summary)
            output_deploy_hooks_summary(result)
            output_rollback_summary(result)
            # rubocop:disable-next Style/StderrPuts
            $stderr.puts result.message
          end
          result.exit_code
        end
      end

      def output_multi_stack_summary(result)
        ms = result.multi_stack_summary
        order_key = ms['mode'] == 'destroy' ? 'destroy_order' : 'deploy_order'
        label = ms['mode'] == 'destroy' ? 'Destroy Order' : 'Deploy Order'
        $stdout.puts 'Multi-Stack Summary:'
        $stdout.puts "  #{label}: #{Array(ms[order_key]).join(' -> ')}"
        (ms['stacks'] || {}).each do |logical_name, info|
          mark = info['status'] == 'success' ? '[OK]' : '[FAIL]'
          $stdout.puts "  #{mark} #{logical_name} (#{info['stack_name']}): #{info['message']}"
        end
      end

      def attach_hook_json_data(data, result)
        if result.respond_to?(:hook_results) && !Array(result.hook_results).empty?
          data['hook_results'] = result.hook_results.map(&:to_h)
        end
        return unless result.respond_to?(:rollback_performed?) && result.rollback_performed?

        data['rollback_performed'] = true
        data['rollback_details'] = result.rollback_details if result.rollback_details
      end

      def attach_rollback_json_data(data, result)
        if result.respond_to?(:rollback_report) && result.rollback_report
          data['rollback_report'] = result.rollback_report.to_h
        end
        return unless result.respond_to?(:rollback_notifications)

        notifications = Array(result.rollback_notifications)
        data['rollback_notifications'] = notifications.map(&:to_h) unless notifications.empty?
      end

      def output_rollback_summary(result)
        report = result.respond_to?(:rollback_report) ? result.rollback_report : nil
        notifications = result.respond_to?(:rollback_notifications) ? Array(result.rollback_notifications) : []
        return if report.nil? && notifications.empty?

        if report
          $stdout.puts 'Rollback Diagnosis Summary:'
          $stdout.puts "  Stack:      #{report.stack_name} (trigger: #{report.trigger})"
          cause = report.primary_cause
          if cause
            $stdout.puts "  Root Cause: #{cause.logical_resource_id} [#{cause.resource_type}] (#{cause.code})"
            $stdout.puts "  Reason:     #{cause.error_message}"
            if cause.suggested_action && !cause.suggested_action.empty?
              $stdout.puts "  Action:     #{cause.suggested_action}"
            end
          end
        end

        return if notifications.empty?

        $stdout.puts 'Rollback Notifications:'
        notifications.each do |notification|
          mark = notification.success? ? '[OK]' : '[FAIL]'
          $stdout.puts "  #{mark} [#{notification.target_type}] #{notification.target_name} " \
                       "(#{notification.duration_ms}ms): #{notification.message}"
        end
      end

      def output_deploy_hooks_summary(result)
        has_hooks = result.respond_to?(:hook_results) && !Array(result.hook_results).empty?
        has_rollback = result.respond_to?(:rollback_performed?) && result.rollback_performed?
        return unless has_hooks || has_rollback

        $stdout.puts 'Deploy Hooks Summary:'
        Array(result.hook_results).each do |hr|
          mark = hr.success? ? '[PASS]' : '[FAIL]'
          $stdout.puts "  #{mark} [#{hr.event}] #{hr.name} (#{hr.duration_ms}ms): #{hr.message}"
        end
        return unless has_rollback

        strategy = result.rollback_details.is_a?(Hash) ? result.rollback_details['strategy'] : nil
        suffix = strategy ? " (#{strategy})" : ''
        $stdout.puts "  Rollback Performed: yes#{suffix}"
      end

      def output_blue_green_summary(result)
        bg = result.blue_green_summary
        $stdout.puts 'Blue/Green Deployment Summary:'
        $stdout.puts "  Target Environment:   #{bg['target_stack_name']} (#{bg['target_color']})"
        if bg['previous_stack_name']
          $stdout.puts "  Previous Environment: #{bg['previous_stack_name']} (#{bg['previous_color']})"
        end
        Array(bg['health_checks']).each do |hc|
          mark = hc['passed'] ? '[PASS]' : '[FAIL]'
          $stdout.puts "  Health Check #{mark} #{hc['name']} (#{hc['attempts']} attempt(s)): #{hc['message']}"
        end
        $stdout.puts "  Traffic Switched:     #{bg['traffic_switched'] ? 'yes' : 'no'}"
        prune_label = if bg['pruned']
                        "pruned (#{bg['pruned_stack_name']})"
                      elsif bg['previous_stack_name']
                        "retained (#{bg['previous_stack_name']})"
                      else
                        'n/a (initial deployment)'
                      end
        $stdout.puts "  Old Environment:      #{prune_label}"
      end

      def output_deploy_diagnostics(diagnostics)
        return if @options[:format] == :json

        diagnostics.select { |d| d.severity == :warning }.each do |diag|
          $stdout.puts "[WARN] [#{diag.code}] #{diag.summary}"
        end
      end

      def extract_dashboard_url(result)
        return result.dashboard_url if result.respond_to?(:dashboard_url) && result.dashboard_url
        return nil unless result.respond_to?(:outputs) && result.outputs

        result.outputs['DashboardUrl'] || result.outputs[:DashboardUrl]
      end

      def execute_invoke_local
        name = @argv.first
        if name.nil? || name.strip.empty?
          return handle_error('Function name is required for invoke local.', EXIT_INVALID_INPUT)
        end

        application = load_application!
        function = application.functions[name]
        unless function
          return handle_error("Function '#{name}' not found in application '#{application.name}'.",
                              EXIT_INVALID_INPUT)
        end

        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        event_data = load_event_data(source_dir)
        return event_data if event_data.is_a?(Integer)

        begin
          runner_opts = {
            application: application,
            source_dir: source_dir
          }
          runner_opts[:local_efs] = false if @options[:no_local_efs] || @options[:no_docker]
          runner_opts[:efs_dir] = @options[:efs_dir] if @options[:efs_dir]
          result = Veltrunode::Runner.run(
            function,
            event_data,
            **runner_opts
          )
        rescue Veltrunode::Runner::TimeoutError, StandardError => e
          return handle_error(e.message, EXIT_INVALID_INPUT)
        end

        output_invoke_local_success(result)
      end

      def load_event_data(source_dir = Dir.pwd)
        event_file = @options[:event]
        return {} if event_file.nil? || event_file.strip.empty?

        if event_file.strip == '-'
          content = $stdin.read.to_s
          return {} if content.strip.empty?

          return parse_event_json(content, 'stdin')
        end

        resolved_file = File.expand_path(event_file, source_dir)
        return handle_error("Event file not found: #{event_file}", EXIT_INVALID_INPUT) unless File.exist?(resolved_file)

        parse_event_json(File.read(resolved_file), "event file '#{event_file}'")
      end

      def parse_event_json(content, source_label)
        JSON.parse(content)
      rescue JSON::ParserError => e
        handle_error("Invalid JSON in #{source_label}: #{e.message}", EXIT_INVALID_INPUT)
      end

      def output_invoke_local_success(result)
        if @options[:format] == :json
          output_json_success(result.to_h)
        else
          result.warnings.each do |warning|
            $stdout.puts "[WARN] #{warning}"
          end
          if result.result.is_a?(Hash) || result.result.is_a?(Array)
            $stdout.puts JSON.pretty_generate(result.result)
          else
            $stdout.puts result.result.to_s
          end
        end

        EXIT_SUCCESS
      end

      def execute_destroy
        application = load_application!

        on_preview = lambda do |stack_name, resources|
          next if @options[:format] == :json

          $stdout.puts "Destroy plan for stack '#{stack_name}':"
          $stdout.puts "  #{resources.size} resource(s) will be deleted:"
          resources.each do |r|
            phys_str = r.physical_resource_id ? " (#{r.physical_resource_id})" : ''
            $stdout.puts "  [DELETE] #{r.logical_resource_id} [#{r.resource_type}]#{phys_str}"
          end
        end

        on_progress = lambda do |event|
          next if @options[:format] == :json

          reason = event.resource_status_reason ? " (#{event.resource_status_reason})" : ''
          $stdout.puts "[PROGRESS] #{event.logical_resource_id} [#{event.resource_type}] " \
                       "#{event.resource_status}#{reason}"
        end

        prompter = build_destroy_prompter(application)

        result = Veltrunode::Destroy::Pipeline.execute(
          application,
          options: @options,
          on_preview: on_preview,
          on_progress: on_progress,
          prompter: prompter
        )

        handle_destroy_result(result)
      end

      def build_destroy_prompter(application)
        pipeline_class = Veltrunode::Destroy::Pipeline
        is_protected = pipeline_class.new(application).protected_stage?

        lambda do |stage, stack_name|
          if is_protected
            # 保護ステージ: スタック名の手入力を要求
            return false unless $stdin.respond_to?(:tty?) && $stdin.tty?

            $stdout.puts "This is a protected stage ('#{stage}'). This action is irreversible."
            $stdout.print "Type the stack name '#{stack_name}' to confirm deletion: "
            $stdout.flush
            input = $stdin.gets&.strip
            input == stack_name
          else
            # 非保護ステージ: --yes でスキップ、または y/N プロンプト
            return true if @options[:yes]
            return false unless $stdin.respond_to?(:tty?) && $stdin.tty?

            $stdout.print "Are you sure you want to delete stack '#{stack_name}'? [y/N]: "
            $stdout.flush
            answer = $stdin.gets&.strip&.downcase
            %w[y yes].include?(answer)
          end
        rescue StandardError
          false
        end
      end

      def handle_destroy_result(result)
        if result.success?
          if @options[:format] == :json
            data = {
              'message' => result.message,
              'stack_name' => result.stack_name,
              'stack_not_found' => result.stack_not_found?,
              'resources' => result.resources.map(&:to_h),
              'events' => result.events.map(&:to_h)
            }
            data['multi_stack'] = result.multi_stack_summary if result.respond_to?(:multi_stack_summary)
            output_json_success(data)
          else
            output_multi_stack_summary(result) if result.respond_to?(:multi_stack_summary)
            $stdout.puts result.message
          end
          EXIT_SUCCESS
        else
          if @options[:format] == :json
            err_data = {}
            err_data['multi_stack'] = result.multi_stack_summary if result.respond_to?(:multi_stack_summary)
            output_json_error(result.message, result.exit_code, result.diagnostics, data: err_data)
          else
            output_multi_stack_summary(result) if result.respond_to?(:multi_stack_summary)
            # rubocop:disable-next Style/StderrPuts
            $stderr.puts result.message
          end
          result.exit_code
        end
      end

      def execute_efs_verify
        @current_command = 'efs verify'
        app = load_application!
        name = @argv.first

        report = Veltrunode::AWS::Inspectors::EfsInspector.inspect(app, target_name: name)

        if @options[:format] == :json
          status_str = report.success? ? 'success' : 'error'
          data = report.to_h
          diags = report.diagnostics
          output_json(command: 'efs verify', status: status_str, diagnostics: diags, data: data)
        else
          print_efs_verify_text_report(report)
        end

        report.success? ? EXIT_SUCCESS : EXIT_VALIDATION_FAILED
      end

      def print_efs_verify_text_report(report)
        $stdout.puts '=' * 80
        $stdout.puts '  Veltrunode EFS Verification Report'
        $stdout.puts '=' * 80
        $stdout.puts "Target:              #{report.target_name}"
        $stdout.puts "Function:            #{report.function_name || '(none)'}"
        $stdout.puts "Access Point ID:     #{report.access_point_id || '(none)'}"
        $stdout.puts "File System ID:      #{report.file_system_id || '(none)'}"
        $stdout.puts "Overall Confidence:  #{report.overall_confidence}"
        $stdout.puts "\nChecks:"

        report.checks.each do |check|
          tag = case check.status
                when :passed then '[PASSED]'
                when :warning then '[WARNING]'
                when :failed then '[FAILED]'
                else '[SKIPPED]'
                end
          $stdout.puts "  #{tag.ljust(9)} #{format_check_name(check.name)} (confidence: #{check.confidence})"
          $stdout.puts "            - #{check.summary}"

          next unless check.diagnostic

          diag = check.diagnostic
          $stdout.puts "            - #{diag.code}: #{diag.summary}"
          $stdout.puts "              Suggested action: #{diag.suggested_action}"
        end

        unattached_diags = report.diagnostics - report.checks.map(&:diagnostic).compact
        unless unattached_diags.empty?
          $stdout.puts "\nDiagnostics:"
          unattached_diags.each do |diag|
            prefix = diag.severity == :error ? '[ERROR]' : '[WARN]'
            $stdout.puts "  #{prefix} #{diag.code}: #{diag.summary}"
            $stdout.puts "         Suggested action: #{diag.suggested_action}"
          end
        end

        $stdout.puts "\nDiagnostic Limitations:"
        report.limitations.each do |lim|
          $stdout.puts "  - #{lim}"
        end

        $stdout.puts "\n#{'-' * 80}"
        errors_count = report.diagnostics.count { |d| d.severity == :error }
        warnings_count = report.diagnostics.count { |d| d.severity == :warning }

        if report.success?
          status_msg = warnings_count.positive? ? "SUCCESS (#{warnings_count} warnings)" : 'SUCCESS (All checks passed)'
          $stdout.puts "Status: #{status_msg}"
        else
          $stdout.puts "Status: FAILED (#{errors_count} errors, #{warnings_count} warnings)"
        end
        $stdout.puts '=' * 80
      end

      def format_check_name(name)
        case name.to_s
        when 'access_point_status' then 'Access Point Status'
        when 'file_system_status' then 'File System Status'
        when 'vpc_consistency' then 'VPC Configuration Consistency'
        when 'mount_target_reachability' then 'Mount Target AZ Reachability'
        when 'security_group_egress' then 'Lambda Security Group Outbound (TCP 2049 Egress)'
        when 'security_group_ingress' then 'EFS Security Group Inbound (TCP 2049 Ingress)'
        when 'subnets_and_routes' then 'Subnet State & Route Table Verification'
        when 'posix_and_root_directory' then 'Access Point Root Directory & POSIX Identity'
        when 'lambda_iam_permissions' then 'Lambda Execution Role EFS IAM Permissions'
        when 'encryption_at_rest' then 'EFS Encryption at Rest'
        when 'backup_policy' then 'EFS Automatic Backup Policy'
        when 'cloudwatch_alarms' then 'EFS CloudWatch Alarms (BurstCreditBalance / PercentIOLimit)'
        else
          name.to_s.split('_').map(&:capitalize).join(' ')
        end
      end

      def execute_efs_quota
        @current_command = 'efs quota'
        name = @argv.first
        application = nil
        begin
          application = load_application!
        rescue StandardError
          # Veltrunodefile がない場合でもリージョン内の全ファイルシステムを取得可能
        end

        report = Veltrunode::AWS::Inspectors::EfsQuotaInspector.inspect(
          application,
          target_name: name,
          aws_region: @options[:region]
        )

        if @options[:format] == :json
          status_str = report.success? ? 'success' : 'error'
          output_json(
            command: 'efs quota',
            status: status_str,
            diagnostics: report.diagnostics,
            data: report.to_h
          )
        else
          print_efs_quota_text_report(report)
        end

        return EXIT_SUCCESS if report.success?
        return EXIT_AWS_AUTH_FAILED if report.diagnostics.any? { |d| d.code == 'VLT-AWS-AUTH-001' }

        EXIT_VALIDATION_FAILED
      end

      def print_efs_quota_text_report(report)
        $stdout.puts '=' * 124
        $stdout.puts "  Veltrunode EFS Storage & Quota Report (Region: #{report.region})"
        $stdout.puts '=' * 124

        $stdout.puts "\nFile Systems Storage Breakdown:"
        fs_headers = [
          'File System ID'.ljust(22),
          'Name / Mount'.ljust(18),
          'Total Size'.rjust(12),
          'Standard'.rjust(12),
          'IA'.rjust(12),
          'Archive'.rjust(12),
          'Size Limit'.rjust(14),
          'Mount Targets'.rjust(15)
        ].join(' ')
        $stdout.puts fs_headers
        $stdout.puts '-' * 124

        if report.file_systems.empty?
          $stdout.puts '  (No EFS file systems found)'
        else
          inspector_cls = Veltrunode::AWS::Inspectors::EfsQuotaInspector
          report.file_systems.each do |fs|
            mt_str = "#{fs.mount_targets_count} / #{fs.mount_targets_limit}"
            row = [
              fs.file_system_id.ljust(22),
              fs.display_name.to_s[0, 18].ljust(18),
              inspector_cls.format_size(fs.total_bytes).rjust(12),
              inspector_cls.format_size(fs.standard_bytes).rjust(12),
              inspector_cls.format_size(fs.ia_bytes).rjust(12),
              inspector_cls.format_size(fs.archive_bytes).rjust(12),
              inspector_cls.format_size(fs.size_limit_bytes).rjust(14),
              mt_str.rjust(15)
            ].join(' ')
            $stdout.puts row
          end
        end

        if report.quotas && !report.quotas.empty?
          $stdout.puts "\nRegional EFS Quotas (#{report.region}):"
          q_headers = [
            'Quota Metric'.ljust(38),
            'Used'.rjust(12),
            'Limit'.rjust(12),
            'Usage (%)'.rjust(12)
          ].join(' ')
          $stdout.puts q_headers
          $stdout.puts '-' * 78

          fs_q = report.quotas['file_systems'] || {}
          mt_q = report.quotas['mount_targets'] || {}

          $stdout.puts [
            'File Systems'.ljust(38),
            format_number(fs_q['used'].to_i).rjust(12),
            format_number(fs_q['limit'].to_i).rjust(12),
            "#{format('%.2f', fs_q['usage_percent'].to_f)}%".rjust(12)
          ].join(' ')

          $stdout.puts [
            'Mount Targets (Total)'.ljust(38),
            format_number(mt_q['used'].to_i).rjust(12),
            format_number(mt_q['limit'].to_i).rjust(12),
            "#{format('%.2f', mt_q['usage_percent'].to_f)}%".rjust(12)
          ].join(' ')

          if mt_q['max_per_file_system']
            $stdout.puts [
              'Mount Targets (Max per File System)'.ljust(38),
              format_number(mt_q['max_used_per_file_system'].to_i).rjust(12),
              format_number(mt_q['max_per_file_system'].to_i).rjust(12),
              "#{format('%.2f', mt_q['max_per_file_system_usage_percent'].to_f)}%".rjust(12)
            ].join(' ')
          end
        end

        unless report.diagnostics.empty?
          $stdout.puts "\nDiagnostics:"
          report.diagnostics.each do |diag|
            prefix = diag.severity == :error ? '[ERROR]' : '[WARN]'
            $stdout.puts "  #{prefix} #{diag.code}: #{diag.summary}"
            $stdout.puts "         Suggested action: #{diag.suggested_action}"
          end
        end

        $stdout.puts '=' * 124
      end

      def execute_efs_bench
        @current_command = 'efs bench'
        fn_name = @argv.first
        if fn_name.nil? || fn_name.strip.empty?
          return handle_error('Function name is required for efs bench.', EXIT_INVALID_INPUT)
        end

        application = nil
        begin
          application = load_application!
        rescue StandardError
          # Veltrunodefile がない場合でも直接指定された関数名で実行可能
        end

        if application.respond_to?(:functions) && !application.functions.empty?
          fn = application.functions.find { |f| f.logical_name == fn_name }
          if fn && Array(fn.mounts).empty?
            return handle_error(
              "Function '#{fn_name}' does not have any EFS mounts configured.",
              EXIT_VALIDATION_FAILED
            )
          end
        end

        report = Veltrunode::AWS::EfsBenchmarker.run(
          application,
          function_name: fn_name,
          aws_region: @options[:region]
        )

        if @options[:format] == :json
          status_str = report.success? ? 'success' : 'error'
          output_json(
            command: 'efs bench',
            status: status_str,
            diagnostics: report.diagnostics,
            data: report.to_h
          )
        else
          print_efs_bench_text_report(report)
        end

        return EXIT_SUCCESS if report.success?
        return EXIT_AWS_AUTH_FAILED if report.diagnostics.any? { |d| d.code == 'VLT-AWS-AUTH-001' }

        EXIT_VALIDATION_FAILED
      end

      def print_efs_bench_text_report(report)
        $stdout.puts '=' * 96
        $stdout.puts '  Veltrunode EFS I/O Benchmark Report'
        $stdout.puts '=' * 96
        $stdout.puts "Function:            #{report.function_name}"
        $stdout.puts "Mount Path:          #{report.mount_path}"
        $stdout.puts "Region:              #{report.region}"
        $stdout.puts "Temp File Cleanup:   #{report.cleaned_up? ? 'COMPLETED' : 'FAILED'}"

        r4k = report.random_4kb || {}
        s1m = report.sequential_1mb || {}

        $stdout.puts "\nBenchmark Results:"
        headers = [
          'Workload'.ljust(28),
          'Write Latency'.rjust(16),
          'Read Latency'.rjust(16),
          'Write Speed / IOPS'.rjust(20),
          'Read Speed / IOPS'.rjust(20)
        ].join(' ')
        $stdout.puts headers
        $stdout.puts '-' * 96

        r4k_w_lat = format('%.3f ms', r4k['write_latency_ms'].to_f)
        r4k_r_lat = format('%.3f ms', r4k['read_latency_ms'].to_f)
        r4k_w_spd = format(
          '%<mbps>.2f MB/s (%<iops>.0f IOPS)',
          mbps: r4k['write_throughput_mbps'].to_f,
          iops: r4k['write_iops'].to_f
        )
        r4k_r_spd = format(
          '%<mbps>.2f MB/s (%<iops>.0f IOPS)',
          mbps: r4k['read_throughput_mbps'].to_f,
          iops: r4k['read_iops'].to_f
        )

        $stdout.puts [
          '4KB Random I/O'.ljust(28),
          r4k_w_lat.rjust(16),
          r4k_r_lat.rjust(16),
          r4k_w_spd.rjust(20),
          r4k_r_spd.rjust(20)
        ].join(' ')

        s1m_w_lat = format('%.3f ms', s1m['write_latency_ms'].to_f)
        s1m_r_lat = format('%.3f ms', s1m['read_latency_ms'].to_f)
        s1m_w_spd = format('%.2f MB/s', s1m['write_throughput_mbps'].to_f)
        s1m_r_spd = format('%.2f MB/s', s1m['read_throughput_mbps'].to_f)

        $stdout.puts [
          '1MB Sequential I/O'.ljust(28),
          s1m_w_lat.rjust(16),
          s1m_r_lat.rjust(16),
          s1m_w_spd.rjust(20),
          s1m_r_spd.rjust(20)
        ].join(' ')

        unless report.diagnostics.empty?
          $stdout.puts "\nDiagnostics:"
          report.diagnostics.each do |diag|
            prefix = diag.severity == :error ? '[ERROR]' : '[WARN]'
            $stdout.puts "  #{prefix} #{diag.code}: #{diag.summary}"
            $stdout.puts "         Suggested action: #{diag.suggested_action}"
          end
        end

        $stdout.puts '=' * 96
      end

      def execute_layer_inspect
        @current_command = 'layer inspect'
        name = @argv.first
        if name.nil? || name.strip.empty?
          return handle_error('Layer name is required for layer inspect.', EXIT_INVALID_INPUT)
        end

        application = load_application!
        layer = application.layers.find { |l| l.name == name }
        unless layer
          return handle_error("Layer '#{name}' not found in application '#{application.name}'.",
                              EXIT_INVALID_INPUT)
        end

        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        require_relative 'aws/inspectors'

        begin
          report = Veltrunode::AWS::Inspectors::LayerInspector.inspect(
            application,
            layer_name: name,
            source_dir: source_dir
          )
        rescue StandardError => e
          return handle_error(e.message, EXIT_INVALID_INPUT)
        end

        if @options[:format] == :json
          output_json(
            command: 'layer inspect',
            status: 'success',
            diagnostics: report.diagnostics,
            data: report.to_h
          )
        else
          print_layer_inspect_text(report)
        end

        EXIT_SUCCESS
      end

      def print_layer_inspect_text(report)
        $stdout.puts '=' * 80
        $stdout.puts '  Veltrunode Layer Inspection Report'
        $stdout.puts '=' * 80
        $stdout.puts "Layer Name:           #{report.layer_name}"
        $stdout.puts "Description:          #{report.description || '(none)'}"
        $stdout.puts "Content Hash:         #{report.content_hash}"
        $stdout.puts "Artifact SHA256:      #{report.sha256}"
        $stdout.puts "Compatible Runtimes:  #{report.compatible_runtimes.join(', ')}"
        $stdout.puts "Architectures:        #{report.architectures.join(', ')}"
        $stdout.puts "\nPackage Size:"
        $stdout.puts "  Compressed:         #{format_bytes(report.compressed_size)}"
        $stdout.puts "  Uncompressed:       #{format_bytes(report.uncompressed_size)}"
        $stdout.puts "  Total Entries:      #{report.total_entries}"
        $stdout.puts "\nReuse Status:"
        $stdout.puts "  Reusable:           #{report.reusable? ? 'Yes' : 'No'}"
        if report.matched_version
          $stdout.puts "  Matched Version:    Version #{report.matched_version} (#{report.matched_arn})"
        end
        $stdout.puts "  Reason:             #{report.reuse_reason}"
        $stdout.puts "\nPublished Versions (AWS):"
        if report.published_versions.empty?
          $stdout.puts '  (No published versions found on AWS or AWS not connected)'
        else
          report.published_versions.each do |v|
            desc = v['description'].to_s.empty? ? '(no description)' : v['description']
            $stdout.puts "  - Version #{v['version']} (#{v['created_date']}): #{desc}"
          end
        end
        $stdout.puts "\nLargest Entries:"
        if report.largest_entries.empty?
          $stdout.puts '  (No entries)'
        else
          report.largest_entries.each_with_index do |entry, idx|
            pct = "#{entry['percentage']}%".rjust(6)
            size_str = format_bytes(entry['size']).ljust(22)
            $stdout.puts "  ##{idx + 1}  #{pct}  #{size_str}  #{entry['path']}"
          end
        end
        $stdout.puts "\nDuplicate Files Across Resources:"
        if report.duplicate_files.empty?
          $stdout.puts '  None detected.'
        else
          report.duplicate_files.each do |dup|
            sources = Array(dup['duplicated_in']).join(', ')
            $stdout.puts "  - #{dup['path']} (#{format_bytes(dup['size'])})"
            $stdout.puts "    Also in:        #{sources}"
            $stdout.puts "    Recommendation: #{dup['recommendation']}" if dup['recommendation']
          end
        end
        $stdout.puts '=' * 80
      end

      def execute_layer_tree
        @current_command = 'layer tree'
        target_name = @argv.first
        application = load_application!

        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        require_relative 'aws/inspectors'

        begin
          report = Veltrunode::AWS::Inspectors::LayerTreeInspector.inspect(
            application,
            target_name: target_name,
            source_dir: source_dir
          )
        rescue StandardError => e
          return handle_error(e.message, EXIT_INVALID_INPUT)
        end

        if @options[:format] == :json
          output_json(
            command: 'layer tree',
            status: 'success',
            diagnostics: report.diagnostics,
            data: report.to_h
          )
        else
          $stdout.puts report.render_ascii_tree
        end

        EXIT_SUCCESS
      end

      def execute_layer_prune
        @current_command = 'layer prune'
        name = @argv.first
        if name.nil? || name.strip.empty?
          return handle_error('Layer name is required for layer prune.', EXIT_INVALID_INPUT)
        end

        application = load_application!
        layer = application.layers.find { |l| l.name == name }
        unless layer
          return handle_error("Layer '#{name}' not found in application '#{application.name}'.",
                              EXIT_INVALID_INPUT)
        end

        require_relative 'aws/layer_cleaner'

        dry_run = @options[:dry_run] || false
        retain_limit = @options[:retain]
        confirm = @options[:confirm] || @options[:yes] || false

        begin
          report = Veltrunode::AWS::LayerCleaner.prune(
            application: application,
            layer_name: name,
            retain_limit: retain_limit,
            dry_run: dry_run,
            confirm: confirm
          )
        rescue Veltrunode::AWS::LayerCleaner::ConfirmationRequiredError, StandardError => e
          return handle_error(e.message, EXIT_INVALID_INPUT)
        end

        if @options[:format] == :json
          output_json(
            command: 'layer prune',
            status: 'success',
            diagnostics: [],
            data: report.to_h
          )
        else
          print_layer_prune_text(report)
        end

        EXIT_SUCCESS
      end

      def print_layer_prune_text(report)
        title = report.dry_run? ? 'Veltrunode Layer Prune Report [DRY-RUN]' : 'Veltrunode Layer Prune Report'
        $stdout.puts '=' * 80
        $stdout.puts "  #{title}"
        $stdout.puts '=' * 80
        $stdout.puts "Layer Name:           #{report.layer_name}"
        $stdout.puts "Retention Policy:     Retain latest #{report.retained_limit} version(s)"
        $stdout.puts "Stage:                #{report.stage || '(default)'}"
        $stdout.puts "\nSummary:"
        $stdout.puts "  Total Versions:       #{report.summary['total_versions']}"
        $stdout.puts "  Retained Versions:    #{report.summary['retained_count']}"
        $stdout.puts "  Protected References: #{report.summary['referenced_count']}"
        action_label = report.dry_run? ? 'To Prune (Candidates):' : 'Pruned Versions:      '
        $stdout.puts "  #{action_label} #{report.summary['pruned_count']}"

        if report.pruned_versions.any?
          header = report.dry_run? ? "\nPrune Candidates:" : "\nPruned Versions:"
          $stdout.puts header
          report.pruned_versions.each do |item|
            $stdout.puts "  - Version #{item['version']}: #{item['layer_version_arn']} (#{item['created_date']})"
          end
        end

        if report.retained_versions.any?
          $stdout.puts "\nRetained Versions:"
          report.retained_versions.each do |item|
            reason_str = if item['status'] == 'retained_as_latest'
                           'Latest'
                         else
                           "Referenced by #{Array(item['references']).join(', ')}"
                         end
            $stdout.puts "  - Version #{item['version']} [#{reason_str}]: #{item['layer_version_arn']}"
          end
        end

        if report.summary['total_versions'].zero?
          $stdout.puts "\nNo published versions found for layer '#{report.layer_name}'."
        end

        $stdout.puts '=' * 80
      end

      def execute_cache_prune
        @current_command = 'cache prune'
        application = nil
        begin
          application = load_application!
        rescue StandardError
          # Veltrunodefile が存在しないディレクトリでもデフォルト設定または CLI オプションで実行可能
        end

        source_dir = if @options[:file] && File.exist?(@options[:file].to_s)
                       File.dirname(File.expand_path(@options[:file]))
                     else
                       Dir.pwd
                     end
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        cache_dir = File.join(source_dir, '.veltrunode', 'cache')
        cache_config = application.respond_to?(:cache_config) ? application.cache_config : {}

        report = Veltrunode::Build::Cache.prune(
          cache_dir: cache_dir,
          cache_config: cache_config,
          max_size_mb: @options[:max_size_mb],
          prune_after_days: @options[:prune_after_days],
          dry_run: @options[:dry_run] || false
        )

        if @options[:format] == :json
          output_json(
            command: 'cache prune',
            status: 'success',
            diagnostics: [],
            data: report.to_h
          )
        else
          print_cache_prune_text(report)
        end

        EXIT_SUCCESS
      end

      def print_cache_prune_text(report)
        title = if report.dry_run?
                  'Veltrunode Build Cache Prune Report [DRY-RUN]'
                else
                  'Veltrunode Build Cache Prune Report'
                end
        $stdout.puts '=' * 80
        $stdout.puts "  #{title}"
        $stdout.puts '=' * 80
        $stdout.puts "Cache Directory:      #{report.cache_dir}"
        $stdout.puts "Max Size Policy:      #{report.max_size_mb} MB (#{format_bytes(report.max_size_bytes)})"
        $stdout.puts "Expiration Policy:    #{report.prune_after_days} days"
        $stdout.puts "\nSummary:"
        $stdout.puts "  Entries Before:     #{report.total_entries_before} (#{format_bytes(report.total_bytes_before)})"
        $stdout.puts "  Entries After:      #{report.total_entries_after} (#{format_bytes(report.total_bytes_after)})"
        $stdout.puts "  Pruned Entries:     #{report.pruned_count} " \
                     "(Expired: #{report.expired_count}, LRU Capacity: #{report.lru_evicted_count})"
        $stdout.puts "  Freed Space:        #{format_bytes(report.freed_bytes)}"

        if report.pruned_entries.any?
          header = report.dry_run? ? "\nPrune Candidates:" : "\nPruned Entries:"
          $stdout.puts header
          report.pruned_entries.each do |entry|
            hash_short = entry['content_hash'].to_s[0..11]
            reason_label = entry['reason'] == 'expired' ? 'EXPIRED' : 'LRU_CAPACITY'
            $stdout.puts "  - #{hash_short}... [#{reason_label}] #{format_bytes(entry['size_bytes'])} " \
                         "(last accessed: #{entry['last_accessed_at']})"
          end
        end

        $stdout.puts '=' * 80
      end

      def format_bytes(bytes)
        b = bytes.to_i
        if b >= 1_048_576
          format('%<mb>.1f MB (%<bytes>d bytes)', mb: b / 1_048_576.0, bytes: b)
        elsif b >= 1_024
          format('%<kb>.1f KB (%<bytes>d bytes)', kb: b / 1_024.0, bytes: b)
        else
          "#{b} bytes"
        end
      end

      def execute_schedule_preview
        @current_command = 'schedule preview'
        name = @argv.first
        if name.nil? || name.strip.empty?
          return handle_error('Schedule name is required for schedule preview.', EXIT_INVALID_INPUT)
        end

        count_raw = @options[:count]
        count = count_raw.to_s.strip.empty? ? 10 : count_raw.to_i
        if count <= 0 || (count_raw && count_raw.to_s !~ /\A\d+\z/)
          return handle_error("Invalid count '#{count_raw}'. Count must be a positive integer.", EXIT_INVALID_INPUT)
        end

        application = load_application!
        schedule = application.schedules.find { |s| s.name == name }
        unless schedule
          return handle_error("Schedule '#{name}' not found in application '#{application.name}'.",
                              EXIT_INVALID_INPUT)
        end

        require_relative 'scheduler'

        begin
          result = Veltrunode::Scheduler.preview(schedule, count: count)
        rescue Veltrunode::Scheduler::ScheduleExpressionError => e
          return handle_error(e.message, EXIT_VALIDATION_FAILED)
        rescue StandardError => e
          return handle_error(e.message, EXIT_INVALID_INPUT)
        end

        if @options[:format] == :json
          output_json(
            command: 'schedule preview',
            status: 'success',
            diagnostics: [],
            data: result.to_h
          )
        else
          print_schedule_preview_text(result)
        end

        EXIT_SUCCESS
      end

      def execute_tail
        @current_command = 'tail'
        targets = @argv.dup
        return handle_error('Function name is required for tail command.', EXIT_INVALID_INPUT) if targets.empty?

        application = nil
        begin
          application = load_application!
        rescue StandardError
          # Veltrunodefile がない場合でも直接指定された関数名で実行可能
        end

        resolved_targets = targets.map do |name|
          if application.respond_to?(:functions)
            matching_fn = application.functions.find { |f| f.logical_name == name }
            matching_fn ? matching_fn.logical_name : name
          else
            name
          end
        end

        region = @options[:region] || (application.respond_to?(:region) ? application.region : nil)

        begin
          streamer = Veltrunode::AWS::LogStreamer.new(
            targets: resolved_targets,
            region: region,
            filter_pattern: @options[:filter_pattern],
            since: @options[:since],
            follow: @options[:follow],
            format: @options[:format]
          )
        rescue ArgumentError => e
          return handle_error(e.message, EXIT_INVALID_INPUT)
        end

        trap_installed = false
        begin
          trap('INT') do
            streamer.stop!
          end
          trap_installed = true
        rescue ArgumentError
          # シグナル非サポート環境ではトラップをスキップ
        end

        begin
          streamer.stream
        rescue Veltrunode::AWS::LogStreamError => e
          exit_code = if e.message.include?('authorization failed') || e.message.include?('MissingCredentials')
                        EXIT_AWS_AUTH_FAILED
                      else
                        EXIT_INVALID_INPUT
                      end
          return handle_error(e.message, exit_code)
        rescue Interrupt
          return EXIT_SUCCESS
        ensure
          trap('INT', 'DEFAULT') if trap_installed
        end

        EXIT_SUCCESS
      end

      def execute_metrics
        @current_command = 'metrics'
        fn_arg = @argv.first

        application = nil
        begin
          application = load_application!
        rescue StandardError
          # Veltrunodefile がないディレクトリでも直接関数名を指定して実行可能
        end

        target_functions = []
        if fn_arg && !fn_arg.strip.empty?
          target_functions = [fn_arg.strip]
        elsif application.respond_to?(:functions) && !application.functions.empty?
          target_functions = application.functions.map(&:logical_name)
        else
          return handle_error(
            'Function name is required when Veltrunodefile is not found or has no functions.',
            EXIT_INVALID_INPUT
          )
        end

        period = @options[:period] || '24h'
        region = @options[:region] || (application.respond_to?(:region) ? application.region : nil)

        begin
          collector = Veltrunode::AWS::MetricsCollector.new(
            region: region,
            period: period
          )
        rescue ArgumentError => e
          return handle_error(e.message, EXIT_INVALID_INPUT)
        end

        begin
          metrics_results = collector.collect_all(target_functions)
        rescue Veltrunode::AWS::MetricsError => e
          exit_code = if e.message.include?('authorization failed') || e.message.include?('MissingCredentials')
                        EXIT_AWS_AUTH_FAILED
                      else
                        EXIT_INVALID_INPUT
                      end
          return handle_error(e.message, exit_code)
        rescue StandardError => e
          return handle_error("Failed to collect metrics: #{e.message}", EXIT_INVALID_INPUT)
        end

        if @options[:format] == :json
          output_metrics_json(metrics_results, period: period, region: collector.region)
        else
          print_metrics_table(metrics_results, period: period, region: collector.region)
        end

        EXIT_SUCCESS
      end

      def print_metrics_table(metrics_results, period:, region:)
        $stdout.puts '=' * 115
        $stdout.puts "  Veltrunode Lambda Metrics (Period: #{period}, Region: #{region})"
        $stdout.puts '=' * 115

        headers = [
          'Function'.ljust(20),
          'Invocations'.rjust(14),
          'Errors'.rjust(10),
          'Error Rate'.rjust(12),
          'Throttles'.rjust(12),
          'Duration (p50)'.rjust(16),
          '(p95)'.rjust(12),
          '(p99)'.rjust(12)
        ].join(' ')
        $stdout.puts headers
        $stdout.puts '-' * 115

        metrics_results.each do |m|
          inv_str = format_number(m.invocations)
          err_str = format_number(m.errors)
          rate_str = "#{format('%.2f', m.error_rate)}%"
          thr_str = format_number(m.throttles)
          p50_str = m.duration_p50 ? "#{m.duration_p50} ms" : '-'
          p95_str = m.duration_p95 ? "#{m.duration_p95} ms" : '-'
          p99_str = m.duration_p99 ? "#{m.duration_p99} ms" : '-'

          row = [
            m.function_name.ljust(20),
            inv_str.rjust(14),
            err_str.rjust(10),
            rate_str.rjust(12),
            thr_str.rjust(12),
            p50_str.rjust(16),
            p95_str.rjust(12),
            p99_str.rjust(12)
          ].join(' ')
          $stdout.puts row
        end

        $stdout.puts '=' * 115
      end

      def format_number(num)
        num.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\1,').reverse
      end

      def output_metrics_json(metrics_results, period:, region:)
        start_time = metrics_results.first&.start_time&.iso8601
        end_time = metrics_results.first&.end_time&.iso8601

        data = {
          'period' => period,
          'region' => region,
          'start_time' => start_time,
          'end_time' => end_time,
          'functions' => metrics_results.map(&:to_h)
        }

        output_json(
          command: 'metrics',
          status: 'success',
          diagnostics: [],
          data: data
        )
      end

      def print_schedule_preview_text(result)
        $stdout.puts '=' * 80
        $stdout.puts '  Veltrunode Schedule Preview'
        $stdout.puts '=' * 80
        $stdout.puts "Schedule:         #{result.schedule_name}"
        $stdout.puts "Target Function:  #{result.target_function || '(none)'}"
        $stdout.puts "Expression:       #{result.expression} (#{result.expression_type})"
        $stdout.puts "Timezone:         #{result.timezone}"
        $stdout.puts "Count:            #{result.count}"
        $stdout.puts "Base Time (UTC):  #{result.from_time.utc.strftime('%Y-%m-%d %H:%M:%S UTC')}"
        $stdout.puts "\nUpcoming Occurrences:"

        result.occurrences.each do |occ|
          seq = "##{occ.sequence}".ljust(5)
          local = occ.local_display.ljust(34)
          utc = occ.utc_display
          line = "  #{seq} #{local} |  #{utc}"
          if occ.dst_transition
            trans = occ.dst_transition
            line += "  * [DST Transition] #{trans.from_abbr} -> #{trans.to_abbr}"
          end
          $stdout.puts line
          $stdout.puts "        Notice: #{occ.shift_notice}" if occ.shift_notice
        end

        $stdout.puts "\nDST Transitions:"
        if result.dst_transitions.empty?
          $stdout.puts '  None in this preview window.'
        else
          result.dst_transitions.each do |dt|
            $stdout.puts "  - ##{dt.sequence}: #{dt.description}"
          end
        end

        $stdout.puts "\n#{'-' * 80}"
        $stdout.puts "Note: #{result.disclaimer}"
        $stdout.puts '=' * 80
      end

      def load_application!
        file_path = @options[:file]
        file_path = nil if file_path.respond_to?(:empty?) && file_path.empty?
        # rubocop:disable-next Naming/MemoizedInstanceVariableName
        @loaded_application ||= file_path ? Veltrunode::SettingsLoader.load(file_path: file_path) : Veltrunode::SettingsLoader.load
      end

      def execute_diff
        @current_command = 'diff'
        application = load_application!
        if @options[:stage] && application.respond_to?(:with_stage)
          application = application.with_stage(@options[:stage])
        end
        region = @options[:region] || (application.respond_to?(:region) ? application.region : nil)
        targets = resolve_diff_targets(application, @argv.first)

        results = targets.map do |target|
          Veltrunode::AWS::TemplateDiffer.diff(
            application: target[:application],
            stack_name: target[:stack_name],
            region: region,
            context_lines: @options[:context_lines]
          )
        end

        if @options[:format] == :json
          data = if results.size == 1
                   results.first.to_h
                 else
                   {
                     'has_changes' => results.any?(&:changes?),
                     'stacks_count' => results.size,
                     'stacks' => results.map(&:to_h)
                   }
                 end
          output_json_success(data, command: 'diff')
        else
          use_color = @options[:color] ? true : false
          results.each { |res| print_template_diff_text(res, use_color: use_color) }
        end

        EXIT_SUCCESS
      rescue Veltrunode::AWS::TemplateDiffError => e
        handle_error(e.message, e.exit_code)
      end

      def resolve_diff_targets(application, explicit_arg)
        requested = explicit_arg || @options[:stack]
        if application.respond_to?(:multi_stack?) && application.multi_stack?
          require_relative 'graph/stack_graph'
          graph = Veltrunode::Graph::StackGraph.build(application)
          stacks = if requested && !requested.to_s.strip.empty?
                     matched = application.stacks[requested.to_s]
                     unless matched
                       raise Veltrunode::ValidationError,
                             "Stack '#{requested}' is not defined in application '#{application.name}'."
                     end
                     [matched]
                   else
                     graph.deploy_order
                   end

          return stacks.map do |st|
            stack_app = st.to_application(application)
            { application: stack_app, stack_name: stack_app.effective_stack_name }
          end
        end

        stack_name = if requested && !requested.to_s.strip.empty?
                       requested.to_s.strip
                     elsif application.respond_to?(:effective_stack_name)
                       application.effective_stack_name
                     else
                       "#{application.name}-#{application.stage}"
                     end
        [{ application: application, stack_name: stack_name }]
      end

      def print_template_diff_text(res, use_color: true)
        status_tag = res.remote_exists? ? '' : ' [NEW STACK]'
        $stdout.puts '=' * 80
        $stdout.puts "  Veltrunode Template Diff: #{res.stack_name}#{status_tag}"
        $stdout.puts '=' * 80

        unless res.changes?
          $stdout.puts "No differences detected between deployed stack '#{res.stack_name}' and local template."
          $stdout.puts '=' * 80
          return
        end

        print_diff_resource_summary(res, use_color: use_color)
        $stdout.puts "Lines: +#{res.added_lines} / -#{res.removed_lines}"
        $stdout.puts '-' * 80
        diff_body = use_color ? res.colored_diff : res.unified_diff
        $stdout.print diff_body
        $stdout.puts '=' * 80
      end

      def print_diff_resource_summary(res, use_color: true)
        add_lbl = colorize("+#{res.added_resources.size} added", "\e[32m", use_color)
        mod_lbl = colorize("~#{res.modified_resources.size} modified", "\e[33m", use_color)
        rem_lbl = colorize("-#{res.removed_resources.size} removed", "\e[31m", use_color)
        $stdout.puts "Resources: #{add_lbl}, #{mod_lbl}, #{rem_lbl}"

        res.added_resources.each do |id|
          $stdout.puts "  #{colorize("[+] #{id}", "\e[32m", use_color)}"
        end
        res.modified_resources.each do |id|
          $stdout.puts "  #{colorize("[~] #{id}", "\e[33m", use_color)}"
        end
        res.removed_resources.each do |id|
          $stdout.puts "  #{colorize("[-] #{id}", "\e[31m", use_color)}"
        end
      end

      def colorize(text, ansi_code, enabled)
        enabled ? "#{ansi_code}#{text}\e[0m" : text
      end

      def execute_drift_detect
        @current_command = 'drift detect'
        explicit_arg = @argv.first
        application = load_application_for_drift(explicit_arg)
        target_stacks = resolve_drift_target_stacks(application, explicit_arg)
        region = @options[:region] || (application.respond_to?(:region) ? application.region : nil)

        reports = target_stacks.map do |stack_name|
          Veltrunode::AWS::DriftDetector.detect(
            application: application,
            stack_name: stack_name,
            region: region
          )
        end

        any_drifted = reports.any?(&:drifted?)
        fail_on_drift = @options[:fail_on_drift] ? true : false
        exit_code = any_drifted && fail_on_drift ? EXIT_DRIFT_DETECTED : EXIT_SUCCESS
        all_diags = reports.flat_map(&:diagnostics)

        if @options[:format] == :json
          status_str = exit_code == EXIT_SUCCESS ? 'success' : 'error'
          data = if reports.size == 1
                   reports.first.to_h.merge('fail_on_drift' => fail_on_drift, 'exit_code' => exit_code)
                 else
                   {
                     'drifted' => any_drifted,
                     'stacks_count' => reports.size,
                     'drifted_stacks_count' => reports.count(&:drifted?),
                     'stacks' => reports.map(&:to_h),
                     'fail_on_drift' => fail_on_drift,
                     'exit_code' => exit_code
                   }
                 end
          output_json(command: 'drift detect', status: status_str, diagnostics: all_diags, data: data)
        else
          reports.each { |report| print_drift_report_text(report) }
          if any_drifted && fail_on_drift
            $stdout.puts '[FAIL] Drift detected and --fail-on-drift is enabled (exiting with code 1).'
          end
        end

        exit_code
      rescue Veltrunode::AWS::DriftDetectionError => e
        handle_error(e.message, e.exit_code)
      end

      def load_application_for_drift(explicit_arg)
        app = load_application!
        app = app.with_stage(@options[:stage]) if @options[:stage] && app.respond_to?(:with_stage)
        app
      rescue StandardError
        return nil if explicit_arg || @options[:stack]

        raise
      end

      def resolve_drift_target_stacks(application, explicit_arg)
        requested = explicit_arg || @options[:stack]
        if requested && !requested.to_s.strip.empty?
          if application.respond_to?(:multi_stack?) && application.multi_stack?
            matched = application.stacks[requested.to_s]
            return [matched.cloudformation_stack_name(application)] if matched
          end
          return [requested.to_s.strip]
        end

        if application.respond_to?(:multi_stack?) && application.multi_stack?
          require_relative 'graph/stack_graph'
          return Veltrunode::Graph::StackGraph.build(application).deploy_order.map do |stack|
            stack.cloudformation_stack_name(application)
          end
        end

        if application.respond_to?(:effective_stack_name)
          [application.effective_stack_name]
        else
          ["#{application.name}-#{application.stage}"]
        end
      end

      def print_drift_report_text(report)
        $stdout.puts '=' * 80
        $stdout.puts '  Veltrunode CloudFormation Drift Detection Report'
        $stdout.puts '=' * 80
        $stdout.puts "Stack Name:           #{report.stack_name}"
        $stdout.puts "Detection ID:         #{report.stack_drift_detection_id}"
        $stdout.puts "Stack Drift Status:   #{report.stack_drift_status}"
        $stdout.puts "Detection Status:     #{report.detection_status}"
        if report.detection_status_reason && !report.detection_status_reason.empty?
          $stdout.puts "Status Reason:        #{report.detection_status_reason}"
        end
        $stdout.puts "Drifted Resources:    #{report.drifted_stack_resource_count} / #{report.resource_drifts.size}"

        if report.drifted_resources.empty?
          $stdout.puts "\nNo drift detected. All resources are IN_SYNC."
        else
          $stdout.puts "\nDrifted Resource Details:"
          report.drifted_resources.each do |res|
            $stdout.puts "  [#{res.stack_resource_drift_status}] #{res.logical_resource_id} (#{res.resource_type})"
            $stdout.puts "    Physical ID: #{res.physical_resource_id}" if res.physical_resource_id
            if res.deleted?
              $stdout.puts '    Status: Resource has been deleted outside of CloudFormation.'
            elsif !res.property_differences.empty?
              $stdout.puts '    Property Differences:'
              res.property_differences.each do |diff|
                $stdout.puts "      [#{diff.symbol_tag}] #{diff.property_path} (#{diff.difference_type})"
                $stdout.puts "          - Expected: #{diff.expected_value}" unless diff.expected_value.nil?
                $stdout.puts "          + Actual:   #{diff.actual_value}" unless diff.actual_value.nil?
              end
            end
          end
        end

        $stdout.puts '=' * 80
      end

      def execute_iam_infer
        application = load_application!
        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        target_functions = @argv.reject { |arg| arg.start_with?('-') }
        report = Veltrunode::IAM::PolicyInferrer.infer_application(
          application,
          source_dir: source_dir,
          function_names: target_functions
        )

        if !target_functions.empty? && report.functions.empty?
          return handle_error("Function '#{target_functions.join(', ')}' not found.", EXIT_INVALID_INPUT)
        end

        exit_code = @options[:strict] && !report.compliant? ? EXIT_POLICY_VIOLATION : EXIT_SUCCESS

        if @options[:policy_only]
          output_iam_policy_only(report)
        elsif @options[:format] == :json
          output_iam_infer_json(report, exit_code)
        else
          output_iam_infer_text(report)
        end

        exit_code
      end

      def output_iam_policy_only(report)
        if report.functions.size == 1
          $stdout.puts report.functions.first.to_policy_json(pretty: true)
        else
          policies = report.functions.to_h { |fn_res| [fn_res.function_name, fn_res.inferred_policy] }
          $stdout.puts JSON.pretty_generate(policies)
        end
      end

      def output_iam_infer_json(report, exit_code)
        if exit_code == EXIT_SUCCESS
          output_json_success(report.to_h, report.diagnostics)
        else
          msg = "IAM least-privilege check failed with #{report.diagnostics.size} warning(s)."
          output_json_error(msg, exit_code, report.diagnostics, data: report.to_h)
        end
      end

      def output_iam_infer_text(report)
        $stdout.puts '=' * 80
        $stdout.puts "  Veltrunode IAM Least-Privilege Inference Report (#{report.application_name})"
        $stdout.puts '=' * 80

        if report.functions.empty?
          $stdout.puts 'No functions found in application.'
          $stdout.puts '=' * 80
          return
        end

        report.functions.each do |fn_res|
          print_function_iam_inference_text(fn_res)
        end

        unless report.diagnostics.empty?
          $stdout.puts 'Diagnostics:'
          report.diagnostics.each do |diag|
            prefix = diag.severity == :error ? '[ERROR]' : '[WARN]'
            $stdout.puts "  #{prefix} [#{diag.code}] #{diag.summary}"
            if diag.suggested_action && !diag.suggested_action.empty?
              $stdout.puts "    Suggested action: #{diag.suggested_action}"
            end
          end
        end

        $stdout.puts '=' * 80
      end

      def print_function_iam_inference_text(fn_res)
        lang_label = fn_res.language ? " (#{fn_res.language})" : ''
        status_label = fn_res.least_privilege_compliant? ? 'COMPLIANT' : 'NEEDS ATTENTION'
        $stdout.puts "Function: #{fn_res.function_name}#{lang_label} [#{status_label}]"
        $stdout.puts "  Analyzed Files:  #{fn_res.analyzed_files.empty? ? '(none)' : fn_res.analyzed_files.join(', ')}"

        unless fn_res.detected_calls.empty?
          $stdout.puts '  Detected SDK Calls:'
          fn_res.detected_calls.each do |call|
            $stdout.puts "    - #{call.file}:#{call.line} #{call.service}.#{call.sdk_method} -> " \
                         "#{call.iam_actions.join(', ')}"
          end
        end

        inferred_str = fn_res.inferred_actions.empty? ? '(none)' : fn_res.inferred_actions.join(', ')
        granted_str = fn_res.granted_actions.empty? ? '(none)' : fn_res.granted_actions.join(', ')
        $stdout.puts "  Inferred Actions: #{inferred_str}"
        $stdout.puts "  Granted Actions:  #{granted_str}"
        $stdout.puts "  Missing Actions:  #{fn_res.missing_actions.join(', ')}" unless fn_res.missing_actions.empty?
        unless fn_res.excessive_actions.empty?
          $stdout.puts "  Excessive Actions: #{fn_res.excessive_actions.join(', ')}"
        end
        $stdout.puts '  Generated IAM Policy:'
        fn_res.to_policy_json(pretty: true).each_line { |line| $stdout.puts "    #{line}" }
        $stdout.puts ''
      end

      def execute_dev
        @current_command = 'dev'
        application = load_application!
        file_path = File.expand_path(@options[:file] || 'Veltrunodefile')
        source_dir = File.dirname(file_path)
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        server = Veltrunode::Dev::Server.new(
          application: application,
          source_dir: source_dir,
          file_path: file_path,
          host: @options[:host] || Veltrunode::Dev::Server::DEFAULT_HOST,
          port: @options[:port] || Veltrunode::Dev::Server::DEFAULT_PORT,
          watch: @options[:watch],
          efs_dir: @options[:efs_dir],
          env_files: @options[:env_files],
          output: $stdout
        )
        server.start(blocking: true)
        EXIT_SUCCESS
      end

      def execute_vpc_verify
        @current_command = 'vpc verify'
        app = load_application!
        name = @argv.reject { |arg| arg.start_with?('-') }.first

        report = Veltrunode::AWS::Inspectors::VpcInspector.inspect(
          app,
          target_name: name,
          aws_region: @options[:region]
        )

        if @options[:format] == :json
          status_str = report.success? ? 'success' : 'error'
          output_json(command: 'vpc verify', status: status_str, diagnostics: report.diagnostics, data: report.to_h)
        else
          print_vpc_verify_text_report(report)
        end

        report.success? ? EXIT_SUCCESS : EXIT_VALIDATION_FAILED
      end

      def print_vpc_verify_text_report(report)
        $stdout.puts '=' * 80
        $stdout.puts '  Veltrunode VPC & PrivateLink Verification Report'
        $stdout.puts '=' * 80
        $stdout.puts "Target:              #{report.target_name}"
        $stdout.puts "Function:            #{report.function_name || '(none)'}"
        $stdout.puts "VPC ID:              #{report.vpc_id || '(unknown)'}"
        subnets_str = report.subnet_ids.empty? ? '(none)' : report.subnet_ids.join(', ')
        $stdout.puts "Subnets:             #{subnets_str}"
        $stdout.puts "Overall Confidence:  #{report.overall_confidence}"
        $stdout.puts "\nChecks:"

        report.checks.each do |check|
          tag = case check.status
                when :passed then '[PASSED]'
                when :warning then '[WARNING]'
                when :failed then '[FAILED]'
                else '[SKIPPED]'
                end
          $stdout.puts "  #{tag.ljust(9)} #{format_check_name(check.name)} (confidence: #{check.confidence})"
          $stdout.puts "            - #{check.summary}"

          next unless check.diagnostic

          diag = check.diagnostic
          $stdout.puts "            - #{diag.code}: #{diag.summary}"
          $stdout.puts "              Suggested action: #{diag.suggested_action}"
        end

        unattached_diags = report.diagnostics - report.checks.map(&:diagnostic).compact
        unless unattached_diags.empty?
          $stdout.puts "\nDiagnostics:"
          unattached_diags.each do |diag|
            prefix = diag.severity == :error ? '[ERROR]' : '[WARN]'
            $stdout.puts "  #{prefix} #{diag.code}: #{diag.summary}"
            $stdout.puts "         Suggested action: #{diag.suggested_action}"
          end
        end

        $stdout.puts "\nDiagnostic Limitations:"
        report.limitations.each do |lim|
          $stdout.puts "  - #{lim}"
        end
        $stdout.puts '=' * 80
      end

      def execute_guardrails_check
        application = load_application!
        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        report = Veltrunode::IAM::GuardrailEvaluator.evaluate_application(
          application,
          source_dir: source_dir,
          guardrails_path: @options[:guardrails]
        )

        exit_code = report.compliant? ? EXIT_SUCCESS : EXIT_POLICY_VIOLATION

        if @options[:format] == :json
          if exit_code == EXIT_SUCCESS
            output_json_success(report.to_h, report.diagnostics)
          else
            msg = "Organization guardrail check failed with #{report.errors_count} violation(s)."
            output_json_error(msg, exit_code, report.diagnostics, data: report.to_h)
          end
        else
          output_guardrails_check_text(report)
        end

        exit_code
      end

      def execute_guardrails_init
        target_arg = @argv.reject { |arg| arg.start_with?('-') }.first
        dest = target_arg || '.veltrunode/guardrails.yml'
        abs_dest = File.expand_path(dest)

        if File.exist?(abs_dest)
          msg = "Guardrail policy file already exists: #{dest}"
          return handle_error(msg, EXIT_INVALID_INPUT)
        end

        FileUtils.mkdir_p(File.dirname(abs_dest))
        File.write(abs_dest, Veltrunode::IAM::GuardrailPolicy.default_template_yaml)

        if @options[:format] == :json
          output_json_success({ 'message' => "Created guardrail policy file: #{dest}", 'path' => abs_dest })
        else
          $stdout.puts "Created guardrail policy file: #{dest}"
          $stdout.puts 'Run `veltrunode validate` or `veltrunode guardrails check` to verify compliance.'
        end

        EXIT_SUCCESS
      end

      def output_guardrails_check_text(report)
        $stdout.puts '=' * 80
        $stdout.puts '  Veltrunode Organization Guardrails (SCP) Compliance Report'
        $stdout.puts '=' * 80

        if report.policy.nil? && report.diagnostics.empty?
          $stdout.puts 'No organization guardrail policy file found.'
          $stdout.puts 'Hint: Create .veltrunode/guardrails.yml via `veltrunode guardrails init` ' \
                       'or pass `--guardrails <path>`.'
          $stdout.puts '=' * 80
          return
        end

        if report.policy
          $stdout.puts "Policy:            #{report.policy.name} (#{report.policy.enforcement})"
          $stdout.puts "Source:            #{report.policy.source_path}" if report.policy.source_path
          $stdout.puts "Checked Resources: #{Array(report.checked_resources).size}"
        end

        status = report.compliant? ? 'COMPLIANT' : "NON-COMPLIANT (#{report.errors_count} violation(s))"
        $stdout.puts "Status:            #{status}"

        unless report.diagnostics.empty?
          $stdout.puts ''
          $stdout.puts 'Violations / Diagnostics:'
          report.diagnostics.each do |diag|
            prefix = diag.severity == :error ? '[ERROR]' : '[WARN]'
            $stdout.puts "  #{prefix} [#{diag.code}] #{diag.summary}"
            if diag.suggested_action && !diag.suggested_action.empty?
              $stdout.puts "    Suggested action: #{diag.suggested_action}"
            end
          end
        end

        $stdout.puts '=' * 80
      end

      def parse_oidc_options!
        extract_single_option('--provider', :provider)
        extract_single_option('--repo', :repo)
        extract_single_option('--role-name', :role_name)
        extract_single_option('--stack-prefix', :stack_prefix)
        extract_single_option('--output', :output, aliases: ['-o'])
        extract_single_option('--existing-provider-arn', :existing_provider_arn)
        extract_single_option('--gitlab-host', :gitlab_host)
        extract_single_option('--audience', :audience)
        extract_single_option('--max-session-duration', :max_session_duration)

        extract_multi_option('--branch', :oidc_branches)
        extract_multi_option('--environment', :oidc_environments)
        extract_multi_option('--tag', :oidc_tags)
        extract_multi_option('--thumbprint', :oidc_thumbprints)

        if @argv.include?('--no-create-provider')
          @options[:oidc_create_provider] = false
          @argv.delete('--no-create-provider')
        end

        if @argv.include?('--pull-request') || @argv.include?('--allow-pr')
          @options[:oidc_allow_pr] = true
          @argv.delete('--pull-request')
          @argv.delete('--allow-pr')
        end

        if @argv.include?('--read-only') || @argv.include?('--readonly')
          @options[:oidc_readonly] = true
          @argv.delete('--read-only')
          @argv.delete('--readonly')
        end

        return unless @argv.include?('--snippet')

        @options[:oidc_snippet] = true
        @argv.delete('--snippet')
      end

      def extract_single_option(flag, key, aliases: [])
        ([flag] + aliases).each do |name|
          if (idx = @argv.index(name))
            if (val = @argv[idx + 1])
              @options[key] = val
              @argv.delete_at(idx + 1)
            end
            @argv.delete_at(idx)
          elsif (idx = @argv.find_index { |arg| arg.start_with?("#{name}=") })
            @options[key] = @argv[idx].split('=', 2)[1]
            @argv.delete_at(idx)
          end
        end
      end

      def extract_multi_option(flag, key)
        while (idx = @argv.index(flag))
          if (val = @argv[idx + 1])
            @options[key] << val
            @argv.delete_at(idx + 1)
          end
          @argv.delete_at(idx)
        end
        while (idx = @argv.find_index { |arg| arg.start_with?("#{flag}=") })
          @options[key] << @argv[idx].split('=', 2)[1]
          @argv.delete_at(idx)
        end
      end

      def execute_oidc_setup
        @current_command = 'oidc setup'
        app_defaults = load_optional_oidc_app_defaults

        oidc_opts = {
          provider: @options[:provider],
          repo: @options[:repo],
          branches: @options[:oidc_branches],
          environments: @options[:oidc_environments],
          tags: @options[:oidc_tags],
          allow_pull_requests: @options[:oidc_allow_pr] || false,
          role_name: @options[:role_name],
          stack_prefix: @options[:stack_prefix] || app_defaults[:stack_prefix],
          bucket: @options[:bucket] || app_defaults[:bucket],
          region: @options[:region] || app_defaults[:region],
          create_provider: @options[:oidc_create_provider],
          existing_provider_arn: @options[:existing_provider_arn],
          gitlab_host: @options[:gitlab_host],
          audience: @options[:audience],
          thumbprints: @options[:oidc_thumbprints],
          policy_mode: @options[:oidc_readonly] ? 'readonly' : 'deploy',
          output_path: @options[:output]
        }
        oidc_opts[:max_session_duration] = @options[:max_session_duration] if @options[:max_session_duration]

        result = Veltrunode::IAM::OidcSetup.generate(**oidc_opts)

        if @options[:format] == :json
          output_json_success(result.to_h)
        elsif @options[:oidc_snippet]
          $stdout.puts result.ci_snippet
        elsif result.output_path
          output_oidc_setup_summary_text(result)
        else
          $stdout.puts result.template_yaml
        end

        EXIT_SUCCESS
      rescue ArgumentError => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def load_optional_oidc_app_defaults
        file_path = @options[:file] || 'Veltrunodefile'
        return {} unless File.exist?(file_path)

        app = Veltrunode::SettingsLoader.load(file_path: file_path)
        defaults = {}
        defaults[:stack_prefix] = app.name if app.respond_to?(:name) && app.name && !app.name.to_s.empty?
        if app.respond_to?(:artifact_bucket) && app.artifact_bucket && !app.artifact_bucket.to_s.empty?
          defaults[:bucket] = app.artifact_bucket
        end
        defaults[:region] = app.region if app.respond_to?(:region) && app.region && !app.region.to_s.empty?
        defaults
      rescue StandardError
        {}
      end

      def output_oidc_setup_summary_text(result)
        cfg = result.config
        $stdout.puts '=' * 80
        $stdout.puts "  Veltrunode CI OIDC Role Setup (#{cfg.provider_label})"
        $stdout.puts '=' * 80
        $stdout.puts "Template Written:  #{result.output_path}"
        $stdout.puts "Provider URL:      #{cfg.provider_url}"
        $stdout.puts "Repository:        #{cfg.repo}"
        $stdout.puts "Role Name:         #{cfg.role_name}"
        $stdout.puts "Stack Prefix:      #{cfg.stack_prefix}"
        $stdout.puts "Policy Mode:       #{cfg.policy_mode}"
        $stdout.puts "Create Provider:   #{cfg.create_provider?}"
        $stdout.puts 'Allowed Subjects:'
        result.subject_claims.each { |claim| $stdout.puts "  - #{claim}" }
        $stdout.puts ''
        $stdout.puts 'CI Workflow Snippet:'
        $stdout.puts '-' * 80
        $stdout.puts result.ci_snippet
        $stdout.puts '=' * 80
      end

      def parse_compliance_options!
        extract_single_option('--standard', :compliance_standard, aliases: ['--framework'])
        extract_single_option('--report-format', :report_format)
        extract_single_option('--template', :template_path, aliases: ['-t'])
      end

      def parse_local_efs_options!
        extract_single_option('--nfs-image', :nfs_image)
        extract_single_option('--nfs-port', :nfs_port)
        extract_single_option('--uid', :posix_uid)
        extract_single_option('--gid', :posix_gid)

        if @argv.include?('--no-local-efs')
          @options[:no_local_efs] = true
          @argv.delete('--no-local-efs')
        end

        return unless @argv.include?('--container-probe')

        @options[:container_probe] = true
        @argv.delete('--container-probe')
      end

      def parse_tune_options!
        extract_single_option('--power-values', :power_values, aliases: ['--memory-values'])
        extract_single_option('--strategy', :tune_strategy)
        extract_single_option('--balanced-weight', :balanced_weight)
        extract_single_option('--num', :tune_iterations, aliases: ['--iterations'])
        extract_single_option('--payload', :tune_payload)
        extract_single_option('--state-machine', :state_machine_arn)

        if @argv.include?('--apply')
          @options[:tune_apply] = true
          @argv.delete('--apply')
        end

        return unless @argv.include?('--no-parallel')

        @options[:tune_no_parallel] = true
        @argv.delete('--no-parallel')
      end

      def parse_efs_cost_options!
        extract_single_option('--size-gb', :efs_size_gb)
        extract_single_option('--access-pattern', :efs_access_pattern)
        extract_single_option('--hot-ratio', :efs_hot_ratio)
        extract_single_option('--monthly-read-gb', :efs_monthly_read_gb)
        extract_single_option('--storage-class', :efs_storage_class)
        extract_single_option('--archive-days', :efs_archive_days)
      end

      def parse_graviton_options!
        extract_single_option('--memory', :bench_memory_mb)
        extract_single_option('--warmup', :bench_warmup)
        extract_single_option('--monthly-invocations', :monthly_invocations, aliases: ['--monthly'])
      end

      def parse_cost_estimate_options!
        extract_single_option('--avg-duration-ms', :avg_duration_ms, aliases: ['--duration-ms'])
        extract_single_option('--efs-gb', :efs_storage_gb, aliases: ['--efs-storage-gb'])
        extract_single_option('--usage-file', :usage_file)
        extract_single_option('--baseline', :cost_baseline, aliases: ['--compare', '--diff-base'])
        extract_single_option('--base-ref', :cost_base_ref)
        extract_single_option('--pricing-source', :pricing_source)

        if @argv.include?('--use-pricing-api')
          @options[:pricing_source] = 'api'
          @argv.delete('--use-pricing-api')
        end
        if @argv.include?('--include-free-tier') || @argv.include?('--free-tier')
          @options[:include_free_tier] = true
          @argv.delete('--include-free-tier')
          @argv.delete('--free-tier')
        end
        return unless @argv.include?('--markdown') || @argv.include?('--pr-comment')

        @options[:cost_markdown] = true
        @argv.delete('--markdown')
        @argv.delete('--pr-comment')
      end

      def execute_cost_estimate
        @current_command = 'cost estimate'
        application = load_application!

        opts = {
          monthly_invocations: @options[:monthly_invocations],
          avg_duration_ms: @options[:avg_duration_ms],
          efs_storage_gb: @options[:efs_storage_gb],
          usage_file: @options[:usage_file],
          include_free_tier: @options[:include_free_tier] || false,
          pricing_source: @options[:pricing_source] || 'static',
          aws_region: @options[:region],
          stage: @options[:stage],
          baseline: @options[:cost_baseline],
          base_ref: @options[:cost_base_ref],
          veltrunodefile_path: @options[:file] || 'Veltrunodefile'
        }

        report = Veltrunode::AWS::CostEstimator.estimate(application, **opts)
        markdown_str = Veltrunode::AWS::CostMarkdownReporter.render(report)
        output_path = @options[:output].to_s.strip
        output_path = nil if output_path.empty?

        write_cost_report_file(report, markdown_str, output_path) if output_path

        if @options[:format] == :json
          payload = report.to_h
          payload['markdown'] = markdown_str
          payload['output_path'] = output_path if output_path
          output_json_success(payload, report.diagnostics)
        elsif output_path
          output_cost_estimate_text(report)
          $stdout.puts "Cost report written to: #{output_path}"
        elsif cost_markdown_requested?
          $stdout.print(markdown_str)
        else
          output_cost_estimate_text(report)
        end
        EXIT_SUCCESS
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def cost_markdown_requested?
        @options[:cost_markdown] ||
          @options[:format] == :markdown ||
          @options[:report_format].to_s.downcase == 'markdown'
      end

      def write_cost_report_file(report, markdown_str, output_path)
        path_str = output_path.to_s
        FileUtils.mkdir_p(File.dirname(File.expand_path(path_str)))
        fmt = @options[:report_format].to_s.downcase
        if fmt == 'json' || (fmt.empty? && path_str.end_with?('.json'))
          File.write(path_str, "#{JSON.pretty_generate(report.to_h)}\n")
        else
          File.write(path_str, markdown_str)
        end
      end

      def output_cost_estimate_text(report)
        $stdout.puts '=' * 94
        $stdout.puts "  Veltrunode FinOps Monthly Cost Estimate (#{report.application_name} / #{report.stage})"
        $stdout.puts '=' * 94
        assump = report.usage_assumptions
        $stdout.puts "Region:        #{report.region} | Pricing Source: #{report.pricing_source}"
        $stdout.puts "Assumptions:   #{format_comma_int(assump['monthly_invocations'])} invokes/mo | " \
                     "#{assump['avg_duration_ms']} ms avg | #{assump['efs_storage_gb']} GB EFS | " \
                     "Free Tier: #{report.include_free_tier}"
        $stdout.puts "Total Cost:    #{format('$%<m>.2f', m: report.total_monthly_usd)} / month " \
                     "(#{format('$%<a>.2f', a: report.total_annual_usd)} / year)"

        if report.diff?
          pct = report.delta_pct ? format(' (%<p>+.1f%%)', p: report.delta_pct) : ''
          $stdout.puts "Baseline Diff: #{format('$%<b>.2f', b: report.baseline_monthly_usd)} -> " \
                       "#{format('$%<c>.2f', c: report.total_monthly_usd)} / mo " \
                       "(#{format_signed_dollar_str(report.delta_monthly_usd)}/mo#{pct}, " \
                       "#{format_signed_dollar_str(report.delta_annual_usd)}/yr) [vs #{report.baseline_label}]"
        end

        $stdout.puts ''
        if report.diff?
          $stdout.puts '1. Cost Diff by Resource:'
          $stdout.puts '  Status  | Service              | Resource             |  Before/mo |   After/mo |    Diff/mo'
          $stdout.puts "  #{'-' * 90}"
          report.resource_diffs.each do |d|
            tag = case d.status
                  when :added then '[+]'
                  when :removed then '[-]'
                  when :changed then '[~]'
                  else '[=]'
                  end
            $stdout.puts "  #{tag.ljust(7)} | #{d.service.ljust(20)} | #{d.resource_name.ljust(20)} | " \
                         "#{format('$%<b>.2f', b: d.before_monthly_usd).rjust(10)} | " \
                         "#{format('$%<a>.2f', a: d.after_monthly_usd).rjust(10)} | " \
                         "#{format_signed_dollar_str(d.delta_monthly_usd).rjust(10)}"
          end
        else
          $stdout.puts '1. Estimated Cost by Resource:'
          $stdout.puts '  Service              | Resource             |  Monthly  |   Annual  | Details'
          $stdout.puts "  #{'-' * 90}"
          report.resources.each do |res|
            $stdout.puts "  #{res.service.ljust(20)} | #{res.resource_name.ljust(20)} | " \
                         "#{format('$%<m>.2f', m: res.monthly_cost_usd).rjust(9)} | " \
                         "#{format('$%<a>.2f', a: res.annual_cost_usd).rjust(9)} | #{res.details}"
          end
        end

        $stdout.puts ''
        $stdout.puts '2. Breakdown by AWS Service:'
        report.service_totals.each do |svc, amt|
          $stdout.puts "  - #{svc.ljust(28)}: #{format('$%<m>.2f', m: amt).rjust(9)} / mo " \
                       "(#{format('$%<a>.2f', a: amt * 12.0).rjust(10)} / yr)"
        end

        unless report.recommendations.empty?
          $stdout.puts ''
          $stdout.puts 'FinOps Optimization Hints:'
          report.recommendations.each { |rec| $stdout.puts "  * #{rec}" }
        end

        report.diagnostics.each do |diag|
          $stdout.puts "[WARN] [#{diag.code}] #{diag.summary}"
        end
        $stdout.puts '=' * 94
      end

      def format_signed_dollar_str(val)
        v = val.to_f
        if v.positive?
          format('+$%<n>.2f', n: v)
        elsif v.negative?
          format('-$%<n>.2f', n: v.abs)
        else
          '$0.00'
        end
      end

      def parse_mock_event_options!
        parse_mock_event_single_options!
        extract_multi_option('--attr', :mock_attrs)
        extract_multi_option('--query', :mock_queries)
        extract_multi_option('--path-param', :mock_path_params)
        extract_multi_option('--header', :mock_headers)
        extract_multi_option('--param', :mock_params)

        if @argv.include?('--base64')
          @options[:mock_base64] = true
          @argv.delete('--base64')
        end
        if @argv.include?('--compact') || @argv.include?('--minify')
          @options[:mock_compact] = true
          @argv.delete('--compact')
          @argv.delete('--minify')
        end
        return unless @argv.include?('--list')

        @options[:mock_list] = true
        @argv.delete('--list')
      end

      def parse_mock_event_single_options!
        extract_single_option('--key', :mock_key)
        extract_single_option('--size', :mock_size)
        extract_single_option('--etag', :mock_etag)
        extract_single_option('--event-name', :mock_event_name)
        extract_single_option('--queue', :mock_queue, aliases: ['--queue-name'])
        extract_single_option('--body', :mock_body, aliases: ['--message'])
        extract_single_option('--message-id', :mock_message_id)
        extract_single_option('--message-group-id', :mock_message_group_id)
        extract_single_option('--deduplication-id', :mock_deduplication_id)
        extract_single_option('--method', :mock_method, aliases: ['--http-method'])
        extract_single_option('--path', :mock_path)
        extract_single_option('--route-key', :mock_route_key)
        extract_single_option('--api-id', :mock_api_id)
        extract_single_option('--schedule-name', :mock_schedule_name, aliases: ['--schedule'])
        extract_single_option('--schedule-group', :mock_schedule_group)
        extract_single_option('--source', :mock_source)
        extract_single_option('--detail-type', :mock_detail_type)
        extract_single_option('--detail', :mock_detail)
        extract_single_option('--account-id', :mock_account_id)
        extract_single_option('--time', :mock_time)
        extract_single_option('--records', :mock_records)
      end

      def execute_mock_event
        @current_command = 'mock event'
        service_arg = @argv.first

        return output_mock_event_list if @options[:mock_list] || service_arg == 'list'

        if service_arg.nil? || service_arg.strip.empty?
          supported = Veltrunode::Local::MockEventGenerator.supported_services.join(', ')
          return handle_error(
            "Mock event service is required (supported: #{supported}). " \
            'Example: `veltrunode mock event s3:put --bucket my-bucket`.',
            EXIT_INVALID_INPUT
          )
        end

        result = Veltrunode::Local::MockEventGenerator.generate(service_arg, **build_mock_event_opts)
        compact = @options[:mock_compact] || false
        output_path = @options[:output].to_s.strip
        output_path = nil if output_path.empty?

        result.write(output_path, compact: compact) if output_path

        if @options[:format] == :json
          payload = result.to_h
          payload['output_path'] = output_path if output_path
          output_json_success(payload)
        elsif output_path
          $stdout.puts "Mock event (#{result.service}) written to: #{output_path}"
        else
          $stdout.print(result.to_json_string(compact: compact))
        end
        EXIT_SUCCESS
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def build_mock_event_opts
        {
          bucket: @options[:bucket],
          key: @options[:mock_key],
          size: @options[:mock_size],
          etag: @options[:mock_etag],
          event_name: @options[:mock_event_name],
          queue: @options[:mock_queue],
          body: @options[:mock_body],
          message_id: @options[:mock_message_id],
          message_group_id: @options[:mock_message_group_id],
          deduplication_id: @options[:mock_deduplication_id],
          attributes: @options[:mock_attrs],
          method: @options[:mock_method],
          path: @options[:mock_path],
          route_key: @options[:mock_route_key],
          query: @options[:mock_queries],
          path_params: @options[:mock_path_params],
          headers: @options[:mock_headers],
          base64: @options[:mock_base64],
          stage: @options[:stage],
          api_id: @options[:mock_api_id],
          host: @options[:host_explicit] ? @options[:host] : nil,
          schedule_name: @options[:mock_schedule_name],
          schedule_group: @options[:mock_schedule_group],
          source: @options[:mock_source],
          detail_type: @options[:mock_detail_type],
          detail: @options[:mock_detail] || @options[:tune_payload],
          region: @options[:region],
          account_id: @options[:mock_account_id],
          time: @options[:mock_time],
          records: @options[:mock_records] || (@options[:count_explicit] ? @options[:count] : nil),
          params: @options[:mock_params]
        }.compact
      end

      def output_mock_event_list
        catalog = Veltrunode::Local::MockEventGenerator.service_catalog
        if @options[:format] == :json
          output_json_success({ 'services' => catalog })
        else
          $stdout.puts 'Supported Mock Event Services:'
          catalog.each do |entry|
            $stdout.puts "  #{entry['service'].ljust(20)} #{entry['description']}"
            $stdout.puts "    Aliases:    #{entry['aliases'].join(', ')}"
            $stdout.puts "    Parameters: #{entry['parameters'].join(', ')}"
          end
        end
        EXIT_SUCCESS
      end

      def parse_console_options!
        extract_single_option('--shell', :console_shell)
        extract_single_option('--eval', :console_eval, aliases: ['-e'])
        extract_single_option('--mock-event', :console_mock_event)
        extract_multi_option('--require', :console_requires)
        extract_multi_option('-r', :console_requires)

        if @argv.include?('--irb')
          @options[:console_shell] = 'irb'
          @argv.delete('--irb')
        end
        if @argv.include?('--pry')
          @options[:console_shell] = 'pry'
          @argv.delete('--pry')
        end
        if @argv.include?('--no-bundler')
          @options[:console_no_bundler] = true
          @argv.delete('--no-bundler')
        end
        return unless @argv.include?('--no-load')

        @options[:console_no_load] = true
        @argv.delete('--no-load')
      end

      def execute_console
        @current_command = 'console'
        function_name = @argv.first
        application = load_application!

        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        result = Veltrunode::Local::ConsoleRunner.start(
          application,
          function_name: function_name,
          source_dir: source_dir,
          stage: @options[:stage],
          region: @options[:region],
          shell: @options[:console_shell] || 'irb',
          env_files: @options[:env_files],
          efs_dir: @options[:efs_dir],
          event_file: @options[:event],
          mock_event: @options[:console_mock_event],
          require_paths: @options[:console_requires],
          load_bundler: !@options[:console_no_bundler],
          load_code: !@options[:console_no_load],
          eval_code: @options[:console_eval],
          quiet: @options[:format] == :json
        )

        output_console_result(result)
        EXIT_SUCCESS
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def output_console_result(result)
        if @options[:format] == :json
          output_json_success(result.to_h)
        elsif @options[:console_eval]
          val = result.eval_result
          if val.is_a?(Hash) || val.is_a?(Array)
            $stdout.puts JSON.pretty_generate(val)
          else
            $stdout.puts val.inspect
          end
        end
      end

      def parse_scaffold_options!
        extract_single_option('--name', :scaffold_app_name, aliases: ['--app-name'])
        extract_single_option('--arch', :scaffold_arch, aliases: ['--architecture'])
        extract_single_option('--ruby-version', :scaffold_ruby_version)
        extract_single_option('--dir', :scaffold_dir)

        if @argv.include?('--interactive')
          @options[:scaffold_interactive] = true
          @argv.delete('--interactive')
        end
        if @argv.include?('--no-interactive')
          @options[:scaffold_interactive] = false
          @argv.delete('--no-interactive')
        end
        if @argv.include?('--force') || @argv.include?('--overwrite')
          @options[:scaffold_force] = true
          @argv.delete('--force')
          @argv.delete('--overwrite')
        end
        return unless @argv.include?('--list-templates')

        @options[:scaffold_list] = true
        @argv.delete('--list-templates')
      end

      def execute_scaffold
        @current_command = 'scaffold'
        return output_scaffold_templates if @options[:scaffold_list] || @argv.first == 'list'

        template_arg = @options[:template_path]
        target_dir = @options[:scaffold_dir] || @argv.first
        scaffold_opts = resolve_scaffold_options(template_arg, target_dir)

        result = Veltrunode::Scaffold::Generator.run(
          scaffold_opts[:target_dir],
          template: scaffold_opts[:template],
          app_name: scaffold_opts[:app_name],
          region: scaffold_opts[:region],
          architecture: scaffold_opts[:architecture],
          ruby_version: scaffold_opts[:ruby_version],
          force: @options[:scaffold_force] || false
        )

        output_scaffold_result(result)
        EXIT_SUCCESS
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def resolve_scaffold_options(template_arg, target_dir)
        defaults = {
          template: template_arg,
          target_dir: target_dir,
          app_name: @options[:scaffold_app_name],
          region: @options[:region],
          architecture: @options[:scaffold_arch],
          ruby_version: @options[:scaffold_ruby_version]
        }

        if should_prompt_scaffold?(template_arg)
          prompter = Veltrunode::Scaffold::Prompter.new(input: $stdin, output: $stdout)
          return prompter.prompt(catalog: Veltrunode::Scaffold.template_catalog, defaults: defaults)
        end

        if template_arg.nil? || template_arg.to_s.strip.empty?
          supported = Veltrunode::Scaffold.supported_templates.join(', ')
          raise ArgumentError,
                "Template is required (supported: #{supported}). " \
                'Use --template=<name> or run interactively in a TTY.'
        end

        defaults[:target_dir] = '.' if defaults[:target_dir].nil? || defaults[:target_dir].to_s.strip.empty?
        defaults
      end

      def should_prompt_scaffold?(template_arg)
        return false if @options[:scaffold_interactive] == false
        return false if @options[:yes] || @options[:format] == :json
        return true if @options[:scaffold_interactive] == true

        (template_arg.nil? || template_arg.to_s.strip.empty?) && $stdin.respond_to?(:tty?) && $stdin.tty?
      end

      def output_scaffold_templates
        catalog = Veltrunode::Scaffold.template_catalog
        if @options[:format] == :json
          output_json_success({ 'templates' => catalog })
        else
          $stdout.puts 'Available Veltrunode Scaffold Templates:'
          catalog.each do |entry|
            $stdout.puts "  #{entry['name'].ljust(12)} #{entry['description']}"
            $stdout.puts "    Aliases: #{entry['aliases'].join(', ')}"
          end
        end
        EXIT_SUCCESS
      end

      def output_scaffold_result(result)
        if @options[:format] == :json
          output_json_success(result.to_h)
          return
        end

        $stdout.puts "Scaffolded '#{result.template}' project '#{result.app_name}' in #{result.target_dir}"
        $stdout.puts "  Region: #{result.region} | Architecture: #{result.architecture} | Ruby: #{result.ruby_version}"
        unless result.created_files.empty?
          $stdout.puts "Created files (#{result.created_files.size}):"
          result.created_files.each { |f| $stdout.puts "  + #{f}" }
        end
        unless result.overwritten_files.empty?
          $stdout.puts "Overwritten files (#{result.overwritten_files.size}):"
          result.overwritten_files.each { |f| $stdout.puts "  ~ #{f}" }
        end
        unless result.skipped_files.empty?
          $stdout.puts "Skipped files (#{result.skipped_files.size}, use --force to overwrite):"
          result.skipped_files.each { |f| $stdout.puts "  - #{f}" }
        end
        return if result.next_steps.empty?

        $stdout.puts ''
        $stdout.puts 'Next steps:'
        result.next_steps.each { |step| $stdout.puts "  #{step}" }
      end

      def parse_lsp_options!
        extract_single_option('--log-file', :lsp_log_file)
        return unless @argv.include?('--stdio')

        @options[:lsp_stdio] = true
        @argv.delete('--stdio')
      end

      def execute_lsp
        @current_command = 'lsp'
        Veltrunode::LSP.start(
          input: $stdin,
          output: $stdout,
          log_file: @options[:lsp_log_file]
        )
      end

      def parse_scan_options!
        extract_single_option('--sbom', :scan_sbom_path)
        extract_single_option('--scanner', :scan_scanner)
        extract_single_option('--fail-on', :scan_fail_on)
        extract_single_option('--severity', :scan_min_severity)

        if @argv.include?('--ignore-unfixed')
          @options[:scan_ignore_unfixed] = true
          @argv.delete('--ignore-unfixed')
        end
        if @argv.include?('--offline')
          @options[:scan_offline] = true
          @argv.delete('--offline')
        end
        return unless @argv.include?('--osv-api')

        @options[:scan_prefer_osv_api] = true
        @argv.delete('--osv-api')
      end

      def execute_scan
        @current_command = 'scan'
        sbom_path = @options[:scan_sbom_path] || @argv.first
        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        report = Veltrunode::Security::SbomScanner.scan(
          sbom_path: sbom_path,
          source_dir: source_dir,
          scanner: @options[:scan_scanner] || 'auto',
          fail_on: @options[:scan_fail_on] || 'HIGH',
          min_severity: @options[:scan_min_severity] || 'LOW',
          ignore_unfixed: @options[:scan_ignore_unfixed] || false,
          offline: @options[:scan_offline] || false,
          prefer_osv_api: @options[:scan_prefer_osv_api] || false
        )

        output_path = @options[:output].to_s.strip
        output_path = nil if output_path.empty?
        if output_path
          Veltrunode::Security::SbomScanner.write_report(report, output_path, format: @options[:report_format])
        end

        output_scan_report(report, output_path)
        report.exit_code
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def output_scan_report(report, output_path)
        if @options[:format] == :json
          payload = report.to_h
          payload['output_path'] = output_path if output_path
          if report.passed?
            output_json_success(payload, report.diagnostics)
          else
            msg = "Vulnerability scan failed: #{report.blocking_count} blocking vulnerability(ies) " \
                  "at or above #{report.fail_on}."
            output_json_error(msg, report.exit_code, report.diagnostics, data: payload)
          end
        elsif @options[:cost_markdown] || @options[:report_format].to_s.downcase == 'markdown'
          $stdout.print(Veltrunode::Security::SbomScanner.format_markdown(report))
        else
          $stdout.print(Veltrunode::Security::SbomScanner.format_text(report))
          $stdout.puts "Scan report written to: #{output_path}" if output_path
        end
      end

      def execute_completion
        @current_command = 'completion'
        shell_arg = @argv.first
        if shell_arg.nil? || shell_arg.strip.empty?
          supported = CompletionGenerator::SUPPORTED_SHELLS.join(', ')
          return handle_error(
            "Shell name is required (supported: #{supported}). Example: `veltrunode completion zsh`.",
            EXIT_INVALID_INPUT
          )
        end

        shell = CompletionGenerator.normalize_shell(shell_arg)
        script = CompletionGenerator.generate(shell)

        if @options[:format] == :json
          output_json_success(
            {
              'shell' => shell,
              'script' => script,
              'install' => CompletionGenerator.install_instructions(shell)
            }
          )
        else
          $stdout.print(script)
        end
        EXIT_SUCCESS
      rescue ArgumentError => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def execute_dynamic_complete
        @current_command = '__complete'
        kind = @argv[0]
        prefix = @argv[1]
        file_path = @options[:file] || 'Veltrunodefile'

        if kind.nil? || kind.strip.empty?
          if @options[:format] == :json
            output_json_success(
              {
                'file' => file_path,
                'candidates' => CompletionResolver.resolve_all(file_path: file_path)
              }
            )
          end
          return EXIT_SUCCESS
        end

        candidates = CompletionResolver.resolve(kind, file_path: file_path, prefix: prefix)
        if @options[:format] == :json
          output_json_success(
            {
              'kind' => kind,
              'file' => file_path,
              'candidates' => candidates
            }
          )
        else
          candidates.each { |item| $stdout.puts(item) }
        end
        EXIT_SUCCESS
      end

      def execute_graviton_compare
        @current_command = 'bench arch'
        fn_name = @argv.first
        if fn_name.nil? || fn_name.strip.empty?
          return handle_error(
            'Function name is required for arch benchmark (e.g. `veltrunode bench arch api`).',
            EXIT_INVALID_INPUT
          )
        end

        application = nil
        file_path = @options[:file] || 'Veltrunodefile'
        if File.exist?(file_path)
          application = load_application!
          unless application.functions[fn_name] || application.functions[fn_name.to_sym]
            return handle_error("Function '#{fn_name}' not found in application '#{application.name}'.",
                                EXIT_INVALID_INPUT)
          end
        end

        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        payload = load_tune_payload(source_dir)
        return payload if payload.is_a?(Integer)

        opts = {
          function_name: fn_name,
          memory_mb: @options[:bench_memory_mb],
          monthly_invocations: @options[:monthly_invocations],
          payload: payload,
          parallel: !@options[:tune_no_parallel],
          aws_region: @options[:region],
          stage: @options[:stage]
        }
        opts[:iterations] = @options[:tune_iterations] if @options[:tune_iterations]
        opts[:warmup_iterations] = @options[:bench_warmup] if @options[:bench_warmup]

        report = Veltrunode::AWS::GravitonComparator.compare(application, **opts)
        unless report.success?
          first_err = report.diagnostics.find { |d| d.severity == :error }
          code = first_err&.code == 'VLT-AWS-AUTH-001' ? EXIT_AWS_AUTH_FAILED : EXIT_INVALID_INPUT
          msg = first_err ? first_err.summary : "Architecture benchmark failed for function '#{fn_name}'."
          return handle_error(msg, code, diagnostics: report.diagnostics, data: report.to_h)
        end

        if @options[:format] == :json
          output_json_success(report.to_h, report.diagnostics)
        else
          output_graviton_compare_text(report)
        end
        EXIT_SUCCESS
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def output_graviton_compare_text(report)
        x86 = report.x86_64
        arm = report.arm64
        $stdout.puts '=' * 94
        $stdout.puts "  Veltrunode x86_64 vs Graviton (arm64) Cost & Performance Report (#{report.function_name})"
        $stdout.puts '=' * 94
        $stdout.puts "AWS Function:  #{report.aws_function_name} (#{report.region}, #{report.runtime})"
        $stdout.puts "Benchmark:     #{report.memory_mb} MB | #{report.iterations} iterations " \
                     "(warmup: #{report.warmup_iterations}, parallel: #{report.parallel})"
        $stdout.puts "Traffic Basis: #{format_comma_int(report.monthly_invocations)} invocations/month " \
                     "(source: #{report.invocations_source})"
        $stdout.puts ''

        $stdout.puts '1. Performance, Memory & Cost Comparison Table:'
        $stdout.puts '  Metric                       |          x86_64 |  arm64 (Graviton) | Delta (arm64 vs x86)'
        $stdout.puts "  #{'-' * 88}"
        print_arch_row('Avg Duration (ms)', format('%<v>.2f ms', v: x86.avg_duration_ms),
                       format('%<v>.2f ms', v: arm.avg_duration_ms), format_speed_change(report.speedup_pct))
        print_arch_row('p50 / p95 Duration (ms)',
                       format('%<p50>.1f / %<p95>.1f', p50: x86.p50_duration_ms, p95: x86.p95_duration_ms),
                       format('%<p50>.1f / %<p95>.1f', p50: arm.p50_duration_ms, p95: arm.p95_duration_ms), '-')
        if x86.cold_start_ms || arm.cold_start_ms
          x86_cs = x86.cold_start_ms ? format('%<v>.2f ms', v: x86.cold_start_ms) : '-'
          arm_cs = arm.cold_start_ms ? format('%<v>.2f ms', v: arm.cold_start_ms) : '-'
          print_arch_row('Cold Start / Init (ms)', x86_cs, arm_cs, '-')
        end
        print_arch_row('Avg Billed Duration (ms)', format('%<v>.2f ms', v: x86.avg_billed_duration_ms),
                       format('%<v>.2f ms', v: arm.avg_billed_duration_ms),
                       format('%<d>+.2f ms', d: report.billed_duration_delta_ms.to_f))
        print_arch_row('Max Memory Used (MB)', format_mem_mb(x86.max_memory_used_mb),
                       format_mem_mb(arm.max_memory_used_mb), format_mem_diff(report.memory_diff_mb))
        print_arch_row('Compute Cost / ms ($)', format('$%<v>.10f', v: x86.compute_cost_per_ms_usd),
                       format('$%<v>.10f', v: arm.compute_cost_per_ms_usd),
                       format('-%<p>.1f%%', p: report.compute_rate_savings_pct.to_f))
        print_arch_row('Compute Cost / 1M ms ($)', format('$%<v>.6f', v: x86.cost_per_1m_ms_usd),
                       format('$%<v>.6f', v: arm.cost_per_1m_ms_usd),
                       format('-%<p>.1f%%', p: report.compute_rate_savings_pct.to_f))
        print_arch_row('Effective Cost / ms ($)', format('$%<v>.10f', v: x86.effective_cost_per_ms_usd),
                       format('$%<v>.10f', v: arm.effective_cost_per_ms_usd),
                       format_savings_delta(report.effective_cost_per_ms_savings_pct))
        print_arch_row('Cost / 1M Invocations ($)', format('$%<v>.4f', v: x86.cost_per_1m_usd),
                       format('$%<v>.4f', v: arm.cost_per_1m_usd),
                       format_savings_delta(report.cost_savings_pct))
        print_arch_row('Estimated Monthly Cost ($)', format('$%<v>.2f', v: x86.monthly_cost_usd),
                       format('$%<v>.2f', v: arm.monthly_cost_usd),
                       format_dollar_savings(report.monthly_savings_usd, '/mo'))
        print_arch_row('Estimated Annual Cost ($)', format('$%<v>.2f', v: x86.annual_cost_usd),
                       format('$%<v>.2f', v: arm.annual_cost_usd),
                       format_dollar_savings(report.annual_savings_usd, '/yr'))

        $stdout.puts ''
        $stdout.puts '2. Visual Comparison Graphs:'
        $stdout.puts report.render_comparison_graphs

        unless report.volume_projections.empty?
          $stdout.puts ''
          $stdout.puts '3. Estimated Annual Savings Projection by Monthly Volume:'
          $stdout.puts '  Monthly Traffic              | x86_64 / yr |  arm64 / yr | Monthly Sav. |  Annual Savings'
          $stdout.puts "  #{'-' * 88}"
          report.volume_projections.each do |proj|
            $stdout.puts "  #{proj.label.ljust(28)} | " \
                         "#{format('$%<x>.2f', x: proj.x86_annual_usd).rjust(11)} | " \
                         "#{format('$%<a>.2f', a: proj.arm64_annual_usd).rjust(11)} | " \
                         "#{format('$%<m>.2f', m: proj.monthly_savings_usd).rjust(12)} | " \
                         "#{format('$%<y>.2f', y: proj.annual_savings_usd).rjust(15)}"
          end
        end

        $stdout.puts ''
        badge = case report.recommendation
                when 'migrate_to_arm64' then 'MIGRATE TO ARM64 (Graviton)'
                when 'keep_x86_64' then 'KEEP X86_64'
                else 'NEUTRAL'
                end
        $stdout.puts "Recommendation: [#{badge}]"
        $stdout.puts "  #{report.recommendation_reason}"
        if report.migrate_recommended?
          $stdout.puts '  Veltrunodefile Snippet:'
          report.dsl_snippet.each_line { |line| $stdout.puts "    #{line}" }
        end
        report.diagnostics.each do |diag|
          $stdout.puts "[WARN] [#{diag.code}] #{diag.summary}"
          $stdout.puts "       Suggested action: #{diag.suggested_action}"
        end
        $stdout.puts '=' * 94
      end

      def print_arch_row(metric, x86_str, arm_str, delta_str)
        $stdout.puts "  #{metric.ljust(28)} | #{x86_str.rjust(15)} | #{arm_str.rjust(17)} | #{delta_str}"
      end

      def format_comma_int(val)
        val.to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
      end

      def format_mem_mb(val)
        val ? "#{val} MB" : '-'
      end

      def format_mem_diff(diff)
        return '-' if diff.nil?

        diff >= 0 ? "+#{diff} MB" : "#{diff} MB"
      end

      def format_speed_change(speedup_pct)
        return '-' if speedup_pct.nil?

        speedup_pct >= 0 ? format('%<v>.1f%% faster', v: speedup_pct) : format('%<v>.1f%% slower', v: speedup_pct.abs)
      end

      def format_savings_delta(savings_pct)
        return '-' if savings_pct.nil?

        savings_pct >= 0 ? format('-%<v>.1f%% saved', v: savings_pct) : format('+%<v>.1f%% cost', v: savings_pct.abs)
      end

      def format_dollar_savings(amount, suffix)
        return '-' if amount.nil?

        if amount >= 0
          format('Save $%<v>.2f%<s>s', v: amount, s: suffix)
        else
          format('+$%<v>.2f%<s>s', v: amount.abs, s: suffix)
        end
      end

      def execute_efs_cost
        @current_command = 'efs cost'
        name = @argv.first
        application = nil
        begin
          application = load_application!
        rescue StandardError
          # Veltrunodefile がない場合でも --size-gb またはリージョン内の EFS から試算可能
        end

        sim_opts = {
          target_name: name,
          size_gb: @options[:efs_size_gb],
          access_pattern: @options[:efs_access_pattern] || 'balanced',
          hot_ratio_pct: @options[:efs_hot_ratio],
          monthly_read_gb: @options[:efs_monthly_read_gb],
          storage_class: @options[:efs_storage_class] || 'standard',
          aws_region: @options[:region]
        }
        sim_opts[:archive_days] = @options[:efs_archive_days] if @options[:efs_archive_days]

        report = Veltrunode::AWS::EfsCostSimulator.simulate(application, **sim_opts)
        unless report.success?
          first_err = report.diagnostics.find { |d| d.severity == :error }
          code = first_err&.code == 'VLT-AWS-AUTH-001' ? EXIT_AWS_AUTH_FAILED : EXIT_INVALID_INPUT
          msg = first_err ? first_err.summary : 'EFS cost simulation failed.'
          return handle_error(msg, code, diagnostics: report.diagnostics, data: report.to_h)
        end

        if @options[:format] == :json
          output_json_success(report.to_h, report.diagnostics)
        else
          output_efs_cost_text(report)
        end
        EXIT_SUCCESS
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def output_efs_cost_text(report)
        $stdout.puts '=' * 94
        $stdout.puts "  Veltrunode EFS Lifecycle Cost Simulation Report (#{report.target_name})"
        $stdout.puts '=' * 94
        $stdout.puts "Data Source:    #{report.data_source} | Region: #{report.region} (#{report.storage_class})"
        $stdout.puts "Total Data:     #{format('%<gb>.2f', gb: report.total_gb)} GB " \
                     "(Access Pattern: #{report.access_pattern}, Hot Ratio: #{report.hot_ratio_pct}%)"
        p_tbl = report.pricing
        $stdout.puts "Unit Rates:     Standard=$#{p_tbl[:standard]}/GB | IA=$#{p_tbl[:ia]}/GB | " \
                     "Archive=$#{p_tbl[:archive]}/GB | Read=$#{p_tbl[:read]}/GB"
        $stdout.puts ''

        $stdout.puts '1. Monthly Cost Comparison (Standard vs IA vs Archive):'
        $stdout.puts '  Plan                                      | Std GB  | IA GB   | Arc GB  ' \
                     '| Monthly   | Savings/mo      | Annual'
        $stdout.puts "  #{'-' * 106}"
        report.class_comparison.each do |sc|
          sav_str = format('$%<sav>6.2f (%<pct>4.1f%%)', sav: sc.monthly_savings_usd, pct: sc.savings_pct).rjust(15)
          $stdout.puts "  #{sc.label.ljust(41)} | " \
                       "#{format('%<std>7.1f', std: sc.standard_gb)} | " \
                       "#{format('%<ia>7.1f', ia: sc.ia_gb)} | " \
                       "#{format('%<arc>7.1f', arc: sc.archive_gb)} | " \
                       "#{format('$%<tot>8.2f', tot: sc.total_monthly_usd)} | " \
                       "#{sav_str} | " \
                       "#{format('$%<ann>8.2f', ann: sc.annual_savings_usd)}"
        end

        $stdout.puts ''
        $stdout.puts '2. transition_to_ia Days Simulation:'
        $stdout.puts '  Policy        | IA GB   | Storage   | Access    | Total/mo  | Savings  | Cost Profile'
        $stdout.puts "  #{'-' * 88}"
        baseline = [report.standard_only_scenario.total_monthly_usd, 0.01].max
        report.ia_day_scenarios.each do |sc|
          bar_len = [(sc.total_monthly_usd / baseline * 20).round, 20].min
          bar = '#' * [bar_len, 1].max
          mark = sc.transition_to_ia_days == report.recommended_transition_to_ia_days ? ' [RECOMMENDED]' : ''
          $stdout.puts "  #{sc.transition_to_ia_policy.ljust(13)} | " \
                       "#{format('%<ia>7.1f', ia: sc.ia_gb)} | " \
                       "#{format('$%<st>8.2f', st: sc.storage_cost_usd)} | " \
                       "#{format('$%<ac>8.2f', ac: sc.access_cost_usd)} | " \
                       "#{format('$%<tot>8.2f', tot: sc.total_monthly_usd)} | " \
                       "#{format('%<pct>6.1f%%', pct: sc.savings_pct)} | #{bar}#{mark}"
        end

        $stdout.puts ''
        $stdout.puts "Recommended Policy: transition_to_ia: '#{report.recommended_transition_to_ia_policy}', " \
                     "transition_to_archive: '#{report.recommended_transition_to_archive_policy}'"
        $stdout.puts 'Veltrunodefile Snippet:'
        report.dsl_snippet.each_line { |line| $stdout.puts "  #{line}" }
        report.diagnostics.each do |diag|
          $stdout.puts "[WARN] [#{diag.code}] #{diag.summary}"
          $stdout.puts "       Suggested action: #{diag.suggested_action}"
        end
        $stdout.puts '=' * 94
      end

      def execute_tune
        @current_command = 'tune'
        fn_name = @argv.first
        if fn_name.nil? || fn_name.strip.empty?
          return handle_error('Function name is required for tune command (e.g. `veltrunode tune worker`).',
                              EXIT_INVALID_INPUT)
        end

        application = load_application!
        unless application.functions[fn_name] || application.functions[fn_name.to_sym]
          return handle_error("Function '#{fn_name}' not found in application '#{application.name}'.",
                              EXIT_INVALID_INPUT)
        end

        source_dir = @options[:file] ? File.dirname(File.expand_path(@options[:file])) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        payload = load_tune_payload(source_dir)
        return payload if payload.is_a?(Integer)

        tune_opts = {
          function_name: fn_name,
          power_values: @options[:power_values],
          strategy: @options[:tune_strategy] || Veltrunode::AWS::PowerTuner::DEFAULT_STRATEGY,
          payload: payload,
          parallel: !@options[:tune_no_parallel],
          state_machine_arn: @options[:state_machine_arn],
          aws_region: @options[:region],
          stage: @options[:stage]
        }
        tune_opts[:iterations] = @options[:tune_iterations] if @options[:tune_iterations]
        tune_opts[:balanced_weight] = @options[:balanced_weight] if @options[:balanced_weight]

        report = Veltrunode::AWS::PowerTuner.run(application, **tune_opts)
        unless report.success?
          first_err = report.diagnostics.find { |d| d.severity == :error }
          code = first_err&.code == 'VLT-AWS-AUTH-001' ? EXIT_AWS_AUTH_FAILED : EXIT_INVALID_INPUT
          msg = first_err ? first_err.summary : "Power tuning failed for function '#{fn_name}'."
          return handle_error(msg, code, diagnostics: report.diagnostics, data: report.to_h)
        end

        apply_result = maybe_apply_tuned_memory(report, fn_name)
        output_tune_success(report, apply_result)
        EXIT_SUCCESS
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def load_tune_payload(source_dir)
        if @options[:tune_payload] && !@options[:tune_payload].to_s.strip.empty?
          begin
            return JSON.parse(@options[:tune_payload])
          rescue JSON::ParserError => e
            return handle_error("Invalid JSON in --payload: #{e.message}", EXIT_INVALID_INPUT)
          end
        end

        load_event_data(source_dir)
      end

      def maybe_apply_tuned_memory(report, fn_name)
        return nil unless @options[:tune_apply] && report.recommended_memory_mb

        file_path = @options[:file] || 'Veltrunodefile'
        Veltrunode::AWS::VeltrunodefileMemoryUpdater.apply(
          file_path: file_path,
          function_name: fn_name,
          new_memory_mb: report.recommended_memory_mb,
          dry_run: @options[:dry_run] || false
        )
      end

      def output_tune_success(report, apply_result)
        if @options[:format] == :json
          payload = report.to_h
          payload['apply_result'] = apply_result.to_h if apply_result
          output_json_success(payload, report.diagnostics)
        else
          output_tune_report_text(report, apply_result)
        end
      end

      def output_tune_report_text(report, apply_result)
        $stdout.puts '=' * 84
        $stdout.puts "  Veltrunode AWS Lambda Power Tuning Report (#{report.function_name})"
        $stdout.puts '=' * 84
        $stdout.puts "AWS Function:  #{report.aws_function_name} (#{report.region}, #{report.architecture})"
        $stdout.puts "Execution:     #{report.mode} (parallel: #{report.parallel}, strategy: #{report.strategy})"
        $stdout.puts "Current Mem:   #{report.current_memory_mb} MB"
        $stdout.puts "Recommended:   #{report.recommended_memory_mb} MB " \
                     "(Best Cost: #{report.best_cost_memory_mb} MB | Best Speed: #{report.best_speed_memory_mb} MB)"
        if report.cost_savings_pct || report.speed_improvement_pct
          $stdout.puts "Estimated:     Speed #{format_signed_pct(report.speed_improvement_pct)} | " \
                       "Cost Savings #{format_signed_pct(report.cost_savings_pct)}"
        end
        $stdout.puts "Visualization: #{report.visualization_url}" if report.visualization_url

        $stdout.puts ''
        $stdout.puts '  Memory (MB) | Avg (ms)  | p95 (ms)  | Max Mem | Cost / 1M ($) | Score  | Notes'
        $stdout.puts "  #{'-' * 80}"
        report.benchmarks.each do |b|
          notes = build_benchmark_notes(b, report)
          max_mem_str = b.max_memory_used_mb ? "#{b.max_memory_used_mb} MB" : '-'
          score_str = b.score ? format('%<score>.3f', score: b.score) : '-'
          $stdout.puts "  #{b.memory_mb.to_s.rjust(11)} | " \
                       "#{format('%<avg>9.2f', avg: b.avg_duration_ms)} | " \
                       "#{format('%<p95>9.2f', p95: b.p95_duration_ms)} | " \
                       "#{max_mem_str.rjust(7)} | " \
                       "#{format('%<cost>13.4f', cost: b.cost_per_1m_usd)} | " \
                       "#{score_str.rjust(6)} | #{notes}"
        end

        output_tune_apply_footer(report, apply_result)
        $stdout.puts '=' * 84
      end

      def build_benchmark_notes(benchmark, report)
        tags = []
        tags << 'RECOMMENDED' if benchmark.memory_mb == report.recommended_memory_mb
        tags << 'CURRENT' if benchmark.memory_mb == report.current_memory_mb
        tags << 'CHEAPEST' if benchmark.memory_mb == report.best_cost_memory_mb
        tags << 'FASTEST' if benchmark.memory_mb == report.best_speed_memory_mb
        tags << "ERRORS:#{benchmark.error_count}" if benchmark.error_count.to_i.positive?
        tags.join(', ')
      end

      def format_signed_pct(val)
        return 'n/a' if val.nil?

        val >= 0 ? "+#{val}%" : "#{val}%"
      end

      def output_tune_apply_footer(report, apply_result)
        $stdout.puts ''
        if apply_result
          if apply_result.dry_run
            $stdout.puts "[DRY-RUN] Preview of Veltrunodefile update (#{apply_result.file_path}):"
          elsif apply_result.applied?
            $stdout.puts "Applied recommended memory (#{apply_result.new_memory_mb} MB) to #{apply_result.file_path}."
          else
            $stdout.puts "Veltrunodefile already uses #{apply_result.new_memory_mb} MB (no changes needed)."
          end
          apply_result.diff_lines.each { |line| $stdout.puts "  #{line}" }
        elsif report.memory_changed?
          $stdout.puts 'One-click apply to Veltrunodefile:'
          $stdout.puts "  veltrunode tune #{report.function_name} --apply"
        else
          $stdout.puts "Current memory (#{report.current_memory_mb} MB) is already optimal for '#{report.strategy}'."
        end
      end

      def build_local_efs_server
        file_path = @options[:file] || 'Veltrunodefile'
        source_dir = File.exist?(file_path) ? File.dirname(File.expand_path(file_path)) : Dir.pwd
        source_dir = Dir.pwd if source_dir.empty? || source_dir == '.'

        application = nil
        if File.exist?(file_path)
          begin
            application = load_application!
          rescue StandardError
            application = nil
          end
        end

        opts = {
          application: application,
          source_dir: source_dir,
          data_dir: @options[:efs_dir],
          nfs_image: @options[:nfs_image],
          override_uid: @options[:posix_uid],
          override_gid: @options[:posix_gid]
        }
        opts[:nfs_port] = @options[:nfs_port] if @options[:nfs_port]
        Veltrunode::Local::EfsNfsServer.new(**opts)
      end

      def execute_local_efs_start
        @current_command = 'local efs start'
        server = build_local_efs_server
        state = server.start

        if @options[:format] == :json
          output_json_success(state.to_h)
        else
          output_local_efs_start_text(state)
        end
        EXIT_SUCCESS
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def execute_local_efs_stop
        @current_command = 'local efs stop'
        server = build_local_efs_server
        result = server.stop

        if @options[:format] == :json
          output_json_success(result)
        else
          $stdout.puts "Stopped local EFS NFS server '#{result['container_name']}'."
          unless result['removed_volumes'].empty?
            $stdout.puts "Removed NFS volumes: #{result['removed_volumes'].join(', ')}"
          end
          $stdout.puts "Local EFS data preserved at: #{result['data_preserved_at']}"
        end
        EXIT_SUCCESS
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def execute_local_efs_status
        @current_command = 'local efs status'
        server = build_local_efs_server
        info = server.status

        if @options[:format] == :json
          output_json_success(info)
        else
          $stdout.puts '=' * 80
          $stdout.puts '  Veltrunode Local EFS (NFS) Status'
          $stdout.puts '=' * 80
          $stdout.puts "Status:     #{info['running'] ? 'RUNNING' : 'STOPPED'}"
          $stdout.puts "Container:  #{info['container_name']}"
          $stdout.puts "Network:    #{info['network_name']}" if info['network_name']
          $stdout.puts "NFS Target: #{info['nfs_ip']}:#{info['nfs_port']}" if info['nfs_ip']
          mounts = Array(info['mounts'])
          if mounts.empty?
            $stdout.puts 'Mounts:     (none)'
          else
            $stdout.puts 'Mounts:'
            mounts.each do |m|
              posix = m['posix'] || {}
              $stdout.puts "  - #{m['name']}: #{m['lambda_path']} (volume: #{m['volume_name']}, " \
                           "uid:gid=#{posix['uid']}:#{posix['gid']}, mode=#{posix['permissions']})"
            end
          end
          $stdout.puts '=' * 80
        end
        EXIT_SUCCESS
      end

      def execute_local_efs_verify
        @current_command = 'local efs verify'
        server = build_local_efs_server
        report = server.verify(run_container_probe: @options[:container_probe] || false)
        exit_code = report['passed'] ? EXIT_SUCCESS : EXIT_VALIDATION_FAILED

        if @options[:format] == :json
          if exit_code == EXIT_SUCCESS
            output_json_success(report)
          else
            output_json_error('Local EFS POSIX permission verification failed.', exit_code, [], data: report)
          end
        else
          output_local_efs_verify_text(report)
        end
        exit_code
      rescue ArgumentError, Veltrunode::Error => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def output_local_efs_start_text(state)
        $stdout.puts '=' * 80
        $stdout.puts "  Veltrunode Local EFS NFS Server Started (#{state.application_name})"
        $stdout.puts '=' * 80
        $stdout.puts "Container: #{state.container_name} (#{state.container_id[0, 12]})"
        $stdout.puts "Network:   #{state.network_name}"
        $stdout.puts "NFS Addr:  #{state.nfs_ip}:#{state.nfs_port} (image: #{state.nfs_image})"
        $stdout.puts "Exports:   #{state.exports_file}"
        $stdout.puts 'Mounts:'
        state.mounts.each do |m|
          $stdout.puts "  - #{m.name}: #{m.lambda_path} -> #{m.host_dir}"
          $stdout.puts "      volume=#{m.volume_name}, posix=#{m.posix.uid}:#{m.posix.gid}, " \
                       "owner=#{m.posix.owner_uid}:#{m.posix.owner_gid}, mode=#{m.posix.mode_octal}"
        end
        $stdout.puts ''
        $stdout.puts 'Run `veltrunode invoke local <function>` to automatically bind these NFS mounts.'
        $stdout.puts '=' * 80
      end

      def output_local_efs_verify_text(report)
        $stdout.puts '=' * 80
        $stdout.puts "  Veltrunode Local EFS POSIX Permission Verification (#{report['application_name']})"
        $stdout.puts '=' * 80
        $stdout.puts "NFS Server:     #{report['nfs_running'] ? 'RUNNING' : 'STOPPED'}"
        $stdout.puts "Overall Result: #{report['passed'] ? 'PASSED' : 'FAILED'}"
        Array(report['mounts']).each do |m|
          posix = m['posix'] || {}
          access = m['access'] || {}
          tag = m['passed'] ? '[PASS]' : '[FAIL]'
          $stdout.puts "  #{tag} #{m['mount_name']} (#{m['lambda_path']})"
          $stdout.puts "         POSIX User: #{posix['uid']}:#{posix['gid']} | " \
                       "Owner: #{posix['owner_uid']}:#{posix['owner_gid']} | Mode: #{posix['permissions']}"
          $stdout.puts "         Access:     read=#{access['readable']} write=#{access['writable']} " \
                       "exec=#{access['executable']} (class=#{access['matched_class']})"
          Array(m['errors']).each { |err| $stdout.puts "         Error:      #{err}" }
          Array(m['warnings']).each { |warn| $stdout.puts "         Warning:    #{warn}" }
        end
        $stdout.puts '=' * 80
      end

      def execute_compliance
        @current_command = 'compliance'
        standard = @options[:compliance_standard] || 'all'
        strict = @options[:strict] || false
        report = run_compliance_audit(standard)

        explicit_report_fmt = resolve_explicit_compliance_report_format
        output_path = @options[:output]

        if explicit_report_fmt == :pdf && (output_path.nil? || output_path.to_s.strip.empty?)
          return handle_error(
            'PDF compliance report requires --output <path> (e.g. --output compliance-report.pdf).',
            EXIT_INVALID_INPUT
          )
        end

        written_path = nil
        written_format = nil
        if output_path && !output_path.to_s.strip.empty?
          written_format = Veltrunode::Compliance.resolve_report_format(
            explicit_format: explicit_report_fmt,
            output_path: output_path,
            default: :markdown
          )
          written_path = Veltrunode::Compliance.write_report(
            report,
            output_path: output_path,
            report_format: written_format,
            strict: strict
          )
        end

        compliant = report.compliant?(strict: strict)
        exit_code = compliant ? EXIT_SUCCESS : EXIT_POLICY_VIOLATION
        output_compliance_result(report, exit_code: exit_code, strict: strict,
                                         report_format: explicit_report_fmt,
                                         written_path: written_path, written_format: written_format)
        exit_code
      rescue ArgumentError => e
        handle_error(e.message, EXIT_INVALID_INPUT)
      end

      def run_compliance_audit(standard)
        if @options[:template_path] && !@options[:template_path].to_s.strip.empty?
          Veltrunode::Compliance.audit_template_file(
            @options[:template_path],
            standard: standard,
            stage: @options[:stage] || 'unknown',
            region: @options[:region] || 'unknown'
          )
        else
          application = load_application!
          if @options[:stage] && application.respond_to?(:with_stage)
            application = application.with_stage(@options[:stage])
          end
          Veltrunode::Compliance.audit_application(application, standard: standard)
        end
      end

      def resolve_explicit_compliance_report_format
        if @options[:report_format]
          return Veltrunode::Compliance.resolve_report_format(explicit_format: @options[:report_format])
        end

        cli_fmt = @options[:format].to_s.downcase
        return :markdown if %w[markdown md].include?(cli_fmt)
        return :pdf if cli_fmt == 'pdf'

        nil
      end

      def output_compliance_result(report, exit_code:, strict:, report_format:, written_path:, written_format:)
        if @options[:format] == :json
          payload = report.to_h(strict: strict)
          if written_path
            payload['report_path'] = written_path
            payload['report_format'] = written_format.to_s
          end
          if exit_code == EXIT_SUCCESS
            output_json_success(payload, report.diagnostics)
          else
            msg = "Compliance audit failed with #{report.failed_count} failure(s) " \
                  "and #{report.warning_count} warning(s)."
            output_json_error(msg, exit_code, report.diagnostics, data: payload)
          end
        elsif report_format == :markdown && written_path.nil?
          $stdout.puts Veltrunode::Compliance.render_markdown(report, strict: strict)
        else
          output_compliance_text(report, strict: strict, written_path: written_path, written_format: written_format)
        end
      end

      def output_compliance_text(report, strict:, written_path:, written_format:)
        $stdout.puts '=' * 80
        $stdout.puts "  Veltrunode Security Compliance Audit Report (#{report.application_name})"
        $stdout.puts '=' * 80
        $stdout.puts "Frameworks:        #{report.frameworks.join(', ')}"
        $stdout.puts "Template Source:   #{report.template_source}"
        $stdout.puts "Audited Resources: #{report.resources_count}"
        status_label = report.compliant?(strict: strict) ? 'COMPLIANT' : 'NON-COMPLIANT'
        $stdout.puts "Overall Status:    #{status_label} (Score: #{report.compliance_score}%)"
        $stdout.puts "Checks Summary:    #{report.passed_count} passed, #{report.failed_count} failed, " \
                     "#{report.warning_count} warnings (#{report.total_checks} total)"
        $stdout.puts "Report Written:    #{written_path} (#{written_format.to_s.upcase})" if written_path

        $stdout.puts ''
        $stdout.puts 'Control Domains:'
        report.category_summary.each_value do |cat|
          $stdout.puts "  - #{cat['label'].ljust(24)} [#{cat['status'].rjust(4)}] " \
                       "(pass: #{cat['passed']}, fail: #{cat['failed']}, warn: #{cat['warnings']})"
        end

        actionable = report.failed_findings + report.warning_findings
        unless actionable.empty?
          $stdout.puts ''
          $stdout.puts 'Findings & Remediation Suggestions:'
          actionable.each do |finding|
            tag = finding.fail? ? '[FAIL]' : '[WARN]'
            $stdout.puts "  #{tag} [#{finding.rule_id} / #{finding.severity.to_s.upcase}] " \
                         "#{finding.resource_id} (#{finding.resource_type})"
            $stdout.puts "         Standards:   #{finding.standards.join(', ')}"
            $stdout.puts "         Finding:     #{finding.message}"
            $stdout.puts "         Remediation: #{finding.remediation}"
          end
        end

        $stdout.puts '=' * 80
      end

      # ヘルプ・バージョン・エラー表示

      def print_version
        if @options[:format] == :json
          output_json_success({ 'version' => Veltrunode::VERSION }, command: 'version')
        else
          $stdout.puts Veltrunode::VERSION
        end
      end

      def print_help
        help_text = <<~HELP
          veltrunode - Ruby-first toolkit for AWS Lambda and EventBridge Scheduler

          Usage:
            veltrunode [options] <command> [arguments]

          Options:
            --help, -h               Show this help message
            --version, -v            Show version information
            --format <json|text>     Set output format (default: text)
            --file <path>            Set custom Veltrunodefile path (default: Veltrunodefile)
            --no-cache               Disable packaging cache
            --aws                    Run AWS connection and account constraint validation
            --runtime <name>         Set function runtime (default: ruby)
            --event <path>           Path to JSON event file for invoke local
            --bucket <name>          S3 bucket for artifact upload
            --yes, -y                Skip confirmation prompt for protected stage deployments
            --confirm                Explicitly confirm production cleanup / destroy
            --dry-run                Perform trial run without changing AWS resources
            --retain <num>           Number of latest layer versions to keep
            --filter-pattern <pat>   Filter pattern for CloudWatch Logs
            --since <duration>       Start time for logs (e.g. 5m, 1h, 30s, default: 5m)
            --follow                 Stream logs continuously (default: true)
            --no-follow              Do not stream logs, print existing events and exit
            --region <region>        AWS region for API calls
            --stage <stage>          Stage name for deployment/lookup
            --active-stage <color>   Explicit active color/stage for Blue/Green deploy (blue|green)
            --no-prune               Retain previous environment after Blue/Green traffic switch
            --skip-hooks             Skip pre_deploy / post_deploy / on_failure lifecycle hooks
            --no-rollback            Disable automatic stack rollback when a post_deploy hook fails
            --rollback-webhook <url> Webhook URL to notify on deployment rollback
            --rollback-sns <arn>     Amazon SNS Topic ARN to notify on deployment rollback
            --stack <name>           Target a specific stack in multi-stack applications
            --fail-on-drift          Exit with code 1 when drift is detected (for CI)
            --policy-only            Output only inferred IAM Policy JSON for iam infer
            --strict                 Fail with exit code 8 on missing or excessive IAM permissions
            --guardrails <path>      Path to organization SCP/guardrail policy file (YAML/JSON)
            --provider <name>        CI OIDC provider (github|gitlab) for oidc setup
            --repo <owner/repo>      Repository path for OIDC trust policy (e.g. owner/repo)
            --branch <name>          Allowed Git branch(es) for OIDC trust policy (default: main)
            --environment <name>     Allowed CI deployment environment(s) for OIDC trust policy
            --tag <pattern>          Allowed Git tag(s) for OIDC trust policy
            --role-name <name>       Custom IAM Role name for oidc setup
            --stack-prefix <prefix>  Stack/resource name prefix for least-privilege CI deploy role
            --output, -o <path>      Write generated template to a file
            --no-create-provider     Reference existing AWS OIDC provider without creating a new one
            --existing-provider-arn  Explicit ARN of an existing IAM OIDC Identity Provider
            --gitlab-host <host>     Self-hosted GitLab hostname (default: gitlab.com)
            --read-only              Generate read-only CI role for plan/diff/drift inspection
            --snippet                Output CI workflow YAML snippet (GitHub Actions / GitLab CI)
            --standard <name>        Compliance benchmark standard (all|cis|pci-dss, default: all)
            --report-format <fmt>    Compliance audit report format (text|markdown|pdf|json)
            --template <path>        CloudFormation template file (YAML/JSON) to audit directly
            --nfs-image <image>      Docker image for local EFS NFS server (local efs start)
            --nfs-port <port>        Host port for local EFS NFS server (default: 2049)
            --uid <num>              Override POSIX UID for local EFS emulation / verification
            --gid <num>              Override POSIX GID for local EFS emulation / verification
            --no-local-efs           Disable automatic local NFS mount binding during invoke local
            --power-values <list>    Comma-separated memory values in MB for tune (e.g. 128,256,512,1024)
            --strategy <mode>        Optimization strategy for tune (balanced|cost|speed, default: balanced)
            --balanced-weight <num>  Cost weight (0.0-1.0, default: 0.5) for balanced tune strategy
            --num <count>            Invocations per memory configuration for tune (default: 10)
            --payload <json>         Inline JSON test payload for tune command
            --state-machine <arn>    AWS Lambda Power Tuning Step Functions State Machine ARN
            --apply                  Automatically apply recommended memory value to Veltrunodefile
            --no-parallel            Run tune benchmarks sequentially instead of in parallel
            --size-gb <num>          Total EFS dataset size in GB for offline efs cost simulation
            --access-pattern <mode>  EFS access frequency profile (hot|balanced|cold, default: balanced)
            --hot-ratio <0..100>     Percentage of actively accessed hot data for efs cost
            --monthly-read-gb <num>  Monthly read volume in GB for efs cost simulation
            --storage-class <type>   EFS storage redundancy class (standard|one-zone, default: standard)
            --archive-days <days>    Archive transition threshold in days for efs cost (default: 90)
            --memory <mb>            Override memory size (MB) for bench arch x86_64 vs arm64 comparison
            --warmup <count>         Warmup invocations per architecture for bench arch (default: 1)
            --monthly-invocations    Monthly invocation volume for annual savings / cost estimate (e.g. 10M)
            --avg-duration-ms <ms>   Average Lambda execution duration in ms for cost estimate (default: 100)
            --efs-gb <gb>            Estimated EFS storage size in GB per mount for cost estimate (default: 10)
            --usage-file <path>      YAML/JSON per-resource usage overrides file for cost estimate
            --baseline <path>        Baseline JSON snapshot or Veltrunodefile for cost diff calculation
            --base-ref <git-ref>     Git ref (e.g. origin/main) to compare Veltrunodefile cost diff against
            --pricing-source <src>   Pricing source for cost estimate (static|api|auto, default: static)
            --use-pricing-api        Query AWS Pricing API (with static fallback) for cost estimate
            --include-free-tier      Deduct AWS Lambda Always-Free Tier credit in cost estimate
            --markdown               Output PR-ready Markdown cost diff report for cost estimate
            --key <key>              S3 object key for mock event s3:put (default: uploads/sample.json)
            --queue <name>           SQS queue name for mock event sqs:receive (default: example-queue)
            --method <verb>          HTTP method for mock event apigw:v2 (default: GET)
            --path <path>            HTTP request path for mock event apigw:v2 (default: /items)
            --header <k:v>           HTTP header for mock event apigw:v2 (repeatable)
            --query <k=v>            Query string parameter for mock event apigw:v2 (repeatable)
            --body <str>             Request / message body for mock event (apigw:v2, sqs:receive)
            --schedule-name <name>   Schedule / rule name for mock event scheduler:trigger
            --detail <json>          JSON detail payload for mock event scheduler:trigger
            --param <k=v>            Generic parameter override for mock event (repeatable)
            --records <num>          Number of Records entries to generate for s3:put / sqs:receive
            --compact                Emit compact single-line JSON for mock event
            --list                   List supported mock event services and parameters
            --shell <irb|pry>        Interactive Ruby shell for console (default: irb)
            --irb / --pry            Shorthand to select IRB or Pry for console
            --eval, -e <code>        Evaluate a Ruby expression inside console context and exit
            --mock-event <service>   Pre-populate console Event object using mock event generator
            --require, -r <path>     Additional Ruby file to load in console (repeatable)
            --no-bundler             Skip Bundler setup in console
            --no-load                Skip automatic project/handler Ruby file loading in console
            --template, -t <name>    Scaffold template (api|worker|efs-heavy) or compliance template path
            --name <app_name>        Application name for veltrunode scaffold
            --arch <arm64|x86_64>    Target CPU architecture for veltrunode scaffold (default: arm64)
            --ruby-version <ver>     Ruby runtime version for veltrunode scaffold (3.2|3.3|3.4)
            --interactive            Force interactive prompt mode for veltrunode scaffold
            --no-interactive         Disable interactive prompt mode for veltrunode scaffold
            --force                  Overwrite existing files in veltrunode scaffold
            --list-templates         List available project templates for veltrunode scaffold
            --stdio                  Use stdio transport for veltrunode lsp (default)
            --log-file <path>        Write JSON-RPC debug log to file for veltrunode lsp
            --sbom <path>            Path to SBOM JSON (CycloneDX/SPDX) for veltrunode scan
            --scanner <tool>         Vulnerability scanner for scan (auto|trivy|grype|osv, default: auto)
            --fail-on <severity>     Exit code 8 threshold for scan (critical|high|medium|low|none, default: high)
            --severity <level>       Minimum severity to display in scan report (default: low)
            --ignore-unfixed         Exclude vulnerabilities without a published fixed version in scan
            --offline                Run Trivy/OSV scan in offline mode without network DB updates
            --osv-api                Query OSV.dev REST API directly for veltrunode scan
            --no-color               Disable ANSI colored output for diff
            --context <num>          Number of context lines in unified diff (default: 3)
            --port, -p <num>         Port number for local dev server (default: 3000)
            --host <addr>            Bind host address for local dev server (default: 127.0.0.1)
            --efs-dir <path>         Local directory base path for EFS mount emulation in dev server
            --env-file <path>        Additional .env file to load in dev server
            --no-watch               Disable file watching / hot reload in dev server
            --period <duration>      Time period for metrics (e.g. 1h, 24h, 7d, default: 24h)

          Commands:
            init                       # Initialize a new Veltrunode project
            validate                   # Validate Veltrunodefile schema and settings
            build                      # Build functions and layers
            plan                       # Generate execution plan
            diff [STACK]               # Show colored unified diff between deployed and local template
            deploy                     # Deploy application stack
            invoke local NAME          # Execute Lambda function locally
            dev                        # Start local HTTP dev server with hot reload (default port: 3000)
            destroy                    # Destroy application stack
            efs verify NAME            # Verify EFS access and configuration
            efs quota [NAME]           # Display EFS storage breakdown (Standard / IA) and regional quotas
            efs bench NAME             # Run EFS 4KB random and 1MB sequential I/O benchmark via Lambda
            efs cost [NAME]            # Simulate EFS Standard/IA/Archive monthly cost & recommend transition_to_ia days
            vpc verify [NAME]          # Verify VPC route tables, endpoints (S3/ECR/Logs), peering, TGW, and private DNS
            layer inspect NAME         # Inspect Lambda Layer version
            layer tree [NAME]          # Display ASCII dependency tree of functions, layers, and gems
            layer prune NAME           # Prune old Lambda Layer versions
            cache prune                # Prune local build cache (.veltrunode/cache) by LRU and expiration
            schedule preview NAME      # Preview future run times for schedule
            tail NAME [NAME2...]       # Stream CloudWatch Logs for Lambda functions in real time
            metrics [NAME]             # Display CloudWatch metrics for Lambda functions
            drift detect [STACK]       # Detect CloudFormation stack drift and display property diffs
            iam infer [FUNCTION]       # Statically infer least-privilege IAM policies from function source code
            guardrails check           # Check application compliance against organization SCP guardrails
            guardrails init [PATH]     # Generate a starter organization guardrails file (.veltrunode/guardrails.yml)
            oidc setup                 # Generate CloudFormation template for CI OIDC IAM Role (GitHub/GitLab)
            compliance [check|report]  # Audit CloudFormation template against CIS / PCI-DSS & export Markdown/PDF report
            local efs start            # Start local Docker NFS server container to emulate EFS mounts
            local efs stop             # Stop local Docker NFS server container and remove NFS volumes
            local efs status           # Show status and mount mappings of local EFS NFS server
            local efs verify           # Verify POSIX UID/GID and file permissions on local EFS mounts
            tune NAME                  # Run AWS Lambda Power Tuning and recommend optimal memory for Veltrunodefile
            bench arch NAME            # Benchmark identical function on x86_64 vs Graviton (arm64) & estimate savings
            cost estimate              # Estimate monthly AWS cost & output PR Markdown cost diff report (FinOps)
            mock event SERVICE         # Generate mock AWS Lambda event JSON (s3:put, sqs:receive, apigw:v2, scheduler:trigger)
            console [FUNCTION]         # Start interactive Ruby shell (IRB/Pry) with ENV, Bundler/Layers, and Event/Context
            scaffold [DIR]             # Interactively generate use-case project scaffold (api, worker, efs-heavy)
            lsp                        # Start Language Server Protocol (LSP) server over stdio for Veltrunodefile
            scan [SBOM_PATH]           # Scan generated SBOM (CycloneDX/SPDX) for CVEs using Trivy, Grype, or OSV
            completion SHELL           # Generate shell completion script (bash, zsh, fish)
        HELP

        if @options[:format] == :json
          commands = [
            { name: 'init', description: 'Initialize a new Veltrunode project' },
            { name: 'validate', description: 'Validate Veltrunodefile schema and settings' },
            { name: 'build', description: 'Build functions and layers' },
            { name: 'plan', description: 'Generate execution plan' },
            { name: 'diff [STACK]',
              description: 'Show colored unified diff between deployed and local template' },
            { name: 'deploy', description: 'Deploy application stack' },
            { name: 'invoke local NAME', description: 'Execute Lambda function locally' },
            { name: 'dev',
              description: 'Start local HTTP dev server with hot reload (default port: 3000)' },
            { name: 'destroy', description: 'Destroy application stack' },
            { name: 'efs verify NAME', description: 'Verify EFS access and configuration' },
            { name: 'efs quota [NAME]',
              description: 'Display EFS storage breakdown (Standard / IA) and regional quotas' },
            { name: 'efs bench NAME',
              description: 'Run EFS 4KB random and 1MB sequential I/O benchmark via Lambda' },
            { name: 'efs cost [NAME]',
              description: 'Simulate EFS Standard/IA/Archive monthly cost & recommend transition_to_ia days' },
            { name: 'vpc verify [NAME]',
              description: 'Verify VPC route tables, endpoints (S3/ECR/Logs), peering, TGW, and private DNS' },
            { name: 'layer inspect NAME', description: 'Inspect Lambda Layer version' },
            { name: 'layer tree [NAME]',
              description: 'Display ASCII dependency tree of functions, layers, and gems' },
            { name: 'layer prune NAME', description: 'Prune old Lambda Layer versions' },
            { name: 'cache prune',
              description: 'Prune local build cache (.veltrunode/cache) by LRU and expiration' },
            { name: 'schedule preview NAME', description: 'Preview future run times for schedule' },
            { name: 'tail NAME [NAME2...]', description: 'Stream CloudWatch Logs for Lambda functions in real time' },
            { name: 'metrics [NAME]', description: 'Display CloudWatch metrics for Lambda functions' },
            { name: 'drift detect [STACK]',
              description: 'Detect CloudFormation stack drift and display property diffs' },
            { name: 'iam infer [FUNCTION]',
              description: 'Statically infer least-privilege IAM policies from function source code' },
            { name: 'guardrails check',
              description: 'Check application compliance against organization SCP guardrails' },
            { name: 'guardrails init [PATH]',
              description: 'Generate a starter organization guardrails file (.veltrunode/guardrails.yml)' },
            { name: 'oidc setup',
              description: 'Generate CloudFormation template for CI OIDC IAM Role (GitHub/GitLab)' },
            { name: 'compliance [check|report]',
              description: 'Audit CloudFormation template against CIS / PCI-DSS & export Markdown/PDF report' },
            { name: 'local efs start',
              description: 'Start local Docker NFS server container to emulate EFS mounts' },
            { name: 'local efs stop',
              description: 'Stop local Docker NFS server container and remove NFS volumes' },
            { name: 'local efs status',
              description: 'Show status and mount mappings of local EFS NFS server' },
            { name: 'local efs verify',
              description: 'Verify POSIX UID/GID and file permissions on local EFS mounts' },
            { name: 'tune NAME',
              description: 'Run AWS Lambda Power Tuning and recommend optimal memory for Veltrunodefile' },
            { name: 'bench arch NAME',
              description: 'Benchmark identical function on x86_64 vs Graviton (arm64) & estimate savings' },
            { name: 'cost estimate',
              description: 'Estimate monthly AWS cost & output PR Markdown cost diff report (FinOps)' },
            { name: 'mock event SERVICE',
              description: 'Generate mock AWS Lambda event JSON (s3:put, sqs:receive, apigw:v2, scheduler:trigger)' },
            { name: 'console [FUNCTION]',
              description: 'Start interactive Ruby shell (IRB/Pry) with ENV, Bundler/Layers, and Event/Context' },
            { name: 'scaffold [DIR]',
              description: 'Interactively generate use-case project scaffold (api, worker, efs-heavy)' },
            { name: 'lsp',
              description: 'Start Language Server Protocol (LSP) server over stdio for Veltrunodefile' },
            { name: 'scan [SBOM_PATH]',
              description: 'Scan generated SBOM (CycloneDX/SPDX) for CVEs using Trivy, Grype, or OSV' },
            { name: 'completion SHELL',
              description: 'Generate shell completion script (bash, zsh, fish)' }
          ]
          output_json_success({ 'commands' => commands }, command: 'help')
        else
          $stdout.puts help_text
        end
      end

      def handle_unknown_command(command)
        @current_command = 'unknown'
        message = "Unknown command '#{command}'."
        handle_error(message, EXIT_INVALID_INPUT)
      end

      def handle_error(message, exit_code, diagnostics: [], data: {})
        if @options[:format] == :json
          output_json_error(message, exit_code, diagnostics, data: data)
        else
          # rubocop:disable-next Style/StderrPuts
          $stderr.puts "Error: #{message}"
        end
        exit_code
      end

      def output_success(text, json_data = {})
        if @options[:format] == :json
          output_json_success(json_data)
        else
          $stdout.puts text
        end
        EXIT_SUCCESS
      end

      def output_json(command: @current_command, status: 'success', diagnostics: [], data: {}, stream: $stdout)
        json_str = JsonFormatter.format(
          command: command || 'unknown',
          status: status,
          diagnostics: diagnostics,
          data: data
        )
        stream.puts json_str
      end

      def output_json_success(data = {}, diagnostics = [], command: @current_command)
        output_json(command: command, status: 'success', diagnostics: diagnostics, data: data, stream: $stdout)
      end

      def output_json_error(message, exit_code, diagnostics = [], data: {}, command: @current_command)
        merged_data = { 'error_code' => exit_code, 'message' => message }.merge(data)
        output_json(command: command, status: 'error', diagnostics: diagnostics, data: merged_data, stream: $stderr)
      end
    end
  end
end
