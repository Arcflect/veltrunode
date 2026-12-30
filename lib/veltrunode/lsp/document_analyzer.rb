# frozen_string_literal: true

require_relative 'dsl_catalog'

module Veltrunode
  module LSP
    # 編集中の Veltrunodefile テキストバッファを解析し、LSP の各機能
    # （diagnostics / completion / hover / definition / documentSymbol）に必要な情報を生成する。
    class DocumentAnalyzer
      # LSP DiagnosticSeverity
      SEVERITY_ERROR = 1
      SEVERITY_WARNING = 2
      SEVERITY_INFORMATION = 3

      # LSP SymbolKind
      SYMBOL_KIND_MODULE = 2
      SYMBOL_KIND_NAMESPACE = 3
      SYMBOL_KIND_CLASS = 5
      SYMBOL_KIND_METHOD = 6
      SYMBOL_KIND_PROPERTY = 7
      SYMBOL_KIND_FUNCTION = 12
      SYMBOL_KIND_EVENT = 24

      IDENT_PATTERN = /(?::([a-zA-Z0-9_-]+)|['"]([a-zA-Z0-9_-]+)['"])/

      DEFINITION_RULES = [
        { kind: :application, symbol_kind: SYMBOL_KIND_MODULE,
          pattern: /^\s*Veltrunode\.application\s+#{IDENT_PATTERN}/ },
        { kind: :function, symbol_kind: SYMBOL_KIND_FUNCTION,
          pattern: /^\s*function\s+#{IDENT_PATTERN}/ },
        { kind: :layer, symbol_kind: SYMBOL_KIND_NAMESPACE,
          pattern: /^\s*layer\s+#{IDENT_PATTERN}/ },
        { kind: :efs_mount, symbol_kind: SYMBOL_KIND_PROPERTY,
          pattern: /^\s*(?:efs_mount|efs|managed_access_point|managed_file_system)\s+#{IDENT_PATTERN}/ },
        { kind: :schedule, symbol_kind: SYMBOL_KIND_EVENT,
          pattern: /^\s*schedule\s+#{IDENT_PATTERN}/ },
        { kind: :stack, symbol_kind: SYMBOL_KIND_CLASS,
          pattern: /^\s*stack\s+#{IDENT_PATTERN}/ },
        { kind: :vpc, symbol_kind: SYMBOL_KIND_NAMESPACE,
          pattern: /^\s*(?:vpc|vpc_helper)\s+#{IDENT_PATTERN}/ },
        { kind: :http_api, symbol_kind: SYMBOL_KIND_METHOD,
          pattern: /^\s*http_api(?:\s+#{IDENT_PATTERN})?/ },
        { kind: :rest_api, symbol_kind: SYMBOL_KIND_METHOD,
          pattern: /^\s*rest_api(?:\s+#{IDENT_PATTERN})?/ }
      ].freeze

      SCOPE_OPENERS = {
        'Veltrunode.application' => :application,
        'function' => :function,
        'layer' => :layer,
        'efs_mount' => :efs_mount,
        'efs' => :efs_mount,
        'managed_file_system' => :efs_mount,
        'managed_access_point' => :efs_mount,
        'schedule' => :schedule,
        'http_api' => :http_api,
        'rest_api' => :rest_api,
        'defaults' => :defaults,
        'hooks' => :hooks,
        'blue_green' => :blue_green,
        'stack' => :stack,
        'alarms' => :alarms,
        'permit' => :permit
      }.freeze

      Definition = Struct.new(:kind, :symbol_kind, :name, :line, :start_col, :end_col, :block_end_line,
                              keyword_init: true) do
        def selection_range
          {
            'start' => { 'line' => line, 'character' => start_col },
            'end' => { 'line' => line, 'character' => end_col }
          }
        end

        def full_range(lines)
          end_ln = [block_end_line || line, lines.size - 1].min
          end_ch = (lines[end_ln] || '').length
          {
            'start' => { 'line' => line, 'character' => 0 },
            'end' => { 'line' => end_ln, 'character' => end_ch }
          }
        end
      end

      attr_reader :text, :filename, :source_dir, :lines

      def initialize(text:, filename: 'Veltrunodefile', source_dir: nil)
        @text = text.to_s
        @filename = filename.to_s
        @source_dir = source_dir
        @lines = @text.split("\n", -1)
      end

      # 構文エラーおよび Veltrunode::Validation::Engine によるバリデーション診断を LSP 形式で返す
      def diagnose
        syntax_diag = check_syntax
        return [syntax_diag] if syntax_diag

        begin
          app = Veltrunode.parse(@text, @filename)
        rescue Veltrunode::ValidationError => e
          return convert_validation_error(e)
        rescue StandardError => e
          return [build_exception_diagnostic(e)]
        end

        return [] unless app

        engine_diags = Veltrunode::Validation::Engine.run(app, source_dir: @source_dir)
        engine_diags.map { |diag| convert_veltrunode_diagnostic(diag) }
      end

      # ドキュメント内の全リソース定義（function / layer / efs_mount / schedule / stack / api 等）を抽出
      def definitions
        @definitions ||= scan_definitions
      end

      # 指定行における DSL ブロックスコープを判定する
      def scope_at(line_idx)
        stack = [:root]
        max_idx = [line_idx.to_i, @lines.size - 1].min

        (0..max_idx).each do |idx|
          raw = @lines[idx].to_s
          stripped = strip_comment(raw).strip
          next if stripped.empty?

          if idx < max_idx && stripped.match?(/\Aend\b/)
            stack.pop if stack.size > 1
            next
          end

          next unless idx < max_idx && opens_block?(stripped)

          opened = detect_opened_scope(stripped)
          stack.push(opened) if opened
        end

        stack.last
      end

      # カーソル位置における LSP CompletionItem 配列を返す
      def completion_at(line_idx, character)
        line_str = @lines[line_idx.to_i].to_s
        prefix = line_str[0, character.to_i].to_s

        if (ref_ctx = detect_reference_context(prefix))
          return build_reference_completions(ref_ctx[:kind], ref_ctx[:typed], ref_ctx[:has_colon])
        end

        if (enum_ctx = detect_enum_context(prefix))
          return build_enum_completions(enum_ctx[:kind], enum_ctx[:typed], enum_ctx[:has_colon])
        end

        word_prefix = prefix[/[a-zA-Z0-9_.]*\z/].to_s
        scope = scope_at(line_idx)
        entries = DslCatalog.entries_for_scope(scope)
        entries = entries.select { |e| e.name.downcase.start_with?(word_prefix.downcase) } unless word_prefix.empty?
        entries.map(&:to_completion_item)
      end

      # カーソル位置のシンボル参照または DSL キーワードに対する LSP Hover オブジェクトを返す
      def hover_at(line_idx, character)
        line_str = @lines[line_idx.to_i].to_s
        token = extract_token_at(line_str, character.to_i)
        return nil unless token

        prefix = line_str[0, token[:start]].to_s
        ref_ctx = detect_reference_context(prefix)

        # 1. 参照シンボル（:runtime_gems, :workspace, :worker 等）の定義ホバー
        if token[:is_symbol] || ref_ctx
          target_def = find_definition(token[:name], preferred_kind: ref_ctx&.dig(:kind))
          return build_definition_hover(target_def, token, line_idx) if target_def
        end

        # 2. DSL キーワードのドキュメントホバー
        entry = resolve_catalog_entry(line_str, token)
        return nil unless entry

        {
          'contents' => {
            'kind' => 'markdown',
            'value' => entry.hover_markdown
          },
          'range' => make_range(line_idx, token[:start], token[:end])
        }
      end

      # カーソル位置のシンボル参照から対応する定義箇所への LSP Location を返す
      def definition_at(uri, line_idx, character)
        line_str = @lines[line_idx.to_i].to_s
        token = extract_token_at(line_str, character.to_i)
        return nil unless token

        prefix = line_str[0, token[:start]].to_s
        ref_ctx = detect_reference_context(prefix)
        return nil unless token[:is_symbol] || ref_ctx

        target_def = find_definition(token[:name], preferred_kind: ref_ctx&.dig(:kind))
        return nil unless target_def

        {
          'uri' => uri,
          'range' => target_def.selection_range
        }
      end

      # エディタのアウトライン表示用 LSP DocumentSymbol 配列を返す
      def document_symbols
        definitions.map do |defn|
          {
            'name' => defn.name,
            'detail' => defn.kind.to_s,
            'kind' => defn.symbol_kind,
            'range' => defn.full_range(@lines),
            'selectionRange' => defn.selection_range
          }
        end
      end

      private

      def check_syntax
        RubyVM::InstructionSequence.compile(@text, @filename)
        nil
      rescue SyntaxError => e
        line_num = extract_line_from_message(e.message) || 0
        {
          'range' => line_content_range(line_num),
          'severity' => SEVERITY_ERROR,
          'code' => 'VLT-DSL-SYNTAX',
          'source' => 'veltrunode',
          'message' => clean_syntax_error_message(e.message)
        }
      end

      def convert_validation_error(err)
        bt_line = extract_line_from_backtrace(err.backtrace)
        diags = err.respond_to?(:diagnostics) ? Array(err.diagnostics) : []
        if diags.empty?
          return [
            {
              'range' => line_content_range(bt_line || 0),
              'severity' => SEVERITY_ERROR,
              'code' => 'VLT-DSL-VALIDATION',
              'source' => 'veltrunode',
              'message' => err.message.to_s
            }
          ]
        end

        diags.map { |d| convert_veltrunode_diagnostic(d, fallback_line: bt_line) }
      end

      def build_exception_diagnostic(err)
        line_num = extract_line_from_backtrace(err.backtrace) || 0
        {
          'range' => line_content_range(line_num),
          'severity' => SEVERITY_ERROR,
          'code' => 'VLT-DSL-RUNTIME',
          'source' => 'veltrunode',
          'message' => "#{err.class}: #{err.message}"
        }
      end

      def convert_veltrunode_diagnostic(diag, fallback_line: nil)
        range = locate_diagnostic_range(diag, fallback_line: fallback_line)
        msg = diag.summary.to_s
        if diag.suggested_action && !diag.suggested_action.to_s.strip.empty?
          msg = "#{msg}\nSuggested action: #{diag.suggested_action}"
        end

        {
          'range' => range,
          'severity' => map_severity(diag.severity),
          'code' => diag.code.to_s,
          'source' => 'veltrunode',
          'message' => msg
        }
      end

      def map_severity(sev)
        case sev.to_sym
        when :error then SEVERITY_ERROR
        when :warning then SEVERITY_WARNING
        else SEVERITY_INFORMATION
        end
      end

      def locate_diagnostic_range(diag, fallback_line: nil)
        return line_content_range(fallback_line) if fallback_line

        evidence = diag.respond_to?(:evidence) && diag.evidence.is_a?(Hash) ? diag.evidence : {}
        candidates = extract_search_tokens(evidence, diag.summary.to_s)
        candidates.each do |tok|
          match_range = find_token_in_lines(tok)
          return match_range if match_range
        end

        line_content_range(0)
      end

      def extract_search_tokens(evidence, summary)
        tokens = []
        %w[
          method_name referenced_layer referenced_mount referenced_function
          reference target layer mount function schedule stack name
        ].each do |key|
          val = evidence[key].to_s.strip
          tokens << val unless val.empty?
        end
        summary.scan(/'([a-zA-Z0-9_:-]+)'/).reverse_each { |m| tokens << m[0] }
        tokens.uniq
      end

      def find_token_in_lines(token)
        escaped = Regexp.escape(token)
        @lines.each_with_index do |line_str, idx|
          match = line_str.match(/(?:\b|:|['"])#{escaped}(?:\b|['"])/)
          next unless match

          col = line_str.index(token, match.begin(0)) || match.begin(0)
          return make_range(idx, col, col + token.length)
        end
        nil
      end

      def scan_definitions
        defs = []
        @lines.each_with_index do |line_str, idx|
          stripped = line_str.lstrip
          next if stripped.start_with?('#')

          DEFINITION_RULES.each do |rule|
            match = line_str.match(rule[:pattern])
            next unless match

            name = (match[1] || match[2] || 'default').to_s.strip
            name_start = if match[1]
                           match.begin(1)
                         elsif match[2]
                           match.begin(2)
                         else
                           match.begin(0) + (line_str.length - stripped.length)
                         end
            name_end = name_start + name.length
            end_line = find_block_end_line(idx)

            defs << Definition.new(
              kind: rule[:kind],
              symbol_kind: rule[:symbol_kind],
              name: name,
              line: idx,
              start_col: name_start,
              end_col: name_end,
              block_end_line: end_line
            )
            break
          end
        end
        defs
      end

      def find_block_end_line(start_idx)
        return start_idx unless opens_block?(strip_comment(@lines[start_idx].to_s).strip)

        depth = 0
        (start_idx...@lines.size).each do |idx|
          code = strip_comment(@lines[idx].to_s).strip
          next if code.empty?

          depth += 1 if opens_block?(code)
          depth -= 1 if code.match?(/\Aend\b/)
          return idx if depth <= 0
        end
        @lines.size - 1
      end

      def opens_block?(stripped)
        stripped.match?(/\bdo(?:\s*\|[^|]*\|)?\s*\z/)
      end

      def detect_opened_scope(stripped)
        return :application if stripped.start_with?('Veltrunode.application')

        head = stripped[/\A([a-zA-Z_][a-zA-Z0-9_]*)/, 1]
        SCOPE_OPENERS[head]
      end

      def detect_reference_context(prefix)
        patterns = [
          [:layer, /\b(?:attach_layer|layers)\s*(?:\[\s*)?(:)?([a-zA-Z0-9_-]*)\z/],
          [:efs_mount, /\b(?:mount|mounts)\s*(?:\[\s*)?(:)?([a-zA-Z0-9_-]*)\z/],
          [:function, /\b(?:target|invoke)\s+(:)?([a-zA-Z0-9_-]*)\z/],
          [:function, /\b(?:to|function):\s*(:)?([a-zA-Z0-9_-]*)\z/],
          [:stack, /\b(?:depends_on:|import_value\s*\(?|from_stack\s*\(?)\s*(?:\[\s*)?(:)?([a-zA-Z0-9_-]*)\z/]
        ]
        patterns.each do |kind, regex|
          match = prefix.match(regex)
          next unless match

          return { kind: kind, has_colon: !match[1].nil?, typed: match[2].to_s }
        end
        nil
      end

      def detect_enum_context(prefix)
        patterns = [
          [:architecture, /\barchitecture(?:\s+|:\s*)(:)?([a-zA-Z0-9_]*)\z/],
          [:stage, /\bstage(?:\s+|:\s*)(:)?([a-zA-Z0-9_-]*)\z/],
          [:runtime, /\bruntime\s+(['"]?)([a-zA-Z0-9._-]*)\z/],
          [:throughput_mode, /\bthroughput_mode(?:\s+|:\s*)(:)?([a-zA-Z0-9_]*)\z/],
          [:transition_to_ia, /\btransition_to_ia:\s*(['"]?)([A-Z0-9_]*)\z/],
          [:starting_position, /\bstarting_position(?:\s+|:\s*)(:)?([a-zA-Z0-9_]*)\z/],
          [:deployment_type, /\bdeployment_preference\b.*\btype:\s*(['"]?)([a-zA-Z0-9]*)\z/]
        ]
        patterns.each do |kind, regex|
          match = prefix.match(regex)
          next unless match

          return { kind: kind, has_colon: match[1] == ':', typed: match[2].to_s }
        end
        nil
      end

      def build_reference_completions(kind, typed, has_colon)
        matching = definitions.select { |d| d.kind == kind }
        matching = matching.select { |d| d.name.downcase.start_with?(typed.downcase) } unless typed.empty?
        matching.map do |defn|
          {
            'label' => ":#{defn.name}",
            'kind' => DslCatalog::KIND_REFERENCE,
            'detail' => "#{defn.kind} defined at line #{defn.line + 1}",
            'insertText' => has_colon ? defn.name : ":#{defn.name}",
            'documentation' => {
              'kind' => 'markdown',
              'value' => "Reference to `#{defn.kind} :#{defn.name}` (line #{defn.line + 1})."
            }
          }
        end
      end

      def build_enum_completions(kind, typed, has_colon)
        values = DslCatalog.enum_values_for(kind)
        values = values.select { |v| v[:label].delete(":'\"").downcase.start_with?(typed.downcase) } unless typed.empty?
        values.map do |v|
          insert = has_colon && v[:label].start_with?(':') ? v[:label].delete_prefix(':') : v[:label]
          {
            'label' => v[:label],
            'kind' => DslCatalog::KIND_VALUE,
            'detail' => v[:detail],
            'insertText' => insert
          }
        end
      end

      def extract_token_at(line_str, character)
        return nil if line_str.empty?

        pos = character.clamp(0, line_str.length - 1)
        pos -= 1 if pos.positive? && !word_char?(line_str[pos]) && word_char?(line_str[pos - 1])
        return nil unless word_char?(line_str[pos])

        start_pos = pos
        start_pos -= 1 while start_pos.positive? && word_char?(line_str[start_pos - 1])
        end_pos = pos + 1
        end_pos += 1 while end_pos < line_str.length && word_char?(line_str[end_pos])

        is_symbol = start_pos.positive? && line_str[start_pos - 1] == ':'
        token_start = is_symbol ? start_pos - 1 : start_pos
        {
          name: line_str[start_pos...end_pos],
          start: token_start,
          end: end_pos,
          is_symbol: is_symbol
        }
      end

      def word_char?(ch)
        !ch.nil? && ch.match?(/[a-zA-Z0-9_-]/)
      end

      def find_definition(name, preferred_kind: nil)
        if preferred_kind
          exact = definitions.find { |d| d.kind == preferred_kind && d.name == name }
          return exact if exact
        end
        definitions.find { |d| d.kind != :application && d.name == name }
      end

      def build_definition_hover(defn, token, line_idx)
        end_ln = [defn.block_end_line, defn.line + 11, @lines.size - 1].min
        snippet = @lines[defn.line..end_ln].join("\n")
        markdown = "**#{defn.kind}** `:#{defn.name}` _(defined at line #{defn.line + 1})_\n\n```ruby\n#{snippet}\n```"
        {
          'contents' => {
            'kind' => 'markdown',
            'value' => markdown
          },
          'range' => make_range(line_idx, token[:start], token[:end])
        }
      end

      def resolve_catalog_entry(line_str, token)
        if token[:name] == 'application' && line_str.include?('Veltrunode.application')
          return DslCatalog.find('Veltrunode.application')
        end

        DslCatalog.find(token[:name])
      end

      def extract_line_from_message(msg)
        match = msg.to_s.match(/:(\d+):/)
        return nil unless match

        [match[1].to_i - 1, 0].max
      end

      def extract_line_from_backtrace(backtrace)
        return nil unless backtrace.is_a?(Array)

        base = File.basename(@filename)
        entry = backtrace.find { |frame| frame.include?(@filename) || frame.include?(base) }
        return nil unless entry

        extract_line_from_message(entry)
      end

      def clean_syntax_error_message(msg)
        msg.to_s.sub(/\A#{Regexp.escape(@filename)}:\d+:\s*/, '').strip
      end

      def line_content_range(line_idx)
        idx = line_idx.to_i.clamp(0, [@lines.size - 1, 0].max)
        line_str = @lines[idx].to_s
        first_non_ws = line_str.index(/\S/) || 0
        end_col = line_str.rstrip.length
        end_col = first_non_ws + 1 if end_col <= first_non_ws && !line_str.empty?
        make_range(idx, first_non_ws, end_col)
      end

      def make_range(line_idx, start_col, end_col)
        {
          'start' => { 'line' => line_idx, 'character' => start_col },
          'end' => { 'line' => line_idx, 'character' => end_col }
        }
      end

      def strip_comment(line_str)
        in_single = false
        in_double = false
        line_str.each_char.with_index do |ch, idx|
          if ch == "'" && !in_double
            in_single = !in_single
          elsif ch == '"' && !in_single
            in_double = !in_double
          elsif ch == '#' && !in_single && !in_double
            return line_str[0...idx]
          end
        end
        line_str
      end
    end
  end
end
