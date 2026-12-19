# frozen_string_literal: true

require 'json'
require_relative 'compliance/finding'
require_relative 'compliance/auditor'
require_relative 'compliance/markdown_reporter'
require_relative 'compliance/pdf_reporter'

module Veltrunode
  # CIS AWS Foundations Benchmark / PCI-DSS セキュリティコンプライアンス監査および
  # Markdown / PDF 監査レポート生成ファサード。
  module Compliance
    REPORT_FORMAT_ALIASES = {
      'text' => :text,
      'txt' => :text,
      'markdown' => :markdown,
      'md' => :markdown,
      'pdf' => :pdf,
      'json' => :json
    }.freeze

    class << self
      def audit_application(application, **)
        Auditor.audit_application(application, **)
      end

      def audit_template(template, **)
        Auditor.audit_template(template, **)
      end

      def audit_template_file(path, **)
        Auditor.audit_template_file(path, **)
      end

      def render_markdown(report, strict: false)
        MarkdownReporter.render(report, strict: strict)
      end

      def render_pdf(report, strict: false)
        PdfReporter.render(report, strict: strict)
      end

      def resolve_report_format(explicit_format: nil, output_path: nil, default: :text)
        if explicit_format && !explicit_format.to_s.strip.empty?
          key = explicit_format.to_s.strip.downcase
          resolved = REPORT_FORMAT_ALIASES[key]
          return resolved if resolved

          raise ArgumentError,
                "Unsupported report format '#{explicit_format}'. Supported formats: text, markdown, pdf, json."
        end

        if output_path && !output_path.to_s.strip.empty?
          ext = File.extname(output_path).downcase
          return :pdf if ext == '.pdf'
          return :markdown if %w[.md .markdown].include?(ext)
          return :json if ext == '.json'
        end

        default
      end

      def write_report(report, output_path:, report_format: nil, strict: false)
        fmt = resolve_report_format(explicit_format: report_format, output_path: output_path, default: :markdown)
        case fmt
        when :pdf
          PdfReporter.write(report, output_path, strict: strict)
        when :json
          abs_path = File.expand_path(output_path)
          FileUtils.mkdir_p(File.dirname(abs_path))
          File.write(abs_path, "#{JSON.pretty_generate(report.to_h(strict: strict))}\n")
          abs_path
        else
          MarkdownReporter.write(report, output_path, strict: strict)
        end
      end
    end
  end
end
