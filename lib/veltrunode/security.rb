# frozen_string_literal: true

require_relative 'security/vulnerability'
require_relative 'security/sbom_parser'
require_relative 'security/scanner_adapters'
require_relative 'security/sbom_scanner'

module Veltrunode
  # SBOM ベースの CVE 脆弱性スキャン（Trivy / Grype / OSV）ファサード。
  module Security
    class << self
      def scan(**)
        SbomScanner.scan(**)
      end
    end
  end
end
