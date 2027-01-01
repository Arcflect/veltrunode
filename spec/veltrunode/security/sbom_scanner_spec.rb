# frozen_string_literal: true

require 'json'
require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'veltrunode'
require 'veltrunode/diagnostics/error_code_registry'

RSpec.describe Veltrunode::Security::SbomScanner do
  def capture_cli(argv)
    stdout = StringIO.new
    stderr = StringIO.new
    orig_out = $stdout
    orig_err = $stderr
    $stdout = stdout
    $stderr = stderr
    exit_code = Veltrunode::CLI::Router.run(argv)
    [exit_code, stdout.string, stderr.string]
  ensure
    $stdout = orig_out
    $stderr = orig_err
  end

  def sample_cyclonedx_sbom
    {
      'bomFormat' => 'CycloneDX',
      'specVersion' => '1.5',
      'components' => [
        {
          'type' => 'library',
          'name' => 'nokogiri',
          'version' => '1.15.4',
          'purl' => 'pkg:gem/nokogiri@1.15.4',
          'licenses' => [{ 'license' => { 'id' => 'MIT' } }]
        },
        {
          'type' => 'library',
          'name' => 'rack',
          'version' => '3.0.8',
          'purl' => 'pkg:gem/rack@3.0.8'
        }
      ]
    }
  end

  def sample_spdx_sbom
    {
      'spdxVersion' => 'SPDX-2.3',
      'SPDXID' => 'SPDXRef-DOCUMENT',
      'name' => 'demo-app',
      'packages' => [
        {
          'name' => 'rexml',
          'versionInfo' => '3.2.5',
          'licenseConcluded' => 'BSD-2-Clause',
          'externalRefs' => [
            {
              'referenceCategory' => 'PACKAGE-MANAGER',
              'referenceType' => 'purl',
              'referenceLocator' => 'pkg:gem/rexml@3.2.5'
            }
          ]
        }
      ]
    }
  end

  def trivy_json_payload
    JSON.generate(
      'Results' => [
        {
          'Target' => 'sbom.cdx.json',
          'Vulnerabilities' => [
            {
              'VulnerabilityID' => 'CVE-2024-25062',
              'PkgName' => 'nokogiri',
              'InstalledVersion' => '1.15.4',
              'FixedVersion' => '1.16.2',
              'Severity' => 'HIGH',
              'Title' => 'libxml2 use-after-free in XML reader',
              'PrimaryURL' => 'https://avd.aquasec.com/nvd/cve-2024-25062',
              'CVSS' => { 'nvd' => { 'V3Score' => 7.5, 'V3Vector' => 'CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:N/I:N/A:H' } }
            },
            {
              'VulnerabilityID' => 'CVE-2024-99999',
              'PkgName' => 'rack',
              'InstalledVersion' => '3.0.8',
              'FixedVersion' => '3.0.10',
              'Severity' => 'CRITICAL',
              'Title' => 'Critical request smuggling vulnerability',
              'PrimaryURL' => 'https://avd.aquasec.com/nvd/cve-2024-99999',
              'CVSS' => { 'nvd' => { 'V3Score' => 9.8, 'V3Vector' => 'CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H' } }
            },
            {
              'VulnerabilityID' => 'CVE-2024-11111',
              'PkgName' => 'rack',
              'InstalledVersion' => '3.0.8',
              'Severity' => 'MEDIUM',
              'Title' => 'Moderate ReDoS issue',
              'CVSS' => { 'ghsa' => { 'V3Score' => 5.3 } }
            }
          ]
        }
      ]
    )
  end

  def grype_json_payload
    JSON.generate(
      'matches' => [
        {
          'vulnerability' => {
            'id' => 'GHSA-xxxx-1111-2222',
            'severity' => 'High',
            'description' => 'XML parser denial of service',
            'dataSource' => 'https://github.com/advisories/GHSA-xxxx-1111-2222',
            'cvss' => [
              { 'vector' => 'CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:N/I:N/A:H', 'metrics' => { 'baseScore' => 7.5 } }
            ],
            'fix' => { 'versions' => ['3.3.6'] }
          },
          'relatedVulnerabilities' => [
            { 'id' => 'CVE-2024-41946', 'cvss' => [{ 'metrics' => { 'baseScore' => 7.5 } }] }
          ],
          'artifact' => {
            'name' => 'rexml',
            'version' => '3.2.5',
            'purl' => 'pkg:gem/rexml@3.2.5'
          }
        },
        {
          'vulnerability' => {
            'id' => 'CVE-2024-00001',
            'severity' => 'Low',
            'description' => 'Unfixed minor issue',
            'fix' => { 'versions' => [] }
          },
          'artifact' => { 'name' => 'rexml', 'version' => '3.2.5' }
        }
      ]
    )
  end

  describe Veltrunode::Security::SbomParser do
    it 'parses CycloneDX 1.5 and SPDX 2.3 SBOM files and validates invalid files' do
      Dir.mktmpdir do |dir|
        cdx_path = File.join(dir, 'sbom.cdx.json')
        spdx_path = File.join(dir, 'sbom.spdx.json')
        File.write(cdx_path, JSON.generate(sample_cyclonedx_sbom))
        File.write(spdx_path, JSON.generate(sample_spdx_sbom))

        cdx = described_class.parse_file(cdx_path)
        expect(cdx.format).to eq('CycloneDX')
        expect(cdx.components.map(&:name)).to eq(%w[nokogiri rack])
        expect(cdx.components.first.ecosystem).to eq('RubyGems')
        expect(cdx.components.first.licenses).to eq(['MIT'])

        spdx = described_class.parse_file(spdx_path)
        expect(spdx.format).to eq('SPDX')
        expect(spdx.components.first.name).to eq('rexml')
        expect(spdx.components.first.version).to eq('3.2.5')

        expect { described_class.parse_file(File.join(dir, 'missing.json')) }
          .to raise_error(Veltrunode::Error, /SBOM file not found/)
      end
    end
  end

  describe 'scanner adapters (Trivy, Grype, OSV) and CI exit code thresholds' do
    let(:ok_status) { double('Process::Status', success?: true, exitstatus: 0) }
    let(:vuln_status) { double('Process::Status', success?: false, exitstatus: 1) }

    it 'runs Trivy against sbom.cdx.json, extracts CVE/CVSS/fixed versions, and fails CI on Critical/High' do
      Dir.mktmpdir do |dir|
        sbom_path = File.join(dir, 'build', 'sbom.cdx.json')
        FileUtils.mkdir_p(File.dirname(sbom_path))
        File.write(sbom_path, JSON.generate(sample_cyclonedx_sbom))

        recorded_cmd = nil
        runner = lambda do |*cmd|
          recorded_cmd = cmd
          [trivy_json_payload, '', ok_status]
        end

        report = described_class.scan(
          source_dir: dir,
          scanner: 'trivy',
          offline: true,
          fail_on: 'HIGH',
          binary_finder: ->(bin) { bin == 'trivy' ? '/usr/local/bin/trivy' : nil },
          command_runner: runner
        )

        expect(recorded_cmd).to eq([
                                     '/usr/local/bin/trivy', 'sbom', '--format', 'json', '--quiet',
                                     '--skip-db-update', '--offline-scan', sbom_path
                                   ])
        expect(report.scanner).to eq('trivy')
        expect(report.sbom_format).to eq('CycloneDX')
        expect(report.total_count).to eq(3)
        expect(report.blocking_count).to eq(2) # CRITICAL + HIGH
        expect(report.passed?).to be(false)
        expect(report.exit_code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)

        # Sorted CRITICAL -> HIGH -> MEDIUM
        expect(report.vulnerabilities.map(&:cve_id)).to eq(%w[CVE-2024-99999 CVE-2024-25062 CVE-2024-11111])
        expect(report.vulnerabilities.first.cvss_score).to eq(9.8)
        expect(report.vulnerabilities.first.fixed_version).to eq('3.0.10')

        expect(report.diagnostics.size).to eq(2)
        expect(report.diagnostics.first.code).to eq('VLT-BUILD-SBOM-VULN')
        expect(Veltrunode::Diagnostics::ErrorCodeRegistry.valid?(report.diagnostics.first.code)).to be(true)

        # With fail_on: NONE, exit_code is 0 even when Critical/High exist
        advisory_only = described_class.scan(
          sbom_path: sbom_path,
          scanner: 'trivy',
          fail_on: 'NONE',
          binary_finder: ->(bin) { bin == 'trivy' ? '/usr/local/bin/trivy' : nil },
          command_runner: runner
        )
        expect(advisory_only.passed?).to be(true)
        expect(advisory_only.exit_code).to eq(0)
      end
    end

    it 'runs Grype against SPDX SBOM and respects --ignore-unfixed and --fail-on critical' do
      Dir.mktmpdir do |dir|
        spdx_path = File.join(dir, 'sbom.spdx.json')
        File.write(spdx_path, JSON.generate(sample_spdx_sbom))

        report = described_class.scan(
          sbom_path: spdx_path,
          scanner: 'grype',
          ignore_unfixed: true,
          fail_on: 'CRITICAL',
          binary_finder: ->(bin) { bin == 'grype' ? '/usr/local/bin/grype' : nil },
          command_runner: ->(*_cmd) { [grype_json_payload, '', ok_status] }
        )

        expect(report.scanner).to eq('grype')
        expect(report.total_count).to eq(1) # Unfixed Low filtered out
        vuln = report.vulnerabilities.first
        expect(vuln.cve_id).to eq('CVE-2024-41946')
        expect(vuln.aliases).to include('GHSA-xxxx-1111-2222')
        expect(vuln.fixed_version).to eq('3.3.6')
        expect(vuln.cvss_score).to eq(7.5)
        expect(report.passed?).to be(true) # HIGH does not block when fail_on == CRITICAL
        expect(report.exit_code).to eq(0)
      end
    end

    it 'falls back automatically to OSV.dev REST API when external scanner binaries are absent' do
      Dir.mktmpdir do |dir|
        cdx_path = File.join(dir, 'sbom.cdx.json')
        File.write(cdx_path, JSON.generate(sample_cyclonedx_sbom))

        http_mock = lambda do |method, url, _body|
          if method == :post && url.end_with?('/querybatch')
            {
              'results' => [
                { 'vulns' => [{ 'id' => 'GHSA-m2r2-4444-5555' }] },
                {}
              ]
            }
          elsif method == :get && url.include?('GHSA-m2r2-4444-5555')
            {
              'id' => 'GHSA-m2r2-4444-5555',
              'aliases' => ['CVE-2024-34069'],
              'summary' => 'Nokogiri memory safety issue',
              'database_specific' => { 'severity' => 'HIGH' },
              'severity' => [{ 'type' => 'CVSS_V3', 'score' => '8.1' }],
              'affected' => [
                {
                  'package' => { 'name' => 'nokogiri', 'ecosystem' => 'RubyGems' },
                  'ranges' => [{ 'events' => [{ 'introduced' => '0' }, { 'fixed' => '1.16.5' }] }]
                }
              ],
              'references' => [{ 'type' => 'ADVISORY', 'url' => 'https://nvd.nist.gov/vuln/detail/CVE-2024-34069' }]
            }
          else
            {}
          end
        end

        report = described_class.scan(
          sbom_path: cdx_path,
          scanner: 'auto',
          binary_finder: ->(_bin) {},
          http_client: http_mock
        )

        expect(report.scanner).to eq('osv')
        expect(report.total_count).to eq(1)
        v = report.vulnerabilities.first
        expect(v.cve_id).to eq('CVE-2024-34069')
        expect(v.cvss_score).to eq(8.1)
        expect(v.fixed_version).to eq('1.16.5')
        expect(report.exit_code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
      end
    end

    it 'supports osv-scanner CLI exit code 1 with vulnerability JSON payload' do
      Dir.mktmpdir do |dir|
        cdx_path = File.join(dir, 'sbom.cdx.json')
        File.write(cdx_path, JSON.generate(sample_cyclonedx_sbom))

        osv_cli_json = JSON.generate(
          'results' => [
            {
              'packages' => [
                {
                  'package' => { 'name' => 'rack', 'version' => '3.0.8' },
                  'vulnerabilities' => [
                    {
                      'id' => 'GHSA-rack-0001',
                      'aliases' => ['CVE-2024-26141'],
                      'summary' => 'Range header DoS',
                      'database_specific' => { 'severity' => 'MODERATE' },
                      'affected' => [
                        {
                          'package' => { 'name' => 'rack' },
                          'ranges' => [{ 'events' => [{ 'fixed' => '3.0.9.1' }] }]
                        }
                      ]
                    }
                  ]
                }
              ]
            }
          ]
        )

        report = described_class.scan(
          sbom_path: cdx_path,
          scanner: 'osv',
          fail_on: 'MEDIUM',
          binary_finder: ->(bin) { bin == 'osv-scanner' ? '/usr/local/bin/osv-scanner' : nil },
          command_runner: ->(*_cmd) { [osv_cli_json, '', vuln_status] }
        )

        expect(report.total_count).to eq(1)
        expect(report.vulnerabilities.first.severity).to eq('MEDIUM')
        expect(report.vulnerabilities.first.cve_id).to eq('CVE-2024-26141')
        expect(report.exit_code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
      end
    end
  end

  describe 'CLI integration (veltrunode scan)' do
    it 'renders table, Markdown, JSON envelope, writes report file, and enforces CI exit code 8' do
      Dir.mktmpdir do |dir|
        sbom_path = File.join(dir, 'sbom.cdx.json')
        md_out = File.join(dir, 'reports', 'scan.md')
        File.write(sbom_path, JSON.generate(sample_cyclonedx_sbom))

        blocking_report = Veltrunode::Security::ScanReport.new(
          sbom_path: sbom_path,
          sbom_format: 'CycloneDX',
          components_count: 2,
          scanner: 'trivy',
          fail_on: 'HIGH',
          min_severity: 'LOW',
          ignore_unfixed: false,
          vulnerabilities: [
            Veltrunode::Security::Vulnerability.new(
              cve_id: 'CVE-2024-99999',
              package_name: 'rack',
              installed_version: '3.0.8',
              fixed_version: '3.0.10',
              severity: 'CRITICAL',
              cvss_score: 9.8,
              scanner: 'trivy'
            )
          ],
          diagnostics: [
            Veltrunode::Diagnostics::Diagnostic.new(
              code: 'VLT-BUILD-SBOM-VULN',
              severity: :error,
              summary: '[CRITICAL] CVE-2024-99999 (CVSS 9.8) in rack@3.0.8',
              suggested_action: "Upgrade 'rack' from 3.0.8 to 3.0.10."
            )
          ]
        )

        allow(described_class).to receive(:scan).and_return(blocking_report)

        code_txt, out_txt, err_txt = capture_cli(['scan', '--sbom', sbom_path, '--output', md_out])
        expect(code_txt).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
        expect(err_txt).to be_empty
        expect(out_txt).to include('CVE-2024-99999', '9.8', '3.0.10', 'FAIL (exit 8')
        expect(File.file?(md_out)).to be(true)
        expect(File.read(md_out)).to include('## Veltrunode SBOM Vulnerability Scan Report', '`CVE-2024-99999`')

        code_json, _out_json, err_json = capture_cli(['scan', sbom_path, '--format', 'json'])
        expect(code_json).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
        parsed = JSON.parse(err_json)
        expect(parsed['status']).to eq('error')
        expect(parsed['command']).to eq('scan')
        expect(parsed.dig('data', 'summary', 'blocking')).to eq(1)
        expect(parsed['diagnostics'].first['code']).to eq('VLT-BUILD-SBOM-VULN')

        # Help and shell completion include scan
        code_help, out_help, = capture_cli(['--help'])
        expect(code_help).to eq(0)
        expect(out_help).to include('scan [SBOM_PATH]')
        expect(Veltrunode::CLI::CompletionGenerator.generate('bash')).to include('--fail-on')
      end
    end

    it 'returns exit code 2 on invalid --scanner or --fail-on value' do
      code, _out, err = capture_cli(['scan', '--scanner', 'unknown-tool'])
      expect(code).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
      expect(err).to include('--scanner')
    end
  end
end
