# frozen_string_literal: true

require 'fileutils'
require 'json'
require_relative 'vulnerability'
require_relative 'sbom_parser'
require_relative 'scanner_adapters'
require_relative '../diagnostics/diagnostic'

module Veltrunode
  module Security
    # 生成済み SBOM (sbom.cdx.json / sbom.spdx.json) を Trivy / Grype / OSV へ渡し、
    # 脆弱性 Gem の一覧・CVSS・修正バージョンをレポートし CI 終了コード制御を行うスキャンエンジン。
    class SbomScanner
      SUPPORTED_SCANNERS = %w[auto trivy grype osv].freeze
      DEFAULT_SBOM_CANDIDATES = %w[build/sbom.cdx.json build/sbom.spdx.json sbom.cdx.json sbom.spdx.json].freeze

      class << self
        def scan(**)
          new(**).scan
        end

        def format_text(report)
          lines = []
          lines << ('=' * 98)
          lines << '  Veltrunode SBOM Vulnerability Scan Report'
          lines << ('=' * 98)
          lines << "SBOM:       #{report.sbom_path} (#{report.sbom_format}, #{report.components_count} component(s))"
          lines << "Scanner:    #{report.scanner} | Fail-on: #{report.fail_on} | " \
                   "Ignore unfixed: #{report.ignore_unfixed}"
          counts = report.counts_by_severity
          lines << "Summary:    Total=#{report.total_count} " \
                   "(CRITICAL=#{counts['CRITICAL']}, HIGH=#{counts['HIGH']}, " \
                   "MEDIUM=#{counts['MEDIUM']}, LOW=#{counts['LOW']}, UNKNOWN=#{counts['UNKNOWN']})"
          status_label = if report.passed?
                           'PASS (exit 0)'
                         else
                           "FAIL (exit #{report.exit_code}, #{report.blocking_count} blocking)"
                         end
          lines << "Gate:       #{status_label}"
          lines << ''

          if report.vulnerabilities.empty?
            lines << 'No known vulnerabilities detected.'
          else
            lines << '  Severity | CVE / Advisory     | CVSS | Package              | Installed  | Fixed Version'
            lines << "  #{'-' * 94}"
            report.vulnerabilities.each do |v|
              cvss_str = v.cvss_score ? format('%<s3>4.1f', s3: v.cvss_score) : ' n/a'
              fixed_str = v.fixed? ? v.fixed_version : '(unfixed)'
              lines << "  #{v.severity.ljust(8)} | #{v.cve_id.ljust(18)} | #{cvss_str} | " \
                       "#{v.package_name.ljust(20)} | #{v.installed_version.ljust(10)} | #{fixed_str}"
            end
          end

          lines << ('=' * 98)
          "#{lines.join("\n")}\n"
        end

        def format_markdown(report)
          counts = report.counts_by_severity
          lines = [
            '## Veltrunode SBOM Vulnerability Scan Report',
            '',
            "- **SBOM**: `#{report.sbom_path}` (`#{report.sbom_format}`, #{report.components_count} components)",
            "- **Scanner**: `#{report.scanner}` | **Fail-on**: `#{report.fail_on}` | " \
            "**Gate**: `#{report.passed? ? 'PASS' : 'FAIL'}`",
            "- **Summary**: Total **#{report.total_count}** " \
            "(Critical: #{counts['CRITICAL']}, High: #{counts['HIGH']}, " \
            "Medium: #{counts['MEDIUM']}, Low: #{counts['LOW']})",
            ''
          ]

          if report.vulnerabilities.empty?
            lines << 'No known vulnerabilities detected.'
          else
            lines << '| Severity | CVE / ID | CVSS | Package | Installed | Fixed Version | Reference |'
            lines << '| :--- | :--- | ---: | :--- | :--- | :--- | :--- |'
            report.vulnerabilities.each do |v|
              cvss_str = v.cvss_score ? format('%<s>.1f', s: v.cvss_score) : 'n/a'
              fixed_str = v.fixed? ? "`#{v.fixed_version}`" : '_unfixed_'
              ref_str = v.reference_url ? "[link](#{v.reference_url})" : '-'
              lines << "| **#{v.severity}** | `#{v.cve_id}` | #{cvss_str} | `#{v.package_name}` | " \
                       "`#{v.installed_version}` | #{fixed_str} | #{ref_str} |"
            end
          end
          "#{lines.join("\n")}\n"
        end

        def write_report(report, output_path, format: nil)
          path_str = output_path.to_s
          FileUtils.mkdir_p(File.dirname(File.expand_path(path_str)))
          fmt = format.to_s.downcase
          content = if fmt == 'json' || (fmt.empty? && path_str.end_with?('.json'))
                      "#{JSON.pretty_generate(report.to_h)}\n"
                    elsif fmt == 'markdown' || fmt == 'md' || (fmt.empty? && path_str.end_with?('.md'))
                      format_markdown(report)
                    else
                      format_text(report)
                    end
          File.write(path_str, content)
          path_str
        end
      end

      attr_reader :sbom_path, :scanner_name, :fail_on, :min_severity, :ignore_unfixed

      def initialize(
        sbom_path: nil,
        source_dir: nil,
        scanner: 'auto',
        fail_on: 'HIGH',
        min_severity: 'LOW',
        ignore_unfixed: false,
        offline: false,
        prefer_osv_api: false,
        command_runner: nil,
        binary_finder: nil,
        http_client: nil
      )
        @source_dir = File.expand_path((source_dir || Dir.pwd).to_s)
        @sbom_path = resolve_sbom_path(sbom_path)
        @scanner_name = normalize_scanner(scanner)
        @fail_on = Vulnerability.normalize_threshold(fail_on, default: 'HIGH')
        @min_severity = Vulnerability.normalize_threshold(min_severity, default: 'LOW')
        @ignore_unfixed = ignore_unfixed ? true : false
        @offline = offline ? true : false
        @prefer_osv_api = prefer_osv_api ? true : false
        @command_runner = command_runner
        @binary_finder = binary_finder
        @http_client = http_client
      end

      def scan
        parsed = SbomParser.parse_file(@sbom_path)
        adapter = resolve_adapter
        raw_vulns = adapter.scan(parsed)
        filtered = filter_and_deduplicate(raw_vulns)
        diagnostics = build_diagnostics(filtered)

        ScanReport.new(
          sbom_path: parsed.path,
          sbom_format: parsed.format,
          components_count: parsed.components.size,
          scanner: adapter.name,
          fail_on: @fail_on,
          min_severity: @min_severity,
          ignore_unfixed: @ignore_unfixed,
          vulnerabilities: filtered,
          diagnostics: diagnostics
        )
      end

      private

      def resolve_sbom_path(explicit)
        str = explicit.to_s.strip
        return File.expand_path(str, @source_dir) unless str.empty?

        DEFAULT_SBOM_CANDIDATES.each do |rel|
          candidate = File.join(@source_dir, rel)
          return candidate if File.file?(candidate)
        end

        File.join(@source_dir, 'build', 'sbom.cdx.json')
      end

      def normalize_scanner(raw)
        val = raw.to_s.strip.downcase
        val = 'auto' if val.empty?
        val = 'osv' if val == 'osv-scanner'
        return val if SUPPORTED_SCANNERS.include?(val)

        raise ArgumentError,
              "Invalid --scanner '#{raw}'. Supported scanners: #{SUPPORTED_SCANNERS.join(', ')}."
      end

      def resolve_adapter
        case @scanner_name
        when 'trivy' then build_adapter(:trivy)
        when 'grype' then build_adapter(:grype)
        when 'osv' then build_adapter(:osv)
        else
          %i[trivy grype osv].each do |kind|
            adapter = build_adapter(kind)
            return adapter if adapter.available?
          end
          raise Veltrunode::Error,
                'No vulnerability scanner available. Install Trivy, Grype, or osv-scanner, ' \
                'or disable --offline to query OSV.dev API.'
        end
      end

      def build_adapter(kind)
        common = {
          command_runner: @command_runner,
          binary_finder: @binary_finder,
          offline: @offline
        }
        case kind
        when :trivy
          ScannerAdapters::TrivyAdapter.new(**common)
        when :grype
          ScannerAdapters::GrypeAdapter.new(**common)
        when :osv
          ScannerAdapters::OsvAdapter.new(**common, http_client: @http_client, prefer_api: @prefer_osv_api)
        end
      end

      def filter_and_deduplicate(vulns)
        min_rank = @min_severity == 'NONE' ? 0 : Vulnerability.severity_rank(@min_severity)
        seen = {}
        vulns.each_with_object([]) do |v, memo|
          next if @ignore_unfixed && !v.fixed?
          next if v.severity_rank < min_rank

          key = "#{v.cve_id}|#{v.package_name}|#{v.installed_version}"
          next if seen.key?(key)

          seen[key] = true
          memo << v
        end
      end

      def build_diagnostics(vulns)
        vulns.select { |v| v.meets_threshold?(@fail_on) }.map do |v|
          fix_hint = if v.fixed?
                       "Upgrade '#{v.package_name}' from #{v.installed_version} to #{v.fixed_version}."
                     else
                       "Review advisory #{v.cve_id} for '#{v.package_name}' (no fixed version published yet)."
                     end
          cvss_label = v.cvss_score ? " (CVSS #{v.cvss_score})" : ''

          Diagnostics::Diagnostic.new(
            code: 'VLT-BUILD-SBOM-VULN',
            severity: :error,
            summary: "[#{v.severity}] #{v.cve_id}#{cvss_label} in #{v.package_name}@#{v.installed_version}",
            suggested_action: fix_hint,
            source_path: @sbom_path,
            evidence: {
              'cve_id' => v.cve_id,
              'severity' => v.severity,
              'cvss_score' => v.cvss_score,
              'package_name' => v.package_name,
              'installed_version' => v.installed_version,
              'fixed_version' => v.fixed_version
            }
          )
        end
      end
    end
  end
end
