# frozen_string_literal: true

require 'json'

module Veltrunode
  module AWS
    # AWS Lambda / EFS / CloudWatch / API Gateway / EventBridge Scheduler の料金単価を提供するカタログ。
    # リージョン別の静的料金表を内蔵しつつ、AWS Pricing API (`aws-sdk-pricing`, us-east-1) からの
    # 動的単価取得および安全な静的フォールバックをサポートする。
    class PricingCatalog
      PRICING_API_REGION = 'us-east-1'

      # AWS Pricing API で用いるリージョンコード → Location 表示名マッピング
      REGION_LOCATIONS = {
        'us-east-1' => 'US East (N. Virginia)',
        'us-east-2' => 'US East (Ohio)',
        'us-west-1' => 'US West (N. California)',
        'us-west-2' => 'US West (Oregon)',
        'ap-northeast-1' => 'Asia Pacific (Tokyo)',
        'ap-northeast-2' => 'Asia Pacific (Seoul)',
        'ap-northeast-3' => 'Asia Pacific (Osaka)',
        'ap-southeast-1' => 'Asia Pacific (Singapore)',
        'ap-southeast-2' => 'Asia Pacific (Sydney)',
        'ap-southeast-3' => 'Asia Pacific (Jakarta)',
        'ap-south-1' => 'Asia Pacific (Mumbai)',
        'eu-west-1' => 'EU (Ireland)',
        'eu-west-2' => 'EU (London)',
        'eu-central-1' => 'EU (Frankfurt)',
        'eu-north-1' => 'EU (Stockholm)',
        'ca-central-1' => 'Canada (Central)',
        'sa-east-1' => 'South America (Sao Paulo)'
      }.freeze

      # 静的ベース単価（USD、us-east-1 基準の AWS 公式オンデマンド単価）
      BASE_RATES = {
        lambda_request: 0.0000002, # $0.20 / 1M requests
        lambda_gb_second_x86: 0.0000166667,         # $0.0000166667 / GB-second
        lambda_gb_second_arm64: 0.0000133334,       # $0.0000133334 / GB-second (Graviton ~20% lower)
        lambda_ephemeral_gb_second: 0.0000000309,   # $0.0000000309 / GB-second (> 512 MB)
        lambda_pc_gb_second_x86: 0.0000041667,      # Provisioned Concurrency GB-second (x86_64)
        lambda_pc_gb_second_arm64: 0.0000033334,    # Provisioned Concurrency GB-second (arm64)
        efs_standard_gb_month: 0.30,                # $0.30 / GB-month
        efs_ia_gb_month: 0.016,                     # $0.016 / GB-month
        efs_archive_gb_month: 0.008,                # $0.008 / GB-month
        efs_provisioned_mibps_month: 6.00,          # $6.00 / MiB/s-month
        cloudwatch_alarm_month: 0.10,               # $0.10 / standard alarm-month
        cloudwatch_logs_ingest_gb: 0.50,            # $0.50 / GB ingested
        cloudwatch_logs_storage_gb_month: 0.03,     # $0.03 / GB-month stored
        api_gw_http_per_million: 1.00,              # $1.00 / 1M HTTP API requests
        api_gw_rest_per_million: 3.50,              # $3.50 / 1M REST API requests
        scheduler_per_million: 1.00                 # $1.00 / 1M EventBridge Scheduler invocations
      }.freeze

      # リージョン別の個別料金上書き（EFS・CloudWatch Logs 等のリージョン差異を反映）
      REGION_OVERRIDES = {
        'us-east-1' => {},
        'us-east-2' => {},
        'us-west-2' => {},
        'ap-northeast-1' => {
          efs_standard_gb_month: 0.36,
          efs_ia_gb_month: 0.025,
          efs_archive_gb_month: 0.0125,
          efs_provisioned_mibps_month: 7.20,
          cloudwatch_logs_ingest_gb: 0.76,
          cloudwatch_logs_storage_gb_month: 0.033,
          api_gw_http_per_million: 1.29,
          api_gw_rest_per_million: 4.25
        },
        'ap-northeast-3' => {
          efs_standard_gb_month: 0.36,
          efs_ia_gb_month: 0.025,
          efs_archive_gb_month: 0.0125,
          efs_provisioned_mibps_month: 7.20,
          cloudwatch_logs_ingest_gb: 0.76,
          cloudwatch_logs_storage_gb_month: 0.033,
          api_gw_http_per_million: 1.29,
          api_gw_rest_per_million: 4.25
        },
        'ap-southeast-1' => {
          efs_standard_gb_month: 0.36,
          efs_ia_gb_month: 0.025,
          efs_archive_gb_month: 0.0125,
          efs_provisioned_mibps_month: 7.20,
          cloudwatch_logs_ingest_gb: 0.70,
          api_gw_http_per_million: 1.20,
          api_gw_rest_per_million: 4.25
        },
        'eu-west-1' => {
          efs_standard_gb_month: 0.33,
          efs_ia_gb_month: 0.0176,
          efs_archive_gb_month: 0.0088,
          efs_provisioned_mibps_month: 6.60,
          cloudwatch_logs_ingest_gb: 0.57,
          api_gw_http_per_million: 1.11,
          api_gw_rest_per_million: 3.50
        },
        'eu-central-1' => {
          efs_standard_gb_month: 0.36,
          efs_ia_gb_month: 0.0192,
          efs_archive_gb_month: 0.0096,
          efs_provisioned_mibps_month: 7.20,
          cloudwatch_logs_ingest_gb: 0.63,
          api_gw_http_per_million: 1.16,
          api_gw_rest_per_million: 3.50
        },
        'sa-east-1' => {
          lambda_request: 0.00000024,
          lambda_gb_second_x86: 0.0000196667,
          lambda_gb_second_arm64: 0.0000157334,
          efs_standard_gb_month: 0.456,
          efs_ia_gb_month: 0.0243,
          efs_archive_gb_month: 0.0122,
          efs_provisioned_mibps_month: 9.12,
          cloudwatch_logs_ingest_gb: 0.90,
          api_gw_http_per_million: 1.44,
          api_gw_rest_per_million: 4.95
        }
      }.freeze

      # AWS Lambda Always-Free Tier (月額)
      FREE_TIER = {
        lambda_requests: 1_000_000,
        lambda_gb_seconds: 400_000.0
      }.freeze

      # 料金解決結果
      PricingResult = Struct.new(:region, :source, :rates, :api_fetched_keys, :warnings, keyword_init: true) do
        def [](key)
          rates[key.to_sym]
        end

        def to_h
          {
            'region' => region,
            'source' => source,
            'api_fetched_keys' => api_fetched_keys,
            'rates' => rates.transform_keys(&:to_s)
          }
        end
      end

      class << self
        def resolve(region:, pricing_source: 'static', pricing_client: nil)
          new(region: region, pricing_source: pricing_source, pricing_client: pricing_client).resolve
        end

        def static_rates_for(region)
          reg = region.to_s.strip.downcase
          overrides = REGION_OVERRIDES.fetch(reg, {})
          BASE_RATES.merge(overrides)
        end

        def location_for(region)
          REGION_LOCATIONS[region.to_s.strip.downcase]
        end
      end

      attr_reader :region, :pricing_source

      def initialize(region:, pricing_source: 'static', pricing_client: nil)
        @region = region.nil? || region.to_s.strip.empty? ? 'ap-northeast-1' : region.to_s.strip.downcase
        @pricing_source = normalize_pricing_source(pricing_source)
        @pricing_client = pricing_client
      end

      def resolve
        rates = self.class.static_rates_for(@region).dup
        return build_result('static_catalog', rates, [], []) if @pricing_source == 'static'

        api_keys = []
        warnings = []
        client = resolve_pricing_client

        if client
          fetch_api_overrides(client, rates, api_keys, warnings)
        else
          warnings << 'AWS Pricing API client unavailable; using built-in static regional pricing catalog.'
        end

        source = api_keys.empty? ? 'static_catalog' : 'aws_pricing_api'
        build_result(source, rates, api_keys, warnings)
      end

      private

      def normalize_pricing_source(raw)
        val = raw.to_s.strip.downcase
        val = 'static' if val.empty?
        return val if %w[static api auto].include?(val)

        raise ArgumentError, "Invalid --pricing-source '#{raw}'. Supported values: static, api, auto."
      end

      def build_result(source, rates, api_keys, warnings)
        PricingResult.new(
          region: @region,
          source: source,
          rates: rates.freeze,
          api_fetched_keys: api_keys.freeze,
          warnings: warnings.freeze
        )
      end

      def fetch_api_overrides(client, rates, api_keys, warnings)
        location = self.class.location_for(@region)
        unless location
          warnings << "Region '#{@region}' has no AWS Pricing API location mapping; using static pricing."
          return
        end

        fetch_lambda_api_rates(client, location, rates, api_keys, warnings)
        fetch_efs_api_rates(client, location, rates, api_keys, warnings)
      end

      def fetch_lambda_api_rates(client, location, rates, api_keys, warnings)
        resp = client.get_products(
          service_code: 'AWSLambda',
          filters: [{ type: 'TERM_MATCH', field: 'location', value: location }],
          max_results: 50
        )
        Array(resp.price_list).each do |raw_json|
          product = parse_price_item(raw_json)
          next unless product

          attrs = product.dig('product', 'attributes') || {}
          group = attrs['group'].to_s
          usage = attrs['usagetype'].to_s
          usd = extract_first_usd_price(product)
          next unless usd&.positive?

          if group == 'AWS-Lambda-Duration' && !usage.include?('ARM')
            rates[:lambda_gb_second_x86] = usd
            api_keys << 'lambda_gb_second_x86'
          elsif group == 'AWS-Lambda-Duration-ARM' || (group.include?('Duration') && usage.include?('ARM'))
            rates[:lambda_gb_second_arm64] = usd
            api_keys << 'lambda_gb_second_arm64'
          elsif group == 'AWS-Lambda-Requests'
            rates[:lambda_request] = usd
            api_keys << 'lambda_request'
          end
        end
        api_keys.uniq!
      rescue StandardError => e
        warnings << "AWS Pricing API query for AWSLambda failed (#{e.message}); using static fallback."
      end

      def fetch_efs_api_rates(client, location, rates, api_keys, warnings)
        resp = client.get_products(
          service_code: 'AmazonEFS',
          filters: [{ type: 'TERM_MATCH', field: 'location', value: location }],
          max_results: 50
        )
        Array(resp.price_list).each do |raw_json|
          product = parse_price_item(raw_json)
          next unless product

          attrs = product.dig('product', 'attributes') || {}
          storage_class = attrs['storageClass'].to_s
          usage = attrs['usagetype'].to_s
          usd = extract_first_usd_price(product)
          next unless usd&.positive?

          if storage_class == 'General Purpose' || usage.include?('TimedStorage-ByteHrs')
            rates[:efs_standard_gb_month] = usd
            api_keys << 'efs_standard_gb_month'
          elsif storage_class.include?('Infrequent Access') || usage.include?('IATimedStorage')
            rates[:efs_ia_gb_month] = usd
            api_keys << 'efs_ia_gb_month'
          elsif storage_class.include?('Archive') || usage.include?('ArchiveTimedStorage')
            rates[:efs_archive_gb_month] = usd
            api_keys << 'efs_archive_gb_month'
          end
        end
        api_keys.uniq!
      rescue StandardError => e
        warnings << "AWS Pricing API query for AmazonEFS failed (#{e.message}); using static fallback."
      end

      def parse_price_item(raw_json)
        return raw_json if raw_json.is_a?(Hash)

        JSON.parse(raw_json.to_s)
      rescue JSON::ParserError
        nil
      end

      def extract_first_usd_price(product)
        on_demand = product.dig('terms', 'OnDemand')
        return nil unless on_demand.is_a?(Hash)

        on_demand.each_value do |offer|
          dims = offer['priceDimensions']
          next unless dims.is_a?(Hash)

          dims.each_value do |dim|
            usd_str = dim.dig('pricePerUnit', 'USD')
            next if usd_str.nil? || usd_str.to_s.strip.empty?

            val = usd_str.to_f
            return val if val.positive?
          end
        end
        nil
      end

      def resolve_pricing_client
        return @pricing_client if @pricing_client

        require 'aws-sdk-pricing'
        ::Aws::Pricing::Client.new(region: PRICING_API_REGION)
      rescue LoadError, StandardError
        nil
      end
    end
  end
end
