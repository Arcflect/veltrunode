# frozen_string_literal: true

require 'json'

module Veltrunode
  module Scaffold
    # 全ユースケース別テンプレートで共通する設定ファイル・テスト基盤・CI 定義を提供する基底クラス。
    class BaseTemplate
      DEFAULT_REGION = 'ap-northeast-1'
      DEFAULT_ARCHITECTURE = :arm64
      DEFAULT_RUBY_VERSION = '3.3'

      attr_reader :app_name, :region, :architecture, :ruby_version

      def initialize(app_name:, region: DEFAULT_REGION, architecture: DEFAULT_ARCHITECTURE,
                     ruby_version: DEFAULT_RUBY_VERSION)
        @app_name = app_name.to_s
        @region = region.to_s
        @architecture = architecture.to_sym
        @ruby_version = ruby_version.to_s
      end

      def template_name
        raise NotImplementedError
      end

      def description
        raise NotImplementedError
      end

      def files
        common_files.merge(template_files)
      end

      def next_steps(relative_dir)
        dir_cmd = relative_dir == '.' ? nil : "cd #{relative_dir}"
        steps = []
        steps << dir_cmd if dir_cmd
        steps << 'bundle install'
        steps << 'bundle exec rspec'
        steps << 'veltrunode validate'
        steps.concat(template_next_steps)
        steps
      end

      private

      def template_files
        raise NotImplementedError
      end

      def template_next_steps
        []
      end

      def common_files
        {
          'Gemfile' => gemfile_content,
          '.gitignore' => gitignore_content,
          '.env.example' => env_example_content,
          '.github/workflows/ci.yml' => ci_workflow_content,
          'spec/spec_helper.rb' => spec_helper_content,
          'README.md' => readme_content
        }
      end

      def gemfile_content
        ver = defined?(Veltrunode::VERSION) ? Veltrunode::VERSION : '0.1.0'
        <<~RUBY
          # frozen_string_literal: true

          source 'https://rubygems.org'

          gem 'veltrunode', '~> #{ver}'

          group :development, :test do
            gem 'rspec', '~> 3.12'
            gem 'rubocop', '~> 1.60', require: false
          end
        RUBY
      end

      def gitignore_content
        <<~GITIGNORE
          # Veltrunode build & local emulation artifacts
          build/
          .veltrunode/

          # Local environment overrides
          .env
          .env.local
          .env.*.local

          # Ruby Bundler & Gem artifacts
          /.bundle/
          /vendor/bundle/
          Gemfile.lock

          # Test coverage & temporary files
          /coverage/
          /tmp/
          *.log
          .DS_Store
        GITIGNORE
      end

      def env_example_content
        <<~ENVFILE
          # Copy this file to .env for local development (`veltrunode dev` / `veltrunode console`)
          STAGE=dev
          LOG_LEVEL=info
        ENVFILE
      end

      def spec_helper_content
        <<~RUBY
          # frozen_string_literal: true

          require 'json'
          require 'rspec'

          RSpec.configure do |config|
            config.expect_with :rspec do |expectations|
              expectations.include_chain_clauses_in_custom_matcher_descriptions = true
            end
            config.mock_with :rspec do |mocks|
              mocks.verify_partial_doubles = true
            end
            config.disable_monkey_patching!
            config.warnings = true
            config.order = :random
            Kernel.srand config.seed
          end
        RUBY
      end

      def ci_workflow_content
        <<~YAML
          name: CI

          on:
            push:
              branches: [main]
            pull_request:
              branches: [main]

          jobs:
            test-and-validate:
              runs-on: ubuntu-24.04
              steps:
                - uses: actions/checkout@v4
                - name: Set up Ruby
                  uses: ruby/setup-ruby@v1
                  with:
                    ruby-version: '#{@ruby_version}'
                    bundler-cache: true
                - name: Run RSpec
                  run: bundle exec rspec
                - name: Validate Veltrunodefile
                  run: bundle exec veltrunode validate --format json
        YAML
      end

      def readme_content
        <<~MARKDOWN
          # #{@app_name}

          Generated with `veltrunode scaffold --template=#{template_name}` (#{description}).

          ## Quick Start

          ```bash
          bundle install
          bundle exec rspec
          veltrunode validate
          ```
        MARKDOWN
      end

      def pretty_json(obj)
        "#{JSON.pretty_generate(obj)}\n"
      end
    end
  end
end
