# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'veltrunode/dsl'
require 'veltrunode/compiler/cloudformation'
require 'veltrunode/compiler/manifest'

RSpec.describe 'Multi-stack CloudFormation Compilation (Export / ImportValue)' do
  let(:application) do
    Veltrunode::DSL.application('enterprise-app') do
      aws region: 'ap-northeast-1', account: '123456789012'
      stage :prod

      stack :network do
        managed_file_system :shared_storage do
          vpc_id ref(:vpc_id)
          subnet_ids [ref(:private_subnet_a), ref(:private_subnet_b)]
          local_path '/mnt/shared'
        end

        export :private_subnet_a_id, value: ref(:private_subnet_a), description: 'Primary private subnet ID'
        export :custom_endpoint, value: 'https://internal.example.com', export_name: 'EnterpriseCustomEndpoint'
      end

      stack :app, depends_on: :network do
        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
          vpc_reference subnet_ids: [import_value(:network, :private_subnet_a_id)],
                        security_group_ids: [import_value(:network, :shared_storage_lambda_security_group_id)]
          efs_mount :shared_storage,
                    access_point_arn: import_value(:network, :shared_storage_access_point_arn),
                    local_path: '/mnt/shared'
          environment EFS_AP_ARN: import_value(:network, :shared_storage_access_point_arn),
                      CUSTOM_ENDPOINT: import_value(:network, :custom_endpoint)
        end
      end
    end
  end

  it 'compiles stacks in topological order with matching Export and Fn::ImportValue names' do
    templates = Veltrunode::Compiler::CloudFormation.compile_stacks(application)

    expect(templates.keys).to eq(%w[network app])

    net_tpl = templates['network']
    app_tpl = templates['app']

    # Network stack exports both auto-generated EFS/SG outputs and explicit custom exports
    expect(net_tpl['Resources']).to have_key('SharedStorageFileSystem')
    expect(net_tpl['Resources']).to have_key('SharedStorageAccessPoint')
    expect(net_tpl['Resources']).to have_key('SharedStorageLambdaSecurityGroup')

    expect(net_tpl['Outputs']['SharedStorageAccessPointArn']['Export']).to eq(
      { 'Name' => { 'Fn::Sub' => '${AWS::StackName}-SharedStorageAccessPointArn' } }
    )
    expect(net_tpl['Outputs']['SharedStorageLambdaSecurityGroupId']['Export']).to eq(
      { 'Name' => { 'Fn::Sub' => '${AWS::StackName}-SharedStorageLambdaSecurityGroupId' } }
    )
    expect(net_tpl['Outputs']['PrivateSubnetAId']).to include(
      'Description' => 'Primary private subnet ID',
      'Value' => { 'Ref' => 'PrivateSubnetA' },
      'Export' => { 'Name' => { 'Fn::Sub' => '${AWS::StackName}-PrivateSubnetAId' } }
    )
    expect(net_tpl['Outputs']['CustomEndpoint']['Export']).to eq({ 'Name' => 'EnterpriseCustomEndpoint' })
    expect(net_tpl['Parameters']).to have_key('PrivateSubnetA')

    # App stack resolves cross-stack refs to deterministic Fn::ImportValue expressions
    api_props = app_tpl['Resources']['ApiFunction']['Properties']
    expect(api_props['VpcConfig']['SubnetIds']).to eq(
      [{ 'Fn::ImportValue' => 'enterprise-app-prod-network-PrivateSubnetAId' }]
    )
    expect(api_props['VpcConfig']['SecurityGroupIds']).to eq(
      [{ 'Fn::ImportValue' => 'enterprise-app-prod-network-SharedStorageLambdaSecurityGroupId' }]
    )
    expect(api_props['FileSystemConfigs']).to eq(
      [
        {
          'Arn' => { 'Fn::ImportValue' => 'enterprise-app-prod-network-SharedStorageAccessPointArn' },
          'LocalMountPath' => '/mnt/shared'
        }
      ]
    )
    expect(api_props['Environment']['Variables']).to eq(
      {
        'CUSTOM_ENDPOINT' => { 'Fn::ImportValue' => 'EnterpriseCustomEndpoint' },
        'EFS_AP_ARN' => { 'Fn::ImportValue' => 'enterprise-app-prod-network-SharedStorageAccessPointArn' }
      }
    )
  end

  it 'records stacks, deploy_order, and destroy_order in compiled manifest' do
    manifest = Veltrunode::Compiler::Manifest.to_h(application: application)

    expect(manifest['deploy_order']).to eq(%w[network app])
    expect(manifest['destroy_order']).to eq(%w[app network])
    expect(manifest['stacks'].map { |s| s['name'] }).to eq(%w[network app])
    expect(manifest['stacks'].first['stack_name']).to eq('enterprise-app-prod-network')
    expect(manifest['stacks'].last['stack_name']).to eq('enterprise-app-prod-app')
    expect(manifest['stacks'].last['imports']).not_to be_empty
  end
end
