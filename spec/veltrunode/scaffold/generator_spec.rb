# frozen_string_literal: true

require 'json'
require 'open3'
require 'rbconfig'
require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'veltrunode'

RSpec.describe Veltrunode::Scaffold::Generator do
  def capture_cli(argv, stdin_str: nil)
    stdout = StringIO.new
    stderr = StringIO.new
    orig_out = $stdout
    orig_err = $stderr
    orig_in = $stdin
    $stdout = stdout
    $stderr = stderr
    $stdin = StringIO.new(stdin_str) unless stdin_str.nil?
    exit_code = Veltrunode::CLI::Router.run(argv)
    [exit_code, stdout.string, stderr.string]
  ensure
    $stdout = orig_out
    $stderr = orig_err
    $stdin = orig_in
  end

  # 生成されたプロジェクト配下の RSpec スイートを独立サブプロセスで実際に実行し、0 failures を確認する
  def run_generated_rspec(project_dir)
    rspec_load_paths = $LOAD_PATH.select do |path|
      path.include?('rspec') || path.include?('diff-lcs')
    end
    cmd = [RbConfig.ruby]
    rspec_load_paths.each { |lp| cmd << '-I' << lp }
    cmd << '-I' << File.join(project_dir, 'spec')
    cmd << '-e' << 'require "rspec/core"; exit RSpec::Core::Runner.run(ARGV)'
    cmd << '--' << File.join(project_dir, 'spec')

    Open3.capture3(*cmd, chdir: project_dir)
  end

  describe 'use-case templates (api, worker, efs-heavy)' do
    it 'generates valid api scaffold, compiles CloudFormation with HTTP API, and passes bundled RSpec suite' do
      Dir.mktmpdir do |dir|
        res = described_class.run(dir, template: 'api', app_name: 'shop-api', region: 'ap-northeast-1')

        expect(res.template).to eq('api')
        expect(res.app_name).to eq('shop-api')
        expect(res.architecture).to eq(:arm64)
        expect(res.created_files).to include(
          'Veltrunodefile',
          'Gemfile',
          'lib/response_builder.rb',
          'functions/health.rb',
          'functions/items_api.rb',
          'spec/functions/health_spec.rb',
          'spec/functions/items_api_spec.rb',
          'spec/scaffold_smoke_spec.rb'
        )

        app = Veltrunode.load_file(File.join(dir, 'Veltrunodefile'))
        errors = Veltrunode::Validation::Engine.run(app, source_dir: dir).select { |d| d.severity == :error }
        expect(errors).to be_empty

        yaml = Veltrunode::Compiler::CloudFormation.to_yaml(app)
        expect(yaml).to include('AWS::ApiGatewayV2::Api')
        expect(yaml).to include('AWS::ApiGatewayV2::Route')

        out, err, status = run_generated_rspec(dir)
        expect(status.success?).to be(true), "Generated api RSpec failed:\nSTDOUT:\n#{out}\nSTDERR:\n#{err}"
        expect(out).to include('0 failures')
      end
    end

    it 'generates valid worker scaffold (SQS + EventBridge), compiles CFN, and passes bundled RSpec suite' do
      Dir.mktmpdir do |dir|
        res = described_class.run(dir, template: 'worker', app_name: 'order-worker', architecture: :x86_64)

        expect(res.template).to eq('worker')
        expect(res.architecture).to eq(:x86_64)
        expect(res.created_files).to include(
          'Veltrunodefile',
          'Gemfile',
          'lib/job_processor.rb',
          'functions/queue_worker.rb',
          'functions/scheduled_job.rb',
          'spec/functions/queue_worker_spec.rb',
          'spec/functions/scheduled_job_spec.rb',
          'spec/scaffold_smoke_spec.rb'
        )

        app = Veltrunode.load_file(File.join(dir, 'Veltrunodefile'))
        errors = Veltrunode::Validation::Engine.run(app, source_dir: dir).select { |d| d.severity == :error }
        expect(errors).to be_empty

        yaml = Veltrunode::Compiler::CloudFormation.to_yaml(app)
        expect(yaml).to include('AWS::Lambda::EventSourceMapping')
        expect(yaml).to include('ReportBatchItemFailures')
        expect(yaml).to include('AWS::Scheduler::Schedule')

        out, err, status = run_generated_rspec(dir)
        expect(status.success?).to be(true), "Generated worker RSpec failed:\nSTDOUT:\n#{out}\nSTDERR:\n#{err}"
        expect(out).to include('0 failures')
      end
    end

    it 'generates valid efs-heavy scaffold (EFS + ML inference), compiles CFN, and passes bundled RSpec suite' do
      Dir.mktmpdir do |dir|
        res = described_class.run(dir, template: 'efs-heavy', app_name: 'ml-inference', region: 'us-west-2')

        expect(res.template).to eq('efs-heavy')
        expect(res.region).to eq('us-west-2')
        expect(res.created_files).to include(
          'Veltrunodefile',
          'Gemfile',
          'lib/model_storage.rb',
          'functions/inference.rb',
          'functions/dataset_loader.rb',
          'spec/functions/inference_spec.rb',
          'spec/functions/dataset_loader_spec.rb',
          'spec/scaffold_smoke_spec.rb'
        )

        app = Veltrunode.load_file(File.join(dir, 'Veltrunodefile'))
        errors = Veltrunode::Validation::Engine.run(app, source_dir: dir).select { |d| d.severity == :error }
        expect(errors).to be_empty

        yaml = Veltrunode::Compiler::CloudFormation.to_yaml(app)
        expect(yaml).to include('FileSystemConfigs:')
        expect(yaml).to include('MemorySize: 3008')
        expect(yaml).to include('/mnt/models')

        out, err, status = run_generated_rspec(dir)
        expect(status.success?).to be(true), "Generated efs-heavy RSpec failed:\nSTDOUT:\n#{out}\nSTDERR:\n#{err}"
        expect(out).to include('0 failures')
      end
    end
  end

  describe 'overwrite protection, aliases, and validation' do
    it 'skips existing files by default and overwrites when force: true' do
      Dir.mktmpdir do |dir|
        vf = File.join(dir, 'Veltrunodefile')
        File.write(vf, "# custom existing file\n")

        res1 = described_class.run(dir, template: 'http-api', app_name: 'keep-test')
        expect(res1.template).to eq('api')
        expect(res1.skipped_files).to include('Veltrunodefile')
        expect(File.read(vf)).to eq("# custom existing file\n")

        res2 = described_class.run(dir, template: 'api', app_name: 'overwrite-test', force: true)
        expect(res2.overwritten_files).to include('Veltrunodefile')
        expect(File.read(vf)).to include("Veltrunode.application 'overwrite-test'")
      end
    end

    it 'resolves template aliases and rejects invalid template, architecture, or ruby version' do
      expect(described_class.resolve_template('sqs')).to eq('worker')
      expect(described_class.resolve_template('ml')).to eq('efs-heavy')

      expect { described_class.run('.', template: 'unknown') }.to raise_error(ArgumentError, /Unsupported scaffold/)
      expect do
        described_class.run('.', template: 'api', architecture: 'sparc')
      end.to raise_error(ArgumentError, /--arch/)
      expect { described_class.run('.', template: 'api', ruby_version: '2.7') }.to raise_error(ArgumentError, /Ruby/)
    end
  end

  describe Veltrunode::Scaffold::Prompter do
    it 'interactively collects template selection (with retry), directory, app name, region, arch, and ruby version' do
      input = StringIO.new("invalid\n2\ncustom-dir\nmy-worker\nus-east-1\nx86_64\n3.4\n")
      output = StringIO.new

      prompter = described_class.new(input: input, output: output)
      answers = prompter.prompt(catalog: Veltrunode::Scaffold.template_catalog)

      expect(answers).to eq(
        template: 'worker',
        target_dir: 'custom-dir',
        app_name: 'my-worker',
        region: 'us-east-1',
        architecture: :x86_64,
        ruby_version: '3.4'
      )
      expect(output.string).to include("Invalid selection 'invalid'")
    end
  end

  describe 'CLI integration (veltrunode scaffold)' do
    it 'runs non-interactive scaffold with --template=<name>, --format json, and --list-templates' do
      Dir.mktmpdir do |dir|
        target = File.join(dir, 'orders-api')
        code, out, err = capture_cli([
                                       'scaffold', target,
                                       '--template=api',
                                       '--name', 'orders-api',
                                       '--arch', 'arm64',
                                       '--format', 'json'
                                     ])
        expect(code).to eq(0)
        expect(err).to be_empty
        envelope = JSON.parse(out)
        expect(envelope['status']).to eq('success')
        expect(envelope['command']).to eq('scaffold')
        expect(envelope.dig('data', 'template')).to eq('api')
        expect(envelope.dig('data', 'created_files')).to include('Veltrunodefile', 'Gemfile')
        expect(File.file?(File.join(target, 'Veltrunodefile'))).to be(true)

        code_list, out_list, = capture_cli(['scaffold', '--list-templates'])
        expect(code_list).to eq(0)
        expect(out_list).to include('api', 'worker', 'efs-heavy')
      end
    end

    it 'supports interactive mode via --interactive and returns exit code 2 when template is missing in non-TTY' do
      Dir.mktmpdir do |dir|
        interactive_dir = File.join(dir, 'ml-app')
        answers = "3\n#{interactive_dir}\nml-demo\nap-northeast-1\narm64\n3.3\n"
        code, out, err = capture_cli(['scaffold', '--interactive'], stdin_str: answers)

        expect(code).to eq(0)
        expect(err).to be_empty
        expect(out).to include("Scaffolded 'efs-heavy' project 'ml-demo'")
        expect(File.file?(File.join(interactive_dir, 'functions', 'inference.rb'))).to be(true)

        code_err, _out_err, err_msg = capture_cli(['scaffold', '--no-interactive'])
        expect(code_err).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
        expect(err_msg).to include('Template is required')

        code_help, out_help, = capture_cli(['--help'])
        expect(code_help).to eq(0)
        expect(out_help).to include('scaffold [DIR]')

        fish_script = Veltrunode::CLI::CompletionGenerator.generate('fish')
        expect(fish_script).to include('scaffold')
        expect(fish_script).to include('efs-heavy')
      end
    end
  end
end
