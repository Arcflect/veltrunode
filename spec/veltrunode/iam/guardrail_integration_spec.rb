# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'stringio'
require 'tmpdir'
require 'veltrunode'

RSpec.describe 'Organization SCP Guardrails Integration & CI Gate' do
  let(:tmp_dir) { Dir.mktmpdir('veltrunode_guardrail_integration_') }

  after do
    FileUtils.rm_rf(tmp_dir)
  end

  def write_file(rel_path, content)
    abs = File.join(tmp_dir, rel_path)
    FileUtils.mkdir_p(File.dirname(abs))
    File.write(abs, content)
    abs
  end

  def run_cli(*args)
    stdout = StringIO.new
    stderr = StringIO.new
    orig_out = $stdout
    orig_err = $stderr
    code = nil
    begin
      $stdout = stdout
      $stderr = stderr
      code = Veltrunode::CLI::Router.run(args)
    ensure
      $stdout = orig_out
      $stderr = orig_err
    end
    [code, stdout.string, stderr.string]
  end

  describe 'Veltrunodefile inline guardrails DSL and top-level tags' do
    it 'validates inline guardrails block during Validation::Engine.run' do
      app = Veltrunode::DSL.application('inline-scp-app') do
        aws region: 'us-east-1', account: '123456789012'
        stage :dev
        tags Owner: 'team-a'

        guardrails 'corp-inline-scp' do
          allowed_regions 'ap-northeast-1', 'ap-northeast-3'
          required_tags :Owner, :CostCenter
          denied_resources 'AWS::Lambda::Url'
        end

        function :api do
          handler 'app.handler'
          runtime 'ruby3.3'
          function_url auth_type: :none
        end
      end

      diags = Veltrunode::Validation::Engine.run(app)
      codes = diags.map(&:code)
      expect(codes).to include('VLT-IAM-SCP-REGION', 'VLT-IAM-SCP-TAG', 'VLT-IAM-SCP-RESOURCE')
    end
  end

  describe 'veltrunode validate with organization guardrails file (CI automatic gate)' do
    let(:veltrunodefile_path) { File.join(tmp_dir, 'Veltrunodefile') }

    before do
      write_file('functions/app.rb', "def handler(event:, context:); { statusCode: 200 }; end\n")
      write_file('.veltrunode/guardrails.yml', <<~YAML)
        version: "1.0"
        name: "org-scp-gate"
        allowed_regions:
          - ap-northeast-1
        required_tags:
          - Owner
          - key: CostCenter
            pattern: "^CC-[0-9]{4}$"
        denied_resources:
          - AWS::Lambda::Url
      YAML
    end

    it 'auto-discovers .veltrunode/guardrails.yml and blocks non-compliant apps with EXIT_POLICY_VIOLATION (8)' do
      write_file('Veltrunodefile', <<~RUBY)
        Veltrunode.application('non-compliant-service') do
          aws region: 'us-west-2', account: '123456789012'
          stage :dev

          function :api do
            handler 'functions/app.handler'
            runtime 'ruby3.3'
            function_url auth_type: :none
          end
        end
      RUBY

      code, out, err = run_cli('validate', '--file', veltrunodefile_path)

      expect(code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
      expect(out).to include('[ERROR] [VLT-IAM-SCP-REGION]')
      expect(out).to include('[ERROR] [VLT-IAM-SCP-TAG]')
      expect(out).to include('[ERROR] [VLT-IAM-SCP-RESOURCE]')
      expect(out).to include('Suggested action:')
      expect(err).to include('Validation failed')
    end

    it 'outputs machine-readable JSON with error_code 8 for CI pipelines' do
      write_file('Veltrunodefile', <<~RUBY)
        Veltrunode.application('ci-gate-fail') do
          aws region: 'eu-west-1', account: '123456789012'
          stage :dev
          function :api do
            handler 'functions/app.handler'
            runtime 'ruby3.3'
          end
        end
      RUBY

      code, _out, err = run_cli('validate', '--file', veltrunodefile_path, '--format', 'json')

      expect(code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
      parsed = JSON.parse(err)
      expect(parsed['status']).to eq('error')
      expect(parsed.dig('data', 'error_code')).to eq(8)
      diag_codes = parsed['diagnostics'].map { |d| d['code'] }
      expect(diag_codes).to include('VLT-IAM-SCP-REGION', 'VLT-IAM-SCP-TAG')
    end

    it 'passes validation with exit code 0 when all guardrails are satisfied' do
      write_file('Veltrunodefile', <<~RUBY)
        Veltrunode.application('compliant-service') do
          aws region: 'ap-northeast-1', account: '123456789012'
          stage :dev
          tags Owner: 'core-team', CostCenter: 'CC-2048'

          function :api do
            handler 'functions/app.handler'
            runtime 'ruby3.3'
          end
        end
      RUBY

      code, out, _err = run_cli('validate', '--file', veltrunodefile_path)
      expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
      expect(out).to include('Validation successful.')
    end

    it 'enforces shared guardrail file via VELTRUNODE_GUARDRAILS_FILE environment variable in CI' do
      FileUtils.rm_rf(File.join(tmp_dir, '.veltrunode'))
      shared_scp_path = write_file('shared/org-scp.json', JSON.pretty_generate(
                                                            {
                                                              'Version' => '2012-10-17',
                                                              'Statement' => [
                                                                {
                                                                  'Sid' => 'TokyoOnly',
                                                                  'Effect' => 'Deny',
                                                                  'Action' => '*',
                                                                  'Resource' => '*',
                                                                  'Condition' => {
                                                                    'StringNotEquals' => {
                                                                      'aws:RequestedRegion' => ['ap-northeast-1']
                                                                    }
                                                                  }
                                                                }
                                                              ]
                                                            }
                                                          ))
      write_file('Veltrunodefile', <<~RUBY)
        Veltrunode.application('env-gate-app') do
          aws region: 'us-east-1'
          stage :dev
          function :api do
            handler 'functions/app.handler'
            runtime 'ruby3.3'
          end
        end
      RUBY

      orig_env = ENV.fetch('VELTRUNODE_GUARDRAILS_FILE', nil)
      begin
        ENV['VELTRUNODE_GUARDRAILS_FILE'] = shared_scp_path
        code, out, _err = run_cli('validate', '--file', veltrunodefile_path)
      ensure
        if orig_env.nil?
          ENV.delete('VELTRUNODE_GUARDRAILS_FILE')
        else
          ENV['VELTRUNODE_GUARDRAILS_FILE'] = orig_env
        end
      end

      expect(code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
      expect(out).to include('[ERROR] [VLT-IAM-SCP-REGION]')
    end
  end

  describe 'veltrunode guardrails check / init and generated CI workflow' do
    it 'creates starter guardrails file via guardrails init and checks compliance via guardrails check' do
      guardrail_dest = File.join(tmp_dir, '.veltrunode', 'guardrails.yml')
      code, out, _err = run_cli('guardrails', 'init', guardrail_dest)

      expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
      expect(File.file?(guardrail_dest)).to be true
      expect(out).to include('Created guardrail policy file')

      write_file('functions/app.rb', "def handler(event:, context:); {}; end\n")
      vf = write_file('Veltrunodefile', <<~RUBY)
        Veltrunode.application('check-cmd-app') do
          aws region: 'us-east-1'
          stage :dev
          function :api do
            handler 'functions/app.handler'
            runtime 'ruby3.3'
          end
        end
      RUBY

      check_code, check_out, _check_err = run_cli('guardrails', 'check', '--file', vf, '--guardrails', guardrail_dest)
      expect(check_code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
      expect(check_out).to include('NON-COMPLIANT')
      expect(check_out).to include('[ERROR] [VLT-IAM-SCP-REGION]')
      expect(check_out).to include('[ERROR] [VLT-IAM-SCP-TAG]')
    end

    it 'generates CI workflow with VELTRUNODE_GUARDRAILS_FILE gate via veltrunode init' do
      project_dir = File.join(tmp_dir, 'new_project')
      Veltrunode::Generator.run(project_dir)

      ci_yml = File.read(File.join(project_dir, '.github', 'workflows', 'ci.yml'))
      expect(ci_yml).to include('VELTRUNODE_GUARDRAILS_FILE')
      expect(ci_yml).to include('veltrunode validate')
    end

    it 'documents --guardrails and guardrails check/init in CLI help' do
      code, out, _err = run_cli('--help')
      expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
      expect(out).to include('--guardrails <path>')
      expect(out).to include('guardrails check')
      expect(out).to include('guardrails init [PATH]')
    end
  end
end
