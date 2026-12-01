# frozen_string_literal: true

require 'spec_helper'
require 'veltrunode/dsl'
require 'veltrunode/compiler/cloudformation'

RSpec.describe Veltrunode::Compiler::CloudFormation::CodeDeployCompiler do
  describe 'CloudFormation compilation with TemplateCompiler' do
    it 'generates AWS::CodeDeploy::Application, DeploymentGroup, ServiceRole, Version, and Alias with Alarm rollback' do
      app = Veltrunode.application 'payments-api' do
        aws region: 'ap-northeast-1', artifact_bucket: 'payments-artifacts'
        stage :prod
        runtime ruby: '3.3'

        function :charge, deployment_preference: {
          type: 'Canary10Percent5Minutes',
          alarms: [:errors, :duration, 'ExternalLatencyAlarm', ref(:custom_alarm)],
          hooks: { pre_traffic: :smoke_test }
        } do
          handler 'charge.handler'
          alarms do
            errors threshold: 1
            duration threshold_ratio: 0.8
          end
        end

        function :smoke_test do
          handler 'smoke.handler'
        end
      end

      template = Veltrunode::Compiler::CloudFormation.compile(app)
      resources = template['Resources']

      # 1. AWS::CodeDeploy::Application
      cd_app = resources['ServerlessDeploymentApplication']
      expect(cd_app).not_to be_nil
      expect(cd_app['Type']).to eq('AWS::CodeDeploy::Application')
      expect(cd_app['Properties']).to eq('ComputePlatform' => 'Lambda')

      # 2. AWS::IAM::Role (CodeDeployServiceRole)
      cd_role = resources['CodeDeployServiceRole']
      expect(cd_role).not_to be_nil
      expect(cd_role['Type']).to eq('AWS::IAM::Role')
      expect(cd_role['Properties']['ManagedPolicyArns']).to include(
        'arn:aws:iam::aws:policy/service-role/AWSCodeDeployRoleForLambda'
      )
      hook_stmt = cd_role['Properties']['Policies'].first['PolicyDocument']['Statement'].first
      expect(hook_stmt['Action']).to eq(['lambda:InvokeFunction'])
      expect(hook_stmt['Resource']).to eq([{ 'Fn::GetAtt' => %w[SmokeTestFunction Arn] }])

      # 3. AWS::Lambda::Version & AWS::Lambda::Alias with UpdatePolicy
      version_res = resources['ChargeFunctionVersion']
      expect(version_res['Type']).to eq('AWS::Lambda::Version')
      expect(version_res['DeletionPolicy']).to eq('Retain')
      expect(version_res['Properties']['FunctionName']).to eq('Ref' => 'ChargeFunction')

      alias_res = resources['ChargeFunctionAliasLive']
      expect(alias_res['Type']).to eq('AWS::Lambda::Alias')
      expect(alias_res['Properties']).to eq(
        'FunctionName' => { 'Ref' => 'ChargeFunction' },
        'FunctionVersion' => { 'Fn::GetAtt' => %w[ChargeFunctionVersion Version] },
        'Name' => 'live'
      )
      expect(alias_res['UpdatePolicy']['CodeDeployLambdaAliasUpdate']).to eq(
        'ApplicationName' => { 'Ref' => 'ServerlessDeploymentApplication' },
        'BeforeAllowTrafficHook' => { 'Ref' => 'SmokeTestFunction' },
        'DeploymentGroupName' => { 'Ref' => 'ChargeFunctionDeploymentGroup' }
      )

      # 4. AWS::CodeDeploy::DeploymentGroup with CloudWatch Alarm rollback
      dg = resources['ChargeFunctionDeploymentGroup']
      expect(dg).not_to be_nil
      expect(dg['Type']).to eq('AWS::CodeDeploy::DeploymentGroup')
      dg_props = dg['Properties']
      expect(dg_props['ApplicationName']).to eq('Ref' => 'ServerlessDeploymentApplication')
      expect(dg_props['DeploymentConfigName']).to eq('CodeDeployDefault.LambdaCanary10Percent5Minutes')
      expect(dg_props['DeploymentStyle']).to eq(
        'DeploymentOption' => 'WITH_TRAFFIC_CONTROL',
        'DeploymentType' => 'BLUE_GREEN'
      )
      expect(dg_props['ServiceRoleArn']).to eq('Fn::GetAtt' => %w[CodeDeployServiceRole Arn])

      # AutoRollbackConfiguration linked to alarms
      expect(dg_props['AutoRollbackConfiguration']).to eq(
        'Enabled' => true,
        'Events' => %w[DEPLOYMENT_FAILURE DEPLOYMENT_STOP_ON_ALARM DEPLOYMENT_STOP_ON_REQUEST]
      )

      # AlarmConfiguration
      expect(dg_props['AlarmConfiguration']).to eq(
        'Alarms' => [
          { 'Name' => { 'Ref' => 'ChargeFunctionErrorsAlarm' } },
          { 'Name' => { 'Ref' => 'ChargeFunctionDurationAlarm' } },
          { 'Name' => 'ExternalLatencyAlarm' },
          { 'Name' => { 'Ref' => 'CustomAlarm' } }
        ],
        'Enabled' => true,
        'IgnorePollAlarmFailure' => false
      )

      # Parameter auto-registration for ref(:custom_alarm)
      expect(template['Parameters']).to have_key('CustomAlarm')

      # Outputs
      expect(template['Outputs']).to have_key('ChargeFunctionAliasLiveArn')
      expect(template['Outputs']).to have_key('ChargeFunctionDeploymentGroup')

      # Non-canary function should not have CodeDeploy resources
      expect(resources).not_to have_key('SmokeTestFunctionDeploymentGroup')
      expect(resources).not_to have_key('SmokeTestFunctionVersion')
    end

    it 'supports custom CodeDeploy service role without generating managed CodeDeployServiceRole' do
      app = Veltrunode.application 'custom-role-canary' do
        aws region: 'ap-northeast-1'
        runtime ruby: '3.3'

        function :api do
          handler 'api.handler'
          deployment_preference do
            type 'Linear10PercentEvery1Minute'
            role 'arn:aws:iam::123456789012:role/MyCodeDeployRole'
            auto_rollback false
          end
        end
      end

      template = Veltrunode::Compiler::CloudFormation.compile(app)
      resources = template['Resources']

      expect(resources).not_to have_key('CodeDeployServiceRole')
      dg_props = resources['ApiFunctionDeploymentGroup']['Properties']
      expect(dg_props['DeploymentConfigName']).to eq('CodeDeployDefault.LambdaLinear10PercentEvery1Minute')
      expect(dg_props['ServiceRoleArn']).to eq('arn:aws:iam::123456789012:role/MyCodeDeployRole')
      expect(dg_props['AutoRollbackConfiguration']).to eq('Enabled' => false)
      expect(dg_props).not_to have_key('AlarmConfiguration')
    end

    it 'does not generate any CodeDeploy resources when no function configures deployment_preference' do
      app = Veltrunode.application 'plain-app' do
        aws region: 'ap-northeast-1'
        runtime ruby: '3.3'

        function :hello do
          handler 'hello.handler'
        end
      end

      template = Veltrunode::Compiler::CloudFormation.compile(app)
      resources = template['Resources']

      expect(resources).not_to have_key('ServerlessDeploymentApplication')
      expect(resources).not_to have_key('CodeDeployServiceRole')
    end
  end
end
