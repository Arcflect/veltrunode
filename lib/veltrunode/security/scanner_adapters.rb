# frozen_string_literal: true

require 'json'
require 'net/http'
require 'open3'
require 'uri'
require_relative 'vulnerability'

module Veltrunode
  module Security
    # Trivy / Grype / OSV 各脆弱性スキャナーの共通インターフェースとパーサー実装。
    module ScannerAdapters
      class BaseAdapter
        attr_reader :command_runner, :binary_finder

        def initialize(command_runner: nil, binary_finder: nil, offline: false)
          @command_runner = command_runner || ->(*cmd) { Open3.capture3(*cmd) }
          @binary_finder = binary_finder || method(:default_find_binary)
          @offline = offline ? true : false
        end

        def name
          raise NotImplementedError
        end

        def binary_name
          raise NotImplementedError
        end

        def available?
          !@binary_finder.call(binary_name).nil?
        end

        def scan(_parsed_sbom)
          raise NotImplementedError
        end

        protected

        def default_find_binary(cmd_name)
          ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).each do |dir|
            next if dir.empty?

            candidate = File.join(dir, cmd_name)
            return candidate if File.file?(candidate) && File.executable?(candidate)
          end
          nil
        end

        def ensure_binary!
          path = @binary_finder.call(binary_name)
          return path if path

          raise Veltrunode::Error,
                "Scanner binary '#{binary_name}' was not found in PATH. " \
                "Install #{name} or run with `--scanner osv` (uses OSV.dev API without external binaries)."
        end

        def parse_json_output(stdout, stderr, status, acceptable_exit_codes: [0])
          code = if status.respond_to?(:exitstatus)
                   status.exitstatus
                 elsif status.success?
                   0
                 else
                   1
                 end
          unless acceptable_exit_codes.include?(code)
            err_msg = stderr.to_s.strip
            err_msg = stdout.to_s.strip if err_msg.empty?
            raise Veltrunode::Error, "#{name} failed (exit #{code}): #{err_msg}"
          end

          return {} if stdout.to_s.strip.empty?

          JSON.parse(stdout)
        rescue JSON::ParserError => e
          raise Veltrunode::Error, "Failed to parse #{name} JSON output: #{e.message}"
        end
      end

      # Aqua Security Trivy (`trivy sbom --format json <sbom>`) アダプタ
      class TrivyAdapter < BaseAdapter
        def name
          'trivy'
        end

        def binary_name
          'trivy'
        end

        def scan(parsed_sbom)
          bin = ensure_binary!
          cmd = [bin, 'sbom', '--format', 'json', '--quiet']
          cmd.push('--skip-db-update', '--offline-scan') if @offline
          cmd << parsed_sbom.path

          stdout, stderr, status = @command_runner.call(*cmd)
          data = parse_json_output(stdout, stderr, status, acceptable_exit_codes: [0])
          parse_results(data)
        end

        def parse_results(data)
          vulns = []
          Array(data['Results']).each do |res|
            next unless res.is_a?(Hash)

            Array(res['Vulnerabilities']).each do |v|
              next unless v.is_a?(Hash)

              score, vector = extract_cvss(v['CVSS'])
              vulns << Vulnerability.new(
                cve_id: v['VulnerabilityID'],
                package_name: v['PkgName'],
                installed_version: v['InstalledVersion'],
                fixed_version: v['FixedVersion'],
                severity: v['Severity'],
                cvss_score: score,
                cvss_vector: vector,
                title: v['Title'],
                description: v['Description'],
                reference_url: v['PrimaryURL'] || Array(v['References']).first,
                purl: v.dig('PkgIdentifier', 'PURL'),
                scanner: name
              )
            end
          end
          vulns
        end

        private

        def extract_cvss(cvss_map)
          return [nil, nil] unless cvss_map.is_a?(Hash)

          preferred = %w[nvd ghsa redhat bitnami]
          ordered_keys = (preferred & cvss_map.keys) + (cvss_map.keys - preferred)
          ordered_keys.each do |src|
            entry = cvss_map[src]
            next unless entry.is_a?(Hash)

            score = entry['V3Score'] || entry['V2Score']
            vector = entry['V3Vector'] || entry['V2Vector']
            return [score.to_f, vector] if score
          end
          [nil, nil]
        end
      end

      # Anchore Grype (`grype sbom:<sbom> -o json`) アダプタ
      class GrypeAdapter < BaseAdapter
        def name
          'grype'
        end

        def binary_name
          'grype'
        end

        def scan(parsed_sbom)
          bin = ensure_binary!
          cmd = [bin, "sbom:#{parsed_sbom.path}", '-o', 'json']
          stdout, stderr, status = @command_runner.call(*cmd)
          data = parse_json_output(stdout, stderr, status, acceptable_exit_codes: [0])
          parse_results(data)
        end

        def parse_results(data)
          Array(data['matches']).filter_map do |match|
            next unless match.is_a?(Hash)

            vuln = match['vulnerability'] || {}
            artifact = match['artifact'] || {}
            related = Array(match['relatedVulnerabilities'])
            cve_id, aliases = resolve_cve_and_aliases(vuln['id'], related)
            score, vector = extract_cvss(vuln['cvss'], related)
            fixed_versions = Array(vuln.dig('fix', 'versions')).compact.map(&:to_s).reject(&:empty?)

            Vulnerability.new(
              cve_id: cve_id,
              aliases: aliases,
              package_name: artifact['name'],
              installed_version: artifact['version'],
              fixed_version: fixed_versions.empty? ? nil : fixed_versions.join(', '),
              severity: vuln['severity'],
              cvss_score: score,
              cvss_vector: vector,
              title: vuln['description'].to_s.lines.first&.strip,
              description: vuln['description'],
              reference_url: vuln['dataSource'] || Array(vuln['urls']).first,
              purl: artifact['purl'],
              scanner: name
            )
          end
        end

        private

        def resolve_cve_and_aliases(primary_id, related)
          all_ids = ([primary_id] + related.map { |r| r['id'] }).compact.map(&:to_s).reject(&:empty?).uniq
          cve = all_ids.find { |id| id.start_with?('CVE-') } || all_ids.first.to_s
          [cve, all_ids - [cve]]
        end

        def extract_cvss(primary_cvss, related)
          entries = Array(primary_cvss) + related.flat_map { |r| Array(r['cvss']) }
          best_score = nil
          best_vector = nil

          entries.each do |entry|
            next unless entry.is_a?(Hash)

            score = entry.dig('metrics', 'baseScore')
            next unless score

            num = score.to_f
            if best_score.nil? || num > best_score
              best_score = num
              best_vector = entry['vector']
            end
          end

          [best_score, best_vector]
        end
      end

      # Google OSV (`osv-scanner` CLI または OSV.dev REST API 直接照会) アダプタ
      class OsvAdapter < BaseAdapter
        OSV_API_BASE = 'https://api.osv.dev/v1'
        BATCH_SIZE = 100

        def initialize(command_runner: nil, binary_finder: nil, offline: false, http_client: nil, prefer_api: false)
          super(command_runner: command_runner, binary_finder: binary_finder, offline: offline)
          @http_client = http_client
          @prefer_api = prefer_api ? true : false
        end

        def name
          'osv'
        end

        def binary_name
          'osv-scanner'
        end

        # osv-scanner CLI または OSV.dev API が利用できる（offline で CLI 不在時は false）
        def available?
          return true if super

          !@offline
        end

        def scan(parsed_sbom)
          if !@prefer_api && !@binary_finder.call(binary_name).nil?
            scan_with_cli(parsed_sbom)
          else
            raise Veltrunode::Error, 'OSV API scan cannot run in --offline mode without osv-scanner CLI.' if @offline

            scan_with_api(parsed_sbom)
          end
        end

        def parse_cli_results(data)
          vulns = []
          Array(data['results']).each do |res|
            next unless res.is_a?(Hash)

            Array(res['packages']).each do |pkg_entry|
              next unless pkg_entry.is_a?(Hash)

              pkg_info = pkg_entry['package'] || {}
              pkg_name = pkg_info['name'].to_s
              pkg_ver = pkg_info['version'].to_s
              Array(pkg_entry['vulnerabilities']).each do |raw_v|
                vulns << build_osv_vulnerability(raw_v, package_name: pkg_name, installed_version: pkg_ver, purl: nil)
              end
            end
          end
          vulns
        end

        private

        def scan_with_cli(parsed_sbom)
          bin = ensure_binary!
          cmd = [bin, 'scan', "--sbom=#{parsed_sbom.path}", '--format=json']
          stdout, stderr, status = @command_runner.call(*cmd)
          # osv-scanner は脆弱性検出時に exit 1 を返す仕様のため [0, 1] を許容
          data = parse_json_output(stdout, stderr, status, acceptable_exit_codes: [0, 1])
          parse_cli_results(data)
        end

        def scan_with_api(parsed_sbom)
          components = parsed_sbom.components
          return [] if components.empty?

          vulns = []
          components.each_slice(BATCH_SIZE) do |batch|
            queries = batch.map do |comp|
              {
                'version' => comp.version,
                'package' => { 'name' => comp.name, 'ecosystem' => comp.ecosystem }
              }
            end

            resp = post_json("#{OSV_API_BASE}/querybatch", { 'queries' => queries })
            Array(resp['results']).each_with_index do |entry, idx|
              comp = batch[idx]
              next unless comp && entry.is_a?(Hash)

              Array(entry['vulns']).each do |stub|
                next unless stub.is_a?(Hash)

                full = fetch_vuln_detail_if_needed(stub)
                vulns << build_osv_vulnerability(
                  full,
                  package_name: comp.name,
                  installed_version: comp.version,
                  purl: comp.purl
                )
              end
            end
          end
          vulns
        end

        def fetch_vuln_detail_if_needed(stub)
          return stub if stub.key?('affected') || stub.key?('summary') || stub.key?('severity')

          vuln_id = stub['id'].to_s.strip
          return stub if vuln_id.empty?

          get_json("#{OSV_API_BASE}/vulns/#{URI.encode_www_form_component(vuln_id)}")
        rescue StandardError
          stub
        end

        def build_osv_vulnerability(raw, package_name:, installed_version:, purl:)
          all_ids = ([raw['id']] + Array(raw['aliases'])).compact.map(&:to_s).reject(&:empty?).uniq
          cve_id = all_ids.find { |id| id.start_with?('CVE-') } || all_ids.first.to_s
          score, vector = extract_osv_cvss(raw['severity'])
          db_sev = raw.dig('database_specific', 'severity')
          fixed = extract_osv_fixed_versions(raw['affected'], package_name)
          ref_url = extract_osv_reference_url(raw['references'], cve_id)

          Vulnerability.new(
            cve_id: cve_id,
            aliases: all_ids - [cve_id],
            package_name: package_name,
            installed_version: installed_version,
            fixed_version: fixed,
            severity: db_sev,
            cvss_score: score,
            cvss_vector: vector,
            title: raw['summary'],
            description: raw['details'],
            reference_url: ref_url,
            purl: purl,
            scanner: name
          )
        end

        def extract_osv_cvss(severity_list)
          Array(severity_list).each do |entry|
            next unless entry.is_a?(Hash)

            raw_score = entry['score'].to_s.strip
            next if raw_score.empty?

            return [raw_score.to_f, nil] if raw_score.match?(/\A\d+(?:\.\d+)?\z/)
            return [estimate_cvss3_base_score(raw_score), raw_score] if raw_score.start_with?('CVSS:3')
          end
          [nil, nil]
        end

        # CVSS v3 ベクトル文字列から概算ベーススコアを算出（API が数値スコアを返さない場合の補助）
        def estimate_cvss3_base_score(vector)
          metrics = vector.split('/').each_with_object({}) do |part, memo|
            k, v = part.split(':', 2)
            memo[k] = v if k && v
          end
          impact_count = %w[C I A].count { |k| metrics[k] == 'H' }
          if metrics['AV'] == 'N' && impact_count >= 2
            9.8
          elsif impact_count >= 1
            7.5
          else
            5.3
          end
        end

        def extract_osv_fixed_versions(affected_list, package_name)
          fixed = []
          Array(affected_list).each do |aff|
            next unless aff.is_a?(Hash)

            aff_pkg = aff.dig('package', 'name').to_s
            next if !aff_pkg.empty? && !package_name.empty? && aff_pkg.downcase != package_name.downcase

            Array(aff['ranges']).each do |range|
              Array(range['events']).each do |ev|
                val = ev['fixed'].to_s.strip if ev.is_a?(Hash)
                fixed << val unless val.nil? || val.empty?
              end
            end
          end
          fixed.uniq!
          fixed.empty? ? nil : fixed.join(', ')
        end

        def extract_osv_reference_url(references, cve_id)
          refs = Array(references).select { |r| r.is_a?(Hash) && !r['url'].to_s.strip.empty? }
          advisory = refs.find { |r| r['type'].to_s.upcase == 'ADVISORY' } || refs.first
          return advisory['url'] if advisory

          "https://osv.dev/vulnerability/#{cve_id}" unless cve_id.empty?
        end

        def post_json(url, payload)
          return @http_client.call(:post, url, payload) if @http_client

          uri = URI.parse(url)
          req = Net::HTTP::Post.new(uri.request_uri, { 'Content-Type' => 'application/json' })
          req.body = JSON.generate(payload)
          execute_http(uri, req)
        end

        def get_json(url)
          return @http_client.call(:get, url, nil) if @http_client

          uri = URI.parse(url)
          req = Net::HTTP::Get.new(uri.request_uri)
          execute_http(uri, req)
        end

        def execute_http(uri, request)
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = uri.scheme == 'https'
          http.open_timeout = 10
          http.read_timeout = 20
          res = http.request(request)
          unless res.is_a?(Net::HTTPSuccess)
            raise Veltrunode::Error, "OSV.dev API request failed (HTTP #{res.code}): #{res.body.to_s[0, 200]}"
          end

          JSON.parse(res.body)
        rescue JSON::ParserError => e
          raise Veltrunode::Error, "Invalid JSON from OSV.dev API: #{e.message}"
        end
      end
    end
  end
end
