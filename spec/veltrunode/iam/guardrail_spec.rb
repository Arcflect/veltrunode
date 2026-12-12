# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'veltrunode/iam'
require 'veltrunode/dsl'

RSpec.describe Veltrunode::IAM::GuardrailEvaluator do
  let(:tmp_dir) { Dir.mktmpdir('veltrunode_guardrails_') }

  after do
    FileUtils.rm_rf(tmp_dir)
  end

  def write_file(rel_path, content)
    abs = File.join(tmp_dir, rel_path)
    FileUtils.mkdir_p(File.dirname(abs))
    File.write(abs, content)
    abs
  end

  describe Veltrunode::IAM::GuardrailPolicy do
    it 'loads Veltrunode YAML guardrail policy files with regions, required_tags, denied_resources, and actions' do
      path = write_file('.veltrunode/guardrails.yml', <<~YAML)
        version: "1.0"
        name: "acme-org-guardrails"
        allowed_regions:
          - ap-northeast-1
          - ap-northeast-3
        required_tags:
          - Owner
          - key: Environment
            allowed_values: [dev, staging, prod]
          - key: CostCenter
            pattern: "^CC-[0-9]{4}$"
        denied_resources:
          - AWS::Lambda::Url
          - efs
        denied_actions:
          - "iam:*"
      YAML

      policy = described_class.load_file(path)

      expect(policy.name).to eq('acme-org-guardrails')
      expect(policy.allowed_regions).to eq(%w[ap-northeast-1 ap-northeast-3])
      expect(policy.required_tags.map(&:key)).to eq(%w[CostCenter Environment Owner])
      expect(policy.denied_resources).to eq(%w[AWS::EFS::* AWS::Lambda::Url])
      expect(policy.denied_actions).to eq(['iam:*'])
      expect(policy.severity).to eq(:error)
    end

    it 'parses native AWS Organizations SCP JSON documents directly' do
      scp_json = JSON.pretty_generate(
        {
          'Version' => '2012-10-17',
          'Statement' => [
            {
              'Sid' => 'DenyRegionsOutsideJapan',
              'Effect' => 'Deny',
              'Action' => '*',
              'Resource' => '*',
              'Condition' => {
                'StringNotEquals' => {
                  'aws:RequestedRegion' => %w[ap-northeast-1 ap-northeast-3]
                }
              }
            },
            {
              'Sid' => 'RequireOwnerTag',
              'Effect' => 'Deny',
              'Action' => 'lambda:CreateFunction',
              'Resource' => '*',
              'Condition' => {
                'Null' => {
                  'aws:RequestTag/Owner' => 'true'
                }
              }
            },
            {
              'Sid' => 'DenyEFSAndFunctionUrls',
              'Effect' => 'Deny',
              'Action' => %w[elasticfilesystem:* lambda:CreateFunctionUrlConfig],
              'Resource' => '*'
            }
          ]
        }
      )
      path = write_file('org-scp.json', scp_json)
      policy = described_class.load_file(path)

      expect(policy.allowed_regions).to eq(%w[ap-northeast-1 ap-northeast-3])
      expect(policy.required_tags.map(&:key)).to eq(['Owner'])
      expect(policy.denied_resources).to include('AWS::EFS::*', 'AWS::Lambda::Url')
      expect(policy.denied_actions).to include('elasticfilesystem:*', 'lambda:CreateFunctionUrlConfig')
    end

    it 'discovers default guardrail files in project directory' do
      expected = write_file('.veltrunode/guardrails.yml', "allowed_regions:\n  - ap-northeast-1\n")
      expect(described_class.discover_default_file(tmp_dir)).to eq(expected)
    end
  end

  describe 'compliance rule evaluation' do
    let(:guardrail_path) do
      write_file('.veltrunode/guardrails.yml', <<~YAML)
        version: "1.0"
        name: "corp-scp-policy"
        allowed_regions:
          - ap-northeast-1
        required_tags:
          - Owner
          - key: CostCenter
            pattern: "^CC-[0-9]{4}$"
          - key: Environment
            allowed_values: [dev, staging, prod]
        denied_resources:
          - AWS::Lambda::Url
          - AWS::EFS::*
        denied_actions:
          - "iam:*"
          - "s3:DeleteBucket"
        allowed_accounts:
          - "123456789012"
        allowed_runtimes:
          - ruby3.3
          - python3.12
      YAML
    end

    it 'reports compliant with zero diagnostics when application satisfies all organization guardrails' do
      app = Veltrunode::DSL.application('compliant-app') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :prod

        defaults do
          tags Owner: 'platform-team', CostCenter: 'CC-1234', Environment: 'prod'
          logs retention_days: 30
        end

        function :api do
          handler 'app.handler'
          runtime 'ruby3.3'
          permit do
            allow actions: ['s3:GetObject'], resources: ['arn:aws:s3:::my-bkt/*']
          end
        end
      end

      report = described_class.evaluate_application(app, guardrails_path: guardrail_path)
      expect(report).to be_compliant
      expect(report.diagnostics).to be_empty
      expect(report.checked_resources).not_to be_empty
    end

    it 'detects region, tag, prohibited resource, denied action, account, and runtime violations' do
      app = Veltrunode::DSL.application('non-compliant-app') do
        aws region: 'us-east-1', account: '999999999999'
        stage :dev

        defaults do
          tags CostCenter: 'INVALID', Environment: 'sandbox'
        end

        efs_mount :shared_fs do
          local_path '/mnt/data'
          managed_file_system subnet_ids: ['subnet-12345678'], security_group_ids: ['sg-12345678']
        end

        function :public_api do
          handler 'api.handler'
          runtime 'nodejs18.x'
          function_url auth_type: :none
          mount :shared_fs
          permit do
            allow actions: ['iam:CreateUser', 's3:DeleteBucket'], resources: ['*']
          end
        end
      end

      report = described_class.evaluate_application(app, guardrails_path: guardrail_path)
      expect(report).not_to be_compliant

      codes = report.diagnostics.map(&:code)
      expect(codes).to include(
        'VLT-IAM-SCP-REGION',
        'VLT-IAM-SCP-ACCOUNT',
        'VLT-IAM-SCP-TAG',
        'VLT-IAM-SCP-RESOURCE',
        'VLT-IAM-SCP-ACTION',
        'VLT-IAM-SCP-RUNTIME'
      )

      # All violations carry policy_violation flag and non-empty suggested_action
      expect(report.diagnostics).to all(satisfy { |d| d.severity == :error })
      expect(report.diagnostics).to all(satisfy { |d| d.evidence['policy_violation'] == true })
      expect(report.diagnostics).to all(satisfy { |d| !d.suggested_action.to_s.strip.empty? })

      # Region details
      region_diag = report.diagnostics.find { |d| d.code == 'VLT-IAM-SCP-REGION' }
      expect(region_diag.summary).to include('us-east-1')
      expect(region_diag.suggested_action).to include('ap-northeast-1')

      # Tag details (missing Owner + invalid CostCenter + invalid Environment)
      tag_diags = report.diagnostics.select { |d| d.code == 'VLT-IAM-SCP-TAG' }
      expect(tag_diags.size).to eq(3)
      expect(tag_diags.map { |d| d.evidence['missing_tag'] || d.evidence['tag'] }).to contain_exactly(
        'Owner', 'CostCenter', 'Environment'
      )

      # Prohibited resource details (AWS::Lambda::Url and AWS::EFS::FileSystem)
      res_diags = report.diagnostics.select { |d| d.code == 'VLT-IAM-SCP-RESOURCE' }
      expect(res_diags.map { |d| d.evidence['resource_type'] }).to include(
        'AWS::Lambda::Url',
        'AWS::EFS::FileSystem'
      )
    end

    it 'emits VLT-IAM-SCP-FILE when explicitly specified guardrail file does not exist' do
      app = Veltrunode::DSL.application('missing-file-app') do
        aws region: 'ap-northeast-1'
      end

      report = described_class.evaluate_application(app, guardrails_path: File.join(tmp_dir, 'missing.yml'))
      expect(report).not_to be_compliant
      expect(report.diagnostics.first.code).to eq('VLT-IAM-SCP-FILE')
      expect(report.diagnostics.first.evidence['policy_violation']).to be true
    end

    it 'supports warning-only enforcement mode when configured' do
      warn_path = write_file('warn-guardrails.yml', <<~YAML)
        name: "advisory-guardrails"
        enforcement: warning
        allowed_regions:
          - ap-northeast-1
      YAML

      app = Veltrunode::DSL.application('warn-app') do
        aws region: 'us-west-2'
      end

      report = described_class.evaluate_application(app, guardrails_path: warn_path)
      expect(report).to be_compliant
      expect(report.warnings_count).to eq(1)
      expect(report.diagnostics.first.severity).to eq(:warning)
      expect(report.diagnostics.first.code).to eq('VLT-IAM-SCP-REGION')
    end
  end
end
