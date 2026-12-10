# frozen_string_literal: true

module Veltrunode
  module Compiler
    # Pure Ruby による LCS ベースの Unified Diff 生成および ANSI カラーハイライト器
    class UnifiedDiff
      ANSI_RESET = "\e[0m"
      ANSI_BOLD = "\e[1m"
      ANSI_RED = "\e[31m"
      ANSI_GREEN = "\e[32m"
      ANSI_YELLOW = "\e[33m"
      ANSI_CYAN = "\e[36m"
      ANSI_RED_EMPHASIS = "\e[1;31;4m"
      ANSI_GREEN_EMPHASIS = "\e[1;32;4m"

      Hunk = Struct.new(:old_start, :old_count, :new_start, :new_count, :lines, keyword_init: true) do
        def header
          "@@ -#{old_start},#{old_count} +#{new_start},#{new_count} @@"
        end

        def to_h
          {
            'header' => header,
            'old_start' => old_start,
            'old_count' => old_count,
            'new_start' => new_start,
            'new_count' => new_count,
            'lines' => lines.map { |op, text| { 'op' => op.to_s, 'text' => text } }
          }
        end
      end

      Result = Struct.new(:hunks, :added_lines, :removed_lines, :plain_text, :colored_text, keyword_init: true) do
        def changes?
          !hunks.empty?
        end
        alias_method :has_changes?, :changes?
      end

      class << self
        def generate(old_text, new_text, old_label: 'deployed', new_label: 'local', context_lines: 3)
          new(
            old_text,
            new_text,
            old_label: old_label,
            new_label: new_label,
            context_lines: context_lines
          ).generate
        end
      end

      def initialize(old_text, new_text, old_label: 'deployed', new_label: 'local', context_lines: 3)
        @old_lines = split_lines(old_text)
        @new_lines = split_lines(new_text)
        @old_label = old_label.to_s
        @new_label = new_label.to_s
        @context_lines = [context_lines.to_i, 0].max
      end

      def generate
        ops = compute_edit_ops(@old_lines, @new_lines)
        added = ops.count { |op, _| op == :insert }
        removed = ops.count { |op, _| op == :delete }
        hunks = build_hunks(ops)

        if hunks.empty?
          return Result.new(
            hunks: [].freeze,
            added_lines: 0,
            removed_lines: 0,
            plain_text: '',
            colored_text: ''
          )
        end

        Result.new(
          hunks: hunks.freeze,
          added_lines: added,
          removed_lines: removed,
          plain_text: render_plain(hunks).freeze,
          colored_text: render_colored(hunks).freeze
        )
      end

      private

      def split_lines(text)
        return [] if text.nil? || text.empty?

        text.to_s.split("\n", -1).tap do |arr|
          arr.pop if arr.last == ''
        end
      end

      # 共通の接頭辞・接尾辞をトリミングした上で LCS DP テーブルにより編集列を算出
      def compute_edit_ops(old_arr, new_arr)
        prefix_len = 0
        max_prefix = [old_arr.size, new_arr.size].min
        prefix_len += 1 while prefix_len < max_prefix && old_arr[prefix_len] == new_arr[prefix_len]

        suffix_len = 0
        max_suffix = [old_arr.size - prefix_len, new_arr.size - prefix_len].min
        while suffix_len < max_suffix &&
              old_arr[old_arr.size - 1 - suffix_len] == new_arr[new_arr.size - 1 - suffix_len]
          suffix_len += 1
        end

        mid_old = old_arr[prefix_len...(old_arr.size - suffix_len)]
        mid_new = new_arr[prefix_len...(new_arr.size - suffix_len)]

        ops = []
        prefix_len.times { |i| ops << [:equal, old_arr[i]] }
        ops.concat(lcs_diff(mid_old, mid_new))
        suffix_start = old_arr.size - suffix_len
        suffix_len.times { |i| ops << [:equal, old_arr[suffix_start + i]] }
        ops
      end

      def lcs_diff(a_lines, b_lines)
        return b_lines.map { |l| [:insert, l] } if a_lines.empty?
        return a_lines.map { |l| [:delete, l] } if b_lines.empty?

        m = a_lines.size
        n = b_lines.size
        dp = Array.new(m + 1) { Array.new(n + 1, 0) }

        (m - 1).downto(0) do |i|
          a_val = a_lines[i]
          row = dp[i]
          next_row = dp[i + 1]
          (n - 1).downto(0) do |j|
            row[j] = if a_val == b_lines[j]
                       next_row[j + 1] + 1
                     else
                       [next_row[j], row[j + 1]].max
                     end
          end
        end

        ops = []
        i = 0
        j = 0
        while i < m && j < n
          if a_lines[i] == b_lines[j]
            ops << [:equal, a_lines[i]]
            i += 1
            j += 1
          elsif dp[i + 1][j] >= dp[i][j + 1]
            ops << [:delete, a_lines[i]]
            i += 1
          else
            ops << [:insert, b_lines[j]]
            j += 1
          end
        end

        while i < m
          ops << [:delete, a_lines[i]]
          i += 1
        end
        while j < n
          ops << [:insert, b_lines[j]]
          j += 1
        end

        ops
      end

      def build_hunks(ops)
        change_indices = []
        ops.each_with_index { |(op, _), idx| change_indices << idx if op != :equal }
        return [] if change_indices.empty?

        ranges = []
        change_indices.each do |idx|
          h_start = [idx - @context_lines, 0].max
          h_end = [idx + @context_lines, ops.size - 1].min
          if !ranges.empty? && h_start <= ranges.last[1] + 1
            ranges.last[1] = h_end
          else
            ranges << [h_start, h_end]
          end
        end

        ranges.map { |r_start, r_end| slice_hunk(ops, r_start, r_end) }
      end

      def slice_hunk(ops, r_start, r_end)
        old_pos = 1
        new_pos = 1
        ops[0...r_start].each do |entry|
          op = entry[0]
          old_pos += 1 if op != :insert
          new_pos += 1 if op != :delete
        end

        slice = ops[r_start..r_end]
        old_count = slice.count { |op, _| op != :insert }
        new_count = slice.count { |op, _| op != :delete }

        Hunk.new(
          old_start: old_count.zero? ? [old_pos - 1, 0].max : old_pos,
          old_count: old_count,
          new_start: new_count.zero? ? [new_pos - 1, 0].max : new_pos,
          new_count: new_count,
          lines: slice.freeze
        )
      end

      def render_plain(hunks)
        out = [
          "--- #{@old_label}",
          "+++ #{@new_label}"
        ]
        hunks.each do |hunk|
          out << hunk.header
          hunk.lines.each do |op, text|
            prefix = case op
                     when :insert then '+'
                     when :delete then '-'
                     else ' '
                     end
            out << "#{prefix}#{text}"
          end
        end
        "#{out.join("\n")}\n"
      end

      def render_colored(hunks)
        out = [
          "#{ANSI_BOLD}--- #{@old_label}#{ANSI_RESET}",
          "#{ANSI_BOLD}+++ #{@new_label}#{ANSI_RESET}"
        ]
        hunks.each do |hunk|
          out << "#{ANSI_CYAN}#{hunk.header}#{ANSI_RESET}"
          out.concat(render_colored_hunk_lines(hunk.lines))
        end
        "#{out.join("\n")}\n"
      end

      # 連続する削除ブロックと追加ブロックを検出し、変更箇所（文字単位の差分）をインライン強調します
      def render_colored_hunk_lines(lines)
        rendered = []
        idx = 0
        while idx < lines.size
          op, text = lines[idx]
          if op == :equal
            rendered << " #{text}"
            idx += 1
          elsif op == :delete
            del_block = []
            while idx < lines.size && lines[idx][0] == :delete
              del_block << lines[idx][1]
              idx += 1
            end
            ins_block = []
            while idx < lines.size && lines[idx][0] == :insert
              ins_block << lines[idx][1]
              idx += 1
            end
            rendered.concat(format_change_blocks(del_block, ins_block))
          else
            rendered << "#{ANSI_GREEN}+#{text}#{ANSI_RESET}"
            idx += 1
          end
        end
        rendered
      end

      def format_change_blocks(del_block, ins_block)
        return del_block.map { |line| "#{ANSI_RED}-#{line}#{ANSI_RESET}" } if ins_block.empty?

        pair_count = [del_block.size, ins_block.size].min
        out = []

        del_block.each_with_index do |line, i|
          out << if i < pair_count
                   highlight_inline_diff('-', line, ins_block[i], ANSI_RED, ANSI_RED_EMPHASIS)
                 else
                   "#{ANSI_RED}-#{line}#{ANSI_RESET}"
                 end
        end

        ins_block.each_with_index do |line, i|
          out << if i < pair_count
                   highlight_inline_diff('+', line, del_block[i], ANSI_GREEN, ANSI_GREEN_EMPHASIS)
                 else
                   "#{ANSI_GREEN}+#{line}#{ANSI_RESET}"
                 end
        end

        out
      end

      def highlight_inline_diff(prefix, primary, counterpart, base_color, emphasis_color)
        p_chars = primary.chars
        c_chars = counterpart.chars

        common_prefix = 0
        max_pre = [p_chars.size, c_chars.size].min
        common_prefix += 1 while common_prefix < max_pre && p_chars[common_prefix] == c_chars[common_prefix]

        common_suffix = 0
        max_suf = [p_chars.size - common_prefix, c_chars.size - common_prefix].min
        while common_suffix < max_suf &&
              p_chars[p_chars.size - 1 - common_suffix] == c_chars[c_chars.size - 1 - common_suffix]
          common_suffix += 1
        end

        changed_end = p_chars.size - common_suffix
        return "#{base_color}#{prefix}#{primary}#{ANSI_RESET}" if common_prefix >= changed_end

        pre_str = p_chars[0...common_prefix].join
        mid_str = p_chars[common_prefix...changed_end].join
        suf_str = p_chars[changed_end..].join

        "#{base_color}#{prefix}#{pre_str}#{emphasis_color}#{mid_str}#{ANSI_RESET}#{base_color}#{suf_str}#{ANSI_RESET}"
      end
    end
  end
end
