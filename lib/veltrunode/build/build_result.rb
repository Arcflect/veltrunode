# frozen_string_literal: true

module Veltrunode
  module Build
    class BuildResult
      attr_reader :application,
                  :function_results,
                  :layer_results,
                  :template_path,
                  :template_data,
                  :manifest_path,
                  :manifest_data,
                  :sbom_path,
                  :sbom_data,
                  :diagnostics,
                  :build_logs,
                  :size_diagnostics,
                  :cache_prune_result,
                  :stack_results

      def initialize(
        application:,
        function_results:,
        layer_results:,
        template_path:,
        template_data:,
        manifest_path:,
        manifest_data:,
        sbom_path: nil,
        sbom_data: nil,
        diagnostics: [],
        build_logs: [],
        size_diagnostics: nil,
        cache_prune_result: nil,
        stack_results: {}
      )
        @application = application
        @function_results = Array(function_results).freeze
        @layer_results = Array(layer_results).freeze
        @template_path = template_path.to_s.freeze
        @template_data = (template_data || {}).freeze
        @manifest_path = manifest_path.to_s.freeze
        @manifest_data = (manifest_data || {}).freeze
        @sbom_path = sbom_path&.to_s&.freeze
        @sbom_data = (sbom_data || {}).freeze
        @diagnostics = Array(diagnostics).freeze
        @build_logs = Array(build_logs).map(&:to_s).freeze
        @size_diagnostics = size_diagnostics
        @cache_prune_result = cache_prune_result
        @stack_results = (stack_results || {}).dup.freeze

        freeze
      end

      def multi_stack?
        !@stack_results.empty?
      end

      def functions_count
        @function_results.size
      end

      def layers_count
        @layer_results.size
      end

      def artifacts
        arts = {
          'functions' => @function_results.map do |res|
            {
              'name' => res.function_name,
              'zip_path' => res.zip_path,
              'sha256' => res.sha256,
              'content_hash' => res.content_hash,
              'bytesize' => res.bytesize,
              'cached' => res.cached?
            }
          end,
          'layers' => @layer_results.map do |res|
            entry = {
              'name' => res.layer_name,
              'zip_path' => res.zip_path,
              'sha256' => res.sha256,
              'content_hash' => res.content_hash,
              'bytesize' => res.bytesize,
              'cached' => res.cached?
            }
            if res.respond_to?(:reused?) && res.reused?
              entry['reused'] = true
              entry['layer_version_arn'] = res.layer_version_arn
            end
            entry
          end,
          'template' => {
            'path' => @template_path
          },
          'manifest' => {
            'path' => @manifest_path
          }
        }
        arts['sbom'] = { 'path' => @sbom_path } if @sbom_path
        arts
      end

      def to_h
        res = {
          'status' => 'success',
          'message' => 'Build successful',
          'artifacts' => artifacts,
          'functions_count' => functions_count,
          'layers_count' => layers_count,
          'template_path' => @template_path,
          'manifest_path' => @manifest_path
        }
        res['sbom_path'] = @sbom_path if @sbom_path
        res['size_diagnostics'] = @size_diagnostics.to_h if @size_diagnostics.respond_to?(:to_h)
        res['cache_prune'] = @cache_prune_result.to_h if @cache_prune_result.respond_to?(:to_h)
        res['stacks'] = @stack_results.transform_values(&:to_h) if multi_stack?
        res
      end
    end
  end
end
