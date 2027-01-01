# frozen_string_literal: true

require 'json'

module Veltrunode
  module Security
    # CycloneDX (sbom.cdx.json) および SPDX (sbom.spdx.json) 形式の SBOM を解析し、
    # スキャナー横断で利用可能な正規化コンポーネント一覧を抽出するパーサー。
    class SbomParser
      PURL_ECOSYSTEM_MAP = {
        'gem' => 'RubyGems',
        'pypi' => 'PyPI',
        'npm' => 'npm',
        'golang' => 'Go',
        'cargo' => 'crates.io',
        'maven' => 'Maven',
        'nuget' => 'NuGet'
      }.freeze

      Component = Struct.new(:name, :version, :ecosystem, :purl, :licenses, keyword_init: true) do
        def to_h
          {
            'name' => name,
            'version' => version,
            'ecosystem' => ecosystem,
            'purl' => purl,
            'licenses' => licenses
          }
        end
      end

      ParsedSbom = Struct.new(:path, :format, :spec_version, :components, keyword_init: true)

      class << self
        def parse_file(sbom_path)
          abs_path = File.expand_path(sbom_path.to_s)
          unless File.file?(abs_path)
            raise Veltrunode::Error,
                  "SBOM file not found: #{sbom_path}. Run `veltrunode build` first or pass `--sbom <path>`."
          end

          raw = File.read(abs_path, encoding: 'UTF-8')
          data = JSON.parse(raw)
          parse_hash(data, path: abs_path)
        rescue JSON::ParserError => e
          raise Veltrunode::Error, "Invalid SBOM JSON in '#{sbom_path}': #{e.message}"
        end

        def parse_hash(data, path: 'sbom.cdx.json')
          raise Veltrunode::Error, "Invalid SBOM format in '#{path}': expected JSON object." unless data.is_a?(Hash)

          if data['bomFormat'].to_s.casecmp('CycloneDX').zero?
            parse_cyclonedx(data, path)
          elsif data.key?('spdxVersion')
            parse_spdx(data, path)
          else
            raise Veltrunode::Error,
                  "Unrecognized SBOM format in '#{path}'. Expected CycloneDX (`bomFormat: CycloneDX`) or SPDX JSON."
          end
        end

        def ecosystem_from_purl(purl)
          return 'RubyGems' if purl.nil? || purl.to_s.strip.empty?

          match = purl.to_s.match(%r{\Apkg:([a-zA-Z0-9_-]+)/})
          return 'RubyGems' unless match

          PURL_ECOSYSTEM_MAP.fetch(match[1].downcase, match[1])
        end

        private

        def parse_cyclonedx(data, path)
          comps = Array(data['components']).filter_map do |c|
            next unless c.is_a?(Hash)

            name = c['name'].to_s.strip
            version = c['version'].to_s.strip
            next if name.empty? || version.empty?

            purl = c['purl'].to_s.strip
            purl = "pkg:gem/#{name}@#{version}" if purl.empty?
            licenses = extract_cdx_licenses(c['licenses'])
            Component.new(
              name: name,
              version: version,
              ecosystem: ecosystem_from_purl(purl),
              purl: purl,
              licenses: licenses
            )
          end

          ParsedSbom.new(
            path: path,
            format: 'CycloneDX',
            spec_version: data['specVersion'].to_s,
            components: comps
          )
        end

        def parse_spdx(data, path)
          comps = Array(data['packages']).filter_map do |pkg|
            next unless pkg.is_a?(Hash)

            name = pkg['name'].to_s.strip
            version = pkg['versionInfo'].to_s.strip
            next if name.empty? || version.empty?

            purl = extract_spdx_purl(pkg['externalRefs']) || "pkg:gem/#{name}@#{version}"
            lic = pkg['licenseConcluded'].to_s.strip
            licenses = lic.empty? || lic == 'NOASSERTION' ? [] : [lic]
            Component.new(
              name: name,
              version: version,
              ecosystem: ecosystem_from_purl(purl),
              purl: purl,
              licenses: licenses
            )
          end

          ParsedSbom.new(
            path: path,
            format: 'SPDX',
            spec_version: data['spdxVersion'].to_s,
            components: comps
          )
        end

        def extract_cdx_licenses(raw_licenses)
          Array(raw_licenses).filter_map do |entry|
            next unless entry.is_a?(Hash)

            id = entry.dig('license', 'id') || entry.dig('license', 'name') || entry['expression']
            val = id.to_s.strip
            val.empty? ? nil : val
          end
        end

        def extract_spdx_purl(external_refs)
          ref = Array(external_refs).find do |r|
            r.is_a?(Hash) && r['referenceType'].to_s.downcase == 'purl'
          end
          val = ref ? ref['referenceLocator'].to_s.strip : ''
          val.empty? ? nil : val
        end
      end
    end
  end
end
