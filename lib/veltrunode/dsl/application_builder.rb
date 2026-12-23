# frozen_string_literal: true

require_relative 'base_builder'
require_relative 'layer_builder'
require_relative 'efs_mount_builder'
require_relative 'function_builder'
require_relative 'schedule_builder'
require_relative 'logs_builder'
require_relative 'dashboard_builder'
require_relative 'http_api_builder'
require_relative 'rest_api_builder'
require_relative 'blue_green_builder'
require_relative 'hooks_builder'
require_relative 'rollback_notification_builder'
require_relative 'vpc_helper_builder'
require_relative '../model/application'
require_relative '../model/stage_policy'
require_relative '../iam/guardrail_policy'

module Veltrunode
  module DSL
    class ApplicationBuilder < BaseBuilder
      def initialize(name, cache: nil, cache_config: nil)
        super()
        @name = name.to_s
        @region = 'ap-northeast-1'
        @stage = 'dev'
        @account_constraint = nil
        @artifact_bucket = nil
        @cache_config = cache || cache_config || {}
        @runtime_defaults = {}
        @function_builders = []
        @layer_builders = []
        @schedule_builders = []
        @rule_builders = []
        @efs_mount_builders = []
        @security_group_builders = []
        @vpc_builders = []
        @policies = []
        @tags = {}
        @dashboard_builder = nil
        @http_api_builders = []
        @rest_api_builders = []
        @blue_green_builder = nil
        @hooks_builders = []
        @stack_builders = []
        @rollback_notification_builders = []
        @guardrails = []
      end

      def cache(config = nil, remote: nil, max_size_mb: nil, prune_after_days: nil, **kwargs, &)
        merged = {}
        merged.merge!(config) if config.is_a?(Hash)
        merged[:remote] = remote if remote
        merged[:max_size_mb] = max_size_mb unless max_size_mb.nil?
        merged[:prune_after_days] = prune_after_days unless prune_after_days.nil?
        merged.merge!(kwargs) unless kwargs.empty?

        if block_given?
          builder = CacheBuilder.new(merged)
          builder.instance_eval(&)
          @cache_config = builder.build
        elsif !merged.empty?
          @cache_config = merged
        elsif config
          @cache_config = config
        end
      end

      def aws(region: nil, account: nil, account_constraint: nil, artifact_bucket: nil, bucket: nil)
        @region = region.to_s if region
        @account_constraint = (account || account_constraint)&.to_s
        @artifact_bucket = (artifact_bucket || bucket)&.to_s
      end

      def stage(st)
        @stage = st.to_s
      end

      def runtime(arg = nil, ruby: nil, python: nil, nodejs: nil, node: nil, java: nil, dotnet: nil,
                  provided: nil, rust: nil, go: nil, architecture: nil)
        apply_positional_runtime(arg.to_s) if arg
        @runtime_defaults[:ruby] = normalize_version(ruby, 'ruby') if ruby
        @runtime_defaults[:python] = normalize_version(python, 'python') if python
        @runtime_defaults[:java] = normalize_version(java, 'java') if java
        @runtime_defaults[:dotnet] = normalize_version(dotnet, 'dotnet') if dotnet
        node_val = nodejs || node
        @runtime_defaults[:nodejs] = normalize_version(node_val, 'node') if node_val
        if provided
          p_str = provided.to_s
          @runtime_defaults[:provided] = p_str.start_with?('provided.') ? p_str : "provided.#{p_str}"
        elsif rust || go
          @runtime_defaults[:provided] = 'provided.al2023'
        end
        self.architecture(architecture) if architecture
      end

      def architecture(arch)
        @runtime_defaults[:architecture] = normalize_architecture_symbol(arch) if arch
      end

      def defaults(&)
        return unless block_given?

        defaults_builder = DefaultsBuilder.new
        defaults_builder.instance_eval(&)
        architecture(defaults_builder.architecture_config) if defaults_builder.architecture_config
        @runtime_defaults[:logs] = defaults_builder.logs_config if defaults_builder.logs_config
        @runtime_defaults[:tracing] = defaults_builder.tracing_config if defaults_builder.tracing_config
        @runtime_defaults[:insights] = defaults_builder.insights_config if defaults_builder.insights_config
        @runtime_defaults[:async_invoke] = defaults_builder.async_invoke_config if defaults_builder.async_invoke_config
        @runtime_defaults[:alarms] = defaults_builder.alarms_config if defaults_builder.alarms_config
        @runtime_defaults[:function_url] = defaults_builder.function_url_config if defaults_builder.function_url_config
        if defaults_builder.deployment_preference_config
          @runtime_defaults[:deployment_preference] = defaults_builder.deployment_preference_config
        end
        if defaults_builder.event_sources_config
          @runtime_defaults[:event_sources] = defaults_builder.event_sources_config
        end
        unless defaults_builder.infer_permissions_config.nil?
          @runtime_defaults[:infer_permissions] = defaults_builder.infer_permissions_config
        end
        unless defaults_builder.snap_start_config.nil?
          @runtime_defaults[:snap_start] = defaults_builder.snap_start_config
        end
        unless defaults_builder.environment_config.empty?
          @runtime_defaults[:environment] = (@runtime_defaults[:environment] || {}).merge(
            defaults_builder.environment_config
          )
        end
        @tags.merge!(defaults_builder.tags_config)
      end

      def layer(name, architecture: nil, architectures: nil, compatible_architectures: nil, &)
        builder = LayerBuilder.new(
          name,
          runtime_default: resolve_default_runtime || 'ruby3.3',
          architecture_default: @runtime_defaults[:architecture] || :x86_64
        )
        explicit_arch = architecture || architectures || compatible_architectures
        builder.architectures(explicit_arch) if explicit_arch
        builder.instance_eval(&) if block_given?
        @layer_builders << builder
      end

      def efs_mount(name, **, &)
        builder = EfsMountBuilder.new(name, **)
        builder.instance_eval(&) if block_given?
        @efs_mount_builders << builder
      end
      alias efs efs_mount

      def managed_access_point(name, file_system_id = nil, **, &)
        builder = EfsMountBuilder.new(name)
        builder.managed_access_point(file_system_id, **, &)
        @efs_mount_builders << builder
      end

      def managed_file_system(name, **, &)
        builder = EfsMountBuilder.new(name)
        builder.managed_file_system(**, &)
        @efs_mount_builders << builder
      end
      alias efs_file_system managed_file_system
      alias file_system managed_file_system

      def security_group_helper(name = nil, vpc_id: nil, **, &)
        builder = if name.is_a?(Hash)
                    opts = name
                    target_name = :default
                    target_vpc_id = opts[:vpc_id] || opts['vpc_id']
                    extra_opts = opts.reject { |k, _| k.to_s == 'vpc_id' }
                    SecurityGroupHelperBuilder.new(target_name, vpc_id: target_vpc_id, **extra_opts)
                  else
                    target_name = name || :default
                    SecurityGroupHelperBuilder.new(target_name, vpc_id: vpc_id, **)
                  end
        builder.instance_eval(&) if block_given?
        @security_group_builders << builder
        builder
      end
      alias efs_security_groups security_group_helper
      alias efs_security_group security_group_helper

      def vpc(name = :default, **, &)
        builder = if name.is_a?(Hash)
                    VpcHelperBuilder.new(:default, **name)
                  else
                    VpcHelperBuilder.new(name, **)
                  end
        builder.instance_eval(&) if block_given?
        @vpc_builders << builder
        builder
      end
      alias vpc_helper vpc
      alias network vpc

      def efs_alarms(name, **, &)
        target_name = name.to_s
        existing = @efs_mount_builders.find { |b| b.symbolic_name == target_name }
        if existing
          existing.alarms(**, &)
        else
          builder = EfsMountBuilder.new(target_name)
          builder.alarms(**, &)
          @efs_mount_builders << builder
        end
      end
      alias efs_alarm_helper efs_alarms

      def function(name, runtime: nil, architecture: nil, tracing: nil, insights: nil, async_invoke: nil, alarms: nil,
                   event_source: nil, event_sources: nil, rule: nil, rules: nil,
                   kinesis_stream: nil, msk: nil, mq: nil, function_url: nil,
                   mounts: nil, efs_mounts: nil, efs_mount: nil, mount: nil,
                   image: nil, container_image: nil,
                   custom_runtime: nil, cargo: nil, rust: nil, go: nil, binary: nil, bootstrap: nil,
                   entry: nil, bundle: nil, esbuild: nil, bun: nil, sourcemap: nil, source_map: nil,
                   minify: nil, external: nil, deployment_preference: nil,
                   aliases: nil, alias_name: nil, auto_publish_alias: nil, versioning: nil, snap_start: nil,
                   infer_permissions: nil, least_privilege: nil, env: nil, environment: nil, **, &)
        alarms_cfg = alarms.nil? ? @runtime_defaults[:alarms] : alarms
        fn_url_cfg = function_url.nil? ? @runtime_defaults[:function_url] : function_url
        deploy_pref_cfg = if deployment_preference.nil?
                            @runtime_defaults[:deployment_preference]
                          else
                            deployment_preference
                          end
        aliases_cfg = combine_aliases_defaults(aliases, alias_name, auto_publish_alias)
        versioning_cfg = versioning.nil? ? @runtime_defaults[:versioning] : versioning
        snap_start_cfg = snap_start.nil? ? @runtime_defaults[:snap_start] : snap_start
        infer_arg = infer_permissions.nil? ? least_privilege : infer_permissions
        infer_perm_cfg = infer_arg.nil? ? @runtime_defaults[:infer_permissions] : infer_arg
        env_cfg = {}
        env_cfg.merge!(@runtime_defaults[:environment]) if @runtime_defaults[:environment].is_a?(Hash)
        env_cfg.merge!(env) if env.is_a?(Hash)
        env_cfg.merge!(environment) if environment.is_a?(Hash)
        img_cfg = image.nil? ? container_image : image
        custom_rt_cfg = resolve_custom_runtime_arg(
          custom_runtime: custom_runtime,
          cargo: cargo || rust,
          go: go,
          binary: binary,
          bootstrap: bootstrap
        )
        node_bundle_cfg = resolve_node_bundle_arg(
          bundle: bundle,
          entry: entry,
          esbuild: esbuild,
          bun: bun,
          sourcemap: sourcemap.nil? ? source_map : sourcemap,
          minify: minify,
          external: external
        )
        arch_explicit = !architecture.nil?
        arch_cfg = if arch_explicit
                     normalize_architecture_symbol(architecture)
                   else
                     @runtime_defaults[:architecture] || :x86_64
                   end
        mounts_cfg = combine_mounts_defaults(mounts, efs_mounts, efs_mount, mount)
        es_cfg = combine_event_source_defaults(
          event_source || event_sources || @runtime_defaults[:event_sources],
          rule || rules,
          kinesis_stream,
          msk: msk,
          mq: mq
        )
        builder = FunctionBuilder.new(
          name,
          runtime_default: runtime ? runtime.to_s : resolve_default_runtime,
          architecture_default: arch_cfg,
          architecture_explicit: arch_explicit,
          tracing_default: tracing || @runtime_defaults[:tracing],
          insights_default: insights || @runtime_defaults[:insights],
          async_invoke_default: async_invoke || @runtime_defaults[:async_invoke],
          alarms_default: alarms_cfg,
          event_sources_default: es_cfg,
          function_url_default: fn_url_cfg,
          mounts_default: mounts_cfg,
          image_default: img_cfg,
          custom_runtime_default: custom_rt_cfg,
          node_bundle_default: node_bundle_cfg,
          deployment_preference_default: deploy_pref_cfg,
          aliases_default: aliases_cfg,
          versioning_default: versioning_cfg,
          snap_start_default: snap_start_cfg,
          infer_permissions_default: infer_perm_cfg,
          environment_default: env_cfg.empty? ? nil : env_cfg
        )
        builder.instance_eval(&) if block_given?
        @function_builders << builder
      end

      def schedule(name, &)
        builder = ScheduleBuilder.new(name)
        builder.instance_eval(&) if block_given?
        @schedule_builders << builder
      end

      def rule(name_or_opts = nil, **kwargs, &)
        opts = kwargs.dup
        if name_or_opts.is_a?(Hash)
          opts.merge!(name_or_opts)
        elsif name_or_opts
          opts[:name] = name_or_opts
        end
        builder = EventSourceBuilder.new(:rule, **opts)
        builder.instance_eval(&) if block_given?
        @rule_builders << builder
      end

      def stage_policy(stage, pack: nil, deny_wildcard_actions: nil, require_dlq: nil,
                       require_log_retention: nil, deny_public_storage: nil, &)
        builder = StagePolicyBuilder.new(
          stage,
          pack: pack,
          deny_wildcard_actions: deny_wildcard_actions,
          require_dlq: require_dlq,
          require_log_retention: require_log_retention,
          deny_public_storage: deny_public_storage
        )
        builder.instance_eval(&) if block_given?
        @policies << builder.build
      end
      alias policy stage_policy
      alias custom_policy stage_policy

      def policy_pack(name = :production, stage: nil, **, &)
        target_stage = stage || @stage || name.to_s
        stage_policy(target_stage, pack: name, **, &)
      end

      def tags(hash = {})
        @tags.merge!(hash) if hash.is_a?(Hash)
      end

      def guardrails(path_or_opts = nil, **kwargs, &)
        if block_given?
          base = path_or_opts.is_a?(Hash) ? path_or_opts.merge(kwargs) : kwargs.dup
          base[:name] = path_or_opts.to_s if path_or_opts.is_a?(String) || path_or_opts.is_a?(Symbol)
          builder = GuardrailsBlockBuilder.new(base)
          builder.instance_eval(&)
          @guardrails << builder.build
        elsif path_or_opts.is_a?(Hash)
          @guardrails << IAM::GuardrailPolicy.from_hash(path_or_opts.merge(kwargs), source_path: 'Veltrunodefile')
        elsif path_or_opts.is_a?(String) || path_or_opts.is_a?(Symbol)
          @guardrails << path_or_opts.to_s
        elsif !kwargs.empty?
          @guardrails << IAM::GuardrailPolicy.from_hash(kwargs, source_path: 'Veltrunodefile')
        end
      end
      alias scp_guardrails guardrails
      alias organization_guardrails guardrails

      def dashboard(arg = true, name: nil, title: nil, period: nil, enabled: true, **, &) # rubocop:disable Style/OptionalBooleanParameter
        if arg == false
          @dashboard_builder = nil
          return
        end

        opts = {}
        target_name = :default

        if arg.is_a?(Hash)
          opts = arg
        elsif arg.is_a?(Symbol) || (arg.is_a?(String) && !arg.empty? && arg != 'true' && arg != 'false')
          target_name = arg
        end

        target_name = name || opts[:name] || target_name
        target_title = title || opts[:title]
        target_period = period || opts[:period]
        target_enabled = enabled && (opts[:enabled].nil? || opts[:enabled])

        unless target_enabled
          @dashboard_builder = nil
          return
        end

        builder = DashboardBuilder.new(target_name, title: target_title, period: target_period, enabled: true)
        builder.instance_eval(&) if block_given?
        @dashboard_builder = builder
      end

      def http_api(name_or_opts = nil, **kwargs, &)
        opts = kwargs.dup
        target_name = :default
        if name_or_opts.is_a?(Hash)
          opts.merge!(name_or_opts)
          target_name = opts.delete(:name) || :default
        elsif name_or_opts
          target_name = name_or_opts
        end

        builder = HttpApiBuilder.new(target_name, **opts)
        builder.instance_eval(&) if block_given?
        @http_api_builders << builder
        builder
      end

      def rest_api(name_or_opts = nil, **kwargs, &)
        opts = kwargs.dup
        target_name = :default
        if name_or_opts.is_a?(Hash)
          opts.merge!(name_or_opts)
          target_name = opts.delete(:name) || :default
        elsif name_or_opts
          target_name = name_or_opts
        end

        builder = RestApiBuilder.new(target_name, **opts)
        builder.instance_eval(&) if block_given?
        @rest_api_builders << builder
        builder
      end

      def blue_green(arg = true, **kwargs, &) # rubocop:disable Style/OptionalBooleanParameter
        if arg == false
          @blue_green_builder = nil
          return
        end

        opts = kwargs.dup
        opts.merge!(arg) if arg.is_a?(Hash)

        if opts.key?(:enabled) && opts[:enabled] == false
          @blue_green_builder = nil
          return
        end

        builder = BlueGreenBuilder.new(**opts)
        builder.instance_eval(&) if block_given?
        @blue_green_builder = builder
      end
      alias blue_green_deployment blue_green

      def hooks(arg = nil, **kwargs, &)
        if arg == false
          @hooks_builders = []
          return
        end

        opts = kwargs.dup
        opts.merge!(arg) if arg.is_a?(Hash)

        builder = HooksBuilder.new(**opts)
        builder.instance_eval(&) if block_given?
        @hooks_builders << builder
        builder
      end
      alias deploy_hooks hooks

      def pre_deploy(command_or_name = nil, **, &)
        builder = HooksBuilder.new
        builder.pre_deploy(command_or_name, **, &)
        @hooks_builders << builder
      end

      def post_deploy(command_or_name = nil, **, &)
        builder = HooksBuilder.new
        builder.post_deploy(command_or_name, **, &)
        @hooks_builders << builder
      end

      def on_failure(command_or_name = nil, **, &)
        builder = HooksBuilder.new
        builder.on_failure(command_or_name, **, &)
        @hooks_builders << builder
      end

      def on_rollback(arg = nil, **kwargs, &block)
        if arg == false
          @rollback_notification_builders = []
          return
        end

        opts = kwargs.dup
        opts.merge!(arg) if arg.is_a?(Hash)

        builder = RollbackNotificationBuilder.new(**opts)
        if block_given?
          if block.arity.zero? && arg.nil? && kwargs.empty?
            builder.instance_eval(&block)
          else
            cb_name = arg.is_a?(Symbol) || arg.is_a?(String) ? arg : opts[:name]
            builder.notify(cb_name, stages: opts[:stages] || opts[:only], except: opts[:except], &block)
          end
        elsif arg.is_a?(String)
          if arg.start_with?('http://', 'https://')
            builder.webhook(arg, format: opts[:format], headers: opts[:headers] || {}, timeout: opts[:timeout])
          elsif arg.start_with?('arn:aws:sns:')
            builder.sns(arg, subject: opts[:subject], timeout: opts[:timeout])
          else
            builder.command(arg, timeout: opts[:timeout])
          end
        end

        @rollback_notification_builders << builder
        builder
      end
      alias rollback_notification on_rollback
      alias rollback_alert on_rollback

      def stack(name, depends_on: nil, stack_name: nil, description: nil, &)
        builder = StackBuilder.new(
          name,
          depends_on: depends_on,
          stack_name: stack_name,
          description: description,
          region: @region,
          stage: @stage,
          runtime_defaults: @runtime_defaults,
          tags: {}
        )
        builder.instance_eval(&) if block_given?
        @stack_builders << builder
        builder
      end

      def build
        app_arch = @runtime_defaults[:architecture]
        if app_arch
          @function_builders.each do |fb|
            fb.apply_inferred_architecture(app_arch) if fb.respond_to?(:apply_inferred_architecture)
          end
        end

        functions = @function_builders.map(&:build)

        @layer_builders.each do |lb|
          next if lb.respond_to?(:explicit_architectures?) && lb.explicit_architectures?

          referencing_archs = functions.select do |fn|
            Array(fn.layers).map(&:to_s).include?(lb.name.to_s)
          end.map(&:architecture).compact.uniq

          if referencing_archs.any?
            lb.apply_inferred_architectures(referencing_archs)
          elsif app_arch
            lb.apply_inferred_architectures([app_arch])
          end
        end

        layers = @layer_builders.map(&:build)
        top_mounts = @efs_mount_builders.map(&:build)
        inline_mounts = @function_builders.flat_map(&:inline_mounts)
        mounts = (top_mounts + inline_mounts).uniq(&:symbolic_name)
        schedules = @schedule_builders.map(&:build)
        rules = @rule_builders.map(&:build)
        http_apis = @http_api_builders.map(&:build)
        rest_apis = @rest_api_builders.map(&:build)

        mount_sgs = mounts.map(&:security_group_helper).compact
        explicit_sgs = @security_group_builders.map(&:build)
        all_sgs = (explicit_sgs + mount_sgs).uniq(&:symbolic_name)
        stacks = @stack_builders.map(&:build)

        Model::Application.new(
          name: @name,
          region: @region,
          stage: @stage,
          account_constraint: @account_constraint,
          artifact_bucket: @artifact_bucket,
          cache: @cache_config,
          runtime_defaults: @runtime_defaults,
          functions: functions,
          layers: layers,
          schedules: schedules,
          rules: rules,
          mounts: mounts,
          security_groups: all_sgs,
          vpcs: @vpc_builders.map(&:build),
          policies: @policies,
          tags: @tags,
          dashboard: @dashboard_builder&.build,
          http_apis: http_apis,
          rest_apis: rest_apis,
          blue_green: @blue_green_builder&.build(default_base_stage: @stage),
          hooks: build_deploy_hooks,
          stacks: stacks,
          rollback_notification: build_rollback_notification,
          guardrails: @guardrails
        )
      end

      private

      def build_deploy_hooks
        return nil if @hooks_builders.empty?

        merged = @hooks_builders.map(&:build).reduce { |acc, item| acc.merge(item) }
        merged&.any? ? merged : nil
      end

      def build_rollback_notification
        return nil if @rollback_notification_builders.empty?

        merged = @rollback_notification_builders.map(&:build).reduce { |acc, item| acc.merge(item) }
        merged&.any? ? merged : nil
      end

      def combine_mounts_defaults(*mount_sources)
        items = []
        mount_sources.each do |src|
          next if src.nil? || src == false

          if src.is_a?(Array)
            items.concat(src)
          else
            items << src
          end
        end
        items.empty? ? nil : items
      end

      def combine_aliases_defaults(aliases, alias_name, auto_publish_alias)
        list = []
        [aliases, alias_name, auto_publish_alias].each do |entry|
          next if entry.nil? || entry == false

          if entry.is_a?(Array)
            list.concat(entry)
          else
            list << entry
          end
        end
        list.empty? ? nil : list
      end

      def combine_event_source_defaults(es_cfg, rule_cfg, kinesis_cfg = nil, msk: nil, mq: nil)
        extras = []
        if rule_cfg
          extras.concat(
            if rule_cfg.is_a?(Array)
              rule_cfg.map { |r| r.is_a?(Model::EventSource) ? r : { rule: r } }
            elsif rule_cfg.is_a?(Model::EventSource)
              [rule_cfg]
            else
              [{ rule: rule_cfg }]
            end
          )
        end
        if kinesis_cfg
          extras << (kinesis_cfg.is_a?(Model::EventSource) ? kinesis_cfg : { kinesis_stream: kinesis_cfg })
        end
        extras << (msk.is_a?(Model::EventSource) ? msk : { msk: msk }) if msk
        extras << (mq.is_a?(Model::EventSource) ? mq : { mq: mq }) if mq

        return es_cfg if extras.empty?
        return extras if es_cfg.nil?

        es_list = es_cfg.is_a?(Array) ? es_cfg : [es_cfg]
        es_list + extras
      end

      def apply_positional_runtime(str)
        if str.start_with?('provided') || %w[al2023 al2 custom rust go].include?(str.downcase)
          @runtime_defaults[:provided] = str.start_with?('provided.') ? str : 'provided.al2023'
        elsif str.start_with?('java')
          @runtime_defaults[:java] = normalize_version(str.sub('java', ''), 'java')
        elsif str.start_with?('dotnet')
          @runtime_defaults[:dotnet] = normalize_version(str.sub('dotnet', ''), 'dotnet')
        elsif str.start_with?('python')
          @runtime_defaults[:python] = normalize_version(str.sub('python', ''), 'python')
        elsif str.start_with?('nodejs') || str.start_with?('node')
          @runtime_defaults[:nodejs] = normalize_version(str.sub(/^node(js)?/, ''), 'node')
        elsif str.start_with?('ruby')
          @runtime_defaults[:ruby] = normalize_version(str.sub('ruby', ''), 'ruby')
        end
      end

      def normalize_version(ver, prefix)
        v = ver.to_s
        if prefix == 'node'
          v.sub(/^node(js)?/, '')
        else
          v.start_with?(prefix) ? v.sub(prefix, '') : v
        end
      end

      def resolve_default_runtime
        if @runtime_defaults[:provided]
          @runtime_defaults[:provided]
        elsif @runtime_defaults[:java]
          "java#{@runtime_defaults[:java]}"
        elsif @runtime_defaults[:dotnet]
          "dotnet#{@runtime_defaults[:dotnet]}"
        elsif @runtime_defaults[:python]
          "python#{@runtime_defaults[:python]}"
        elsif @runtime_defaults[:nodejs]
          "nodejs#{@runtime_defaults[:nodejs]}"
        elsif @runtime_defaults[:ruby]
          "ruby#{@runtime_defaults[:ruby]}"
        end
      end

      def resolve_custom_runtime_arg(custom_runtime:, cargo:, go:, binary:, bootstrap:)
        return custom_runtime unless custom_runtime.nil?

        if !cargo.nil? && cargo != false
          return cargo.merge(toolchain: 'cargo') if cargo.is_a?(Hash)

          bin_val = cargo == true ? nil : cargo
          { toolchain: 'cargo', bin: bin_val }.compact
        elsif !go.nil? && go != false
          return go.merge(toolchain: 'go') if go.is_a?(Hash)

          pkg_val = go == true ? nil : go
          { toolchain: 'go', package: pkg_val }.compact
        elsif !binary.nil? && binary != false
          return binary.merge(toolchain: 'prebuilt') if binary.is_a?(Hash)

          { toolchain: 'prebuilt', bootstrap_path: binary.to_s }
        elsif !bootstrap.nil? && bootstrap != false
          return bootstrap.merge(toolchain: 'prebuilt') if bootstrap.is_a?(Hash)

          { toolchain: 'prebuilt', bootstrap_path: bootstrap.to_s }
        end
      end

      def resolve_node_bundle_arg(bundle:, entry:, esbuild:, bun:, sourcemap:, minify:, external:)
        has_any = !bundle.nil? || !entry.nil? || !esbuild.nil? || !bun.nil? ||
                  !sourcemap.nil? || !minify.nil? || !external.nil?
        return nil unless has_any

        cfg = {}
        cfg.merge!(esbuild.transform_keys(&:to_sym)) if esbuild.is_a?(Hash)
        cfg[:entry] = esbuild if esbuild.is_a?(String)
        cfg[:bundler] = 'esbuild' if esbuild

        cfg.merge!(bun.transform_keys(&:to_sym)) if bun.is_a?(Hash)
        cfg[:entry] = bun if bun.is_a?(String)
        cfg[:bundler] = 'bun' if bun

        cfg.merge!(bundle.transform_keys(&:to_sym)) if bundle.is_a?(Hash)
        cfg[:entry] ||= bundle if bundle.is_a?(String)
        cfg[:bundler] = bundle.to_s if bundle.is_a?(Symbol)

        cfg[:entry] = entry if entry
        cfg[:sourcemap] = sourcemap unless sourcemap.nil?
        cfg[:minify] = minify unless minify.nil?
        cfg[:external] = external unless external.nil?
        cfg
      end

      def normalize_architecture_symbol(arch)
        case arch.to_s.strip.downcase
        when 'arm64', 'aarch64'
          :arm64
        when 'x86_64', 'amd64'
          :x86_64
        else
          arch.to_s.to_sym
        end
      end
    end

    class StagePolicyBuilder < BaseBuilder
      def initialize(stage, pack: nil, deny_wildcard_actions: nil, require_dlq: nil,
                     require_log_retention: nil, deny_public_storage: nil)
        super()
        @stage = stage
        @pack_name = pack&.to_s

        base_rules = if pack
                       Model::PolicyPack.builtin(pack).to_rules_hash
                     else
                       {
                         deny_wildcard_actions: false,
                         require_dlq: false,
                         require_log_retention: false,
                         deny_public_storage: false
                       }
                     end

        @deny_wildcard_actions = deny_wildcard_actions.nil? ? base_rules[:deny_wildcard_actions] : deny_wildcard_actions
        @require_dlq = require_dlq.nil? ? base_rules[:require_dlq] : require_dlq
        @require_log_retention = require_log_retention.nil? ? base_rules[:require_log_retention] : require_log_retention
        @deny_public_storage = deny_public_storage.nil? ? base_rules[:deny_public_storage] : deny_public_storage
      end

      def deny_wildcard_actions(val = true) # rubocop:disable Style/OptionalBooleanParameter
        @deny_wildcard_actions = val
      end

      def require_dlq(val = true) # rubocop:disable Style/OptionalBooleanParameter
        @require_dlq = val
      end

      def require_log_retention(val = true) # rubocop:disable Style/OptionalBooleanParameter
        @require_log_retention = val
      end

      def deny_public_storage(val = true) # rubocop:disable Style/OptionalBooleanParameter
        @deny_public_storage = val
      end

      def build
        Model::StagePolicy.new(
          @stage,
          deny_wildcard_actions: @deny_wildcard_actions,
          require_dlq: @require_dlq,
          require_log_retention: @require_log_retention,
          deny_public_storage: @deny_public_storage,
          pack_name: @pack_name
        )
      end
    end

    class DefaultsBuilder < BaseBuilder
      attr_reader :logs_config, :tags_config, :tracing_config, :insights_config, :async_invoke_config, :alarms_config,
                  :event_sources_config, :function_url_config, :architecture_config, :deployment_preference_config,
                  :infer_permissions_config, :snap_start_config, :environment_config

      def initialize
        super
        @logs_config = nil
        @tags_config = {}
        @tracing_config = nil
        @insights_config = nil
        @async_invoke_config = nil
        @alarms_config = nil
        @event_sources_config = nil
        @function_url_config = nil
        @architecture_config = nil
        @deployment_preference_config = nil
        @infer_permissions_config = nil
        @snap_start_config = nil
        @environment_config = {}
      end

      def architecture(arch)
        @architecture_config = arch.to_sym if arch
      end

      def alarms(arg = nil, **kwargs, &block)
        @alarms_config = if block_given?
                           { arg: arg, kwargs: kwargs, block: block }
                         elsif arg.is_a?(Hash)
                           arg.merge(kwargs)
                         elsif arg
                           { preset: arg }.merge(kwargs)
                         else
                           kwargs
                         end
      end

      def logs(retention_days: nil, **, &)
        builder = LogsBuilder.new(retention_days: retention_days)
        builder.instance_eval(&) if block_given?
        cfg = builder.to_h
        cfg['retention_days'] ||= retention_days.to_i if retention_days
        @logs_config = cfg
      end

      def tracing(mode_or_opts = nil, **kwargs)
        @tracing_config = if mode_or_opts.is_a?(Hash)
                            mode_or_opts.merge(kwargs)
                          elsif kwargs.empty?
                            mode_or_opts
                          else
                            { mode: mode_or_opts }.merge(kwargs)
                          end
      end

      def insights(enabled_or_opts = true, **kwargs) # rubocop:disable Style/OptionalBooleanParameter
        @insights_config = if enabled_or_opts.is_a?(Hash)
                             enabled_or_opts.merge(kwargs)
                           elsif kwargs.empty?
                             enabled_or_opts
                           else
                             { enabled: enabled_or_opts }.merge(kwargs)
                           end
      end

      def async_invoke(opts_or_arg = nil, **kwargs)
        @async_invoke_config = if opts_or_arg.is_a?(Hash)
                                 opts_or_arg.merge(kwargs)
                               elsif opts_or_arg.nil?
                                 kwargs.empty? ? nil : kwargs
                               elsif kwargs.empty?
                                 opts_or_arg
                               else
                                 kwargs.merge(enabled: opts_or_arg)
                               end
      end

      def function_url(opts_or_arg = nil, **kwargs, &)
        init_opts = if opts_or_arg.is_a?(Hash)
                      opts_or_arg.merge(kwargs)
                    elsif opts_or_arg.is_a?(Symbol) || opts_or_arg.is_a?(String)
                      kwargs.merge(auth_type: opts_or_arg)
                    else
                      kwargs
                    end

        @function_url_config = if block_given?
                                 builder = FunctionUrlBuilder.new(**init_opts)
                                 builder.instance_eval(&)
                                 builder.build
                               elsif init_opts.empty?
                                 Model::FunctionUrl.from(opts_or_arg.nil? || opts_or_arg)
                               else
                                 Model::FunctionUrl.from(init_opts)
                               end
      end

      def event_source(type_or_opts = nil, **kwargs, &)
        @event_sources_config ||= []
        opts = kwargs.dup
        opts.merge!(type_or_opts) if type_or_opts.is_a?(Hash)

        if opts.key?(:sqs)
          sqs_val = opts.delete(:sqs)
          sqs_opts = sqs_val.is_a?(Hash) ? sqs_val.merge(opts) : opts.merge(queue: sqs_val)
          builder = EventSourceBuilder.new(:sqs, **sqs_opts)
          builder.instance_eval(&) if block_given?
          @event_sources_config << builder.build
          return
        elsif opts.key?(:sns)
          sns_val = opts.delete(:sns)
          sns_opts = sns_val.is_a?(Hash) ? sns_val.merge(opts) : opts.merge(topic: sns_val)
          builder = EventSourceBuilder.new(:sns, **sns_opts)
          builder.instance_eval(&) if block_given?
          @event_sources_config << builder.build
          return
        elsif opts.key?(:s3)
          s3_val = opts.delete(:s3)
          s3_opts = s3_val.is_a?(Hash) ? s3_val.merge(opts) : opts.merge(bucket: s3_val)
          builder = EventSourceBuilder.new(:s3, **s3_opts)
          builder.instance_eval(&) if block_given?
          @event_sources_config << builder.build
          return
        elsif opts.key?(:dynamodb_stream)
          ddb_val = opts.delete(:dynamodb_stream)
          ddb_opts = ddb_val.is_a?(Hash) ? ddb_val.merge(opts) : opts.merge(stream: ddb_val)
          builder = EventSourceBuilder.new(:dynamodb_stream, **ddb_opts)
          builder.instance_eval(&) if block_given?
          @event_sources_config << builder.build
          return
        elsif opts.key?(:kinesis_stream) || opts.key?(:kinesis)
          kin_val = opts.delete(:kinesis_stream) || opts.delete(:kinesis)
          kin_opts = kin_val.is_a?(Hash) ? kin_val.merge(opts) : opts.merge(stream: kin_val)
          builder = EventSourceBuilder.new(:kinesis_stream, **kin_opts)
          builder.instance_eval(&) if block_given?
          @event_sources_config << builder.build
          return
        elsif opts.key?(:msk) || opts.key?(:kafka)
          msk_val = opts.delete(:msk) || opts.delete(:kafka)
          msk_opts = msk_val.is_a?(Hash) ? msk_val.merge(opts) : opts.merge(cluster: msk_val)
          builder = EventSourceBuilder.new(:msk, **msk_opts)
          builder.instance_eval(&) if block_given?
          @event_sources_config << builder.build
          return
        elsif opts.key?(:mq) || opts.key?(:amazon_mq)
          mq_val = opts.delete(:mq) || opts.delete(:amazon_mq)
          mq_opts = mq_val.is_a?(Hash) ? mq_val.merge(opts) : opts.merge(broker: mq_val)
          builder = EventSourceBuilder.new(:mq, **mq_opts)
          builder.instance_eval(&) if block_given?
          @event_sources_config << builder.build
          return
        elsif opts.key?(:rule)
          rule_val = opts.delete(:rule)
          rule_opts = rule_val.is_a?(Hash) ? rule_val.merge(opts) : opts.merge(name: rule_val)
          builder = EventSourceBuilder.new(:rule, **rule_opts)
          builder.instance_eval(&) if block_given?
          @event_sources_config << builder.build
          return
        end

        type = if type_or_opts.is_a?(Symbol) || type_or_opts.is_a?(String)
                 type_or_opts
               elsif opts.key?(:pattern) || opts.key?(:event_pattern) || opts.key?(:bus) || opts.key?(:event_bus)
                 :rule
               elsif opts.key?(:topic) || opts.key?(:topic_arn)
                 :sns
               elsif opts.key?(:bucket)
                 :s3
               elsif opts.key?(:stream) || opts.key?(:stream_arn)
                 :dynamodb_stream
               else
                 :sqs
               end
        builder = EventSourceBuilder.new(type, **opts)
        builder.instance_eval(&) if block_given?
        @event_sources_config << builder.build
      end
      alias event_sources event_source

      def rule(name_or_opts = nil, **kwargs, &)
        @event_sources_config ||= []
        opts = kwargs.dup
        if name_or_opts.is_a?(Hash)
          opts.merge!(name_or_opts)
        elsif name_or_opts
          opts[:name] = name_or_opts
        end
        builder = EventSourceBuilder.new(:rule, **opts)
        builder.instance_eval(&) if block_given?
        @event_sources_config << builder.build
      end
      alias rules rule

      def tags(hash = {})
        @tags_config.merge!(hash)
      end

      def deployment_preference(type_or_opts = nil, **kwargs, &)
        if type_or_opts == false
          @deployment_preference_config = nil
          return
        end

        base = case type_or_opts
               when Hash
                 type_or_opts.dup
               when String, Symbol
                 { type: type_or_opts }
               else
                 {}
               end
        base.merge!(kwargs) unless kwargs.empty?

        if block_given?
          block_builder = FunctionBuilder::DeploymentPreferenceBlockBuilder.new(base)
          block_builder.instance_eval(&)
          base = block_builder.config
        end

        @deployment_preference_config = base unless base.empty?
      end
      alias canary deployment_preference

      def infer_permissions(enabled_or_opts = true, **kwargs) # rubocop:disable Style/OptionalBooleanParameter
        @infer_permissions_config = if enabled_or_opts == false
                                      false
                                    elsif enabled_or_opts.is_a?(Hash)
                                      enabled_or_opts.merge(kwargs)
                                    elsif enabled_or_opts.is_a?(Symbol) || enabled_or_opts.is_a?(String)
                                      { mode: enabled_or_opts }.merge(kwargs)
                                    elsif kwargs.empty?
                                      enabled_or_opts
                                    else
                                      { enabled: enabled_or_opts }.merge(kwargs)
                                    end
      end
      alias least_privilege infer_permissions

      def snap_start(val = true, **kwargs) # rubocop:disable Style/OptionalBooleanParameter
        @snap_start_config = if val == false && kwargs.empty?
                               false
                             elsif val.is_a?(Hash)
                               val.merge(kwargs)
                             elsif !kwargs.empty?
                               if val.is_a?(Symbol) || val.is_a?(String)
                                 kwargs.merge(apply_on: val)
                               else
                                 kwargs.merge(enabled: val ? true : false)
                               end
                             else
                               val
                             end
      end

      def environment(hash = nil, **kwargs)
        @environment_config.merge!(hash) if hash.is_a?(Hash)
        @environment_config.merge!(kwargs) unless kwargs.empty?
      end
      alias env_vars environment

      def env(name_or_hash = nil, **kwargs)
        if name_or_hash.is_a?(Hash)
          environment(name_or_hash, **kwargs)
        elsif name_or_hash.nil?
          environment(**kwargs) unless kwargs.empty?
        elsif kwargs.empty? || kwargs.keys == [:secret]
          super(name_or_hash, secret: kwargs[:secret] || false)
        else
          environment(**kwargs)
        end
      end
    end

    class GuardrailsBlockBuilder < BaseBuilder
      def initialize(initial = {})
        super()
        @config = {
          name: initial[:name] || 'inline-guardrails',
          enforcement: initial[:enforcement] || 'error',
          allowed_regions: Array(initial[:allowed_regions]),
          denied_regions: Array(initial[:denied_regions]),
          required_tags: Array(initial[:required_tags]),
          denied_resources: Array(initial[:denied_resources]),
          denied_actions: Array(initial[:denied_actions]),
          allowed_accounts: Array(initial[:allowed_accounts]),
          allowed_runtimes: Array(initial[:allowed_runtimes]),
          stages: Array(initial[:stages])
        }
      end

      def name(val)
        @config[:name] = val.to_s
      end

      def enforcement(val)
        @config[:enforcement] = val.to_s
      end

      def allowed_regions(*vals)
        @config[:allowed_regions].concat(vals.flatten.compact)
      end
      alias allowed_region allowed_regions

      def denied_regions(*vals)
        @config[:denied_regions].concat(vals.flatten.compact)
      end
      alias denied_region denied_regions

      def required_tags(*vals, **kwargs)
        @config[:required_tags].concat(vals.flatten.compact)
        kwargs.each do |k, v|
          @config[:required_tags] << if v.is_a?(Hash)
                                       v.merge(key: k.to_s)
                                     elsif v.is_a?(Array)
                                       { key: k.to_s, allowed_values: v }
                                     else
                                       { key: k.to_s, pattern: v.to_s }
                                     end
        end
      end

      def required_tag(key, allowed_values: nil, pattern: nil, description: nil)
        @config[:required_tags] << {
          key: key.to_s,
          allowed_values: allowed_values,
          pattern: pattern,
          description: description
        }.compact
      end

      def denied_resources(*vals)
        @config[:denied_resources].concat(vals.flatten.compact)
      end
      alias prohibited_resources denied_resources
      alias deny_resource denied_resources

      def denied_actions(*vals)
        @config[:denied_actions].concat(vals.flatten.compact)
      end
      alias deny_action denied_actions

      def allowed_accounts(*vals)
        @config[:allowed_accounts].concat(vals.flatten.compact)
      end

      def allowed_runtimes(*vals)
        @config[:allowed_runtimes].concat(vals.flatten.compact)
      end

      def stages(*vals)
        @config[:stages].concat(vals.flatten.compact)
      end

      def build
        IAM::GuardrailPolicy.from_hash(@config, source_path: 'Veltrunodefile')
      end
    end
  end
end

require_relative 'stack_builder'
