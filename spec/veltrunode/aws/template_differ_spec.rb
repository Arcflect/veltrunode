# frozen_string_literal: true

require 'spec_helper'
require 'veltrunode/dsl'
require 'veltrunode/aws/template_differ'

RSpec.describe Veltrunode::AWS::TemplateDiffer do
  let(:application) do
    Veltrunode::DSL.application('billing-api') do
      aws region: 'ap-northeast-1'
      stage :prod

      function :api do
        handler 'api.handler'
        runtime 'ruby3.3'
        memory 512
        timeout 30
      end

      function :worker do
        handler 'worker.handler'
        runtime 'ruby3.3'
        memory 256
      end
    end
  end

  let(:cfn_client) { double('CloudFormationClient') }

  describe '.diff' do
    it 'fetches deployed template, normalizes JSON/YAML, and extracts colored unified diff and resource summary' do
      # デプロイ済みテンプレートを JSON かつキー順バラバラで返す（正規化を検証）
      local_tpl = Veltrunode::Compiler::CloudFormation.compile(application)
      remote_tpl = Marshal.load(Marshal.dump(local_tpl))
      remote_tpl['Resources']['ApiFunction']['Properties']['MemorySize'] = 256
      remote_tpl['Resources'].delete('WorkerFunction')
      remote_tpl['Resources'].delete('WorkerFunctionRole')
      remote_tpl['Resources'].delete('WorkerFunctionLogGroup')
      remote_tpl['Resources']['LegacyCleanupFunction'] = {
        'Type' => 'AWS::Lambda::Function',
        'Properties' => { 'FunctionName' => 'legacy' }
      }

      expect(cfn_client).to receive(:get_template)
        .with(stack_name: 'billing-api-prod', template_stage: 'Original')
        .and_return(double(template_body: JSON.generate(remote_tpl)))

      result = described_class.diff(application: application, cfn_client: cfn_client)

      expect(result.remote_exists?).to be true
      expect(result.has_changes?).to be true
      expect(result.added_resources).to include('WorkerFunction')
      expect(result.removed_resources).to eq(['LegacyCleanupFunction'])
      expect(result.modified_resources).to eq(['ApiFunction'])
      expect(result.added_lines).to be > 0
      expect(result.removed_lines).to be > 0

      # Unified diff content
      expect(result.unified_diff).to include('--- deployed/billing-api-prod.yml')
      expect(result.unified_diff).to include('+++ local/billing-api-prod.yml')
      expect(result.unified_diff).to include('-      MemorySize: 256')
      expect(result.unified_diff).to include('+      MemorySize: 512')

      # Colored diff highlights deletions in red, additions in green, and inline value changes
      expect(result.colored_diff).to include("\e[31m-")
      expect(result.colored_diff).to include("\e[32m+")
      expect(result.colored_diff).to include("\e[1;31;4m256\e[0m")
      expect(result.colored_diff).to include("\e[1;32;4m512\e[0m")
      expect(result.colored_diff).to include("\e[36m@@ ")
    end

    it 'reports no changes when deployed template matches local compiled template semantically' do
      local_tpl = Veltrunode::Compiler::CloudFormation.compile(application)

      allow(cfn_client).to receive(:get_template)
        .and_return(double(template_body: JSON.generate(local_tpl)))

      result = described_class.diff(application: application, cfn_client: cfn_client)

      expect(result.remote_exists?).to be true
      expect(result.has_changes?).to be false
      expect(result.added_lines).to eq(0)
      expect(result.removed_lines).to eq(0)
      expect(result.unified_diff).to eq('')
      expect(result.colored_diff).to eq('')
    end

    it 'treats a non-existent stack as a new stack with all local resources added' do
      allow(cfn_client).to receive(:get_template)
        .and_raise(StandardError, 'Stack with id billing-api-prod does not exist')

      result = described_class.diff(application: application, cfn_client: cfn_client)

      expect(result.remote_exists?).to be false
      expect(result.has_changes?).to be true
      expect(result.removed_lines).to eq(0)
      expect(result.added_lines).to be > 0
      expect(result.added_resources).to include('ApiFunction', 'WorkerFunction')
      expect(result.unified_diff).to include('--- /dev/null (new stack)')
      expect(result.colored_diff).to include("\e[32m+")
    end

    it 'raises TemplateDiffError on unexpected AWS API errors' do
      allow(cfn_client).to receive(:get_template).and_raise(StandardError, 'AccessDeniedException')

      expect do
        described_class.diff(application: application, cfn_client: cfn_client)
      end.to raise_error(Veltrunode::AWS::TemplateDiffError, /Failed to fetch deployed template/)
    end
  end
end
