# frozen_string_literal: true

require 'fileutils'
require_relative 'package_result'
require_relative 'layer_package_result'
require_relative 'function_packager'
require_relative 'layer_packager'
require_relative 'layer_reuse_evaluator'
require_relative 'build_result'
require_relative 'cache'
require_relative 'sbom_generator'
require_relative 'size_diagnostics'
require_relative '../compiler/cloudformation'
require_relative '../compiler/manifest'
require_relative '../graph/stack_graph'
require_relative '../iam/policy_inferrer'
require_relative '../iam/guardrail_policy'
require_relative '../validation/engine'

module Veltrunode
  module Build
    class BuildError < Veltrunode::Error
      attr_reader :exit_code

      def initialize(message, exit_code: 5)
        super(message)
        @exit_code = exit_code
      end
    end

    class Pipeline
      class << self
        def execute(
          application,
          source_dir: Dir.pwd,
          output_dir: nil,
          no_cache: false,
          no_docker: false,
          skip_validation: false,
          aws_client: nil,
          check_aws: true,
          check_manifest: true,
          allow_missing_gems: false,
          cache_config: nil,
          s3_client: nil,
          guardrails_path: nil
        )
          new(
            application: application,
            source_dir: source_dir,
            output_dir: output_dir,
            no_cache: no_cache,
            no_docker: no_docker,
            skip_validation: skip_validation,
            aws_client: aws_client,
            check_aws: check_aws,
            check_manifest: check_manifest,
            allow_missing_gems: allow_missing_gems,
            cache_config: cache_config,
            s3_client: s3_client,
            guardrails_path: guardrails_path
          ).execute
        end
      end

      attr_reader :application,
                  :source_dir,
                  :output_dir,
                  :no_cache,
                  :no_docker,
                  :skip_validation,
                  :aws_client,
                  :check_aws,
                  :check_manifest,
                  :allow_missing_gems,
                  :cache_config,
                  :s3_client,
                  :build_logs

      def initialize(
        application:,
        source_dir: Dir.pwd,
        output_dir: nil,
        no_cache: false,
        no_docker: false,
        skip_validation: false,
        aws_client: nil,
        check_aws: true,
        check_manifest: true,
        allow_missing_gems: false,
        cache_config: nil,
        s3_client: nil,
        guardrails_path: nil
      )
        @application = application
        @source_dir = File.expand_path(source_dir.to_s.empty? ? Dir.pwd : source_dir.to_s)
        @output_dir = output_dir ? File.expand_path(output_dir.to_s) : File.join(@source_dir, 'build')
        @no_cache = no_cache ? true : false
        @no_docker = no_docker ? true : false
        @guardrails_path = guardrails_path
        @skip_validation = skip_validation ? true : false
        @aws_client = aws_client
        @check_aws = check_aws ? true : false
        @check_manifest = check_manifest ? true : false
        @allow_missing_gems = allow_missing_gems ? true : false
        @cache_config = cache_config || (application.respond_to?(:cache_config) ? application.cache_config : nil)
        aws_s3 = defined?(::Aws::S3::Client) && aws_client.is_a?(::Aws::S3::Client) ? aws_client : nil
        @s3_client = s3_client || aws_s3
        @build_logs = []
      end

      def execute
        return execute_multi_stack if application.respond_to?(:multi_stack?) && application.multi_stack?

        # 1. Validation phase
        diagnostics = run_validation unless skip_validation

        # 2. Package Layers (with reuse evaluation)
        layer_output_dir = File.join(output_dir, 'artifacts', 'layers')
        layers = extract_collection(:layers)
        existing_manifest_path = File.join(output_dir, 'manifest.json')

        reused_layers_map = {}
        layer_results = layers.map do |layer|
          layer_name = extract_layer_name(layer)

          # コンテンツハッシュベースの再利用判定
          decision = LayerReuseEvaluator.evaluate(
            layer,
            application: application,
            source_dir: source_dir,
            manifest_path: existing_manifest_path,
            aws_client: aws_client,
            check_aws: check_aws && !no_cache,
            check_manifest: check_manifest && !no_cache
          )

          if decision.reusable?
            # ハッシュ一致時は既存LayerバージョンARNを使用（新規発行・パッケージングをスキップ）
            reused_layers_map[layer_name] = decision.layer_version_arn
            log_reuse_decision(layer_name, decision)

            zip_candidate = File.join(layer_output_dir, "#{layer_name}.zip")
            compressed_sz = File.exist?(zip_candidate) ? File.size(zip_candidate) : 0
            LayerPackageResult.new(
              layer_name: layer_name,
              zip_path: zip_candidate,
              content_hash: decision.content_hash,
              sha256: decision.content_hash,
              compressed_size: compressed_sz,
              uncompressed_size: 0,
              size_diagnostics: {},
              entries: [],
              cached: true,
              reused: true,
              layer_version_arn: decision.layer_version_arn,
              reuse_decision: decision
            )
          else
            # ハッシュ不一致または検証不可能な場合は新規発行
            log_reuse_decision(layer_name, decision)

            pkg_opts = {
              layer: layer,
              source_dir: source_dir,
              output_dir: layer_output_dir,
              no_cache: no_cache
            }
            inferred_arch = resolve_layer_target_architecture(layer, layer_name)
            pkg_opts[:architecture] = inferred_arch if inferred_arch
            pkg_opts[:no_docker] = true if @no_docker
            pkg_opts[:allow_missing_gems] = true if resolve_allow_missing_gems(layer)
            pkg_opts[:cache_config] = @cache_config if @cache_config && !@cache_config.empty?
            pkg_opts[:s3_client] = @s3_client if @s3_client

            LayerPackager.package(**pkg_opts)
          end
        end

        # 3. Package Functions
        function_output_dir = File.join(output_dir, 'artifacts', 'functions')
        functions = extract_collection(:functions)
        function_results = functions.map do |fn|
          fn_opts = {
            function: fn,
            source_dir: source_dir,
            output_dir: function_output_dir,
            no_cache: no_cache
          }
          fn_opts[:cache_config] = @cache_config if @cache_config && !@cache_config.empty?
          fn_opts[:s3_client] = @s3_client if @s3_client
          FunctionPackager.package(**fn_opts)
        end

        # 4. Compile CloudFormation Template (reused layers are skipped from LayerVersion resources)
        template_path = File.join(output_dir, 'template.yml')
        cfn_context = { reused_layers: reused_layers_map }
        fn_code_hashes = build_function_code_hashes_map(function_results)
        cfn_context[:function_code_hashes] = fn_code_hashes unless fn_code_hashes.empty?

        inferred_iam_report = infer_iam_permissions_for_build(functions)
        inferred_iam_stmts = inferred_iam_report ? inferred_iam_report.inferred_statements_by_function : {}
        cfn_context[:inferred_iam_statements] = inferred_iam_stmts unless inferred_iam_stmts.empty?

        template_data = Compiler::CloudFormation.generate(
          application,
          output_path: template_path,
          context: cfn_context
        )

        # 5. Generate SBOM (CycloneDX)
        sbom_path = File.join(output_dir, 'sbom.cdx.json')
        sbom_data = SbomGenerator.generate(
          application: application,
          source_dir: source_dir,
          output_path: sbom_path
        )

        # 6. Compile Manifest
        manifest_path = File.join(output_dir, 'manifest.json')
        manifest_inferred_policies = build_manifest_inferred_policies(inferred_iam_report)
        manifest_data = Compiler::Manifest.generate(
          application: application,
          function_results: function_results,
          layer_results: layer_results,
          output_path: manifest_path,
          sbom_path: sbom_path,
          inferred_iam_policies: manifest_inferred_policies
        )

        # 7. Size Diagnostics
        size_diagnostics = SizeDiagnostics.analyze(
          application,
          function_results: function_results,
          layer_results: layer_results,
          source_dir: source_dir
        )

        # 8. Local Cache LRU & Expiration Pruning
        cache_prune_result = prune_local_cache_if_needed

        # Combine diagnostics
        all_diagnostics = Array(diagnostics)
        layer_results.each { |res| all_diagnostics.concat(res.diagnostics) if res.respond_to?(:diagnostics) }
        function_results.each { |res| all_diagnostics.concat(res.diagnostics) if res.respond_to?(:diagnostics) }
        all_diagnostics.concat(size_diagnostics.diagnostics) if size_diagnostics.respond_to?(:diagnostics)

        BuildResult.new(
          application: application,
          function_results: function_results,
          layer_results: layer_results,
          template_path: template_path,
          template_data: template_data,
          manifest_path: manifest_path,
          manifest_data: manifest_data,
          sbom_path: sbom_path,
          sbom_data: sbom_data,
          diagnostics: all_diagnostics,
          build_logs: @build_logs,
          size_diagnostics: size_diagnostics,
          cache_prune_result: cache_prune_result
        )
      rescue Veltrunode::ValidationError
        raise
      rescue StandardError => e
        raise BuildError, "Build failed: #{e.message}"
      end

      private

      def execute_multi_stack
        diagnostics = run_validation unless skip_validation
        graph = Graph::StackGraph.build(application, validate: true)
        ordered_stacks = graph.deploy_order

        stack_results = {}
        all_fn_results = []
        all_layer_results = []
        all_diagnostics = Array(diagnostics)

        ordered_stacks.each do |stack|
          stack_app = stack.to_application(application)
          stack_out_dir = File.join(output_dir, 'stacks', stack.name)
          sub_result = self.class.execute(
            stack_app,
            source_dir: source_dir,
            output_dir: stack_out_dir,
            no_cache: no_cache,
            no_docker: no_docker,
            skip_validation: true,
            aws_client: aws_client,
            check_aws: check_aws,
            check_manifest: check_manifest,
            allow_missing_gems: allow_missing_gems,
            cache_config: @cache_config,
            s3_client: @s3_client
          )
          stack_results[stack.name] = sub_result
          all_fn_results.concat(sub_result.function_results)
          all_layer_results.concat(sub_result.layer_results)
          all_diagnostics.concat(sub_result.diagnostics)
        end

        manifest_path = File.join(output_dir, 'manifest.json')
        manifest_data = Compiler::Manifest.generate(
          application: application,
          function_results: all_fn_results,
          layer_results: all_layer_results,
          output_path: manifest_path
        )

        primary_template = stack_results.values.first&.template_path || File.join(output_dir, 'template.yml')
        primary_data = stack_results.values.first&.template_data || {}

        BuildResult.new(
          application: application,
          function_results: all_fn_results,
          layer_results: all_layer_results,
          template_path: primary_template,
          template_data: primary_data,
          manifest_path: manifest_path,
          manifest_data: manifest_data,
          diagnostics: all_diagnostics.uniq,
          build_logs: @build_logs,
          stack_results: stack_results
        )
      rescue Veltrunode::ValidationError
        raise
      rescue StandardError => e
        raise BuildError, "Multi-stack build failed: #{e.message}"
      end

      def extract_layer_name(layer)
        if layer.respond_to?(:name)
          layer.name.to_s
        elsif layer.is_a?(Hash)
          (layer[:name] || layer['name']).to_s
        else
          layer.to_s
        end
      end

      def build_function_code_hashes_map(function_results)
        Array(function_results).each_with_object({}) do |res, memo|
          next unless res.respond_to?(:function_name)

          fn_name = res.function_name.to_s
          next if fn_name.empty?

          entry = {}
          entry[:content_hash] = res.content_hash.to_s if res.respond_to?(:content_hash) && res.content_hash
          entry[:sha256] = res.sha256.to_s if res.respond_to?(:sha256) && res.sha256
          memo[fn_name] = entry unless entry.empty?
        end
      end

      def log_reuse_decision(layer_name, decision)
        msg = if decision.reusable?
                "[LAYER] Layer '#{layer_name}': Reusing existing version (ARN: #{decision.layer_version_arn}) " \
                  "via #{decision.source}"
              else
                "[LAYER] Layer '#{layer_name}': Publishing new version (#{decision.reason})"
              end
        @build_logs << msg
        $stdout.puts msg if ENV['VELTRUNODE_ENV'] == 'development'
      end

      def prune_local_cache_if_needed
        return nil if @no_cache

        cache_dir = File.join(@source_dir, '.veltrunode', 'cache')
        return nil unless File.directory?(cache_dir) || prune_policy_configured?

        res = Cache.prune(
          cache_dir: cache_dir,
          cache_config: @cache_config
        )
        if res&.pruned_count&.positive?
          msg = "[CACHE] Pruned #{res.pruned_count} cache entry(ies) (freed #{res.freed_bytes} bytes)"
          @build_logs << msg
          $stdout.puts msg if ENV['VELTRUNODE_ENV'] == 'development'
        end
        res
      end

      def prune_policy_configured?
        return false unless @cache_config.is_a?(Hash)

        !(@cache_config[:max_size_mb] || @cache_config['max_size_mb'] ||
          @cache_config[:prune_after_days] || @cache_config['prune_after_days']).nil?
      end

      def run_validation
        resolved_guardrails = @guardrails_path || IAM::GuardrailPolicy.discover_default_file(source_dir)
        diagnostics = if resolved_guardrails
                        Validation::Engine.run(application, guardrails_path: resolved_guardrails)
                      else
                        Validation::Engine.run(application)
                      end
        errors = diagnostics.select { |d| d.severity == :error }

        return diagnostics if errors.empty?

        raise ValidationError.new("Validation failed with #{errors.size} error(s).", diagnostics: diagnostics)
      end

      def extract_collection(name)
        if application.respond_to?(name) && application.public_send(name)
          Array(application.public_send(name))
        elsif application.is_a?(Hash)
          Array(application[name.to_sym] || application[name.to_s])
        else
          []
        end
      end

      def infer_iam_permissions_for_build(functions)
        return nil unless functions.any? { |fn| fn.respond_to?(:infer_permissions?) && fn.infer_permissions? }

        IAM::PolicyInferrer.infer_application(
          application,
          source_dir: source_dir,
          respect_auto_infer: true
        )
      end

      def build_manifest_inferred_policies(report)
        return nil unless report

        policies = {}
        report.functions.each do |fn_res|
          next if fn_res.inferred_statements.empty?

          policies[fn_res.function_name] = fn_res.inferred_policy
        end
        policies.empty? ? nil : policies
      end

      def resolve_allow_missing_gems(layer)
        return true if @allow_missing_gems
        return false unless layer.respond_to?(:build_environment) && layer.build_environment.is_a?(Hash)

        layer.build_environment[:allow_missing_gems] || layer.build_environment['allow_missing_gems'] || false
      end

      def resolve_layer_target_architecture(layer, layer_name)
        return nil unless layer.respond_to?(:default_architecture?) && layer.default_architecture?

        ref_fns = extract_collection(:functions).select do |fn|
          fn.respond_to?(:layers) && Array(fn.layers).map(&:to_s).include?(layer_name.to_s)
        end
        fn_archs = ref_fns.map { |fn| fn.respond_to?(:architecture) ? fn.architecture : nil }.compact.uniq

        candidate = if fn_archs.size == 1
                      fn_archs.first
                    elsif application.respond_to?(:architecture) && application.architecture
                      application.architecture
                    end
        return nil if candidate.nil?

        current_archs = layer.respond_to?(:architectures) ? Array(layer.architectures).map(&:to_sym) : [:x86_64]
        return nil if current_archs == [candidate.to_sym]

        candidate
      end
    end
  end
end
