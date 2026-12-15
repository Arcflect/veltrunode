# frozen_string_literal: true

require 'resolv'
require_relative '../../diagnostics/diagnostic'
require_relative '../../model/vpc_helper'

module Veltrunode
  module AWS
    module Inspectors
      # VPC エンドポイント (PrivateLink / Gateway)、ルートテーブル整合性、
      # VPC ピアリング / Transit Gateway、およびプライベート DNS 名前解決可否を
      # 読み取り専用 AWS API で検証するインスペクター
      class VpcInspector
        LIMITATIONS = [
          'Network Access Control Lists (NACLs) and Security Group runtime packet filtering ' \
          'between Lambda ENIs and PrivateLink ENIs are not packet-probed.',
          'On-premises corporate firewalls, VPN tunnel health, and Transit Gateway route tables ' \
          'outside the target VPC cannot be fully inspected from VPC route tables alone.',
          'VPC Endpoint resource policies and IAM trust boundaries on external PrivateLink services ' \
          'are not evaluated.'
        ].freeze

        CONFIDENCE_HIGH = 'HIGH'
        CONFIDENCE_MEDIUM = 'MEDIUM'
        CONFIDENCE_LOW = 'LOW'

        # 単一チェックの診断結果
        class CheckResult
          attr_reader :name, :status, :confidence, :summary, :evidence, :diagnostic

          def initialize(name:, status:, confidence:, summary:, evidence: {}, diagnostic: nil)
            @name = name.to_s.freeze
            @status = status.to_sym
            @confidence = confidence.to_s.freeze
            @summary = summary.to_s.freeze
            @evidence = evidence.dup.freeze
            @diagnostic = diagnostic
            freeze
          end

          def passed?
            @status == :passed
          end

          def failed?
            @status == :failed
          end

          def warning?
            @status == :warning
          end

          def to_h
            h = {
              'name' => @name,
              'status' => @status.to_s,
              'confidence' => @confidence,
              'summary' => @summary,
              'evidence' => @evidence
            }
            h['diagnostic'] = @diagnostic.to_h if @diagnostic
            h
          end
        end

        # 全体検証結果レポート
        class Report
          attr_reader :target_name, :function_name, :vpc_id, :subnet_ids,
                      :checks, :diagnostics, :overall_confidence, :limitations

          def initialize(
            target_name:,
            function_name: nil,
            vpc_id: nil,
            subnet_ids: [],
            checks: [],
            diagnostics: [],
            overall_confidence: CONFIDENCE_HIGH,
            limitations: LIMITATIONS
          )
            @target_name = target_name.to_s.freeze
            @function_name = function_name&.to_s&.freeze
            @vpc_id = vpc_id&.to_s&.freeze
            @subnet_ids = Array(subnet_ids).map(&:to_s).freeze
            @checks = Array(checks).dup.freeze
            @diagnostics = Array(diagnostics).dup.freeze
            @overall_confidence = overall_confidence.to_s.freeze
            @limitations = Array(limitations).dup.freeze
            freeze
          end

          def success?
            @diagnostics.none? { |d| d.severity == :error }
          end

          def warnings?
            @diagnostics.any? { |d| d.severity == :warning }
          end
          alias has_warnings? warnings?

          def to_h
            {
              'target' => @target_name,
              'function' => @function_name,
              'vpc_id' => @vpc_id,
              'subnet_ids' => @subnet_ids,
              'overall_confidence' => @overall_confidence,
              'checks' => @checks.map(&:to_h),
              'diagnostics' => @diagnostics.map(&:to_h),
              'limitations' => @limitations
            }.compact
          end
        end

        class << self
          def inspect(application, target_name: nil, **clients)
            new(application, target_name: target_name, **clients).inspect
          end
        end

        attr_reader :application, :target_name, :ec2_client, :route53_client, :dns_resolver, :configured_region

        def initialize(
          application,
          target_name: nil,
          ec2_client: nil,
          route53_client: nil,
          dns_resolver: nil,
          aws_region: nil
        )
          @application = application
          @target_name = target_name&.to_s
          @ec2_client = ec2_client
          @route53_client = route53_client
          @dns_resolver = dns_resolver
          @configured_region = aws_region
        end

        def inspect
          target = resolve_target
          return target if target.is_a?(Report)

          vpc_helper = target[:vpc_helper]
          function = target[:function]
          subnet_ids = target[:subnet_ids]

          checks = []
          diagnostics = []

          # 1. サブネット・VPC 可用性および整合性チェック
          vpc_info = check_subnets_and_vpc(vpc_helper, subnet_ids, checks, diagnostics)
          unless vpc_info && vpc_info[:vpc_id]
            return build_report(
              target_name: target[:name],
              function_name: function&.logical_name,
              vpc_id: vpc_helper&.vpc_id,
              subnet_ids: subnet_ids,
              checks: checks,
              diagnostics: diagnostics,
              overall_confidence: CONFIDENCE_LOW
            )
          end

          vpc_id = vpc_info[:vpc_id]

          # 2. ルートテーブル整合性チェック（ローカルルート・ブラックホール・IGW・サブネット間対称性）
          route_table_map = check_route_tables(vpc_id, vpc_info[:subnets], checks, diagnostics)

          # 3. VPC ピアリング / Transit Gateway ルーティング整合性チェック
          check_peerings(vpc_helper, route_table_map, checks, diagnostics) if vpc_helper && !vpc_helper.peerings.empty?
          if vpc_helper && !vpc_helper.transit_gateways.empty?
            check_transit_gateways(vpc_id, vpc_helper, route_table_map, checks, diagnostics)
          end

          # 4. 必要な VPC エンドポイント (S3, ECR, CloudWatch Logs 等) の存在・ルート・DNS 検証
          required_endpoints = resolve_required_endpoints(vpc_helper, function)
          check_vpc_endpoints(vpc_id, vpc_info[:subnets], route_table_map, required_endpoints, checks, diagnostics)

          # 5. プライベート DNS 設定および名前解決可否チェック
          dns_cfg = vpc_helper ? vpc_helper.private_dns : Model::VpcHelper::PrivateDnsConfig.new
          check_private_dns(vpc_id, dns_cfg, checks, diagnostics)

          build_report(
            target_name: target[:name],
            function_name: function&.logical_name,
            vpc_id: vpc_id,
            subnet_ids: subnet_ids,
            checks: checks,
            diagnostics: diagnostics,
            overall_confidence: calculate_overall_confidence(checks, diagnostics)
          )
        end

        private

        def region
          return configured_region.to_s.strip if configured_region && !configured_region.to_s.strip.empty?
          return application.region.to_s if application.respond_to?(:region) && application.region

          'ap-northeast-1'
        end

        def resolve_target
          vpcs = application.respond_to?(:vpcs) ? Array(application.vpcs) : []
          functions = application.respond_to?(:functions) ? Array(application.functions) : []

          if target_name && !target_name.empty?
            if (vpc = vpcs.find { |v| v.name.to_s == target_name })
              fn = functions.find { |f| f.vpc_reference.to_s == vpc.name.to_s }
              return build_target_info(vpc.name, vpc, fn)
            end

            if (fn = functions.find { |f| f.logical_name.to_s == target_name })
              vpc = resolve_vpc_for_function(fn, vpcs)
              return build_target_info(fn.logical_name, vpc, fn)
            end

            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-NOT-FOUND',
              severity: :error,
              summary: "VPC helper or function '#{target_name}' not found in application.",
              suggested_action: 'Specify a defined `vpc` helper name or VPC-attached function name.'
            )
            return build_report(target_name: target_name, diagnostics: [diag], overall_confidence: CONFIDENCE_LOW)
          end

          if vpcs.size == 1
            vpc = vpcs.first
            fn = functions.find { |f| f.vpc_reference.to_s == vpc.name.to_s }
            return build_target_info(vpc.name, vpc, fn)
          end

          vpc_fn = functions.find { |f| !extract_subnet_ids(f, vpcs).empty? }
          if vpc_fn
            vpc = resolve_vpc_for_function(vpc_fn, vpcs)
            return build_target_info(vpc&.name || vpc_fn.logical_name, vpc, vpc_fn)
          end

          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-NOT-FOUND',
            severity: :error,
            summary: 'No VPC helper or VPC-attached Lambda function subnets configured in application.',
            suggested_action: 'Define `vpc :network do subnets ... end` or configure `vpc_reference` on a function.'
          )
          build_report(target_name: 'none', diagnostics: [diag], overall_confidence: CONFIDENCE_LOW)
        end

        def build_target_info(name, vpc_helper, function)
          subnet_ids = if vpc_helper && !vpc_helper.subnet_ids.empty?
                         vpc_helper.subnet_ids
                       else
                         extract_subnet_ids(function, vpc_helper ? [vpc_helper] : [])
                       end

          if subnet_ids.empty?
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-SUBNET',
              severity: :error,
              summary: "No subnet_ids found for VPC verification target '#{name}'.",
              suggested_action: "Specify literal subnet IDs (e.g. 'subnet-xxxx') in `vpc` or `vpc_reference`."
            )
            return build_report(
              target_name: name,
              function_name: function&.logical_name,
              vpc_id: vpc_helper&.vpc_id,
              diagnostics: [diag],
              overall_confidence: CONFIDENCE_LOW
            )
          end

          { name: name.to_s, vpc_helper: vpc_helper, function: function, subnet_ids: subnet_ids }
        end

        def resolve_vpc_for_function(fn, vpcs)
          return nil unless fn.respond_to?(:vpc_reference)

          ref = fn.vpc_reference
          return nil unless ref.is_a?(Symbol) || ref.is_a?(String)

          vpcs.find { |v| v.name.to_s == ref.to_s }
        end

        def extract_subnet_ids(fn, vpcs)
          return [] unless fn.respond_to?(:vpc_reference) && fn.vpc_reference

          ref = fn.vpc_reference
          if ref.is_a?(Symbol) || ref.is_a?(String)
            vpc = vpcs.find { |v| v.name.to_s == ref.to_s }
            return vpc ? vpc.subnet_ids : []
          end

          return [] unless ref.is_a?(Hash)

          raw = ref[:subnet_ids] || ref['subnet_ids'] || ref[:subnets] || ref['subnets'] || ref['SubnetIds']
          Array(raw).select { |s| s.is_a?(String) && s.start_with?('subnet-') }.uniq
        end

        # ------------------------------------------------------------------
        # チェック 1: サブネット・VPC 整合性
        # ------------------------------------------------------------------
        def check_subnets_and_vpc(vpc_helper, subnet_ids, checks, diagnostics)
          client = resolve_ec2_client
          resp = client.describe_subnets(subnet_ids: subnet_ids)
          subnets = Array(resp.subnets)

          found_ids = subnets.map(&:subnet_id)
          missing_ids = subnet_ids - found_ids
          unavailable = subnets.reject { |s| s.state.to_s.downcase == 'available' }.map(&:subnet_id)
          vpc_ids = subnets.map(&:vpc_id).compact.uniq

          if !missing_ids.empty? || !unavailable.empty? || vpc_ids.size != 1
            return record_subnet_error(
              subnet_ids: subnet_ids, missing_ids: missing_ids, unavailable: unavailable,
              vpc_ids: vpc_ids, checks: checks, diagnostics: diagnostics
            )
          end

          actual_vpc_id = vpc_ids.first
          if vpc_helper&.vpc_id && vpc_helper.vpc_id != actual_vpc_id
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-SUBNET',
              severity: :error,
              summary: "Subnets (#{subnet_ids.join(', ')}) belong to VPC '#{actual_vpc_id}', " \
                       "which does not match configured vpc_id '#{vpc_helper.vpc_id}'.",
              suggested_action: "Update `vpc_id` or `subnets` so all subnets reside in VPC '#{vpc_helper.vpc_id}'.",
              evidence: { 'expected_vpc_id' => vpc_helper.vpc_id, 'actual_vpc_id' => actual_vpc_id,
                          'subnet_ids' => subnet_ids }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'subnets_and_vpc', status: :failed, confidence: CONFIDENCE_HIGH,
              summary: "Configured VPC ID '#{vpc_helper.vpc_id}' mismatches subnet VPC '#{actual_vpc_id}'.",
              evidence: diag.evidence, diagnostic: diag
            )
            return nil
          end

          azs = subnets.map(&:availability_zone).compact.uniq.sort
          if azs.size < 2
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-SINGLE-AZ',
              severity: :warning,
              summary: "Lambda subnets reside in only one Availability Zone (#{azs.join(', ')}).",
              suggested_action: 'Configure subnets across at least two Availability Zones for high availability.',
              evidence: { 'vpc_id' => actual_vpc_id, 'subnet_ids' => subnet_ids, 'availability_zones' => azs }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'subnets_and_vpc', status: :warning, confidence: CONFIDENCE_HIGH,
              summary: "Subnets are available in VPC '#{actual_vpc_id}', but span only 1 AZ (#{azs.first}).",
              evidence: diag.evidence, diagnostic: diag
            )
          else
            checks << CheckResult.new(
              name: 'subnets_and_vpc', status: :passed, confidence: CONFIDENCE_HIGH,
              summary: "All #{subnets.size} subnets are available in VPC '#{actual_vpc_id}' " \
                       "across #{azs.size} AZs (#{azs.join(', ')}).",
              evidence: { 'vpc_id' => actual_vpc_id, 'subnet_ids' => found_ids, 'availability_zones' => azs }
            )
          end

          { vpc_id: actual_vpc_id, subnets: subnets }
        rescue StandardError => e
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-SUBNET',
            severity: :error,
            summary: "Failed to describe VPC subnets: #{e.message}",
            suggested_action: 'Verify AWS credentials, subnet IDs, and IAM permission ec2:DescribeSubnets.',
            evidence: { 'subnet_ids' => subnet_ids, 'error' => e.message }
          )
          diagnostics << diag
          checks << CheckResult.new(
            name: 'subnets_and_vpc', status: :failed, confidence: CONFIDENCE_LOW,
            summary: "Could not inspect subnets: #{e.message}",
            evidence: diag.evidence, diagnostic: diag
          )
          nil
        end

        def record_subnet_error(subnet_ids:, missing_ids:, unavailable:, vpc_ids:, checks:, diagnostics:)
          reasons = []
          reasons << "missing subnets: #{missing_ids.join(', ')}" unless missing_ids.empty?
          reasons << "unavailable subnets: #{unavailable.join(', ')}" unless unavailable.empty?
          reasons << "subnets span multiple VPCs: #{vpc_ids.join(', ')}" if vpc_ids.size > 1
          reasons << 'no VPC found' if vpc_ids.empty?

          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-SUBNET',
            severity: :error,
            summary: "VPC subnet consistency check failed (#{reasons.join('; ')}).",
            suggested_action: 'Ensure all Lambda subnets exist, are in available state, and belong to the same VPC.',
            evidence: { 'subnet_ids' => subnet_ids, 'missing_ids' => missing_ids,
                        'unavailable' => unavailable, 'vpc_ids' => vpc_ids }
          )
          diagnostics << diag
          checks << CheckResult.new(
            name: 'subnets_and_vpc', status: :failed, confidence: CONFIDENCE_HIGH,
            summary: diag.summary, evidence: diag.evidence, diagnostic: diag
          )
          nil
        end

        # ------------------------------------------------------------------
        # チェック 2: サブネットのルートテーブル整合性チェック
        # ------------------------------------------------------------------
        def check_route_tables(vpc_id, subnets, checks, diagnostics)
          client = resolve_ec2_client
          resp = client.describe_route_tables(filters: [{ name: 'vpc-id', values: [vpc_id] }])
          all_rts = Array(resp.route_tables)

          main_rt = all_rts.find { |rt| Array(rt.associations).any? { |a| a.respond_to?(:main) && a.main } }
          rt_by_subnet = {}
          subnets.each do |sn|
            explicit_rt = all_rts.find do |rt|
              Array(rt.associations).any? { |a| a.respond_to?(:subnet_id) && a.subnet_id == sn.subnet_id }
            end
            rt_by_subnet[sn.subnet_id] = explicit_rt || main_rt
          end

          blackholes = []
          igw_subnets = []
          missing_local = []
          signatures = {}

          rt_by_subnet.each do |sn_id, rt|
            unless rt
              missing_local << sn_id
              next
            end

            routes = Array(rt.routes)
            has_local = routes.any? { |r| route_gateway_id(r) == 'local' && route_state(r) != 'blackhole' }
            missing_local << sn_id unless has_local

            routes.each do |r|
              if route_state(r) == 'blackhole'
                blackholes << {
                  'subnet_id' => sn_id,
                  'route_table_id' => rt.route_table_id,
                  'destination' => route_destination(r),
                  'target' => route_target(r)
                }
              end

              next unless route_destination(r) == '0.0.0.0/0' &&
                          route_gateway_id(r).start_with?('igw-') &&
                          route_state(r) == 'active'

              igw_subnets << {
                'subnet_id' => sn_id,
                'route_table_id' => rt.route_table_id,
                'gateway_id' => route_gateway_id(r)
              }
            end

            signatures[sn_id] = build_route_signature(routes)
          end

          failed = false

          unless blackholes.empty?
            failed = true
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-ROUTE-BLACKHOLE',
              severity: :error,
              summary: 'Blackhole route(s) detected in Lambda subnet route tables: ' \
                       "#{blackholes.map { |b| "#{b['destination']} (#{b['route_table_id']})" }.uniq.join(', ')}.",
              suggested_action: 'Remove or repair blackhole routes (e.g. broken Peering, Transit Gateway, ' \
                                'or deleted NAT Gateway) in the affected route tables.',
              evidence: { 'vpc_id' => vpc_id, 'blackholes' => blackholes }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'route_tables_blackhole', status: :failed, confidence: CONFIDENCE_HIGH,
              summary: diag.summary, evidence: diag.evidence, diagnostic: diag
            )
          end

          unless igw_subnets.empty?
            failed = true
            sn_list = igw_subnets.map { |i| i['subnet_id'] }.join(', ')
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-ROUTE-IGW',
              severity: :error,
              summary: "Lambda subnet(s) (#{sn_list}) route 0.0.0.0/0 directly to an Internet Gateway (igw-*). " \
                       'Lambda ENIs do not receive public IPs and cannot use an IGW directly.',
              suggested_action: 'Place Lambda functions in private subnets routed to a NAT Gateway and/or ' \
                                'VPC Endpoints (PrivateLink) instead of public subnets.',
              evidence: { 'vpc_id' => vpc_id, 'igw_subnets' => igw_subnets }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'route_tables_igw', status: :failed, confidence: CONFIDENCE_HIGH,
              summary: diag.summary, evidence: diag.evidence, diagnostic: diag
            )
          end

          if signatures.values.uniq.size > 1
            failed = true
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-ROUTE-MISMATCH',
              severity: :error,
              summary: 'Inconsistent routing detected across Lambda subnets; ' \
                       'some subnets lack routes present in other subnets.',
              suggested_action: 'Align non-local routes (Peering, Transit Gateway, Gateway Endpoints, NAT) ' \
                                'consistently across all Lambda subnet route tables.',
              evidence: { 'vpc_id' => vpc_id, 'subnet_route_signatures' => signatures }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'route_tables_consistency', status: :failed, confidence: CONFIDENCE_HIGH,
              summary: diag.summary, evidence: diag.evidence, diagnostic: diag
            )
          end

          unless missing_local.empty?
            failed = true
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-ROUTE-TABLE',
              severity: :error,
              summary: "Active local VPC route not found for subnet(s): #{missing_local.join(', ')}.",
              suggested_action: 'Verify route table associations and active local VPC CIDR routes.',
              evidence: { 'vpc_id' => vpc_id, 'subnets_without_local_route' => missing_local }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'route_tables', status: :failed, confidence: CONFIDENCE_HIGH,
              summary: diag.summary, evidence: diag.evidence, diagnostic: diag
            )
          end

          unless failed
            rt_ids = rt_by_subnet.values.compact.map(&:route_table_id).uniq
            checks << CheckResult.new(
              name: 'route_tables', status: :passed, confidence: CONFIDENCE_HIGH,
              summary: "All #{rt_by_subnet.size} Lambda subnets have consistent, active private route tables " \
                       "(#{rt_ids.join(', ')}) with no blackhole or direct IGW routes.",
              evidence: { 'vpc_id' => vpc_id, 'route_table_ids' => rt_ids }
            )
          end

          rt_by_subnet
        rescue StandardError => e
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-ROUTE-TABLE',
            severity: :warning,
            summary: "Unable to inspect VPC route tables: #{e.message}",
            suggested_action: 'Verify IAM permissions for ec2:DescribeRouteTables.',
            evidence: { 'vpc_id' => vpc_id, 'error' => e.message }
          )
          diagnostics << diag
          checks << CheckResult.new(
            name: 'route_tables', status: :warning, confidence: CONFIDENCE_LOW,
            summary: "Error inspecting route tables: #{e.message}",
            evidence: diag.evidence, diagnostic: diag
          )
          {}
        end

        # ------------------------------------------------------------------
        # チェック 3: VPC ピアリング / Transit Gateway ルーティング整合性
        # ------------------------------------------------------------------
        def check_peerings(vpc_helper, rt_by_subnet, checks, diagnostics)
          client = resolve_ec2_client
          peering_ids = vpc_helper.peerings.map(&:connection_id).uniq
          resp = client.describe_vpc_peering_connections(vpc_peering_connection_ids: peering_ids)
          by_id = Array(resp.vpc_peering_connections).to_h { |p| [p.vpc_peering_connection_id, p] }

          vpc_helper.peerings.each do |req|
            conn = by_id[req.connection_id]
            issues = []

            if conn.nil?
              issues << "VPC peering connection '#{req.connection_id}' does not exist"
            else
              st = conn.respond_to?(:status) && conn.status ? conn.status.code.to_s : 'unknown'
              issues << "peering status is '#{st}' (expected 'active')" unless st == 'active'

              if req.dns_resolution? && !peering_dns_resolution_enabled?(conn)
                issues << 'DNS resolution from remote VPC is disabled on peering connection'
              end
            end

            req.destination_cidrs.each do |cidr|
              missing_subnets = subnets_missing_route(
                rt_by_subnet,
                cidr: cidr,
                target_field: :vpc_peering_connection_id,
                target_id: req.connection_id
              )
              unless missing_subnets.empty?
                issues << "route #{cidr} -> #{req.connection_id} missing/inactive in subnets: " \
                          "#{missing_subnets.join(', ')}"
              end
            end

            if issues.empty?
              checks << CheckResult.new(
                name: "peering_#{req.connection_id}", status: :passed, confidence: CONFIDENCE_HIGH,
                summary: "VPC peering '#{req.connection_id}' is active and routed cleanly across all Lambda subnets.",
                evidence: { 'connection_id' => req.connection_id, 'destination_cidrs' => req.destination_cidrs }
              )
            else
              diag = Diagnostics::Diagnostic.new(
                code: 'VLT-AWS-VPC-PEERING',
                severity: :error,
                summary: "VPC peering '#{req.connection_id}' check failed: #{issues.join('; ')}.",
                suggested_action: "Ensure VPC peering '#{req.connection_id}' is active, enable DNS resolution if " \
                                  'required, and add active routes for all destination CIDRs to every Lambda subnet.',
                evidence: { 'connection_id' => req.connection_id, 'issues' => issues }
              )
              diagnostics << diag
              checks << CheckResult.new(
                name: "peering_#{req.connection_id}", status: :failed, confidence: CONFIDENCE_HIGH,
                summary: diag.summary, evidence: diag.evidence, diagnostic: diag
              )
            end
          end
        rescue StandardError => e
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-PEERING',
            severity: :warning,
            summary: "Unable to inspect VPC peering connections: #{e.message}",
            suggested_action: 'Verify IAM permissions for ec2:DescribeVpcPeeringConnections.',
            evidence: { 'error' => e.message }
          )
          diagnostics << diag
          checks << CheckResult.new(
            name: 'vpc_peerings', status: :warning, confidence: CONFIDENCE_LOW,
            summary: diag.summary, evidence: diag.evidence, diagnostic: diag
          )
        end

        def check_transit_gateways(vpc_id, vpc_helper, rt_by_subnet, checks, diagnostics)
          client = resolve_ec2_client
          tgw_ids = vpc_helper.transit_gateways.map(&:transit_gateway_id).uniq
          resp = client.describe_transit_gateway_attachments(
            filters: [
              { name: 'transit-gateway-id', values: tgw_ids },
              { name: 'resource-id', values: [vpc_id] }
            ]
          )
          attachments_by_tgw = Array(resp.transit_gateway_attachments).group_by(&:transit_gateway_id)

          vpc_helper.transit_gateways.each do |req|
            atts = Array(attachments_by_tgw[req.transit_gateway_id])
            active_att = atts.find { |a| a.state.to_s.downcase == 'available' }
            issues = []

            if active_att.nil?
              states = atts.map(&:state).join(', ')
              detail = states.empty? ? 'no VPC attachment found' : "attachment state(s): #{states}"
              issues << "Transit Gateway '#{req.transit_gateway_id}' is not available for VPC '#{vpc_id}' (#{detail})"
            end

            req.destination_cidrs.each do |cidr|
              missing_subnets = subnets_missing_route(
                rt_by_subnet,
                cidr: cidr,
                target_field: :transit_gateway_id,
                target_id: req.transit_gateway_id
              )
              unless missing_subnets.empty?
                issues << "route #{cidr} -> #{req.transit_gateway_id} missing/inactive in subnets: " \
                          "#{missing_subnets.join(', ')}"
              end
            end

            if issues.empty?
              checks << CheckResult.new(
                name: "transit_gateway_#{req.transit_gateway_id}", status: :passed, confidence: CONFIDENCE_HIGH,
                summary: "Transit Gateway '#{req.transit_gateway_id}' attachment is available " \
                         'and routed across all Lambda subnets.',
                evidence: {
                  'transit_gateway_id' => req.transit_gateway_id,
                  'destination_cidrs' => req.destination_cidrs
                }
              )
            else
              diag = Diagnostics::Diagnostic.new(
                code: 'VLT-AWS-VPC-TGW',
                severity: :error,
                summary: "Transit Gateway '#{req.transit_gateway_id}' check failed: #{issues.join('; ')}.",
                suggested_action: "Ensure Transit Gateway '#{req.transit_gateway_id}' has an available " \
                                  'VPC attachment and active routes for all destination CIDRs ' \
                                  'in every Lambda subnet route table.',
                evidence: { 'transit_gateway_id' => req.transit_gateway_id, 'issues' => issues }
              )
              diagnostics << diag
              checks << CheckResult.new(
                name: "transit_gateway_#{req.transit_gateway_id}", status: :failed, confidence: CONFIDENCE_HIGH,
                summary: diag.summary, evidence: diag.evidence, diagnostic: diag
              )
            end
          end
        rescue StandardError => e
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-TGW',
            severity: :warning,
            summary: "Unable to inspect Transit Gateway attachments: #{e.message}",
            suggested_action: 'Verify IAM permissions for ec2:DescribeTransitGatewayAttachments.',
            evidence: { 'error' => e.message }
          )
          diagnostics << diag
          checks << CheckResult.new(
            name: 'transit_gateways', status: :warning, confidence: CONFIDENCE_LOW,
            summary: diag.summary, evidence: diag.evidence, diagnostic: diag
          )
        end

        # ------------------------------------------------------------------
        # チェック 4: VPC エンドポイント (S3, ECR, CloudWatch Logs 等) の存在検証
        # ------------------------------------------------------------------
        def resolve_required_endpoints(vpc_helper, function)
          base = if vpc_helper
                   vpc_helper.effective_endpoints.dup
                 else
                   Model::VpcHelper.expand_endpoint_entries(Model::VpcHelper::DEFAULT_REQUIRED_ENDPOINTS)
                 end

          if function.respond_to?(:dynamic_references?) && function.dynamic_references?
            extra = []
            extra << 'secretsmanager' if function.dynamic_references.any?(&:secrets_manager?)
            extra << 'ssm' if function.dynamic_references.any?(&:ssm?)
            extra_eps = Model::VpcHelper.expand_endpoint_entries(extra)
            base.concat(extra_eps)
          end

          base.uniq { |ep| ep.resolve_service_name(region).downcase }
        end

        def check_vpc_endpoints(vpc_id, subnets, rt_by_subnet, required_endpoints, checks, diagnostics)
          client = resolve_ec2_client
          resp = client.describe_vpc_endpoints(filters: [{ name: 'vpc-id', values: [vpc_id] }])
          existing = Array(resp.vpc_endpoints)

          subnet_rt_ids = rt_by_subnet.values.compact.map(&:route_table_id).uniq
          lambda_subnet_ids = subnets.map(&:subnet_id)
          missing_services = []
          route_issues = []
          dns_issues = []
          verified = []

          required_endpoints.each do |ep_req|
            svc_name = ep_req.resolve_service_name(region)
            match = existing.find do |ep|
              ep.service_name.to_s.casecmp?(svc_name) && ep.state.to_s.downcase == 'available'
            end

            if match.nil?
              non_avail = existing.find { |ep| ep.service_name.to_s.casecmp?(svc_name) }
              state_info = non_avail ? " (current state: #{non_avail.state})" : ''
              missing_services << "#{svc_name}#{state_info}"
              next
            end

            verified << { 'service_name' => svc_name, 'vpc_endpoint_id' => match.vpc_endpoint_id,
                          'type' => match.vpc_endpoint_type.to_s }

            if ep_req.gateway? || match.vpc_endpoint_type.to_s.casecmp?('Gateway')
              ep_rts = Array(match.route_table_ids)
              unassociated = subnet_rt_ids - ep_rts
              unless unassociated.empty?
                route_issues << {
                  'service_name' => svc_name,
                  'vpc_endpoint_id' => match.vpc_endpoint_id,
                  'missing_route_tables' => unassociated
                }
              end
            elsif ep_req.private_dns_required? && !match.private_dns_enabled
              dns_issues << {
                'service_name' => svc_name,
                'vpc_endpoint_id' => match.vpc_endpoint_id
              }
            end
          end

          unless missing_services.empty?
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-ENDPOINT-MISSING',
              severity: :error,
              summary: "Required VPC endpoint(s) missing or not available in VPC '#{vpc_id}': " \
                       "#{missing_services.join(', ')}.",
              suggested_action: "Create and activate VPC Endpoints (Gateway/PrivateLink) in VPC '#{vpc_id}' for: " \
                                "#{missing_services.join(', ')}.",
              evidence: {
                'vpc_id' => vpc_id,
                'missing_endpoints' => missing_services,
                'verified_endpoints' => verified
              }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'vpc_endpoints', status: :failed, confidence: CONFIDENCE_HIGH,
              summary: diag.summary, evidence: diag.evidence, diagnostic: diag
            )
          end

          unless route_issues.empty?
            detail = route_issues.map do |i|
              "#{i['service_name']} missing RTs [#{i['missing_route_tables'].join(', ')}]"
            end
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-ENDPOINT-ROUTE',
              severity: :error,
              summary: "Gateway VPC endpoint route table association incomplete: #{detail.join('; ')}.",
              suggested_action: 'Associate all Lambda subnet route tables with the Gateway VPC Endpoint(s).',
              evidence: { 'vpc_id' => vpc_id, 'route_issues' => route_issues }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'vpc_endpoints_routes', status: :failed, confidence: CONFIDENCE_HIGH,
              summary: diag.summary, evidence: diag.evidence, diagnostic: diag
            )
          end

          unless dns_issues.empty?
            names = dns_issues.map { |i| "#{i['service_name']} (#{i['vpc_endpoint_id']})" }
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-ENDPOINT-DNS',
              severity: :error,
              summary: "PrivateLink Interface VPC endpoint(s) have private DNS disabled: #{names.join(', ')}.",
              suggested_action: 'Enable Private DNS on the Interface VPC Endpoint(s) so AWS SDK default hostnames ' \
                                'resolve to PrivateLink ENIs.',
              evidence: { 'vpc_id' => vpc_id, 'dns_issues' => dns_issues }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'vpc_endpoints_private_dns', status: :failed, confidence: CONFIDENCE_HIGH,
              summary: diag.summary, evidence: diag.evidence, diagnostic: diag
            )
          end

          return unless missing_services.empty? && route_issues.empty? && dns_issues.empty?

          checks << CheckResult.new(
            name: 'vpc_endpoints', status: :passed, confidence: CONFIDENCE_HIGH,
            summary: "All #{verified.size} required VPC endpoints are available with proper routing and Private DNS " \
                     "(#{verified.map { |v| v['service_name'] }.join(', ')}).",
            evidence: { 'vpc_id' => vpc_id, 'subnet_ids' => lambda_subnet_ids, 'verified_endpoints' => verified }
          )
        rescue StandardError => e
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-ENDPOINT-MISSING',
            severity: :warning,
            summary: "Unable to inspect VPC endpoints: #{e.message}",
            suggested_action: 'Verify IAM permissions for ec2:DescribeVpcEndpoints.',
            evidence: { 'vpc_id' => vpc_id, 'error' => e.message }
          )
          diagnostics << diag
          checks << CheckResult.new(
            name: 'vpc_endpoints', status: :warning, confidence: CONFIDENCE_LOW,
            summary: diag.summary, evidence: diag.evidence, diagnostic: diag
          )
        end

        # ------------------------------------------------------------------
        # チェック 5: プライベート DNS 設定 & 名前解決可否チェック
        # ------------------------------------------------------------------
        def check_private_dns(vpc_id, dns_cfg, checks, diagnostics)
          client = resolve_ec2_client
          dns_support = vpc_bool_attribute_enabled?(client, vpc_id, 'enableDnsSupport')
          dns_hostnames = vpc_bool_attribute_enabled?(client, vpc_id, 'enableDnsHostnames')

          attr_issues = []
          attr_issues << 'enableDnsSupport is disabled' if dns_cfg.enable_dns_support? && !dns_support
          attr_issues << 'enableDnsHostnames is disabled' if dns_cfg.enable_dns_hostnames? && !dns_hostnames

          unless attr_issues.empty?
            diag = Diagnostics::Diagnostic.new(
              code: 'VLT-AWS-VPC-DNS-ATTRIBUTE',
              severity: :error,
              summary: "VPC '#{vpc_id}' private DNS prerequisites not met: #{attr_issues.join(', ')}.",
              suggested_action: "Enable both `enableDnsSupport` and `enableDnsHostnames` on VPC '#{vpc_id}' " \
                                'for PrivateLink Private DNS and Route 53 Private Hosted Zones.',
              evidence: { 'vpc_id' => vpc_id, 'enable_dns_support' => dns_support,
                          'enable_dns_hostnames' => dns_hostnames }
            )
            diagnostics << diag
            checks << CheckResult.new(
              name: 'private_dns_attributes', status: :failed, confidence: CONFIDENCE_HIGH,
              summary: diag.summary, evidence: diag.evidence, diagnostic: diag
            )
          end

          if !dns_cfg.hosted_zones.empty? || !dns_cfg.hostnames.empty?
            associated_zones = fetch_associated_private_hosted_zones(vpc_id)
            verify_hosted_zones(vpc_id, dns_cfg.hosted_zones, associated_zones, checks, diagnostics)
            verify_hostnames_resolution(vpc_id, dns_cfg.hostnames, associated_zones, checks, diagnostics)
          end

          return unless attr_issues.empty? &&
                        diagnostics.none? { |d| d.code.start_with?('VLT-AWS-VPC-DNS-') }

          checks << CheckResult.new(
            name: 'private_dns', status: :passed, confidence: CONFIDENCE_HIGH,
            summary: "VPC '#{vpc_id}' has enableDnsSupport=true and enableDnsHostnames=true; " \
                     'private DNS configuration and hostname resolution checks passed.',
            evidence: {
              'vpc_id' => vpc_id,
              'enable_dns_support' => dns_support,
              'enable_dns_hostnames' => dns_hostnames,
              'hosted_zones_checked' => dns_cfg.hosted_zones,
              'hostnames_checked' => dns_cfg.hostnames
            }
          )
        rescue StandardError => e
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-DNS-ATTRIBUTE',
            severity: :warning,
            summary: "Unable to inspect VPC private DNS settings: #{e.message}",
            suggested_action: 'Verify IAM permissions for ec2:DescribeVpcAttribute and route53:ListHostedZonesByVPC.',
            evidence: { 'vpc_id' => vpc_id, 'error' => e.message }
          )
          diagnostics << diag
          checks << CheckResult.new(
            name: 'private_dns', status: :warning, confidence: CONFIDENCE_LOW,
            summary: diag.summary, evidence: diag.evidence, diagnostic: diag
          )
        end

        def vpc_bool_attribute_enabled?(client, vpc_id, attr_name)
          resp = client.describe_vpc_attribute(vpc_id: vpc_id, attribute: attr_name)
          val_obj = if attr_name == 'enableDnsSupport'
                      resp.enable_dns_support
                    else
                      resp.enable_dns_hostnames
                    end
          raw = val_obj.respond_to?(:value) ? val_obj.value : val_obj
          raw ? true : false
        end

        def fetch_associated_private_hosted_zones(vpc_id)
          r53 = resolve_route53_client
          return [] unless r53

          resp = r53.list_hosted_zones_by_vpc(vpc_id: vpc_id, vpc_region: region)
          Array(resp.hosted_zone_summaries)
        rescue StandardError
          []
        end

        def verify_hosted_zones(vpc_id, required_zones, associated_zones, checks, diagnostics)
          return if required_zones.empty?

          assoc_names = associated_zones.map { |z| z.name.to_s.sub(/\.\z/, '').downcase }
          missing_zones = required_zones.reject { |rz| assoc_names.include?(rz.downcase) }
          return if missing_zones.empty?

          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-DNS-ZONE',
            severity: :error,
            summary: "Required Route 53 Private Hosted Zone(s) not associated with VPC '#{vpc_id}': " \
                     "#{missing_zones.join(', ')}.",
            suggested_action: "Associate Private Hosted Zone(s) [#{missing_zones.join(', ')}] with VPC '#{vpc_id}' " \
                              "in region '#{region}'.",
            evidence: { 'vpc_id' => vpc_id, 'missing_zones' => missing_zones, 'associated_zones' => assoc_names }
          )
          diagnostics << diag
          checks << CheckResult.new(
            name: 'private_dns_hosted_zones', status: :failed, confidence: CONFIDENCE_HIGH,
            summary: diag.summary, evidence: diag.evidence, diagnostic: diag
          )
        end

        def verify_hostnames_resolution(vpc_id, hostnames, associated_zones, checks, diagnostics)
          return if hostnames.empty?

          unresolved = []
          resolved = {}

          hostnames.each do |host|
            records = resolve_hostname_records(host, associated_zones)
            if records.empty?
              unresolved << host
            else
              resolved[host] = records
            end
          end

          return if unresolved.empty?

          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-AWS-VPC-DNS-RESOLVE',
            severity: :error,
            summary: "Private DNS resolution failed for hostname(s) in VPC '#{vpc_id}': #{unresolved.join(', ')}.",
            suggested_action: 'Create A/AAAA/CNAME records in the VPC-associated Route 53 Private Hosted Zone ' \
                              "or verify Route 53 Resolver forwarding rules for: #{unresolved.join(', ')}.",
            evidence: { 'vpc_id' => vpc_id, 'unresolved_hostnames' => unresolved, 'resolved_hostnames' => resolved }
          )
          diagnostics << diag
          checks << CheckResult.new(
            name: 'private_dns_resolution', status: :failed, confidence: CONFIDENCE_HIGH,
            summary: diag.summary, evidence: diag.evidence, diagnostic: diag
          )
        end

        def resolve_hostname_records(hostname, associated_zones)
          norm_host = hostname.to_s.sub(/\.\z/, '').downcase

          # 1. Route 53 Private Hosted Zone のレコードセットを優先検索
          matching_zone = find_best_matching_zone(norm_host, associated_zones)
          if matching_zone
            r53_records = lookup_route53_records(matching_zone.hosted_zone_id, norm_host)
            return r53_records unless r53_records.empty?
          end

          # 2. 注入されたカスタム DNS リゾルバ（テスト / VPC 内エージェント）
          if @dns_resolver.respond_to?(:call)
            res = Array(@dns_resolver.call(hostname)).compact.map(&:to_s).reject(&:empty?)
            return res unless res.empty?
          end

          # 3. プライベートゾーンに該当する場合は Route 53 で見つからなければ未解決とする
          return [] if matching_zone

          # 4. フォールバックとして標準リゾルバで名前解決可否をチェック
          Resolv.getaddresses(hostname)
        rescue StandardError
          []
        end

        def find_best_matching_zone(norm_host, associated_zones)
          candidates = associated_zones.select do |z|
            zone_name = z.name.to_s.sub(/\.\z/, '').downcase
            norm_host == zone_name || norm_host.end_with?(".#{zone_name}")
          end
          candidates.max_by { |z| z.name.to_s.length }
        end

        def lookup_route53_records(zone_id, norm_host)
          r53 = resolve_route53_client
          return [] unless r53

          resp = r53.list_resource_record_sets(
            hosted_zone_id: zone_id,
            start_record_name: "#{norm_host}.",
            max_items: 20
          )
          Array(resp.resource_record_sets).each do |rrset|
            rr_name = rrset.name.to_s.sub(/\.\z/, '').downcase
            next unless rr_name == norm_host || wildcard_dns_match?(rr_name, norm_host)
            next unless %w[A AAAA CNAME].include?(rrset.type.to_s.upcase)

            vals = Array(rrset.resource_records).map(&:value)
            vals << rrset.alias_target.dns_name if rrset.respond_to?(:alias_target) && rrset.alias_target
            return vals.compact unless vals.empty?
          end
          []
        rescue StandardError
          []
        end

        def wildcard_dns_match?(pattern, host)
          return false unless pattern.start_with?('*.')

          suffix = pattern.delete_prefix('*')
          host.end_with?(suffix) && host.length > suffix.length
        end

        # ------------------------------------------------------------------
        # ルートテーブル・クライアント解決ユーティリティ
        # ------------------------------------------------------------------
        def route_destination(route)
          (route.respond_to?(:destination_cidr_block) && route.destination_cidr_block) ||
            (route.respond_to?(:destination_prefix_list_id) && route.destination_prefix_list_id) ||
            (route.respond_to?(:destination_ipv6_cidr_block) && route.destination_ipv6_cidr_block) ||
            ''
        end

        def route_gateway_id(route)
          (route.respond_to?(:gateway_id) && route.gateway_id).to_s
        end

        def route_state(route)
          (route.respond_to?(:state) && route.state).to_s.downcase
        end

        def route_target(route)
          %i[gateway_id nat_gateway_id transit_gateway_id vpc_peering_connection_id network_interface_id].each do |attr|
            val = route.respond_to?(attr) ? route.public_send(attr) : nil
            return val.to_s if val && !val.to_s.empty?
          end
          'unknown'
        end

        def build_route_signature(routes)
          routes.filter_map do |r|
            next if route_gateway_id(r) == 'local'

            dest = route_destination(r)
            target_kind = classify_route_target(r)
            "#{dest}=>#{target_kind}:#{route_state(r)}"
          end.sort.uniq
        end

        def classify_route_target(route)
          return 'nat' if route.respond_to?(:nat_gateway_id) && route.nat_gateway_id
          return "tgw:#{route.transit_gateway_id}" if route.respond_to?(:transit_gateway_id) && route.transit_gateway_id
          if route.respond_to?(:vpc_peering_connection_id) && route.vpc_peering_connection_id
            return "pcx:#{route.vpc_peering_connection_id}"
          end

          gw = route_gateway_id(route)
          return 'vpce' if gw.start_with?('vpce-')
          return 'igw' if gw.start_with?('igw-')

          gw.empty? ? 'other' : gw
        end

        def subnets_missing_route(rt_by_subnet, cidr:, target_field:, target_id:)
          rt_by_subnet.each_with_object([]) do |(sn_id, rt), missing|
            unless rt
              missing << sn_id
              next
            end

            matched = Array(rt.routes).any? do |r|
              route_destination(r) == cidr &&
                r.respond_to?(target_field) &&
                r.public_send(target_field).to_s == target_id.to_s &&
                route_state(r) == 'active'
            end
            missing << sn_id unless matched
          end
        end

        def peering_dns_resolution_enabled?(conn)
          req_opts = conn.respond_to?(:requester_vpc_info) ? conn.requester_vpc_info&.peering_options : nil
          acc_opts = conn.respond_to?(:accepter_vpc_info) ? conn.accepter_vpc_info&.peering_options : nil
          req_ok = req_opts.respond_to?(:allow_dns_resolution_from_remote_vpc) &&
                   req_opts.allow_dns_resolution_from_remote_vpc
          acc_ok = acc_opts.respond_to?(:allow_dns_resolution_from_remote_vpc) &&
                   acc_opts.allow_dns_resolution_from_remote_vpc
          req_ok && acc_ok
        end

        def resolve_ec2_client
          return @ec2_client if @ec2_client

          require 'aws-sdk-ec2' unless defined?(::Aws::EC2::Client)
          @ec2_client = ::Aws::EC2::Client.new(region: region)
        end

        def resolve_route53_client
          return @route53_client if @route53_client

          require 'aws-sdk-route53' unless defined?(::Aws::Route53::Client)
          @route53_client = ::Aws::Route53::Client.new(region: 'us-east-1')
        rescue LoadError
          nil
        end

        def calculate_overall_confidence(checks, diagnostics)
          return CONFIDENCE_LOW if diagnostics.any? { |d| d.severity == :error }
          return CONFIDENCE_LOW if checks.any? { |c| c.confidence == CONFIDENCE_LOW }
          return CONFIDENCE_MEDIUM if checks.any? { |c| c.confidence == CONFIDENCE_MEDIUM || c.warning? }

          CONFIDENCE_HIGH
        end

        def build_report(target_name:, function_name: nil, vpc_id: nil, subnet_ids: [],
                         checks: [], diagnostics: [], overall_confidence: CONFIDENCE_HIGH)
          Report.new(
            target_name: target_name,
            function_name: function_name,
            vpc_id: vpc_id,
            subnet_ids: subnet_ids,
            checks: checks,
            diagnostics: diagnostics,
            overall_confidence: overall_confidence
          )
        end
      end
    end
  end
end
