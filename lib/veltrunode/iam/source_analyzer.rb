# frozen_string_literal: true

require 'ripper'
require_relative 'sdk_action_catalog'

module Veltrunode
  module IAM
    # ソースコードから静的検出された AWS SDK メソッド呼び出しを表す値オブジェクト
    class DetectedCall
      attr_reader :service,
                  :sdk_method,
                  :iam_actions,
                  :file,
                  :line,
                  :language,
                  :resource_hint

      def initialize(
        service:,
        sdk_method:,
        iam_actions:,
        file: nil,
        line: nil,
        language: nil,
        resource_hint: nil
      )
        @service = service.to_s.freeze
        @sdk_method = sdk_method.to_s.freeze
        @iam_actions = Array(iam_actions).map(&:to_s).uniq.sort.freeze
        @file = file&.to_s&.freeze
        @line = line&.to_i
        @language = language&.to_sym
        @resource_hint = freeze_hint(resource_hint)
        freeze
      end

      def to_h
        data = {
          'service' => @service,
          'sdk_method' => @sdk_method,
          'iam_actions' => @iam_actions,
          'file' => @file,
          'line' => @line,
          'language' => @language&.to_s
        }.compact
        data['resource_hint'] = @resource_hint if @resource_hint && !@resource_hint.empty?
        data
      end

      private

      def freeze_hint(hint)
        return nil unless hint.is_a?(Hash) && !hint.empty?

        hint.each_with_object({}) { |(k, v), memo| memo[k.to_s.freeze] = v.to_s.freeze }.freeze
      end
    end

    # Lambda 関数ソースコード（Ruby / Python / JavaScript / TypeScript）を静的解析し、
    # 呼び出されている AWS SDK メソッドと必要な IAM Action を抽出するエンジン
    class SourceAnalyzer
      RUBY_EXTENSIONS = %w[.rb].freeze
      PYTHON_EXTENSIONS = %w[.py].freeze
      JS_EXTENSIONS = %w[.js .mjs .cjs .ts .mts .cts].freeze

      MAX_FILE_BYTES = 2 * 1024 * 1024 # 2MB
      MAX_FOLLOWED_FILES = 100

      AnalysisResult = Struct.new(:language, :analyzed_files, :detected_calls, keyword_init: true) do
        def inferred_actions
          detected_calls.flat_map(&:iam_actions).uniq.sort
        end

        def to_h
          {
            'language' => language&.to_s,
            'analyzed_files' => analyzed_files,
            'inferred_actions' => inferred_actions,
            'detected_calls' => detected_calls.map(&:to_h)
          }
        end
      end

      class << self
        def analyze_function(function, source_dir:)
          new(source_dir: source_dir).analyze_function(function)
        end

        def analyze_file(file_path, source_dir: nil, language: nil)
          dir = source_dir || File.dirname(File.expand_path(file_path.to_s))
          new(source_dir: dir).analyze_files([file_path], language: language)
        end

        def analyze_source(code, language:, file: '<inline>')
          new(source_dir: Dir.pwd).analyze_source(code, language: language, file: file)
        end

        def detect_language(runtime: nil, file_path: nil)
          rt = runtime.to_s.downcase
          return :ruby if rt.start_with?('ruby')
          return :python if rt.start_with?('python')
          return :javascript if rt.start_with?('node')

          ext = File.extname(file_path.to_s).downcase
          return :ruby if RUBY_EXTENSIONS.include?(ext)
          return :python if PYTHON_EXTENSIONS.include?(ext)
          return :javascript if JS_EXTENSIONS.include?(ext)

          nil
        end
      end

      def initialize(source_dir:)
        @source_dir = File.expand_path(source_dir.to_s)
      end

      def analyze_function(function)
        entry_files = resolve_function_entry_files(function)
        lang = self.class.detect_language(
          runtime: function.respond_to?(:runtime) ? function.runtime : nil,
          file_path: entry_files.first
        )

        return AnalysisResult.new(language: lang, analyzed_files: [], detected_calls: []) if entry_files.empty?

        analyze_files(entry_files, language: lang)
      end

      def analyze_files(entry_paths, language: nil)
        visited = {}
        queue = Array(entry_paths).map { |p| File.expand_path(p.to_s, @source_dir) }
        analyzed_rel_paths = []
        calls = []
        detected_lang = language

        until queue.empty? || visited.size >= MAX_FOLLOWED_FILES
          abs_path = queue.shift
          next if visited[abs_path]
          next unless File.file?(abs_path)
          next unless within_source_dir?(abs_path)
          next if File.size(abs_path) > MAX_FILE_BYTES

          visited[abs_path] = true
          file_lang = self.class.detect_language(file_path: abs_path) || language
          next unless file_lang

          detected_lang ||= file_lang
          rel_path = relative_path(abs_path)
          analyzed_rel_paths << rel_path

          code = read_source_file(abs_path)
          next unless code

          calls.concat(analyze_source(code, language: file_lang, file: rel_path))

          follow_local_imports(code, abs_path, file_lang).each do |dep|
            queue << dep unless visited[dep]
          end
        end

        AnalysisResult.new(
          language: detected_lang,
          analyzed_files: analyzed_rel_paths.uniq.sort.freeze,
          detected_calls: deduplicate_calls(calls).freeze
        )
      end

      def analyze_source(code, language:, file: '<inline>')
        return [] if code.nil? || code.empty?

        case language.to_sym
        when :ruby
          analyze_ruby_source(code, file)
        when :python
          analyze_python_source(code, file)
        when :javascript, :typescript, :js, :ts
          analyze_javascript_source(code, file)
        else
          []
        end
      end

      private

      # ------------------------------------------------------------------
      # Ruby 静的解析
      # ------------------------------------------------------------------
      def analyze_ruby_source(code, file)
        cleaned = strip_ruby_comments(code)
        calls = []
        imported_services = extract_ruby_imported_services(cleaned)
        bindings = extract_ruby_bindings(cleaned)

        # 1. インライン直接呼び出し: Aws::S3::Client.new(...).get_object(...)
        cleaned.scan(/Aws::([A-Za-z0-9]+)::(Client|Resource)\.new(?:\s*\([^)]*\))?\s*\.\s*([a-z_][a-z0-9_?!]*)/) do
          match = Regexp.last_match
          svc = SdkActionCatalog.normalize_service(match[1])
          kind = match[2] == 'Resource' ? :resource : :client
          method_name = match[3]
          next unless svc

          line = line_number_at(cleaned, match.begin(0))
          args_slice = extract_args_slice(cleaned, match.end(0))

          if svc == 's3' && kind == :resource
            extract_ruby_s3_resource_chain(cleaned, match, line, file, calls)
          else
            actions = SdkActionCatalog.resolve(svc, method_name)
            next if actions.empty?

            calls << build_call(
              service: svc,
              sdk_method: method_name,
              iam_actions: actions,
              file: file,
              line: line,
              language: :ruby,
              resource_hint: extract_resource_hint(svc, args_slice)
            )
          end
        end

        # 2. 束縛変数経由の呼び出し: s3.get_object(...), @ddb.put_item(...), S3_CLIENT.put_object(...)
        bindings.each do |var_name, info|
          svc = info[:service]
          kind = info[:kind]
          var_pat = Regexp.escape(var_name)

          cleaned.scan(/(?<![A-Za-z0-9_@:])#{var_pat}\s*\.\s*([a-z_][a-z0-9_?!]*)/) do
            match = Regexp.last_match
            method_name = match[1]
            line = line_number_at(cleaned, match.begin(0))
            args_slice = extract_args_slice(cleaned, match.end(0))

            if svc == 's3' && kind == :s3_resource && method_name == 'bucket'
              extract_ruby_s3_bucket_chain(cleaned, match, line, file, calls)
              next
            end

            if svc == 's3' && kind == :s3_bucket && method_name == 'object'
              extract_ruby_s3_object_chain(cleaned, match, line, file, calls, bucket_hint: info[:bucket])
              next
            end

            actions = SdkActionCatalog.resolve(svc, method_name, resource_kind: kind)
            next if actions.empty?

            hint = extract_resource_hint(svc, args_slice)
            hint ||= { type: 's3_bucket', value: info[:bucket] } if svc == 's3' && info[:bucket]

            calls << build_call(
              service: svc,
              sdk_method: method_name,
              iam_actions: actions,
              file: file,
              line: line,
              language: :ruby,
              resource_hint: hint
            )
          end
        end

        # 3. 補助推論: require 'aws-sdk-s3' が明示されていて、引数等で受け取った s3 / s3_client.get_object(...)
        infer_ruby_from_imported_service_vars(cleaned, imported_services, bindings, file, calls)

        calls
      end

      def strip_ruby_comments(code)
        tokens = Ripper.lex(code)
        return strip_hash_comments_fallback(code) unless tokens

        # 行単位でコメントのみをスペースに置換し、行番号と文字位置を保持
        lines = code.lines
        out_lines = Array.new(lines.size) { +'' }
        tokens.each do |(lineno, _col), type, text, _state|
          idx = lineno - 1
          next if idx.negative? || idx >= out_lines.size

          fragment = if %i[on_comment on_embdoc_beg on_embdoc on_embdoc_end].include?(type)
                       text.end_with?("\n") ? "\n" : ''
                     else
                       text
                     end
          out_lines[idx] << fragment
        end
        out_lines.join
      rescue StandardError
        strip_hash_comments_fallback(code)
      end

      def extract_ruby_imported_services(code)
        services = []
        code.scan(/require\s*\(?\s*['"](aws-sdk-[a-z0-9_-]+)['"]\s*\)?/) do |m|
          svc = SdkActionCatalog.normalize_service(m[0])
          services << svc if svc
        end
        services.uniq
      end

      def extract_ruby_bindings(code)
        bindings = {}

        # s3 = Aws::S3::Client.new(...) / @s3 ||= Aws::S3::Client.new / S3 = Aws::S3::Resource.new
        code.scan(/((?:@@|@)?[a-zA-Z_][a-zA-Z0-9_]*)\s*(?:\|\|)?=\s*Aws::([A-Za-z0-9]+)::(Client|Resource)\.new/) do |m|
          var_name = m[0]
          svc = SdkActionCatalog.normalize_service(m[1])
          next unless svc

          kind = if svc == 's3' && m[2] == 'Resource'
                   :s3_resource
                 else
                   :client
                 end
          bindings[var_name] = { service: svc, kind: kind }
        end

        extract_ruby_s3_bucket_bindings(code, bindings)
        extract_ruby_s3_object_bindings(code, bindings)

        bindings
      end

      def extract_ruby_s3_bucket_bindings(code, bindings)
        bindings.keys.each do |res_var|
          next unless bindings[res_var][:kind] == :s3_resource

          pat = /((?:@@|@)?[a-zA-Z_][a-zA-Z0-9_]*)\s*(?:\|\|)?=\s*#{Regexp.escape(res_var)}\s*\.\s*bucket\s*\(([^)]*)\)/
          code.scan(pat) do |m|
            bucket_name = extract_single_string_literal(m[1])
            bindings[m[0]] = { service: 's3', kind: :s3_bucket, bucket: bucket_name }
          end
        end
      end

      def extract_ruby_s3_object_bindings(code, bindings)
        bindings.keys.each do |bkt_var|
          next unless bindings[bkt_var][:kind] == :s3_bucket

          pat = /((?:@@|@)?[a-zA-Z_][a-zA-Z0-9_]*)\s*(?:\|\|)?=\s*#{Regexp.escape(bkt_var)}\s*\.\s*object\b/
          code.scan(pat) do |m|
            bindings[m[0]] = { service: 's3', kind: :s3_object, bucket: bindings[bkt_var][:bucket] }
          end
        end
      end

      def extract_ruby_s3_resource_chain(code, match, line, file, calls)
        tail = code[match.end(0), 240] || ''
        return unless match[3] == 'bucket'

        bkt_match = tail.match(/\A\s*\(([^)]*)\)(.*)/m)
        return unless bkt_match

        bucket_name = extract_single_string_literal(bkt_match[1])
        rest = bkt_match[2]
        extract_ruby_s3_bucket_tail(rest, line, file, calls, bucket_name: bucket_name)
      end

      def extract_ruby_s3_bucket_chain(code, match, line, file, calls)
        tail = code[match.end(0), 240] || ''
        bkt_match = tail.match(/\A\s*\(([^)]*)\)(.*)/m)
        return unless bkt_match

        bucket_name = extract_single_string_literal(bkt_match[1])
        extract_ruby_s3_bucket_tail(bkt_match[2], line, file, calls, bucket_name: bucket_name)
      end

      def extract_ruby_s3_bucket_tail(rest, line, file, calls, bucket_name:)
        hint = bucket_name ? { type: 's3_bucket', value: bucket_name } : nil

        if (obj_m = rest.match(/\A\s*\.\s*object\s*\([^)]*\)\s*\.\s*([a-z_][a-z0-9_?!]*)/))
          method_name = obj_m[1]
          actions = SdkActionCatalog.resolve('s3', method_name, resource_kind: :s3_object)
          return if actions.empty?

          calls << build_call(
            service: 's3', sdk_method: "object.#{method_name}", iam_actions: actions,
            file: file, line: line, language: :ruby, resource_hint: hint
          )
        elsif (bkt_m = rest.match(/\A\s*\.\s*([a-z_][a-z0-9_?!]*)/))
          method_name = bkt_m[1]
          actions = SdkActionCatalog.resolve('s3', method_name, resource_kind: :s3_bucket)
          return if actions.empty?

          calls << build_call(
            service: 's3', sdk_method: "bucket.#{method_name}", iam_actions: actions,
            file: file, line: line, language: :ruby, resource_hint: hint
          )
        end
      end

      def extract_ruby_s3_object_chain(code, match, line, file, calls, bucket_hint:)
        tail = code[match.end(0), 160] || ''
        return unless (m = tail.match(/\A\s*\([^)]*\)\s*\.\s*([a-z_][a-z0-9_?!]*)/))

        method_name = m[1]
        actions = SdkActionCatalog.resolve('s3', method_name, resource_kind: :s3_object)
        return if actions.empty?

        hint = bucket_hint ? { type: 's3_bucket', value: bucket_hint } : nil
        calls << build_call(
          service: 's3', sdk_method: "object.#{method_name}", iam_actions: actions,
          file: file, line: line, language: :ruby, resource_hint: hint
        )
      end

      def infer_ruby_from_imported_service_vars(code, imported_services, existing_bindings, file, calls)
        imported_services.each do |svc|
          code.scan(/(?<![A-Za-z0-9_@:])((?:@)?[a-z_][a-z0-9_]*)\s*\.\s*([a-z_][a-z0-9_?!]*)/) do
            match = Regexp.last_match
            var_name = match[1]
            method_name = match[2]
            next if existing_bindings.key?(var_name)
            next unless variable_suggests_service?(var_name, svc)

            actions = SdkActionCatalog.resolve(svc, method_name)
            next if actions.empty?

            line = line_number_at(code, match.begin(0))
            args_slice = extract_args_slice(code, match.end(0))
            calls << build_call(
              service: svc, sdk_method: method_name, iam_actions: actions,
              file: file, line: line, language: :ruby,
              resource_hint: extract_resource_hint(svc, args_slice)
            )
          end
        end
      end

      # ------------------------------------------------------------------
      # Python (boto3) 静的解析
      # ------------------------------------------------------------------
      def analyze_python_source(code, file)
        cleaned = strip_python_comments(code)
        calls = []
        bindings = extract_python_bindings(cleaned)

        # 1. インライン: boto3.client('s3').get_object(...)
        inline_pat = /
          (?:boto3|[a-zA-Z_]\w*)\s*\.\s*client\s*\(\s*['"]([a-z0-9_-]+)['"][^)]*\)
          \s*\.\s*([a-z_][a-z0-9_]*)
        /x
        cleaned.scan(inline_pat) do
          match = Regexp.last_match
          svc = SdkActionCatalog.normalize_service(match[1])
          method_name = match[2]
          next unless svc

          actions = SdkActionCatalog.resolve(svc, method_name)
          next if actions.empty?

          line = line_number_at(cleaned, match.begin(0))
          args_slice = extract_args_slice(cleaned, match.end(0))
          calls << build_call(
            service: svc, sdk_method: method_name, iam_actions: actions,
            file: file, line: line, language: :python,
            resource_hint: extract_resource_hint(svc, args_slice)
          )
        end

        # 2. 束縛変数経由: s3.get_object(...), table.put_item(...), bucket.objects.all()
        bindings.each do |var_name, info|
          svc = info[:service]
          kind = info[:kind]
          var_pat = Regexp.escape(var_name)

          cleaned.scan(/(?<![A-Za-z0-9_])#{var_pat}\s*\.\s*([a-zA-Z_][a-zA-Z0-9_]*)/) do
            match = Regexp.last_match
            method_name = match[1]
            line = line_number_at(cleaned, match.begin(0))
            args_slice = extract_args_slice(cleaned, match.end(0))

            if svc == 's3' && kind == :s3_resource && %w[Bucket Object].include?(method_name)
              extract_python_s3_resource_chain(cleaned, match, line, file, calls)
              next
            end

            actions = SdkActionCatalog.resolve(svc, method_name, resource_kind: kind)
            next if actions.empty?

            hint = extract_resource_hint(svc, args_slice)
            hint ||= { type: 's3_bucket', value: info[:bucket] } if svc == 's3' && info[:bucket]
            hint ||= { type: 'dynamodb_table', value: info[:table] } if svc == 'dynamodb' && info[:table]

            calls << build_call(
              service: svc, sdk_method: method_name, iam_actions: actions,
              file: file, line: line, language: :python, resource_hint: hint
            )
          end
        end

        calls
      end

      def extract_python_bindings(code)
        bindings = {}
        sessions = ['boto3']

        # session = boto3.Session(...)
        code.scan(/([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*boto3\.Session\s*\(/) do |m|
          sessions << m[0]
        end

        session_pat = sessions.uniq.map { |s| Regexp.escape(s) }.join('|')

        # s3 = boto3.client('s3', ...) / s3 = client('s3')
        client_pat = /
          ([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*
          (?:(?:#{session_pat})\s*\.\s*)?(client|resource)\s*\(\s*['"]([a-z0-9_-]+)['"]
        /x
        code.scan(client_pat) do |m|
          var_name = m[0]
          ctor = m[1]
          svc = SdkActionCatalog.normalize_service(m[2])
          next unless svc

          kind = if svc == 's3' && ctor == 'resource'
                   :s3_resource
                 elsif svc == 'dynamodb' && ctor == 'resource'
                   :dynamodb_resource
                 else
                   :client
                 end
          bindings[var_name] = { service: svc, kind: kind }
        end

        # table = dynamodb.Table('orders')
        bindings.keys.each do |res_var|
          case bindings[res_var][:kind]
          when :dynamodb_resource
            pat = /([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*#{Regexp.escape(res_var)}\s*\.\s*Table\s*\(([^)]*)\)/
            code.scan(pat) do |m|
              table_name = extract_single_string_literal(m[1])
              bindings[m[0]] = { service: 'dynamodb', kind: :client, table: table_name }
            end
          when :s3_resource
            bkt_pat = /([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*#{Regexp.escape(res_var)}\s*\.\s*Bucket\s*\(([^)]*)\)/
            code.scan(bkt_pat) do |m|
              bucket_name = extract_single_string_literal(m[1])
              bindings[m[0]] = { service: 's3', kind: :s3_bucket, bucket: bucket_name }
            end
            obj_pat = /([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*#{Regexp.escape(res_var)}\s*\.\s*Object\s*\(([^)]*)\)/
            code.scan(obj_pat) do |m|
              first_arg = m[1].to_s.split(',', 2).first
              bucket_name = extract_single_string_literal(first_arg)
              bindings[m[0]] = { service: 's3', kind: :s3_object, bucket: bucket_name }
            end
          end
        end

        bindings
      end

      def extract_python_s3_resource_chain(code, match, line, file, calls)
        method_name = match[1]
        tail = code[match.end(0), 200] || ''
        arg_m = tail.match(/\A\s*\(([^)]*)\)\s*\.\s*([a-zA-Z_][a-zA-Z0-9_]*)/)
        return unless arg_m

        first_arg = arg_m[1].to_s.split(',', 2).first
        bucket_name = extract_single_string_literal(first_arg)
        chained_method = arg_m[2]
        kind = method_name == 'Object' ? :s3_object : :s3_bucket
        actions = SdkActionCatalog.resolve('s3', chained_method, resource_kind: kind)
        return if actions.empty?

        hint = bucket_name ? { type: 's3_bucket', value: bucket_name } : nil
        calls << build_call(
          service: 's3', sdk_method: "#{method_name}.#{chained_method}", iam_actions: actions,
          file: file, line: line, language: :python, resource_hint: hint
        )
      end

      # ------------------------------------------------------------------
      # JavaScript / TypeScript (AWS SDK v3 & v2) 静的解析
      # ------------------------------------------------------------------
      def analyze_javascript_source(code, file)
        cleaned = strip_js_comments(code)
        calls = []

        # 1. import / require から AWS SDK v3 コマンド・サービス対応表を抽出
        symbol_service_map = extract_js_imported_symbols(cleaned)
        client_bindings = extract_js_client_bindings(cleaned, symbol_service_map)

        # 2. AWS SDK v3: new GetObjectCommand({ Bucket: '...' }) 等
        cleaned.scan(/new\s+(?:[A-Za-z_$][\w$]*\.)?([A-Z][A-Za-z0-9]*Command)\b/) do
          match = Regexp.last_match
          cmd_class = match[1]
          service_hint = symbol_service_map[cmd_class]
          resolved = SdkActionCatalog.resolve_js_command(cmd_class, service_hint: service_hint)
          next unless resolved && !resolved[:actions].empty?

          line = line_number_at(cleaned, match.begin(0))
          args_slice = extract_args_slice(cleaned, match.end(0))
          calls << build_call(
            service: resolved[:service],
            sdk_method: cmd_class,
            iam_actions: resolved[:actions],
            file: file,
            line: line,
            language: :javascript,
            resource_hint: extract_resource_hint(resolved[:service], args_slice)
          )
        end

        # 3. AWS SDK v2 / v3 クライアントメソッド直接呼び出し: s3.getObject(...), ddb.put(...)
        client_bindings.each do |var_name, svc|
          var_pat = Regexp.escape(var_name)
          cleaned.scan(/(?<![A-Za-z0-9_$])#{var_pat}\s*\.\s*([a-z][A-Za-z0-9_]*)\s*\(/) do
            match = Regexp.last_match
            method_name = match[1]
            next if method_name == 'send'

            actions = SdkActionCatalog.resolve(svc, method_name)
            next if actions.empty?

            line = line_number_at(cleaned, match.begin(0))
            args_slice = extract_args_slice(cleaned, match.end(0) - 1)
            calls << build_call(
              service: svc,
              sdk_method: method_name,
              iam_actions: actions,
              file: file,
              line: line,
              language: :javascript,
              resource_hint: extract_resource_hint(svc, args_slice)
            )
          end
        end

        # 4. AWS SDK v2 インライン: new AWS.S3().getObject(...)
        cleaned.scan(/new\s+AWS\.([A-Za-z0-9]+)(?:\.DocumentClient)?\s*\([^)]*\)\s*\.\s*([a-z][A-Za-z0-9_]*)\s*\(/) do
          match = Regexp.last_match
          svc = SdkActionCatalog.normalize_service(match[1])
          method_name = match[2]
          next unless svc

          actions = SdkActionCatalog.resolve(svc, method_name)
          next if actions.empty?

          line = line_number_at(cleaned, match.begin(0))
          args_slice = extract_args_slice(cleaned, match.end(0) - 1)
          calls << build_call(
            service: svc, sdk_method: method_name, iam_actions: actions,
            file: file, line: line, language: :javascript,
            resource_hint: extract_resource_hint(svc, args_slice)
          )
        end

        calls
      end

      def extract_js_imported_symbols(code)
        map = {}

        # ES Modules: import { S3Client, GetObjectCommand } from '@aws-sdk/client-s3'
        code.scan(/import\s*\{([^}]+)\}\s*from\s*['"](@aws-sdk\/[a-z0-9-]+)['"]/m) do |m|
          svc = SdkActionCatalog.normalize_service(m[1])
          next unless svc

          parse_js_destructured_names(m[0]).each { |sym| map[sym] = svc }
        end

        # CommonJS: const { S3Client, GetObjectCommand } = require('@aws-sdk/client-s3')
        code.scan(/(?:const|let|var)\s*\{([^}]+)\}\s*=\s*require\s*\(\s*['"](@aws-sdk\/[a-z0-9-]+)['"]\s*\)/m) do |m|
          svc = SdkActionCatalog.normalize_service(m[1])
          next unless svc

          parse_js_destructured_names(m[0]).each { |sym| map[sym] = svc }
        end

        # AWS SDK v2 サブモジュール: const S3 = require('aws-sdk/clients/s3')
        req_pat = %r{
          (?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*
          require\s*\(\s*['"]aws-sdk/clients/([a-z0-9_-]+)['"]\s*\)
        }x
        code.scan(req_pat) do |m|
          svc = SdkActionCatalog.normalize_service(m[1])
          map[m[0]] = svc if svc
        end

        imp_pat = %r{import\s+([A-Za-z_$][\w$]*)\s+from\s*['"]aws-sdk/clients/([a-z0-9_-]+)['"]}
        code.scan(imp_pat) do |m|
          svc = SdkActionCatalog.normalize_service(m[1])
          map[m[0]] = svc if svc
        end

        map
      end

      def parse_js_destructured_names(raw)
        raw.split(',').filter_map do |part|
          cleaned = part.strip
          next if cleaned.empty?

          # `GetObjectCommand as GetCmd` または `GetObjectCommand: GetCmd` は元名と別名両方を登録
          if cleaned.include?(' as ')
            cleaned.split(/\s+as\s+/, 2).map(&:strip)
          elsif cleaned.include?(':')
            cleaned.split(':', 2).map(&:strip)
          else
            [cleaned]
          end
        end.flatten
      end

      def extract_js_client_bindings(code, symbol_service_map)
        bindings = {}

        # const s3 = new AWS.S3(...) / new AWS.DynamoDB.DocumentClient(...)
        v2_pat = /(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*new\s+AWS\.([A-Za-z0-9]+)(?:\.DocumentClient)?\s*\(/
        code.scan(v2_pat) do |m|
          svc = SdkActionCatalog.normalize_service(m[1])
          bindings[m[0]] = svc if svc
        end

        # const s3 = new S3Client(...) / const doc = DynamoDBDocumentClient.from(...)
        code.scan(/(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:new\s+)?([A-Z][A-Za-z0-9]*)(?:\.from)?\s*\(/) do |m|
          var_name = m[0]
          cls_name = m[1]
          svc = symbol_service_map[cls_name] || SdkActionCatalog::JS_V3_CLIENT_SERVICES[cls_name]
          bindings[var_name] = svc if svc
        end

        bindings
      end

      # ------------------------------------------------------------------
      # コメント除去・ローカルインポート追跡・ユーティリティ
      # ------------------------------------------------------------------
      def strip_hash_comments_fallback(code)
        code.lines.map do |line|
          if line.lstrip.start_with?('#')
            "\n"
          else
            line
          end
        end.join
      end

      def strip_python_comments(code)
        # トリプルクォート docstring 内のコード風サンプルと # 行コメントを除去（行数は維持）
        no_doc = code.gsub(/("""[\s\S]*?"""|'''[\s\S]*?''')/) { |m| "\n" * m.count("\n") }
        no_doc.lines.map do |line|
          if line.lstrip.start_with?('#')
            "\n"
          else
            line.sub(/(?<!['"])#.*$/, '')
          end
        end.join
      end

      def strip_js_comments(code)
        # ブロックコメントを行数保持で除去し、行コメントを除去（URL の https:// は保持）
        no_block = code.gsub(%r{/\*[\s\S]*?\*/}) { |m| "\n" * m.count("\n") }
        no_block.lines.map do |line|
          if line.lstrip.start_with?('//')
            "\n"
          else
            line.sub(%r{(?<![:'"])//.*$}, '')
          end
        end.join
      end

      def follow_local_imports(code, current_abs_path, language)
        dir = File.dirname(current_abs_path)
        deps = []

        case language
        when :ruby
          code.scan(/require_relative\s*\(?\s*['"]([^'"]+)['"]\s*\)?/) do |m|
            rel = m[0]
            candidate = rel.end_with?('.rb') ? File.expand_path(rel, dir) : File.expand_path("#{rel}.rb", dir)
            deps << candidate if File.file?(candidate)
          end
        when :python
          code.scan(/^\s*from\s+(\.[a-zA-Z0-9_.]*)\s+import\b/) do |m|
            rel_mod = m[0].sub(/\A\.+/, '').tr('.', '/')
            next if rel_mod.empty?

            candidate = File.expand_path("#{rel_mod}.py", dir)
            deps << candidate if File.file?(candidate)
          end
        when :javascript
          code.scan(%r{(?:from|require\s*\()\s*['"](\.\.?/[^'"]+)['"]}) do |m|
            rel = m[0]
            candidates = [rel, "#{rel}.ts", "#{rel}.js", "#{rel}.mjs", "#{rel}.cjs", "#{rel}/index.ts",
                          "#{rel}/index.js"]
            found = candidates.map { |c| File.expand_path(c, dir) }.find { |p| File.file?(p) }
            deps << found if found
          end
        end

        deps.uniq
      end

      def resolve_function_entry_files(function)
        candidates = []

        if function.respond_to?(:node_bundle?) && function.node_bundle? && function.respond_to?(:entry)
          entry = function.entry.to_s.strip
          unless entry.empty?
            abs = File.expand_path(entry, @source_dir)
            candidates << abs if File.file?(abs)
          end
        end

        handler = function.respond_to?(:handler) ? function.handler.to_s.strip : ''
        unless handler.empty?
          mod_path = handler.include?('.') ? handler.rpartition('.').first : handler
          unless mod_path.nil? || mod_path.empty?
            %w[.rb .py .ts .mts .js .mjs .cjs].each do |ext|
              abs = File.expand_path("#{mod_path}#{ext}", @source_dir)
              if File.file?(abs)
                candidates << abs
                break
              end
            end
          end
        end

        candidates.uniq
      end

      def extract_args_slice(code, start_offset)
        tail = code[start_offset, 400] || ''
        paren_idx = tail.index('(')
        return tail[0, 120] if paren_idx.nil? || paren_idx > 12

        depth = 0
        end_idx = paren_idx
        tail[paren_idx..].each_char.with_index(paren_idx) do |ch, idx|
          depth += 1 if ch == '('
          depth -= 1 if ch == ')'
          end_idx = idx
          break if depth <= 0
        end
        tail[paren_idx..end_idx]
      end

      def extract_resource_hint(service, args_slice)
        return nil if args_slice.nil? || args_slice.empty?

        case service
        when 's3'
          if (m = args_slice.match(/(?:bucket|Bucket)\s*(?::|=>|=)\s*(['"])([^'"\#{}$]+)\1/))
            { type: 's3_bucket', value: m[2] }
          end
        when 'dynamodb'
          if (m = args_slice.match(/(?:table_name|TableName)\s*(?::|=>|=)\s*(['"])([^'"\#{}$]+)\1/))
            { type: 'dynamodb_table', value: m[2] }
          end
        when 'ssm'
          if (m = args_slice.match(/(?:name|Name|path|Path)\s*(?::|=>|=)\s*(['"])([^'"\#{}$]+)\1/))
            { type: 'ssm_parameter', value: m[2] }
          end
        when 'secretsmanager'
          if (m = args_slice.match(/(?:secret_id|SecretId)\s*(?::|=>|=)\s*(['"])([^'"\#{}$]+)\1/))
            { type: 'secret', value: m[2] }
          end
        when 'sns'
          if (m = args_slice.match(/(?:topic_arn|TopicArn)\s*(?::|=>|=)\s*(['"])(arn:aws:sns:[^'"\#{}$]+)\1/))
            { type: 'arn', value: m[2] }
          end
        when 'sqs'
          if (m = args_slice.match(/(?:queue_url|QueueUrl)\s*(?::|=>|=)\s*(['"])([^'"\#{}$]+)\1/))
            { type: 'sqs_queue_url', value: m[2] }
          end
        end
      end

      def extract_single_string_literal(raw)
        return nil if raw.nil?

        m = raw.to_s.strip.match(/\A(['"])([^'"\#{}$]+)\1\z/)
        m ? m[2] : nil
      end

      def variable_suggests_service?(var_name, service)
        clean = var_name.to_s.delete_prefix('@').downcase
        return true if [service, "#{service}_client", "aws_#{service}"].include?(clean)
        return true if service == 'dynamodb' && %w[ddb ddb_client dynamo dynamo_client].include?(clean)
        return true if service == 'secretsmanager' && %w[secrets secrets_client sm_client].include?(clean)

        false
      end

      def build_call(service:, sdk_method:, iam_actions:, file:, line:, language:, resource_hint: nil)
        DetectedCall.new(
          service: service,
          sdk_method: sdk_method,
          iam_actions: iam_actions,
          file: file,
          line: line,
          language: language,
          resource_hint: resource_hint
        )
      end

      def deduplicate_calls(calls)
        calls.uniq { |c| [c.service, c.sdk_method, c.iam_actions, c.file, c.line, c.resource_hint] }
             .sort_by { |c| [c.file.to_s, c.line.to_i, c.service, c.sdk_method] }
      end

      def line_number_at(code, offset)
        code[0, offset].count("\n") + 1
      end

      def within_source_dir?(abs_path)
        real_base = File.exist?(@source_dir) ? File.realpath(@source_dir) : @source_dir
        real_path = File.exist?(abs_path) ? File.realpath(abs_path) : abs_path
        prefix = real_base.end_with?(File::SEPARATOR) ? real_base : "#{real_base}#{File::SEPARATOR}"
        real_path == real_base || real_path.start_with?(prefix)
      end

      def relative_path(abs_path)
        prefix = @source_dir.end_with?(File::SEPARATOR) ? @source_dir : "#{@source_dir}#{File::SEPARATOR}"
        abs_path.start_with?(prefix) ? abs_path.delete_prefix(prefix) : File.basename(abs_path)
      end

      def read_source_file(abs_path)
        File.read(abs_path, encoding: 'UTF-8')
      rescue StandardError
        nil
      end
    end
  end
end
