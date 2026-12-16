# frozen_string_literal: true

module Veltrunode
  module Dev
    # プロジェクト配下の .env / .env.local / .env.<stage> および関数定義の環境変数を
    # 自動読み込み・マージするローダー
    class EnvironmentLoader
      attr_reader :source_dir, :stage, :extra_env_files, :loaded_files

      class << self
        def parse_dotenv(content)
          vars = {}
          content.to_s.each_line do |raw_line|
            line = raw_line.strip
            next if line.empty? || line.start_with?('#')

            line = line.sub(/\Aexport\s+/, '')
            eq_idx = line.index('=')
            next unless eq_idx&.positive?

            key = line[0...eq_idx].strip
            next unless key.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)

            raw_val = line[(eq_idx + 1)..].to_s.strip
            vars[key] = unquote_value(raw_val)
          end
          vars
        end

        private

        def unquote_value(val)
          if val.length >= 2 && val.start_with?('"') && val.end_with?('"')
            val[1..-2]
              .gsub('\n', "\n")
              .gsub('\r', "\r")
              .gsub('\t', "\t")
              .gsub('\"', '"')
              .gsub('\\\\', '\\')
          elsif val.length >= 2 && val.start_with?("'") && val.end_with?("'")
            val[1..-2]
          else
            # クォートされていない値の末尾コメント (スペース + #) を除去
            val.sub(/\s+#.*\z/, '').strip
          end
        end
      end

      def initialize(source_dir:, stage: 'dev', extra_env_files: [])
        @source_dir = File.expand_path(source_dir.to_s)
        @stage = stage.to_s.strip
        @extra_env_files = Array(extra_env_files).compact.map(&:to_s).reject(&:empty?)
        @loaded_files = []
        @dotenv_vars = {}
        reload!
      end

      def reload!
        @loaded_files = []
        @dotenv_vars = {}

        candidate_files.each do |abs_path|
          next unless File.file?(abs_path)

          parsed = self.class.parse_dotenv(File.read(abs_path, encoding: 'UTF-8'))
          @dotenv_vars.merge!(parsed)
          @loaded_files << abs_path
        rescue StandardError
          next
        end

        @dotenv_vars
      end

      def dotenv_vars
        @dotenv_vars.dup
      end

      # 関数固有の environment 設定と .env ファイルをマージしてローカル実行用の環境変数を返す
      # .env ファイルの値はローカル開発向けの上書き（特に DynamicReference のローカル置換）として機能する
      def environment_for(function)
        env = {}

        if function.respond_to?(:environment) && function.environment.is_a?(Hash)
          function.environment.each do |k, v|
            next if k.nil?

            key = k.to_s
            env[key] = resolve_function_env_value(key, v)
          end
        end

        # .env 系ファイルの値をローカル環境変数として上書き・追加
        @dotenv_vars.each do |k, v|
          env[k.to_s] = v.to_s
        end

        env
      end

      def candidate_files
        files = [
          File.join(@source_dir, '.env'),
          File.join(@source_dir, '.env.local')
        ]
        unless @stage.empty?
          files << File.join(@source_dir, ".env.#{@stage}")
          files << File.join(@source_dir, ".env.#{@stage}.local")
        end

        @extra_env_files.each do |path|
          files << File.expand_path(path, @source_dir)
        end

        files.uniq
      end

      def relative_loaded_files
        prefix = @source_dir.end_with?(File::SEPARATOR) ? @source_dir : "#{@source_dir}#{File::SEPARATOR}"
        @loaded_files.map { |f| f.start_with?(prefix) ? f.delete_prefix(prefix) : f }
      end

      private

      def resolve_function_env_value(key, val)
        if val.respond_to?(:dynamic_reference?) && val.dynamic_reference?
          return @dotenv_vars[key] if @dotenv_vars.key?(key)
          return ENV.fetch(key, nil) if ENV.key?(key)

          return val.to_cfn_string
        end

        return val.raw_value.to_s if val.respond_to?(:secret?) && val.secret? && val.respond_to?(:raw_value)

        val.nil? ? '' : val.to_s
      end
    end
  end
end
