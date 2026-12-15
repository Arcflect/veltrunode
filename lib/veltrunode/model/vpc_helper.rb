# frozen_string_literal: true

module Veltrunode
  module Model
    # VPC エンドポイント (PrivateLink / Gateway)、VPC ピアリング、Transit Gateway、
    # およびプライベート DNS 設定を宣言的に参照・検証するためのモデル
    class VpcHelper
      # 短縮サービス名 → { suffix:, type: (:gateway | :interface) }
      ENDPOINT_CATALOG = {
        's3' => { suffix: 's3', type: :gateway }.freeze,
        'dynamodb' => { suffix: 'dynamodb', type: :gateway }.freeze,
        'ecr_api' => { suffix: 'ecr.api', type: :interface }.freeze,
        'ecr.api' => { suffix: 'ecr.api', type: :interface }.freeze,
        'ecr_dkr' => { suffix: 'ecr.dkr', type: :interface }.freeze,
        'ecr.dkr' => { suffix: 'ecr.dkr', type: :interface }.freeze,
        'logs' => { suffix: 'logs', type: :interface }.freeze,
        'cloudwatch_logs' => { suffix: 'logs', type: :interface }.freeze,
        'monitoring' => { suffix: 'monitoring', type: :interface }.freeze,
        'secretsmanager' => { suffix: 'secretsmanager', type: :interface }.freeze,
        'ssm' => { suffix: 'ssm', type: :interface }.freeze,
        'sts' => { suffix: 'sts', type: :interface }.freeze,
        'sqs' => { suffix: 'sqs', type: :interface }.freeze,
        'sns' => { suffix: 'sns', type: :interface }.freeze,
        'kms' => { suffix: 'kms', type: :interface }.freeze,
        'events' => { suffix: 'events', type: :interface }.freeze,
        'efs' => { suffix: 'elasticfilesystem', type: :interface }.freeze,
        'elasticfilesystem' => { suffix: 'elasticfilesystem', type: :interface }.freeze,
        'rds' => { suffix: 'rds', type: :interface }.freeze,
        'lambda' => { suffix: 'lambda', type: :interface }.freeze
      }.freeze

      # Lambda VPC 環境で標準的に検証する必須エンドポイント
      DEFAULT_REQUIRED_ENDPOINTS = %w[s3 ecr_api ecr_dkr logs].freeze

      # 個別 VPC エンドポイント要件
      class EndpointRequirement
        attr_reader :service, :endpoint_type, :private_dns, :service_name_override

        def initialize(service:, endpoint_type: nil, private_dns: nil, service_name_override: nil)
          @service = service.to_s.strip.freeze
          meta = ENDPOINT_CATALOG[@service.downcase]
          @endpoint_type = normalize_type(endpoint_type || meta&.fetch(:type, :interface) || :interface)
          @private_dns = if private_dns.nil?
                           @endpoint_type == :interface
                         else
                           private_dns ? true : false
                         end
          @service_name_override = service_name_override ? service_name_override.to_s.strip.freeze : nil
          freeze
        end

        def gateway?
          @endpoint_type == :gateway
        end

        def interface?
          @endpoint_type == :interface
        end

        def private_dns_required?
          interface? && @private_dns
        end

        def resolve_service_name(region)
          return @service_name_override if @service_name_override && !@service_name_override.empty?
          return @service if @service.start_with?('com.amazonaws.') || @service.include?('.vpce-svc-')

          meta = ENDPOINT_CATALOG[@service.downcase]
          suffix = meta ? meta[:suffix] : @service
          "com.amazonaws.#{region}.#{suffix}"
        end

        def to_h(region: nil)
          data = {
            'service' => @service,
            'type' => @endpoint_type.to_s,
            'private_dns' => @private_dns
          }
          data['service_name'] = resolve_service_name(region) if region
          data
        end

        private

        def normalize_type(raw)
          val = raw.to_s.strip.downcase
          val == 'gateway' ? :gateway : :interface
        end
      end

      # VPC ピアリング接続要件
      class PeeringRequirement
        attr_reader :connection_id, :destination_cidrs, :peer_vpc_id, :dns_resolution

        def initialize(connection_id:, destination_cidr: nil, destination_cidrs: [], peer_vpc_id: nil,
                       dns_resolution: false)
          cid = connection_id.to_s.strip
          raise ValidationError, 'VPC peering connection_id is required (e.g. pcx-xxxx)' if cid.empty?

          @connection_id = cid.freeze
          cidrs = Array(destination_cidrs) + (destination_cidr ? [destination_cidr] : [])
          @destination_cidrs = cidrs.map { |c| c.to_s.strip }.reject(&:empty?).uniq.freeze
          @peer_vpc_id = peer_vpc_id ? peer_vpc_id.to_s.strip.freeze : nil
          @dns_resolution = dns_resolution ? true : false
          freeze
        end

        def dns_resolution?
          @dns_resolution
        end

        def to_h
          {
            'connection_id' => @connection_id,
            'destination_cidrs' => @destination_cidrs,
            'peer_vpc_id' => @peer_vpc_id,
            'dns_resolution' => @dns_resolution
          }.compact
        end
      end

      # Transit Gateway 接続要件
      class TransitGatewayRequirement
        attr_reader :transit_gateway_id, :destination_cidrs

        def initialize(transit_gateway_id:, destination_cidr: nil, destination_cidrs: [])
          tgw_id = transit_gateway_id.to_s.strip
          raise ValidationError, 'Transit Gateway ID is required (e.g. tgw-xxxx)' if tgw_id.empty?

          @transit_gateway_id = tgw_id.freeze
          cidrs = Array(destination_cidrs) + (destination_cidr ? [destination_cidr] : [])
          @destination_cidrs = cidrs.map { |c| c.to_s.strip }.reject(&:empty?).uniq.freeze
          freeze
        end

        def to_h
          {
            'transit_gateway_id' => @transit_gateway_id,
            'destination_cidrs' => @destination_cidrs
          }
        end
      end

      # プライベート DNS 検証要件
      class PrivateDnsConfig
        attr_reader :enable_dns_support, :enable_dns_hostnames, :hosted_zones, :hostnames

        def initialize(enable_dns_support: true, enable_dns_hostnames: true, hosted_zones: [], hostnames: [])
          @enable_dns_support = enable_dns_support ? true : false
          @enable_dns_hostnames = enable_dns_hostnames ? true : false
          @hosted_zones = Array(hosted_zones).map { |z| z.to_s.strip.sub(/\.\z/, '') }.reject(&:empty?).uniq.freeze
          @hostnames = Array(hostnames).map { |h| h.to_s.strip.sub(/\.\z/, '') }.reject(&:empty?).uniq.freeze
          freeze
        end

        def enable_dns_support?
          @enable_dns_support
        end

        def enable_dns_hostnames?
          @enable_dns_hostnames
        end

        def to_h
          {
            'enable_dns_support' => @enable_dns_support,
            'enable_dns_hostnames' => @enable_dns_hostnames,
            'hosted_zones' => @hosted_zones,
            'hostnames' => @hostnames
          }
        end
      end

      attr_reader :name,
                  :vpc_id,
                  :subnet_ids,
                  :security_group_ids,
                  :endpoints,
                  :peerings,
                  :transit_gateways,
                  :private_dns

      alias symbolic_name name

      class << self
        # :ecr を ecr_api + ecr_dkr に展開しつつ EndpointRequirement 配列を構築
        def expand_endpoint_entries(raw_entries)
          list = []
          Array(raw_entries).each do |entry|
            case entry
            when EndpointRequirement
              list << entry
            when Hash
              svc = entry[:service] || entry['service'] || entry[:name] || entry['name']
              next if svc.nil? || svc.to_s.strip.empty?

              expand_single_endpoint(
                svc,
                endpoint_type: entry[:type] || entry['type'] || entry[:endpoint_type] || entry['endpoint_type'],
                private_dns: entry.key?(:private_dns) ? entry[:private_dns] : entry['private_dns'],
                service_name_override: entry[:service_name] || entry['service_name']
              ).each { |ep| list << ep }
            else
              next if entry.nil? || entry.to_s.strip.empty?

              expand_single_endpoint(entry).each { |ep| list << ep }
            end
          end
          list.uniq { |ep| [ep.service.downcase, ep.service_name_override] }
        end

        private

        def expand_single_endpoint(service, endpoint_type: nil, private_dns: nil, service_name_override: nil)
          key = service.to_s.strip.downcase
          if key == 'ecr' && service_name_override.nil?
            return [
              EndpointRequirement.new(service: 'ecr_api', endpoint_type: :interface, private_dns: private_dns),
              EndpointRequirement.new(service: 'ecr_dkr', endpoint_type: :interface, private_dns: private_dns)
            ]
          end

          [
            EndpointRequirement.new(
              service: service.to_s.strip,
              endpoint_type: endpoint_type,
              private_dns: private_dns,
              service_name_override: service_name_override
            )
          ]
        end
      end

      def initialize(
        name: :default,
        vpc_id: nil,
        subnet_ids: [],
        security_group_ids: [],
        endpoints: [],
        peerings: [],
        transit_gateways: [],
        private_dns: nil
      )
        n = name.to_s.strip
        raise ValidationError, 'VpcHelper name is required' if n.empty?

        @name = n.freeze
        @vpc_id = vpc_id && !vpc_id.to_s.strip.empty? ? vpc_id.to_s.strip.freeze : nil
        @subnet_ids = Array(subnet_ids).map { |s| s.to_s.strip }.reject(&:empty?).uniq.freeze
        @security_group_ids = Array(security_group_ids).map { |s| s.to_s.strip }.reject(&:empty?).uniq.freeze
        @endpoints = self.class.expand_endpoint_entries(endpoints).freeze
        @peerings = normalize_peerings(peerings).freeze
        @transit_gateways = normalize_transit_gateways(transit_gateways).freeze
        @private_dns = normalize_private_dns(private_dns)
        freeze
      end

      def to_vpc_reference_hash
        res = {}
        res['subnet_ids'] = @subnet_ids unless @subnet_ids.empty?
        res['security_group_ids'] = @security_group_ids unless @security_group_ids.empty?
        res
      end

      def effective_endpoints
        return @endpoints unless @endpoints.empty?

        self.class.expand_endpoint_entries(DEFAULT_REQUIRED_ENDPOINTS)
      end

      def to_h(region: nil)
        {
          'name' => @name,
          'vpc_id' => @vpc_id,
          'subnet_ids' => @subnet_ids,
          'security_group_ids' => @security_group_ids,
          'endpoints' => @endpoints.map { |ep| ep.to_h(region: region) },
          'peerings' => @peerings.map(&:to_h),
          'transit_gateways' => @transit_gateways.map(&:to_h),
          'private_dns' => @private_dns.to_h
        }.compact
      end

      private

      def normalize_peerings(raw)
        Array(raw).filter_map do |item|
          case item
          when PeeringRequirement
            item
          when Hash
            PeeringRequirement.new(
              connection_id: item[:connection_id] || item['connection_id'] || item[:id] || item['id'],
              destination_cidr: item[:destination_cidr] || item['destination_cidr'] || item[:cidr] || item['cidr'],
              destination_cidrs: item[:destination_cidrs] || item['destination_cidrs'] || [],
              peer_vpc_id: item[:peer_vpc_id] || item['peer_vpc_id'],
              dns_resolution: item[:dns_resolution] || item['dns_resolution'] || false
            )
          when String, Symbol
            PeeringRequirement.new(connection_id: item.to_s)
          end
        end
      end

      def normalize_transit_gateways(raw)
        Array(raw).filter_map do |item|
          case item
          when TransitGatewayRequirement
            item
          when Hash
            TransitGatewayRequirement.new(
              transit_gateway_id: item[:transit_gateway_id] || item['transit_gateway_id'] || item[:id] || item['id'],
              destination_cidr: item[:destination_cidr] || item['destination_cidr'] || item[:cidr] || item['cidr'],
              destination_cidrs: item[:destination_cidrs] || item['destination_cidrs'] || []
            )
          when String, Symbol
            TransitGatewayRequirement.new(transit_gateway_id: item.to_s)
          end
        end
      end

      def normalize_private_dns(raw)
        case raw
        when PrivateDnsConfig
          raw
        when Hash
          dns_support = raw.key?(:enable_dns_support) ? raw[:enable_dns_support] : raw.fetch('enable_dns_support', true)
          dns_hostnames = if raw.key?(:enable_dns_hostnames)
                            raw[:enable_dns_hostnames]
                          else
                            raw.fetch('enable_dns_hostnames', true)
                          end
          PrivateDnsConfig.new(
            enable_dns_support: dns_support,
            enable_dns_hostnames: dns_hostnames,
            hosted_zones: raw[:hosted_zones] || raw['hosted_zones'] || raw[:hosted_zone] || raw['hosted_zone'] || [],
            hostnames: raw[:hostnames] || raw['hostnames'] || raw[:hostname] || raw['hostname'] || []
          )
        else
          PrivateDnsConfig.new
        end
      end
    end
  end
end
