# frozen_string_literal: true

require_relative '../diagnostics/diagnostic'

module Veltrunode
  module Compliance
    # 単一のコンプライアンス検証結果（PASS / FAIL / WARN）を表す不変オブジェクト。
    class Finding
      CATEGORIES = %i[encryption logging least_privilege public_access].freeze
      SEVERITIES = %i[critical high medium low].freeze
      STATUSES = %i[pass fail warn].freeze

      CATEGORY_LABELS = {
        encryption: 'Encryption',
        logging: 'Logging & Retention',
        least_privilege: 'Least Privilege IAM',
        public_access: 'Public Access Blocking'
      }.freeze

      attr_reader :rule_id, :diagnostic_code, :category, :standards, :frameworks,
                  :severity, :status, :resource_id, :resource_type,
                  :title, :message, :remediation, :evidence

      def initialize(
        rule_id:,
        diagnostic_code:,
        category:,
        standards:,
        frameworks:,
        severity:,
        status:,
        resource_id:,
        resource_type:,
        title:,
        message:,
        remediation:,
        evidence: {}
      )
        @rule_id = rule_id.to_s.freeze
        @diagnostic_code = diagnostic_code.to_s.freeze
        @category = validate_enum(category.to_sym, CATEGORIES, 'category')
        @standards = Array(standards).map(&:to_s).freeze
        @frameworks = Array(frameworks).map { |f| f.to_s.downcase }.uniq.freeze
        @severity = validate_enum(severity.to_sym, SEVERITIES, 'severity')
        @status = validate_enum(status.to_sym, STATUSES, 'status')
        @resource_id = resource_id.to_s.freeze
        @resource_type = resource_type.to_s.freeze
        @title = title.to_s.freeze
        @message = message.to_s.freeze
        @remediation = remediation.to_s.freeze
        @evidence = (evidence || {}).transform_keys(&:to_s).freeze
        freeze
      end

      def pass?
        @status == :pass
      end

      def fail?
        @status == :fail
      end

      def warn?
        @status == :warn
      end

      def category_label
        CATEGORY_LABELS.fetch(@category, @category.to_s)
      end

      def to_diagnostic
        return nil if pass?

        diag_severity = fail? ? :error : :warning
        Diagnostics::Diagnostic.new(
          code: @diagnostic_code,
          severity: diag_severity,
          summary: "[#{@rule_id}] #{@resource_id} (#{@resource_type}): #{@message}",
          suggested_action: @remediation,
          aws_resource_id: @resource_id,
          evidence: @evidence.merge(
            'policy_violation' => fail?,
            'rule_id' => @rule_id,
            'category' => @category.to_s,
            'standards' => @standards,
            'severity' => @severity.to_s,
            'resource_type' => @resource_type
          )
        )
      end

      def to_h
        {
          'rule_id' => @rule_id,
          'diagnostic_code' => @diagnostic_code,
          'category' => @category.to_s,
          'category_label' => category_label,
          'standards' => @standards,
          'frameworks' => @frameworks,
          'severity' => @severity.to_s,
          'status' => @status.to_s,
          'resource_id' => @resource_id,
          'resource_type' => @resource_type,
          'title' => @title,
          'message' => @message,
          'remediation' => @remediation,
          'evidence' => @evidence
        }
      end

      private

      def validate_enum(value, allowed, name)
        return value if allowed.include?(value)

        raise ArgumentError, "Invalid #{name}: #{value.inspect}. Must be one of #{allowed.join(', ')}."
      end
    end

    # コンプライアンス監査レポートの構造化結果モデル。
    class Report
      attr_reader :application_name, :stage, :region, :template_source,
                  :standard, :frameworks, :audited_at, :resources_count,
                  :findings

      def initialize(
        application_name:,
        stage:,
        region:,
        template_source:,
        standard:,
        frameworks:,
        audited_at:,
        resources_count:,
        findings:
      )
        @application_name = application_name.to_s.freeze
        @stage = stage.to_s.freeze
        @region = region.to_s.freeze
        @template_source = template_source.to_s.freeze
        @standard = standard.to_s.freeze
        @frameworks = Array(frameworks).map(&:to_s).freeze
        @audited_at = audited_at.to_s.freeze
        @resources_count = resources_count.to_i
        @findings = Array(findings).freeze
        freeze
      end

      def passed_findings
        @findings.select(&:pass?)
      end

      def failed_findings
        @findings.select(&:fail?)
      end

      def warning_findings
        @findings.select(&:warn?)
      end

      def passed_count
        passed_findings.size
      end

      def failed_count
        failed_findings.size
      end

      def warning_count
        warning_findings.size
      end

      def total_checks
        @findings.size
      end

      def compliant?(strict: false)
        return failed_count.zero? && warning_count.zero? if strict

        failed_count.zero?
      end

      def compliance_score
        return 100.0 if total_checks.zero?

        ((passed_count.to_f / total_checks) * 100.0).round(1)
      end

      def category_summary
        Finding::CATEGORIES.each_with_object({}) do |cat, memo|
          items = @findings.select { |f| f.category == cat }
          failed = items.count(&:fail?)
          warned = items.count(&:warn?)
          passed = items.count(&:pass?)
          status = if failed.positive?
                     'FAIL'
                   elsif warned.positive?
                     'WARN'
                   else
                     'PASS'
                   end
          memo[cat.to_s] = {
            'label' => Finding::CATEGORY_LABELS[cat],
            'total' => items.size,
            'passed' => passed,
            'failed' => failed,
            'warnings' => warned,
            'status' => status
          }
        end
      end

      def diagnostics
        @findings.filter_map(&:to_diagnostic)
      end

      def to_h(strict: false)
        {
          'application_name' => @application_name,
          'stage' => @stage,
          'region' => @region,
          'template_source' => @template_source,
          'standard' => @standard,
          'frameworks' => @frameworks,
          'audited_at' => @audited_at,
          'resources_count' => @resources_count,
          'compliant' => compliant?(strict: strict),
          'compliance_score' => compliance_score,
          'summary' => {
            'total_checks' => total_checks,
            'passed' => passed_count,
            'failed' => failed_count,
            'warnings' => warning_count
          },
          'categories' => category_summary,
          'findings' => @findings.map(&:to_h)
        }
      end
    end
  end
end
