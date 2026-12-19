# frozen_string_literal: true

module Veltrunode
  module AWS
    # Power Tuning で推奨された最適メモリ値を Veltrunodefile の対象 function 定義へ
    # 安全にワンクリック適用（書き換え・構文検証・差分生成）するアップデータ。
    class VeltrunodefileMemoryUpdater
      BLOCK_CLOSER_PATTERN = /\A\s*end\b/

      Result = Struct.new(
        :file_path,
        :function_name,
        :previous_memory_mb,
        :new_memory_mb,
        :applied,
        :changed,
        :dry_run,
        :diff_lines,
        :updated_content,
        keyword_init: true
      ) do
        def applied?
          applied
        end

        def changed?
          changed
        end

        def to_h
          {
            'file_path' => file_path,
            'function_name' => function_name,
            'previous_memory_mb' => previous_memory_mb,
            'new_memory_mb' => new_memory_mb,
            'applied' => applied,
            'changed' => changed,
            'dry_run' => dry_run,
            'diff' => diff_lines
          }
        end
      end

      class << self
        def apply(file_path:, function_name:, new_memory_mb:, dry_run: false)
          new(
            file_path: file_path,
            function_name: function_name,
            new_memory_mb: new_memory_mb,
            dry_run: dry_run
          ).apply
        end
      end

      def initialize(file_path:, function_name:, new_memory_mb:, dry_run: false)
        @file_path = File.expand_path(file_path.to_s)
        @function_name = function_name.to_s.strip
        @new_memory_mb = Integer(new_memory_mb)
        @dry_run = dry_run ? true : false
      end

      def apply
        raise Veltrunode::Error, "Veltrunodefile not found: #{@file_path}" unless File.file?(@file_path)

        original = File.read(@file_path)
        updated, prev_memory = rewrite_content(original)
        changed = updated != original
        diff_lines = build_diff_lines(original, updated)

        validate_updated_dsl!(updated)

        written = false
        if changed && !@dry_run
          File.write(@file_path, updated)
          written = true
        end

        Result.new(
          file_path: @file_path,
          function_name: @function_name,
          previous_memory_mb: prev_memory,
          new_memory_mb: @new_memory_mb,
          applied: written,
          changed: changed,
          dry_run: @dry_run,
          diff_lines: diff_lines,
          updated_content: updated
        )
      end

      private

      def rewrite_content(content)
        lines = content.lines
        start_idx = find_function_definition_line(lines)
        unless start_idx
          raise Veltrunode::Error,
                "Could not locate `function :#{@function_name}` definition in #{@file_path}."
        end

        def_line = lines[start_idx]

        # 1. 定義行にインラインキーワード memory: / memory_size: がある場合は置換
        if (match = def_line.match(/\b(memory(?:_size)?)\s*:\s*(\d+)/))
          prev = match[2].to_i
          lines[start_idx] = def_line.sub(/\b(memory(?:_size)?)\s*:\s*\d+/, "\\1: #{@new_memory_mb}")
          return [lines.join, prev]
        end

        # 2. do ... end ブロックがある場合はブロック直下の memory 行を更新または挿入
        if opens_do_block?(def_line)
          end_idx = find_matching_block_end(lines, start_idx)
          unless end_idx
            raise Veltrunode::Error,
                  "Could not find closing `end` for `function :#{@function_name}` block in #{@file_path}."
          end

          return rewrite_block(lines, start_idx, end_idx)
        end

        # 3. 1行定義（ブロックなし・memory: なし）の場合は末尾に `, memory: <val>` を追記
        lines[start_idx] = append_inline_memory(def_line)
        [lines.join, nil]
      end

      def find_function_definition_line(lines)
        escaped = Regexp.escape(@function_name)
        pattern = /\A\s*function(?:\s+|\(\s*)(?::#{escaped}|'#{escaped}'|"#{escaped}")(?:\b|['"\s,)])/
        lines.index { |line| !line.lstrip.start_with?('#') && pattern.match?(line) }
      end

      def opens_do_block?(line)
        stripped = strip_inline_comment(line)
        /\bdo(?:\s*\|[^|]*\|)?\s*\z/.match?(stripped)
      end

      def find_matching_block_end(lines, start_idx)
        depth = 1
        ((start_idx + 1)...lines.size).each do |idx|
          stripped = strip_inline_comment(lines[idx])
          next if stripped.strip.empty?

          depth -= 1 if BLOCK_CLOSER_PATTERN.match?(stripped)
          return idx if depth.zero?

          depth += 1 if /\bdo(?:\s*\|[^|]*\|)?\s*\z/.match?(stripped)
        end
        nil
      end

      def rewrite_block(lines, start_idx, end_idx)
        depth = 1
        ((start_idx + 1)...end_idx).each do |idx|
          line = lines[idx]
          stripped = strip_inline_comment(line)

          if depth == 1 && (match = line.match(/\A(\s*)(memory(?:_size)?)(?:\s+|\(\s*)(\d+)(\s*\))?/))
            prev = match[3].to_i
            lines[idx] = line.sub(
              /\A(\s*memory(?:_size)?(?:\s+|\(\s*))\d+/,
              "\\1#{@new_memory_mb}"
            )
            return [lines.join, prev]
          end

          depth += 1 if /\bdo(?:\s*\|[^|]*\|)?\s*\z/.match?(stripped)
          depth -= 1 if BLOCK_CLOSER_PATTERN.match?(stripped)
        end

        indent = detect_block_indent(lines, start_idx, end_idx)
        newline = lines[start_idx].end_with?("\r\n") ? "\r\n" : "\n"
        insert_idx = find_insert_position(lines, start_idx, end_idx)
        lines.insert(insert_idx, "#{indent}memory #{@new_memory_mb}#{newline}")
        [lines.join, nil]
      end

      def detect_block_indent(lines, start_idx, end_idx)
        ((start_idx + 1)...end_idx).each do |idx|
          next if lines[idx].strip.empty? || lines[idx].lstrip.start_with?('#')

          return lines[idx][/\A\s*/]
        end
        base = lines[start_idx][/\A\s*/]
        "#{base}  "
      end

      def find_insert_position(lines, start_idx, end_idx)
        ((start_idx + 1)...end_idx).each do |idx|
          return idx + 1 if lines[idx].match?(/\A\s*(?:runtime|handler)\b/)
        end
        end_idx
      end

      def append_inline_memory(line)
        newline = line[/\r?\n\z/] || "\n"
        body = line.sub(/\r?\n\z/, '')
        indent = body[/\A\s*/]
        code, comment = split_inline_comment(body)
        header = comment ? "#{code.rstrip} do #{comment}" : "#{code.rstrip} do"
        "#{header}#{newline}#{indent}  memory #{@new_memory_mb}#{newline}#{indent}end#{newline}"
      end

      def strip_inline_comment(line)
        split_inline_comment(line.sub(/\r?\n\z/, '')).first
      end

      def split_inline_comment(text)
        in_single = false
        in_double = false
        text.chars.each_with_index do |ch, idx|
          if ch == "'" && !in_double
            in_single = !in_single
          elsif ch == '"' && !in_single
            in_double = !in_double
          elsif ch == '#' && !in_single && !in_double
            return [text[0...idx], text[idx..]]
          end
        end
        [text, nil]
      end

      def validate_updated_dsl!(updated_content)
        return unless defined?(Veltrunode) && Veltrunode.respond_to?(:parse)

        app = Veltrunode.parse(updated_content, @file_path)
        fn = app.functions[@function_name] || app.functions[@function_name.to_sym]
        return if fn && fn.memory.to_i == @new_memory_mb

        raise Veltrunode::Error,
              "Updated Veltrunodefile did not reflect memory #{@new_memory_mb}MB for function '#{@function_name}'."
      rescue Veltrunode::Error
        raise
      rescue StandardError => e
        raise Veltrunode::Error,
              "Refusing to write invalid Veltrunodefile after memory update: #{e.message}"
      end

      def build_diff_lines(original, updated)
        return [] if original == updated

        orig_lines = original.lines.map(&:chomp)
        new_lines = updated.lines.map(&:chomp)
        diff = []
        max_len = [orig_lines.size, new_lines.size].max

        # 変更された行を簡潔なコンテキスト付きで抽出
        orig_idx = 0
        new_idx = 0
        while orig_idx < orig_lines.size || new_idx < new_lines.size
          o = orig_lines[orig_idx]
          n = new_lines[new_idx]
          if o == n
            orig_idx += 1
            new_idx += 1
          elsif new_lines.size > orig_lines.size && n && orig_lines[orig_idx] == new_lines[new_idx + 1]
            diff << "+#{new_idx + 1}: #{n}"
            new_idx += 1
          elsif orig_lines.size > new_lines.size && o && orig_lines[orig_idx + 1] == new_lines[new_idx]
            diff << "-#{orig_idx + 1}: #{o}"
            orig_idx += 1
          else
            diff << "-#{orig_idx + 1}: #{o}" if o
            diff << "+#{new_idx + 1}: #{n}" if n
            orig_idx += 1
            new_idx += 1
          end
          break if diff.size > max_len * 2
        end
        diff
      end
    end
  end
end
