# frozen_string_literal: true

require_relative 'base_builder'
require_relative '../model/vpc_helper'

module Veltrunode
  module DSL
    # vpc :corp_network do ... end ブロック用 DSL ビルダー
    class VpcHelperBuilder < BaseBuilder
      attr_reader :name

      def initialize(name = :default, **opts)
        super()
        @name = name.to_s
        @vpc_id = opts[:vpc_id] || opts[:id]
        @subnet_ids = Array(opts[:subnet_ids] || opts[:subnets])
        @security_group_ids = Array(opts[:security_group_ids] || opts[:security_groups])
        @endpoints = Array(opts[:endpoints])
        @peerings = Array(opts[:peerings])
        @transit_gateways = Array(opts[:transit_gateways])
        @private_dns = opts[:private_dns] || {}
      end

      def vpc_id(val)
        @vpc_id = val.to_s
      end
      alias id vpc_id

      def subnets(*vals)
        @subnet_ids.concat(vals.flatten.compact.map(&:to_s))
      end
      alias subnet_ids subnets
      alias subnet subnets

      def security_groups(*vals)
        @security_group_ids.concat(vals.flatten.compact.map(&:to_s))
      end
      alias security_group_ids security_groups
      alias security_group security_groups

      def endpoints(*vals)
        @endpoints.concat(vals.flatten.compact)
      end
      alias vpc_endpoints endpoints
      alias privatelink endpoints

      def endpoint(service, type: nil, private_dns: nil, service_name: nil)
        @endpoints << {
          service: service,
          type: type,
          private_dns: private_dns,
          service_name: service_name
        }.compact
      end

      def peering(connection_id, destination_cidr: nil, destination_cidrs: [], peer_vpc_id: nil,
                  dns_resolution: false)
        @peerings << {
          connection_id: connection_id,
          destination_cidr: destination_cidr,
          destination_cidrs: destination_cidrs,
          peer_vpc_id: peer_vpc_id,
          dns_resolution: dns_resolution
        }.compact
      end
      alias vpc_peering peering

      def transit_gateway(transit_gateway_id, destination_cidr: nil, destination_cidrs: [])
        @transit_gateways << {
          transit_gateway_id: transit_gateway_id,
          destination_cidr: destination_cidr,
          destination_cidrs: destination_cidrs
        }.compact
      end
      alias tgw transit_gateway

      def private_dns(enable_dns_support: nil, enable_dns_hostnames: nil, hosted_zones: nil,
                      hosted_zone: nil, hostnames: nil, hostname: nil)
        @private_dns[:enable_dns_support] = enable_dns_support unless enable_dns_support.nil?
        @private_dns[:enable_dns_hostnames] = enable_dns_hostnames unless enable_dns_hostnames.nil?

        zones = Array(hosted_zones) + (hosted_zone ? [hosted_zone] : [])
        @private_dns[:hosted_zones] = (Array(@private_dns[:hosted_zones]) + zones).uniq unless zones.empty?

        hosts = Array(hostnames) + (hostname ? [hostname] : [])
        return if hosts.empty?

        @private_dns[:hostnames] = (Array(@private_dns[:hostnames]) + hosts).uniq
      end

      def build
        Model::VpcHelper.new(
          name: @name,
          vpc_id: @vpc_id,
          subnet_ids: @subnet_ids,
          security_group_ids: @security_group_ids,
          endpoints: @endpoints,
          peerings: @peerings,
          transit_gateways: @transit_gateways,
          private_dns: @private_dns
        )
      end
    end
  end
end
