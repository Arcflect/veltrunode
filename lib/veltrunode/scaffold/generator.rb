# frozen_string_literal: true

require 'fileutils'
require_relative 'api_template'
require_relative 'worker_template'
require_relative 'efs_heavy_template'
require_relative 'prompter'

module Veltrunode
  module Scaffold
    # ユースケース別テンプレート（api / worker / efs-heavy）に基づきプロジェクト雛形を生成するジェネレータ。
    class Generator
      SUPPORTED_ARCHITECTURES = %i[arm64 x86_64].freeze
      SUPPORTED_RUBY_VERSIONS = %w[3.2 3.3 3.4].freeze

      TEMPLATES = {
        'api' => {
          klass: ApiTemplate,
          aliases: %w[http http-api http_api apigw],
          description: 'HTTP API (API Gateway v2) with health check, CRUD items handler, CORS, and RSpec suite'
        },
        'worker' => {
          klass: WorkerTemplate,
          aliases: %w[sqs eventbridge async queue],
          description: 'Asynchronous worker (SQS partial batch failure + EventBridge Scheduler) with RSpec suite'
        },
        'efs-heavy' => {
          klass: EfsHeavyTemplate,
          aliases: %w[efs ml data efs_heavy],
          description: 'EFS-backed ML inference & large dataset processing with atomic EFS storage and RSpec suite'
        }
      }.freeze

      Result = Struct.new(
        :template,
        :app_name,
        :target_dir,
        :region,
        :architecture,
        :ruby_version,
        :created_files,
        :overwritten_files,
        :skipped_files,
        :next_steps,
        keyword_init: true
      ) do
        def to_h
          {
            'template' => template,
            'app_name' => app_name,
            'target_dir' => target_dir,
            'region' => region,
            'architecture' => architecture.to_s,
            'ruby_version' => ruby_version,
            'created_files' => created_files,
            'overwritten_files' => overwritten_files,
            'skipped_files' => skipped_files,
            'next_steps' => next_steps
          }
        end
      end

      class << self
        def supported_templates
          TEMPLATES.keys
        end

        def template_catalog
          TEMPLATES.map do |name, info|
            {
              'name' => name,
              'aliases' => info[:aliases],
              'description' => info[:description]
            }
          end
        end

        def resolve_template(raw_name)
          normalized = raw_name.to_s.strip.downcase
          if normalized.empty?
            raise ArgumentError,
                  "Template name is required. Supported templates: #{supported_templates.join(', ')}."
          end

          return normalized if TEMPLATES.key?(normalized)

          matched = TEMPLATES.find { |_k, v| v[:aliases].include?(normalized) }
          return matched.first if matched

          raise ArgumentError,
                "Unsupported scaffold template '#{raw_name}'. " \
                "Supported templates: #{supported_templates.join(', ')}."
        end

        def run(target_dir = '.', **)
          new(target_dir, **).generate
        end
      end

      attr_reader :template_name, :target_dir, :app_name, :region, :architecture, :ruby_version, :force

      def initialize(
        target_dir = '.',
        template:,
        app_name: nil,
        region: BaseTemplate::DEFAULT_REGION,
        architecture: BaseTemplate::DEFAULT_ARCHITECTURE,
        ruby_version: BaseTemplate::DEFAULT_RUBY_VERSION,
        force: false
      )
        @template_name = self.class.resolve_template(template)
        @raw_target_dir = target_dir.nil? || target_dir.to_s.strip.empty? ? '.' : target_dir.to_s.strip
        @target_dir = File.expand_path(@raw_target_dir)
        @app_name = normalize_app_name(app_name || File.basename(@target_dir))
        @region = normalize_region(region)
        @architecture = normalize_architecture(architecture)
        @ruby_version = normalize_ruby_version(ruby_version)
        @force = force ? true : false
      end

      def generate
        tpl = build_template_instance
        created = []
        overwritten = []
        skipped = []

        tpl.files.each do |rel_path, content|
          dest_path = File.join(@target_dir, rel_path)
          if File.exist?(dest_path)
            if @force
              File.write(dest_path, content)
              overwritten << rel_path
            else
              skipped << rel_path
            end
          else
            FileUtils.mkdir_p(File.dirname(dest_path))
            File.write(dest_path, content)
            created << rel_path
          end
        end

        Result.new(
          template: @template_name,
          app_name: @app_name,
          target_dir: @target_dir,
          region: @region,
          architecture: @architecture,
          ruby_version: @ruby_version,
          created_files: created,
          overwritten_files: overwritten,
          skipped_files: skipped,
          next_steps: tpl.next_steps(@raw_target_dir)
        )
      end

      private

      def build_template_instance
        klass = TEMPLATES.fetch(@template_name)[:klass]
        klass.new(
          app_name: @app_name,
          region: @region,
          architecture: @architecture,
          ruby_version: @ruby_version
        )
      end

      def normalize_app_name(raw_name)
        name = raw_name.to_s.strip
        name = "veltrunode-#{@template_name}-app" if name.empty? || name == '.' || name == File::SEPARATOR
        sanitized = name.gsub(/[^a-zA-Z0-9_-]/, '-').gsub(/-+/, '-').sub(/\A-+/, '').sub(/-+\z/, '')
        sanitized.empty? ? "veltrunode-#{@template_name}-app" : sanitized
      end

      def normalize_region(raw)
        val = raw.to_s.strip
        val.empty? ? BaseTemplate::DEFAULT_REGION : val
      end

      def normalize_architecture(raw)
        val = raw.to_s.strip.downcase
        return BaseTemplate::DEFAULT_ARCHITECTURE if val.empty?

        sym = val.to_sym
        return sym if SUPPORTED_ARCHITECTURES.include?(sym)

        raise ArgumentError,
              "Invalid --arch '#{raw}'. Supported architectures: #{SUPPORTED_ARCHITECTURES.join(', ')}."
      end

      def normalize_ruby_version(raw)
        val = raw.to_s.strip.delete_prefix('ruby')
        return BaseTemplate::DEFAULT_RUBY_VERSION if val.empty?
        return val if SUPPORTED_RUBY_VERSIONS.include?(val)

        raise ArgumentError,
              "Invalid Ruby version '#{raw}'. Supported versions: #{SUPPORTED_RUBY_VERSIONS.join(', ')}."
      end
    end
  end
end
