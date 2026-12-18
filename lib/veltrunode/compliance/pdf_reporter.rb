# frozen_string_literal: true

require 'fileutils'
require_relative '../version'

module Veltrunode
  module Compliance
    # 外部ライブラリ依存なしで標準 PDF 1.4 準拠のコンプライアンス監査レポート（A4・マルチページ対応）
    # を生成する純粋 Ruby PDF レポーター。
    class PdfReporter
      PAGE_WIDTH = 595
      PAGE_HEIGHT = 842
      MARGIN_X = 42
      TOP_Y = 800
      BOTTOM_Y = 58
      CONTENT_WIDTH = PAGE_WIDTH - (MARGIN_X * 2)

      class << self
        def render(report, strict: false)
          new(report, strict: strict).render
        end

        def write(report, output_path, strict: false)
          abs_path = File.expand_path(output_path)
          FileUtils.mkdir_p(File.dirname(abs_path))
          binary = render(report, strict: strict)
          File.binwrite(abs_path, binary)
          abs_path
        end
      end

      def initialize(report, strict: false)
        @report = report
        @strict = strict
        @pages = []
        @current_ops = nil
        @cursor_y = TOP_Y
      end

      def render
        start_new_page
        draw_title_banner
        draw_executive_summary
        draw_category_summary
        draw_findings_section
        draw_passed_controls_section
        finalize_page_footers
        assemble_pdf_document
      end

      private

      def start_new_page
        @current_ops = []
        @pages << @current_ops
        @cursor_y = TOP_Y
      end

      def ensure_space(required_height)
        return if (@cursor_y - required_height) >= BOTTOM_Y

        start_new_page
      end

      def draw_title_banner
        # Dark navy header banner
        rect_fill(MARGIN_X, @cursor_y - 54, CONTENT_WIDTH, 58, 0.10, 0.18, 0.30)
        text_line('Veltrunode Security Compliance Audit Report', MARGIN_X + 14, @cursor_y - 20,
                  font: 'F2', size: 15, color: [1.0, 1.0, 1.0])
        subtitle = "Standards: #{@report.frameworks.join(' | ')}"
        text_line(subtitle, MARGIN_X + 14, @cursor_y - 38, font: 'F1', size: 9, color: [0.85, 0.90, 0.96])

        # Overall status pill on top right
        compliant = @report.compliant?(strict: @strict)
        badge_rgb = compliant ? [0.10, 0.52, 0.25] : [0.76, 0.14, 0.14]
        badge_label = compliant ? 'COMPLIANT' : 'NON-COMPLIANT'
        rect_fill(PAGE_WIDTH - MARGIN_X - 118, @cursor_y - 42, 108, 22, *badge_rgb)
        text_line(badge_label, PAGE_WIDTH - MARGIN_X - 108, @cursor_y - 35,
                  font: 'F2', size: 10, color: [1.0, 1.0, 1.0])

        @cursor_y -= 72
      end

      def draw_executive_summary
        draw_section_heading('1. Executive Summary')

        rows = [
          ['Application', @report.application_name],
          ['Stage / Region', "#{@report.stage} / #{@report.region}"],
          ['Template Source', @report.template_source],
          ['Audited At (UTC)', @report.audited_at],
          ['Audited Resources', @report.resources_count.to_s],
          ['Compliance Score',
           "#{@report.compliance_score}% (Passed: #{@report.passed_count}, " \
           "Failed: #{@report.failed_count}, Warnings: #{@report.warning_count}, " \
           "Total: #{@report.total_checks})"]
        ]

        rows.each do |label, value|
          ensure_space(16)
          text_line("#{label}:", MARGIN_X + 4, @cursor_y, font: 'F2', size: 9, color: [0.18, 0.22, 0.28])
          wrapped = wrap_text(value.to_s, 70)
          wrapped.each_with_index do |line, idx|
            ensure_space(14) if idx.positive?
            text_line(line, MARGIN_X + 125, @cursor_y, font: 'F1', size: 9, color: [0.10, 0.10, 0.10])
            @cursor_y -= 13
          end
        end

        @cursor_y -= 10
      end

      def draw_category_summary
        draw_section_heading('2. Compliance Summary by Control Domain')
        ensure_space(95)

        # Table header bar
        rect_fill(MARGIN_X, @cursor_y - 14, CONTENT_WIDTH, 18, 0.92, 0.94, 0.97)
        text_line('Control Domain', MARGIN_X + 6, @cursor_y - 9, font: 'F2', size: 9)
        text_line('Total', MARGIN_X + 235, @cursor_y - 9, font: 'F2', size: 9)
        text_line('Passed', MARGIN_X + 290, @cursor_y - 9, font: 'F2', size: 9)
        text_line('Failed', MARGIN_X + 350, @cursor_y - 9, font: 'F2', size: 9)
        text_line('Warn', MARGIN_X + 405, @cursor_y - 9, font: 'F2', size: 9)
        text_line('Status', MARGIN_X + 455, @cursor_y - 9, font: 'F2', size: 9)
        @cursor_y -= 24

        @report.category_summary.each_value do |cat|
          ensure_space(18)
          status = cat['status']
          status_color = case status
                         when 'FAIL' then [0.76, 0.14, 0.14]
                         when 'WARN' then [0.75, 0.45, 0.0]
                         else [0.10, 0.52, 0.25]
                         end

          text_line(cat['label'], MARGIN_X + 6, @cursor_y, font: 'F1', size: 9)
          text_line(cat['total'].to_s, MARGIN_X + 240, @cursor_y, font: 'F1', size: 9)
          text_line(cat['passed'].to_s, MARGIN_X + 296, @cursor_y, font: 'F1', size: 9)
          text_line(cat['failed'].to_s, MARGIN_X + 356, @cursor_y, font: 'F1', size: 9)
          text_line(cat['warnings'].to_s, MARGIN_X + 410, @cursor_y, font: 'F1', size: 9)
          text_line(status, MARGIN_X + 455, @cursor_y, font: 'F2', size: 9, color: status_color)
          draw_horizontal_rule(@cursor_y - 5, color: [0.86, 0.88, 0.91])
          @cursor_y -= 17
        end

        @cursor_y -= 10
      end

      def draw_findings_section
        draw_section_heading('3. Findings & Remediation Guidance')

        actionable = @report.failed_findings + @report.warning_findings
        if actionable.empty?
          ensure_space(18)
          text_line('No compliance violations or warnings were detected.', MARGIN_X + 6, @cursor_y,
                    font: 'F1', size: 9, color: [0.10, 0.52, 0.25])
          @cursor_y -= 22
          return
        end

        actionable.each_with_index do |finding, idx|
          draw_finding_block(finding, idx + 1)
        end
      end

      def draw_finding_block(finding, index)
        finding_lines = wrap_text("Finding: #{finding.message}", 92)
        remediation_lines = wrap_text("Remediation: #{finding.remediation}", 92)
        estimated_height = 40 + ((finding_lines.size + remediation_lines.size) * 12)
        ensure_space(estimated_height)

        status_label = finding.fail? ? 'FAIL' : 'WARN'
        accent = finding.fail? ? [0.76, 0.14, 0.14] : [0.75, 0.45, 0.0]

        header = "#{index}. [#{status_label} | #{finding.severity.to_s.upcase}] #{finding.rule_id}: #{finding.title}"
        wrap_text(header, 88).each do |h_line|
          text_line(h_line, MARGIN_X + 4, @cursor_y, font: 'F2', size: 9.5, color: accent)
          @cursor_y -= 13
        end

        meta = "Resource: #{finding.resource_id} (#{finding.resource_type}) | " \
               "Standards: #{finding.standards.join(', ')} | Code: #{finding.diagnostic_code}"
        wrap_text(meta, 96).each do |m_line|
          text_line(m_line, MARGIN_X + 10, @cursor_y, font: 'F3', size: 8, color: [0.30, 0.34, 0.40])
          @cursor_y -= 11
        end

        finding_lines.each do |line|
          ensure_space(14)
          text_line(line, MARGIN_X + 10, @cursor_y, font: 'F1', size: 8.5, color: [0.12, 0.12, 0.12])
          @cursor_y -= 12
        end

        remediation_lines.each do |line|
          ensure_space(14)
          text_line(line, MARGIN_X + 10, @cursor_y, font: 'F2', size: 8.5, color: [0.10, 0.28, 0.48])
          @cursor_y -= 12
        end

        draw_horizontal_rule(@cursor_y - 2, color: [0.88, 0.90, 0.92])
        @cursor_y -= 12
      end

      def draw_passed_controls_section
        draw_section_heading('4. Passed Controls (Audit Evidence)')

        passed = @report.passed_findings
        if passed.empty?
          ensure_space(16)
          text_line('No passed controls recorded.', MARGIN_X + 6, @cursor_y, font: 'F1', size: 9)
          @cursor_y -= 18
          return
        end

        passed.each do |finding|
          line = "[PASS] #{finding.rule_id} (#{finding.standards.join(', ')}) - " \
                 "#{finding.resource_id} (#{finding.resource_type}): #{finding.title}"
          wrap_text(line, 96).each do |wrapped|
            ensure_space(14)
            text_line(wrapped, MARGIN_X + 6, @cursor_y, font: 'F1', size: 8, color: [0.16, 0.36, 0.22])
            @cursor_y -= 11
          end
        end
      end

      def draw_section_heading(title)
        ensure_space(28)
        text_line(title, MARGIN_X, @cursor_y, font: 'F2', size: 11.5, color: [0.10, 0.18, 0.30])
        draw_horizontal_rule(@cursor_y - 4, color: [0.10, 0.18, 0.30], width: 1.0)
        @cursor_y -= 18
      end

      def finalize_page_footers
        total = @pages.size
        @pages.each_with_index do |ops, idx|
          footer_ops = []
          footer_ops << '0.78 0.80 0.84 RG 0.5 w ' \
                        "#{MARGIN_X} 44 m #{PAGE_WIDTH - MARGIN_X} 44 l S"
          left = "Generated by Veltrunode v#{Veltrunode::VERSION} - Compliance Audit Evidence"
          right = "Page #{idx + 1} of #{total}"
          footer_ops << build_text_op(left, MARGIN_X, 30, font: 'F1', size: 8, color: [0.45, 0.48, 0.52])
          footer_ops << build_text_op(right, PAGE_WIDTH - MARGIN_X - 58, 30,
                                      font: 'F1', size: 8, color: [0.45, 0.48, 0.52])
          ops.concat(footer_ops)
        end
      end

      def rect_fill(x, y, w, h, r, g, b)
        @current_ops << format(
          '%<r>.2f %<g>.2f %<b>.2f rg %<x>.2f %<y>.2f %<w>.2f %<h>.2f re f',
          r: r, g: g, b: b, x: x, y: y, w: w, h: h
        )
      end

      def draw_horizontal_rule(y, color: [0.80, 0.80, 0.80], width: 0.5)
        @current_ops << format(
          '%<r>.2f %<g>.2f %<b>.2f RG %<w>.2f w %<x1>.2f %<y>.2f m %<x2>.2f %<y>.2f l S',
          r: color[0], g: color[1], b: color[2], w: width, x1: MARGIN_X, y: y, x2: PAGE_WIDTH - MARGIN_X
        )
      end

      def text_line(text, x, y, font: 'F1', size: 9, color: [0.10, 0.10, 0.10])
        @current_ops << build_text_op(text, x, y, font: font, size: size, color: color)
      end

      def build_text_op(text, x, y, font:, size:, color:)
        escaped = pdf_escape(text)
        format(
          '%<r>.2f %<g>.2f %<b>.2f rg BT /%<font>s %<size>.1f Tf %<x>.2f %<y>.2f Td (%<text>s) Tj ET',
          r: color[0], g: color[1], b: color[2], font: font, size: size, x: x, y: y, text: escaped
        )
      end

      def pdf_escape(text)
        ascii = text.to_s
                    .gsub("\u2014", '--')
                    .gsub("\u2013", '-')
                    .gsub(/[^\x20-\x7E]/, '?')
        ascii.gsub('\\', '\\\\\\\\').gsub('(', '\\(').gsub(')', '\\)')
      end

      def wrap_text(text, max_chars)
        words = text.to_s.gsub(/\s+/, ' ').strip.split
        return [''] if words.empty?

        lines = []
        current = +''
        words.each do |word|
          if current.empty?
            if word.length > max_chars
              word.scan(/.{1,#{max_chars}}/).each { |chunk| lines << chunk }
            else
              current << word
            end
          elsif (current.length + 1 + word.length) <= max_chars
            current << ' ' << word
          else
            lines << current
            if word.length > max_chars
              chunks = word.scan(/.{1,#{max_chars}}/)
              lines.concat(chunks[0...-1])
              current = +chunks.last
            else
              current = +word
            end
          end
        end
        lines << current unless current.empty?
        lines
      end

      def assemble_pdf_document
        objects = []
        # 1: Catalog, 2: Pages, 3: F1 Helvetica, 4: F2 Helvetica-Bold, 5: F3 Courier
        page_obj_ids = []
        next_id = 6

        page_entries = @pages.map do |ops|
          page_id = next_id
          content_id = next_id + 1
          next_id += 2
          page_obj_ids << page_id
          [page_id, content_id, "#{ops.join("\n")}\n"]
        end

        objects << [1, '<< /Type /Catalog /Pages 2 0 R >>']
        kids_ref = page_obj_ids.map { |id| "#{id} 0 R" }.join(' ')
        objects << [2, "<< /Type /Pages /Kids [#{kids_ref}] /Count #{page_obj_ids.size} >>"]
        objects << [3, '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>']
        objects << [4, '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>']
        objects << [5, '<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>']

        page_entries.each do |page_id, content_id, stream|
          page_dict = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 #{PAGE_WIDTH} #{PAGE_HEIGHT}] " \
                      '/Resources << /Font << /F1 3 0 R /F2 4 0 R /F3 5 0 R >> >> ' \
                      "/Contents #{content_id} 0 R >>"
          stream_dict = "<< /Length #{stream.bytesize} >>\nstream\n#{stream}endstream"
          objects << [page_id, page_dict]
          objects << [content_id, stream_dict]
        end

        out = +"%PDF-1.4\n%\xE2\xE3\xCF\xD3\n".b
        offsets = [0]

        objects.each do |obj_id, body|
          offsets[obj_id] = out.bytesize
          out << "#{obj_id} 0 obj\n#{body}\nendobj\n".b
        end

        xref_offset = out.bytesize
        out << "xref\n0 #{objects.size + 1}\n".b
        out << "0000000000 65535 f \n".b
        1.upto(objects.size) do |i|
          out << format("%<offset>010d 00000 n \n", offset: offsets[i]).b
        end

        out << "trailer\n<< /Size #{objects.size + 1} /Root 1 0 R >>\n".b
        out << "startxref\n#{xref_offset}\n%%EOF\n".b
        out
      end
    end
  end
end
