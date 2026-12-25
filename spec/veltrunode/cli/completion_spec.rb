# frozen_string_literal: true

require 'json'
require 'open3'
require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'veltrunode/cli'

RSpec.describe 'CLI Shell Completion (#295)' do
  describe Veltrunode::CLI::CompletionResolver do
    it 'extracts functions, stages, layers, mounts, schedules, stacks, and vpcs from Veltrunodefile' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application "shop-app" do
            aws region: "ap-northeast-1", account: "123456789012"
            stage :prod
            runtime ruby: "3.3"

            stage_policy :staging do
              deny_wildcard_actions true
            end

            blue_green do
              blue_stage "prod-blue"
              green_stage "prod-green"
            end

            vpc :main do
              subnet_ids ["subnet-11112222"]
              security_group_ids ["sg-11112222"]
            end

            layer :common_gems do
              from_gemfile "Gemfile"
            end

            efs_mount :shared_data,
                      arn: "arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-0123456789abcdef0",
                      local_path: "/mnt/shared"

            function :api do
              handler "api.handler"
              attach_layer :common_gems
              mount :shared_data
            end

            function :order_worker do
              handler "worker.handler"
            end

            schedule :nightly_cleanup do
              cron "0 2 * * ? *"
              target_function :order_worker
            end
          end
        RUBY

        expect(described_class.resolve('functions', file_path: vf)).to contain_exactly('api', 'order_worker')
        expect(described_class.resolve('functions', file_path: vf, prefix: 'ord')).to eq(['order_worker'])
        expect(described_class.resolve('stages', file_path: vf))
          .to include('prod', 'staging', 'prod-blue', 'prod-green')
        expect(described_class.resolve('layers', file_path: vf)).to eq(['common_gems'])
        expect(described_class.resolve('mounts', file_path: vf)).to eq(['shared_data'])
        expect(described_class.resolve('schedules', file_path: vf)).to eq(['nightly_cleanup'])
        expect(described_class.resolve('vpcs', file_path: vf)).to eq(['main'])
        expect(described_class.resolve('efs_targets', file_path: vf)).to include('shared_data', 'api', 'order_worker')
        expect(described_class.resolve('layer_targets', file_path: vf)).to include('common_gems', 'api', 'order_worker')
      end
    end

    it 'aggregates stacks and nested stack resources from multi-stack Veltrunodefile' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application "enterprise" do
            aws region: "ap-northeast-1"
            stage :production

            stack :network do
              managed_file_system :shared_fs do
                vpc_id "vpc-0123456789abcdef0"
                subnet_ids ["subnet-11112222"]
                local_path "/mnt/shared"
              end
            end

            stack :app, depends_on: :network do
              function :billing_api do
                handler "billing.handler"
              end
            end
          end
        RUBY

        expect(described_class.resolve('stacks', file_path: vf)).to eq(%w[network app])
        expect(described_class.resolve('functions', file_path: vf)).to eq(['billing_api'])
        expect(described_class.resolve('mounts', file_path: vf)).to eq(['shared_fs'])
        expect(described_class.resolve('stages', file_path: vf)).to eq(['production'])
      end
    end

    it 'falls back cleanly to static scanning when Veltrunodefile has a syntax error or missing ENV' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application "wip-app" do
            stage :staging
            stage_policy :prod do
              deny_wildcard_actions true
            end
            function :payments do
              handler "payments.handler"
              # Unfinished edit causing syntax error:
              environment SECRET: ENV.fetch("UNSET_KEY"
            end
            function "notifications" do
              handler "notify.handler"
            end
          end
        RUBY

        expect(described_class.resolve('functions', file_path: vf)).to eq(%w[payments notifications])
        expect(described_class.resolve('stages', file_path: vf)).to eq(%w[staging prod])
      end
    end

    it 'returns empty list for resources and default stages when Veltrunodefile does not exist' do
      missing = '/tmp/nonexistent-veltrunodefile-for-completion-spec'
      expect(described_class.resolve('functions', file_path: missing)).to eq([])
      expect(described_class.resolve('layers', file_path: missing)).to eq([])
      expect(described_class.resolve('stages', file_path: missing)).to eq(%w[dev staging prod])
    end
  end

  describe Veltrunode::CLI::CompletionGenerator do
    it 'generates bash, zsh, and fish completion scripts with subcommands and dynamic Veltrunodefile hooks' do
      %w[bash zsh fish].each do |shell|
        script = described_class.generate(shell)
        expect(script).to include('veltrunode')
        expect(script).to include('veltrunode __complete')
        %w[build deploy plan efs layer local tune bench completion].each do |cmd|
          expect(script).to include(cmd)
        end
        expect(script).to include('functions')
        expect(script).to include('stages')
      end

      expect(described_class.generate('ZSH')).to start_with('#compdef veltrunode')
      expect(described_class.generate('bash')).to include('complete -F _veltrunode_completions veltrunode')
      expect(described_class.generate('fish')).to include('complete -c veltrunode')
    end

    it 'raises ArgumentError for unsupported shells' do
      expect { described_class.generate('powershell') }.to raise_error(ArgumentError, /Unsupported shell/)
    end

    it 'produces syntax-valid bash script and executes real bash completion for subcommands, functions, and stages' do
      bash_bin = `which bash`.strip
      skip 'bash not installed' if bash_bin.empty?

      script = described_class.generate('bash')
      _out, err, status = Open3.capture3(bash_bin, '-n', stdin_data: script)
      expect(status.success?).to be(true), "bash -n failed: #{err}"

      # Live execution test of _veltrunode_completions in a real bash subprocess
      harness = <<~BASH
        #{script}
        veltrunode() {
          if [[ "$1" == "__complete" ]]; then
            local kind="$2"
            local file_arg=""
            if [[ "$3" == "--file" ]]; then
              file_arg="$4"
            fi
            case "$kind" in
              functions)
                if [[ "$file_arg" == "custom/Veltrunodefile" ]]; then
                  printf '%s\n' custom_api custom_worker
                else
                  printf '%s\n' api order_worker
                fi
                ;;
              stages)
                printf '%s\n' dev staging prod
                ;;
            esac
          fi
        }

        run_case() {
          COMPREPLY=()
          COMP_WORDS=("$@")
          COMP_CWORD=$(( ${#COMP_WORDS[@]} - 1 ))
          _veltrunode_completions
          printf '%s\n' "${COMPREPLY[*]}"
        }

        echo "TOP=$(run_case veltrunode "")"
        echo "EFS=$(run_case veltrunode efs "")"
        echo "LOCALEFS=$(run_case veltrunode local efs "")"
        echo "FUNCS=$(run_case veltrunode tail "")"
        echo "STAGE=$(run_case veltrunode deploy --stage "")"
        echo "STAGEEQ=$(run_case veltrunode deploy "--stage=pr")"
        echo "CUSTOMFILE=$(run_case veltrunode --file custom/Veltrunodefile tune "")"
      BASH

      stdout, stderr, run_status = Open3.capture3(bash_bin, stdin_data: harness)
      expect(run_status.success?).to be(true), "bash execution failed: #{stderr}"

      results = stdout.lines.to_h { |line| line.strip.split('=', 2) }
      expect(results['TOP'].split).to include('build', 'deploy', 'plan', 'efs', 'completion')
      expect(results['EFS'].split).to contain_exactly('verify', 'quota', 'bench', 'cost')
      expect(results['LOCALEFS'].split).to contain_exactly('start', 'stop', 'status', 'verify')
      expect(results['FUNCS'].split).to contain_exactly('api', 'order_worker')
      expect(results['STAGE'].split).to contain_exactly('dev', 'staging', 'prod')
      expect(results['STAGEEQ'].split).to eq(['--stage=prod'])
      expect(results['CUSTOMFILE'].split).to contain_exactly('custom_api', 'custom_worker')
    end

    it 'produces syntax-valid zsh script verified via zsh -n' do
      zsh_bin = `which zsh`.strip
      skip 'zsh not installed' if zsh_bin.empty?

      script = described_class.generate('zsh')
      _out, err, status = Open3.capture3(zsh_bin, '-n', stdin_data: script)
      expect(status.success?).to be(true), "zsh -n failed: #{err}"
    end
  end

  describe 'CLI integration (veltrunode completion / __complete)' do
    let(:stdout) { StringIO.new }
    let(:stderr) { StringIO.new }

    before do
      allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
      allow($stdout).to receive(:print) { |val| stdout.print(val) }
      allow($stdout).to receive(:flush)
      allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
    end

    def run_cli(args)
      stdout.truncate(0)
      stdout.rewind
      stderr.truncate(0)
      stderr.rewind
      Veltrunode::CLI::Router.run(args)
    end

    it 'outputs raw shell completion scripts for bash, zsh, and fish' do
      expect(run_cli(%w[completion bash])).to eq(0)
      expect(stdout.string).to include('complete -F _veltrunode_completions veltrunode')

      expect(run_cli(%w[completion zsh])).to eq(0)
      expect(stdout.string).to include('#compdef veltrunode')

      expect(run_cli(%w[completion fish])).to eq(0)
      expect(stdout.string).to include('complete -c veltrunode')
    end

    it 'outputs structured JSON for `veltrunode completion <shell> --format json`' do
      expect(run_cli(%w[completion zsh --format json])).to eq(0)
      parsed = JSON.parse(stdout.string)
      expect(parsed.keys).to contain_exactly('command', 'status', 'diagnostics', 'data')
      expect(parsed['command']).to eq('completion')
      expect(parsed['status']).to eq('success')
      expect(parsed['data']['shell']).to eq('zsh')
      expect(parsed['data']['script']).to include('#compdef veltrunode')
      expect(parsed['data']['install']).to include('veltrunode completion zsh')
    end

    it 'dynamically resolves functions and stages via `veltrunode __complete` and `completion candidates`' do
      Dir.mktmpdir do |tmpdir|
        vf = File.join(tmpdir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application "comp-app" do
            aws region: "ap-northeast-1"
            stage :qa
            runtime ruby: "3.3"

            function :web_api do
              handler "web.handler"
            end

            function :batch_job do
              handler "batch.handler"
            end
          end
        RUBY

        expect(run_cli(['__complete', 'functions', '--file', vf])).to eq(0)
        expect(stdout.string.lines.map(&:strip)).to eq(%w[web_api batch_job])

        expect(run_cli(['completion', 'candidates', 'stages', '--file', vf])).to eq(0)
        expect(stdout.string.lines.map(&:strip)).to eq(['qa'])

        expect(run_cli(['__complete', 'functions', '--file', vf, '--format', 'json'])).to eq(0)
        parsed = JSON.parse(stdout.string)
        expect(parsed['status']).to eq('success')
        expect(parsed['data']['candidates']).to eq(%w[web_api batch_job])
      end
    end

    it 'returns exit code 2 for missing or unsupported shell and registers completion in help' do
      expect(run_cli(%w[completion])).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
      expect(stderr.string).to include('Shell name is required')

      expect(run_cli(%w[completion csh])).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
      expect(stderr.string).to include('Unsupported shell')

      expect(run_cli(['--help'])).to eq(0)
      expect(stdout.string).to include('completion SHELL')

      expect(run_cli(%w[--help --format json])).to eq(0)
      names = JSON.parse(stdout.string)['data']['commands'].map { |c| c['name'] }
      expect(names).to include('completion SHELL')
    end
  end
end
