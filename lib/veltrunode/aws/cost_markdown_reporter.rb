# frozen_string_literal: true

require 'fileutils'

module Veltrunode
  module AWS
    # CostEstimator::Report を GitHub / GitLab PR コメント連携向けの
    # Markdown コスト見積もり・コスト差分レポートへ整形出力するレポーター。
    class CostMarkdownReporter
      COMMENT_MARKER = '<!-- veltrunode-cost-estimate -->'

      STATUS_BADGES = {
        added: '`+ Added`',
        removed: '`- Removed`',
        changed: '`~ Changed`',
        unchanged: '`= Unchanged`'
      }.freeze

      class << self
        def render(report)
          new(report).render
        end

        def write(report, output_path)
          content = render(report)
          FileUtils.mkdir_p(File.dirname(File.expand_path(output_path.to_s)))
          File.write(output_path.to_s, content)
          output_path.to_s
        end
      end

      attr_reader :report

      def initialize(report)
        @report = report
      end

      def render
        lines = []
        lines << COMMENT_MARKER
        lines << "## Veltrunode FinOps Cost Estimate — `#{@report.application_name}` (`#{@report.stage}`)"
        lines << ''
        lines << build_summary_callout
        lines << ''
        lines.concat(build_summary_table)
        lines << ''

        lines.concat(@report.diff? ? build_diff_table : build_resources_table)
        lines << ''

        lines.concat(build_service_totals_table)
        lines << ''

        unless @report.recommendations.empty?
          lines << '### FinOps Optimization Hints'
          lines << ''
          @report.recommendations.each { |rec| lines << "- #{rec}" }
          lines << ''
        end

        unless @report.diagnostics.empty?
          lines << '### Warnings'
          lines << ''
          @report.diagnostics.each do |diag|
            lines << "- **[#{diag.code}]** #{diag.summary}"
          end
          lines << ''
        end

        lines.concat(build_assumptions_details)
        "#{lines.join("\n")}\n"
      end

      private

      def build_summary_callout
        if @report.diff?
          delta_m = @report.delta_monthly_usd.to_f
          pct_str = @report.delta_pct ? " (#{format_signed_pct(@report.delta_pct)})" : ''
          if delta_m > 0.005
            "> **Cost Impact:** Monthly estimate **increased by #{format_signed_usd(delta_m)}#{pct_str}** " \
              "(#{format_signed_usd(@report.delta_annual_usd)}/year) compared to `#{@report.baseline_label}`."
          elsif delta_m < -0.005
            "> **Cost Impact:** Monthly estimate **decreased by #{format_usd(delta_m.abs)}#{pct_str}** " \
              "(#{format_signed_usd(@report.delta_annual_usd)}/year) compared to `#{@report.baseline_label}`."
          else
            '> **Cost Impact:** No significant monthly cost change (`$0.00/mo`) ' \
              "compared to `#{@report.baseline_label}`."
          end
        else
          "> **Estimated Total:** **#{format_usd(@report.total_monthly_usd)} / month** " \
            "(#{format_usd(@report.total_annual_usd)} / year) in `#{@report.region}`."
        end
      end

      def build_summary_table
        if @report.diff?
          pct_str = @report.delta_pct ? format_signed_pct(@report.delta_pct) : 'n/a'
          [
            '| Period | Baseline | Proposed | Diff | Change |',
            '| :--- | ---: | ---: | ---: | ---: |',
            "| **Monthly** | #{format_usd(@report.baseline_monthly_usd)} | " \
            "**#{format_usd(@report.total_monthly_usd)}** | " \
            "**#{format_signed_usd(@report.delta_monthly_usd)}** | #{pct_str} |",
            "| **Annual** | #{format_usd(@report.baseline_annual_usd)} | " \
            "#{format_usd(@report.total_annual_usd)} | " \
            "#{format_signed_usd(@report.delta_annual_usd)} | #{pct_str} |"
          ]
        else
          [
            '| Metric | Value |',
            '| :--- | ---: |',
            "| **Estimated Monthly Cost** | **#{format_usd(@report.total_monthly_usd)}** |",
            "| **Estimated Annual Cost** | #{format_usd(@report.total_annual_usd)} |",
            "| **Region / Pricing Source** | `#{@report.region}` (`#{@report.pricing_source}`) |"
          ]
        end
      end

      def build_diff_table
        lines = [
          '### Cost Diff by Resource',
          '',
          '| Status | Service | Resource | Before / mo | After / mo | Diff / mo | Details |',
          '| :--- | :--- | :--- | ---: | ---: | ---: | :--- |'
        ]
        @report.resource_diffs.each do |diff|
          badge = STATUS_BADGES.fetch(diff.status.to_sym, diff.status.to_s)
          lines << "| #{badge} | #{escape_md(diff.service)} | `#{escape_md(diff.resource_name)}` | " \
                   "#{format_usd(diff.before_monthly_usd)} | #{format_usd(diff.after_monthly_usd)} | " \
                   "#{format_signed_usd(diff.delta_monthly_usd)} | #{escape_md(diff.details)} |"
        end
        lines
      end

      def build_resources_table
        lines = [
          '### Estimated Cost by Resource',
          '',
          '| Service | Resource | Monthly (USD) | Annual (USD) | Details |',
          '| :--- | :--- | ---: | ---: | :--- |'
        ]
        @report.resources.each do |res|
          lines << "| #{escape_md(res.service)} | `#{escape_md(res.resource_name)}` | " \
                   "#{format_usd(res.monthly_cost_usd)} | #{format_usd(res.annual_cost_usd)} | " \
                   "#{escape_md(res.details)} |"
        end
        lines
      end

      def build_service_totals_table
        lines = [
          '### Breakdown by AWS Service',
          '',
          '| AWS Service | Monthly (USD) | Annual (USD) | Share |',
          '| :--- | ---: | ---: | ---: |'
        ]
        total = [@report.total_monthly_usd.to_f, 0.01].max
        @report.service_totals.each do |svc, amt|
          share = @report.total_monthly_usd.positive? ? format('%<p>.1f%%', p: (amt / total) * 100.0) : '0.0%'
          lines << "| #{escape_md(svc)} | #{format_usd(amt)} | #{format_usd(amt * 12.0)} | #{share} |"
        end
        lines
      end

      def build_assumptions_details
        assump = @report.usage_assumptions
        [
          '<details>',
          '<summary>Usage Assumptions &amp; Pricing Metadata</summary>',
          '',
          "- **Region**: `#{@report.region}`",
          "- **Pricing Source**: `#{@report.pricing_source}`",
          "- **Default Monthly Invocations / Function**: `#{format_comma(assump['monthly_invocations'])}`",
          "- **Default Avg Duration**: `#{assump['avg_duration_ms']} ms`",
          "- **Default EFS Storage / Mount**: `#{assump['efs_storage_gb']} GB`",
          "- **Lambda Free Tier Applied**: `#{@report.include_free_tier}`",
          '',
          '</details>'
        ]
      end

      def format_usd(val)
        v = val.to_f
        v.negative? ? format('-$%<n>.2f', n: v.abs) : format('$%<n>.2f', n: v)
      end

      def format_signed_usd(val)
        v = val.to_f
        if v.positive?
          format('+$%<n>.2f', n: v)
        elsif v.negative?
          format('-$%<n>.2f', n: v.abs)
        else
          '$0.00'
        end
      end

      def format_signed_pct(val)
        v = val.to_f
        v >= 0 ? format('+%<n>.1f%%', n: v) : format('%<n>.1f%%', n: v)
      end

      def format_comma(num)
        num.to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
      end

      def escape_md(str)
        str.to_s.gsub('|', '\\|')
      end
    end
  end
end
