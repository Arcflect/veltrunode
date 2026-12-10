# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'veltrunode/cli'
require 'veltrunode/dsl'

RSpec.describe 'veltrunode diff CLI command' do
  let(:stdout) { StringIO.new }
  let(:stderr) { StringIO.new }
  let(:application) do
    Veltrunode::DSL.application('billing-api') do
      aws region: 'ap-northeast-1'
      stage :prod

      function :api do
        handler 'api.handler'
        runtime 'ruby3.3'
        memory 512
      end
    end
  end

  let(:diff_result_with_changes) do
    Veltrunode::AWS::TemplateDiffResult.new(
      stack_name: 'billing-api-prod',
      remote_exists: true,
      has_changes: true,
      added_lines: 2,
      removed_lines: 1,
      added_resources: ['WorkerFunction'],
      removed_resources: ['LegacyFunction'],
      modified_resources: ['ApiFunction'],
      hunks: [
        Veltrunode::Compiler::UnifiedDiff::Hunk.new(
          old_start: 10,
          old_count: 3,
          new_start: 10,
          new_count: 4,
          lines: [
            [:equal, '    Properties:'],
            [:delete, '      MemorySize: 256'],
            [:insert, '      MemorySize: 512'],
            [:insert, '      Timeout: 30']
          ]
        )
      ],
      unified_diff: "--- deployed/billing-api-prod.yml\n+++ local/billing-api-prod.yml\n" \
                    "@@ -10,3 +10,4 @@\n     Properties:\n-      MemorySize: 256\n" \
                    "+      MemorySize: 512\n+      Timeout: 30\n",
      colored_diff: "\e[1m--- deployed/billing-api-prod.yml\e[0m\n\e[1m+++ local/billing-api-prod.yml\e[0m\n" \
                    "\e[36m@@ -10,3 +10,4 @@\e[0m\n     Properties:\n" \
                    "\e[31m-      MemorySize: \e[1;31;4m256\e[0m\e[31m\e[0m\n" \
                    "\e[32m+      MemorySize: \e[1;32;4m512\e[0m\e[32m\e[0m\n" \
                    "\e[32m+      Timeout: 30\e[0m\n"
    )
  end

  let(:diff_result_no_changes) do
    Veltrunode::AWS::TemplateDiffResult.new(
      stack_name: 'billing-api-prod',
      remote_exists: true,
      has_changes: false
    )
  end

  before do
    allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
    allow($stdout).to receive(:print) { |val| stdout.print(val) }
    allow($stdout).to receive(:flush)
    allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
    allow(Veltrunode::SettingsLoader).to receive(:load).and_return(application)
  end

  def run_cli(args)
    stdout.truncate(0)
    stdout.rewind
    stderr.truncate(0)
    stderr.rewind
    Veltrunode::CLI::Router.run(args)
  end

  it 'displays colored unified diff and resource change summary by default' do
    expect(Veltrunode::AWS::TemplateDiffer).to receive(:diff)
      .with(application: application, stack_name: 'billing-api-prod', region: 'ap-northeast-1', context_lines: 3)
      .and_return(diff_result_with_changes)

    code = run_cli(%w[diff --color])

    expect(code).to eq(0)
    expect(stdout.string).to include('Veltrunode Template Diff: billing-api-prod')
    expect(stdout.string).to include("\e[32m[+] WorkerFunction\e[0m")
    expect(stdout.string).to include("\e[33m[~] ApiFunction\e[0m")
    expect(stdout.string).to include("\e[31m[-] LegacyFunction\e[0m")
    expect(stdout.string).to include("\e[31m-")
    expect(stdout.string).to include("\e[32m+")
    expect(stdout.string).to include("\e[1;32;4m512\e[0m")
  end

  it 'outputs plain unified diff without ANSI escape sequences when --no-color is passed' do
    expect(Veltrunode::AWS::TemplateDiffer).to receive(:diff)
      .with(application: application, stack_name: 'billing-api-prod', region: 'ap-northeast-1', context_lines: 5)
      .and_return(diff_result_with_changes)

    code = run_cli(%w[diff --no-color --context 5])

    expect(code).to eq(0)
    expect(stdout.string).not_to include("\e[")
    expect(stdout.string).to include('-      MemorySize: 256')
    expect(stdout.string).to include('+      MemorySize: 512')
  end

  it 'displays clean message when no differences are detected' do
    allow(Veltrunode::AWS::TemplateDiffer).to receive(:diff).and_return(diff_result_no_changes)

    code = run_cli(%w[diff])

    expect(code).to eq(0)
    expect(stdout.string).to include("No differences detected between deployed stack 'billing-api-prod'")
  end

  it 'outputs structured JSON when --format json is specified' do
    allow(Veltrunode::AWS::TemplateDiffer).to receive(:diff).and_return(diff_result_with_changes)

    code = run_cli(%w[diff --format json])

    expect(code).to eq(0)
    parsed = JSON.parse(stdout.string)
    expect(parsed['command']).to eq('diff')
    expect(parsed['status']).to eq('success')
    expect(parsed['data']['has_changes']).to be true
    expect(parsed['data']['summary']['modified_resources']).to eq(['ApiFunction'])
    expect(parsed['data']['unified_diff']).to include('+      MemorySize: 512')
  end

  it 'supports multi-stack applications and compares all stacks in deploy order' do
    multi_app = Veltrunode::DSL.application('enterprise-app') do
      aws region: 'ap-northeast-1'
      stage :prod

      stack :network do
        export :vpc_id, value: 'vpc-123'
      end

      stack :app, depends_on: :network do
        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
        end
      end
    end
    allow(Veltrunode::SettingsLoader).to receive(:load).and_return(multi_app)

    checked = []
    allow(Veltrunode::AWS::TemplateDiffer).to receive(:diff) do |stack_name:, **_rest|
      checked << stack_name
      diff_result_no_changes
    end

    code = run_cli(%w[diff --format json])

    expect(code).to eq(0)
    expect(checked).to eq(%w[enterprise-app-prod-network enterprise-app-prod-app])
    parsed = JSON.parse(stdout.string)
    expect(parsed['data']['stacks_count']).to eq(2)
  end

  it 'returns error exit code when TemplateDiffError occurs' do
    allow(Veltrunode::AWS::TemplateDiffer).to receive(:diff).and_raise(
      Veltrunode::AWS::TemplateDiffError.new('AccessDeniedException', exit_code: 4)
    )

    code = run_cli(%w[diff])

    expect(code).to eq(4)
    expect(stderr.string).to include('AccessDeniedException')
  end
end
