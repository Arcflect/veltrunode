# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'stringio'
require 'tmpdir'
require 'veltrunode'

RSpec.describe Veltrunode::AWS::Inspectors::VpcInspector do
  let(:vpc_id) { 'vpc-0123456789abcdef0' }
  let(:subnet_a) do
    double('Subnet', subnet_id: 'subnet-aaa111', vpc_id: vpc_id, state: 'available',
                     availability_zone: 'ap-northeast-1a')
  end
  let(:subnet_b) do
    double('Subnet', subnet_id: 'subnet-bbb222', vpc_id: vpc_id, state: 'available',
                     availability_zone: 'ap-northeast-1c')
  end

  def build_route(dest:, state: 'active', gateway_id: nil, nat_gateway_id: nil, peering_id: nil, tgw_id: nil)
    double(
      'Route',
      destination_cidr_block: dest,
      destination_prefix_list_id: nil,
      destination_ipv6_cidr_block: nil,
      state: state,
      gateway_id: gateway_id,
      nat_gateway_id: nat_gateway_id,
      vpc_peering_connection_id: peering_id,
      transit_gateway_id: tgw_id,
      network_interface_id: nil
    )
  end

  def build_rt(id:, subnet_id: nil, main: false, routes: [])
    assoc = double('Assoc', subnet_id: subnet_id, main: main)
    double('RouteTable', route_table_id: id, associations: [assoc], routes: routes)
  end

  def build_endpoint(id:, service_name:, type: 'Interface', state: 'available',
                     route_table_ids: [], private_dns_enabled: true)
    double(
      'VpcEndpoint',
      vpc_endpoint_id: id,
      service_name: service_name,
      vpc_endpoint_type: type,
      state: state,
      route_table_ids: route_table_ids,
      private_dns_enabled: private_dns_enabled
    )
  end

  def build_healthy_application
    Veltrunode::DSL.application('corp-rds-api') do
      aws region: 'ap-northeast-1', account: '123456789012'
      stage :prod

      vpc :corp_network do
        vpc_id 'vpc-0123456789abcdef0'
        subnets 'subnet-aaa111', 'subnet-bbb222'
        security_groups 'sg-0123456789abcdef0'
        endpoints :s3, :ecr, :logs
        peering 'pcx-11111111', destination_cidr: '10.20.0.0/16', dns_resolution: true
        transit_gateway 'tgw-22222222', destination_cidrs: ['10.30.0.0/16']
        private_dns enable_dns_support: true,
                    enable_dns_hostnames: true,
                    hosted_zones: ['internal.corp.local'],
                    hostnames: ['rds-primary.internal.corp.local']
      end

      function :api do
        handler 'functions/api.handler'
        runtime 'ruby3.3'
        vpc :corp_network
      end
    end
  end

  def build_healthy_clients
    ec2 = double('EC2Client')
    r53 = double('Route53Client')

    routes_a = [
      build_route(dest: '10.0.0.0/16', gateway_id: 'local'),
      build_route(dest: '0.0.0.0/0', nat_gateway_id: 'nat-aaa'),
      build_route(dest: '10.20.0.0/16', peering_id: 'pcx-11111111'),
      build_route(dest: '10.30.0.0/16', tgw_id: 'tgw-22222222')
    ]
    routes_b = [
      build_route(dest: '10.0.0.0/16', gateway_id: 'local'),
      build_route(dest: '0.0.0.0/0', nat_gateway_id: 'nat-bbb'),
      build_route(dest: '10.20.0.0/16', peering_id: 'pcx-11111111'),
      build_route(dest: '10.30.0.0/16', tgw_id: 'tgw-22222222')
    ]
    rt_a = build_rt(id: 'rtb-aaa', subnet_id: 'subnet-aaa111', routes: routes_a)
    rt_b = build_rt(id: 'rtb-bbb', subnet_id: 'subnet-bbb222', routes: routes_b)

    allow(ec2).to receive(:describe_subnets).and_return(double(subnets: [subnet_a, subnet_b]))
    allow(ec2).to receive(:describe_route_tables).and_return(double(route_tables: [rt_a, rt_b]))

    peering_opts = double(allow_dns_resolution_from_remote_vpc: true)
    peering_conn = double(
      vpc_peering_connection_id: 'pcx-11111111',
      status: double(code: 'active'),
      requester_vpc_info: double(peering_options: peering_opts),
      accepter_vpc_info: double(peering_options: peering_opts)
    )
    allow(ec2).to receive(:describe_vpc_peering_connections)
      .and_return(double(vpc_peering_connections: [peering_conn]))

    tgw_att = double(transit_gateway_id: 'tgw-22222222', state: 'available')
    allow(ec2).to receive(:describe_transit_gateway_attachments)
      .and_return(double(transit_gateway_attachments: [tgw_att]))

    endpoints = [
      build_endpoint(id: 'vpce-s3', service_name: 'com.amazonaws.ap-northeast-1.s3',
                     type: 'Gateway', route_table_ids: %w[rtb-aaa rtb-bbb]),
      build_endpoint(id: 'vpce-ecr-api', service_name: 'com.amazonaws.ap-northeast-1.ecr.api'),
      build_endpoint(id: 'vpce-ecr-dkr', service_name: 'com.amazonaws.ap-northeast-1.ecr.dkr'),
      build_endpoint(id: 'vpce-logs', service_name: 'com.amazonaws.ap-northeast-1.logs')
    ]
    allow(ec2).to receive(:describe_vpc_endpoints).and_return(double(vpc_endpoints: endpoints))

    allow(ec2).to receive(:describe_vpc_attribute).with(vpc_id: vpc_id, attribute: 'enableDnsSupport')
                                                  .and_return(double(enable_dns_support: double(value: true)))
    allow(ec2).to receive(:describe_vpc_attribute).with(vpc_id: vpc_id, attribute: 'enableDnsHostnames')
                                                  .and_return(double(enable_dns_hostnames: double(value: true)))

    zone = double(hosted_zone_id: 'Z123456', name: 'internal.corp.local.')
    allow(r53).to receive(:list_hosted_zones_by_vpc).and_return(double(hosted_zone_summaries: [zone]))
    rrset = double(
      name: 'rds-primary.internal.corp.local.',
      type: 'A',
      resource_records: [double(value: '10.20.1.50')],
      alias_target: nil
    )
    allow(r53).to receive(:list_resource_record_sets).and_return(double(resource_record_sets: [rrset]))

    [ec2, r53]
  end

  describe 'healthy VPC, PrivateLink, peering, TGW, and private DNS verification' do
    it 'passes all checks with HIGH confidence and compiles Function VpcConfig from vpc helper' do
      app = build_healthy_application
      ec2, r53 = build_healthy_clients

      # CloudFormation compilation resolves vpc :corp_network into VpcConfig
      template = Veltrunode::Compiler::CloudFormation.compile(app)
      vpc_cfg = template.dig('Resources', 'ApiFunction', 'Properties', 'VpcConfig')
      expect(vpc_cfg['SubnetIds']).to eq(%w[subnet-aaa111 subnet-bbb222])
      expect(vpc_cfg['SecurityGroupIds']).to eq(['sg-0123456789abcdef0'])

      report = described_class.inspect(app, ec2_client: ec2, route53_client: r53)

      expect(report).to be_success
      expect(report.overall_confidence).to eq('HIGH')
      expect(report.diagnostics).to be_empty
      expect(report.checks.map(&:name)).to include(
        'subnets_and_vpc',
        'route_tables',
        'peering_pcx-11111111',
        'transit_gateway_tgw-22222222',
        'vpc_endpoints',
        'private_dns'
      )
      expect(report.checks).to all(be_passed)
    end
  end

  describe 'route table consistency anomalies' do
    it 'detects blackhole routes, direct IGW routes, and asymmetric subnet route tables' do
      app = build_healthy_application
      ec2, r53 = build_healthy_clients

      rt_a = build_rt(
        id: 'rtb-aaa',
        subnet_id: 'subnet-aaa111',
        routes: [
          build_route(dest: '10.0.0.0/16', gateway_id: 'local'),
          build_route(dest: '0.0.0.0/0', gateway_id: 'igw-99999'),
          build_route(dest: '10.20.0.0/16', peering_id: 'pcx-11111111', state: 'blackhole')
        ]
      )
      rt_b = build_rt(
        id: 'rtb-bbb',
        subnet_id: 'subnet-bbb222',
        routes: [
          build_route(dest: '10.0.0.0/16', gateway_id: 'local'),
          build_route(dest: '0.0.0.0/0', nat_gateway_id: 'nat-bbb'),
          build_route(dest: '10.20.0.0/16', peering_id: 'pcx-11111111', state: 'active')
        ]
      )
      allow(ec2).to receive(:describe_route_tables).and_return(double(route_tables: [rt_a, rt_b]))

      report = described_class.inspect(app, ec2_client: ec2, route53_client: r53)
      codes = report.diagnostics.map(&:code)

      expect(report).not_to be_success
      expect(codes).to include(
        'VLT-AWS-VPC-ROUTE-BLACKHOLE',
        'VLT-AWS-VPC-ROUTE-IGW',
        'VLT-AWS-VPC-ROUTE-MISMATCH',
        'VLT-AWS-VPC-PEERING',
        'VLT-AWS-VPC-TGW'
      )
    end
  end

  describe 'VPC endpoints (S3, ECR, CloudWatch Logs) validation' do
    it 'detects missing endpoints, unassociated Gateway route tables, and disabled PrivateLink DNS' do
      app = build_healthy_application
      ec2, r53 = build_healthy_clients

      endpoints = [
        # S3 Gateway is missing rtb-bbb
        build_endpoint(id: 'vpce-s3', service_name: 'com.amazonaws.ap-northeast-1.s3',
                       type: 'Gateway', route_table_ids: ['rtb-aaa']),
        # ECR API has private_dns_enabled=false
        build_endpoint(id: 'vpce-ecr-api', service_name: 'com.amazonaws.ap-northeast-1.ecr.api',
                       private_dns_enabled: false)
        # ecr.dkr and logs are completely missing
      ]
      allow(ec2).to receive(:describe_vpc_endpoints).and_return(double(vpc_endpoints: endpoints))

      report = described_class.inspect(app, ec2_client: ec2, route53_client: r53)
      codes = report.diagnostics.map(&:code)

      expect(report).not_to be_success
      expect(codes).to include(
        'VLT-AWS-VPC-ENDPOINT-MISSING',
        'VLT-AWS-VPC-ENDPOINT-ROUTE',
        'VLT-AWS-VPC-ENDPOINT-DNS'
      )

      missing_diag = report.diagnostics.find { |d| d.code == 'VLT-AWS-VPC-ENDPOINT-MISSING' }
      expect(missing_diag.evidence['missing_endpoints']).to include(
        'com.amazonaws.ap-northeast-1.ecr.dkr',
        'com.amazonaws.ap-northeast-1.logs'
      )
    end
  end

  describe 'private DNS resolution checks' do
    it 'detects disabled VPC DNS attributes, unassociated Private Hosted Zone, and unresolved hostnames' do
      app = build_healthy_application
      ec2, r53 = build_healthy_clients

      allow(ec2).to receive(:describe_vpc_attribute).with(vpc_id: vpc_id, attribute: 'enableDnsHostnames')
                                                    .and_return(double(enable_dns_hostnames: double(value: false)))
      allow(r53).to receive(:list_hosted_zones_by_vpc).and_return(double(hosted_zone_summaries: []))

      report = described_class.inspect(
        app,
        ec2_client: ec2,
        route53_client: r53,
        dns_resolver: ->(_host) { [] }
      )
      codes = report.diagnostics.map(&:code)

      expect(report).not_to be_success
      expect(codes).to include(
        'VLT-AWS-VPC-DNS-ATTRIBUTE',
        'VLT-AWS-VPC-DNS-ZONE',
        'VLT-AWS-VPC-DNS-RESOLVE'
      )
    end
  end

  describe 'static validation and CLI integration (veltrunode vpc verify)' do
    it 'emits VLT-REF-001 for unknown vpc helper reference and VLT-DSL-VPC-001 for invalid CIDR' do
      app = Veltrunode::DSL.application('bad-vpc-dsl') do
        aws region: 'ap-northeast-1'
        vpc :net do
          subnets 'subnet-111'
          peering 'pcx-123', destination_cidr: 'not-a-cidr'
        end
        function :api do
          handler 'app.handler'
          runtime 'ruby3.3'
          vpc :nonexistent_vpc
        end
      end

      diags = Veltrunode::Validation::Engine.run(app)
      expect(diags.map(&:code)).to include('VLT-REF-001', 'VLT-DSL-VPC-001')
    end

    it 'runs veltrunode vpc verify in both text and JSON formats and documents command in help' do
      Dir.mktmpdir('veltrunode_vpc_cli_') do |dir|
        vf = File.join(dir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application('vpc-cli-app') do
            aws region: 'ap-northeast-1'
            vpc :corp do
              vpc_id 'vpc-0123456789abcdef0'
              subnets 'subnet-aaa111', 'subnet-bbb222'
              endpoints :s3, :ecr, :logs
            end
            function :api do
              handler 'app.handler'
              runtime 'ruby3.3'
              vpc :corp
            end
          end
        RUBY

        ok_report = described_class::Report.new(
          target_name: 'corp',
          function_name: 'api',
          vpc_id: vpc_id,
          subnet_ids: %w[subnet-aaa111 subnet-bbb222],
          checks: [
            described_class::CheckResult.new(
              name: 'vpc_endpoints',
              status: :passed,
              confidence: 'HIGH',
              summary: 'All required endpoints (s3, ecr.api, ecr.dkr, logs) are available.'
            )
          ],
          diagnostics: []
        )
        allow(described_class).to receive(:inspect).and_return(ok_report)

        stdout = StringIO.new
        orig_out = $stdout
        code = nil
        begin
          $stdout = stdout
          code = Veltrunode::CLI::Router.run(['vpc', 'verify', '--file', vf])
        ensure
          $stdout = orig_out
        end

        expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
        expect(stdout.string).to include('Veltrunode VPC & PrivateLink Verification Report')
        expect(stdout.string).to include('[PASSED]')

        stdout.truncate(0)
        stdout.rewind
        begin
          $stdout = stdout
          code = Veltrunode::CLI::Router.run(['vpc', 'verify', '--file', vf, '--format', 'json'])
        ensure
          $stdout = orig_out
        end

        expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
        parsed = JSON.parse(stdout.string)
        expect(parsed['status']).to eq('success')
        expect(parsed.dig('data', 'vpc_id')).to eq(vpc_id)

        stdout.truncate(0)
        stdout.rewind
        begin
          $stdout = stdout
          Veltrunode::CLI::Router.run(['--help'])
        ensure
          $stdout = orig_out
        end
        expect(stdout.string).to include('vpc verify [NAME]')
      end
    end
  end
end
