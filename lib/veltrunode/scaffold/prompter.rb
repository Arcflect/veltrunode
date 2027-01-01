# frozen_string_literal: true

module Veltrunode
  module Scaffold
    # 対話モードでユースケーステンプレート・アプリ名・出力先・リージョン・アーキテクチャを収集するプロンプター。
    class Prompter
      ARCHITECTURES = %w[arm64 x86_64].freeze
      RUBY_VERSIONS = %w[3.3 3.4 3.2].freeze

      attr_reader :input, :output

      def initialize(input: $stdin, output: $stdout)
        @input = input
        @output = output
      end

      def prompt(catalog:, defaults: {})
        @output.puts 'Veltrunode Interactive Project Scaffold'
        @output.puts 'Press Enter to accept the default value in [brackets].'
        @output.puts ''

        template = ask_template(catalog, defaults[:template])
        default_dir = defaults[:target_dir] || "my-#{template}-app"
        target_dir = ask_text('Target directory', default: default_dir)
        default_name = defaults[:app_name] || derive_app_name(target_dir)
        app_name = ask_text('Application name', default: default_name)
        region = ask_text('AWS region', default: defaults[:region] || BaseTemplate::DEFAULT_REGION)
        architecture = ask_choice(
          'CPU architecture',
          ARCHITECTURES,
          default: (defaults[:architecture] || BaseTemplate::DEFAULT_ARCHITECTURE).to_s
        )
        ruby_version = ask_choice(
          'Ruby runtime version',
          RUBY_VERSIONS,
          default: (defaults[:ruby_version] || BaseTemplate::DEFAULT_RUBY_VERSION).to_s
        )

        {
          template: template,
          target_dir: target_dir,
          app_name: app_name,
          region: region,
          architecture: architecture.to_sym,
          ruby_version: ruby_version
        }
      end

      private

      def ask_template(catalog, default_template)
        default_name = default_template.to_s.strip
        default_name = catalog.first['name'] if default_name.empty?

        @output.puts 'Select a project template:'
        catalog.each_with_index do |entry, idx|
          marker = entry['name'] == default_name ? ' (default)' : ''
          @output.puts "  #{idx + 1}) #{entry['name'].ljust(11)} - #{entry['description']}#{marker}"
        end

        loop do
          raw = read_answer("Template [#{default_name}]: ")
          return default_name if raw.empty?

          if raw.match?(/\A\d+\z/)
            idx = raw.to_i - 1
            return catalog[idx]['name'] if idx >= 0 && idx < catalog.size
          else
            found = catalog.find do |entry|
              entry['name'] == raw.downcase || Array(entry['aliases']).include?(raw.downcase)
            end
            return found['name'] if found
          end

          names = catalog.map { |e| e['name'] }.join(', ')
          @output.puts "Invalid selection '#{raw}'. Choose 1-#{catalog.size} or one of: #{names}."
        end
      end

      def ask_text(label, default:)
        raw = read_answer("#{label} [#{default}]: ")
        raw.empty? ? default.to_s : raw
      end

      def ask_choice(label, choices, default:)
        loop do
          raw = read_answer("#{label} (#{choices.join('/')}) [#{default}]: ")
          return default if raw.empty?

          normalized = raw.downcase
          return normalized if choices.include?(normalized)

          @output.puts "Invalid value '#{raw}'. Supported options: #{choices.join(', ')}."
        end
      end

      def read_answer(prompt_text)
        @output.print(prompt_text)
        @output.flush if @output.respond_to?(:flush)
        line = @input.gets
        return '' if line.nil?

        line.strip
      end

      def derive_app_name(dir)
        base = File.basename(File.expand_path(dir.to_s))
        base.empty? || base == '.' ? 'my-veltrunode-app' : base
      end
    end
  end
end
