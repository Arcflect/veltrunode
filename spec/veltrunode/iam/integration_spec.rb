# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'stringio'
require 'tmpdir'
require 'veltrunode'

RSpec.describe 'IAM Least-Privilege Automatic Inference Integration' do
  let(:tmp_dir) { Dir.mktmpdir('veltrunode_iam_integration_') }

  after do
    FileUtils.rm_rf(tmp_dir)
  end

  def write_file(rel_path, content)
    abs = File.join(tmp_dir, rel_path)
    FileUtils.mkdir_p(File.dirname(abs))
    File.write(abs, content)
    abs
  end

  describe 'DSL, Model, and CloudFormation RoleCompiler / TemplateCompiler integration' do
    it 'automatically generates a least-privilege IAM policy in AWS::IAM::Role when infer_permissions is enabled' do
      write_file('functions/worker.rb', <<~RUBY)
        require 'aws-sdk-s3'

        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          body = s3.get_object(bucket: 'invoices-bucket', key: 'raw.csv').body.read
          s3.put_object(bucket: 'invoices-bucket', key: 'processed.csv', body: body)
        end
      RUBY

      app = Veltrunode::DSL.application('billing-worker') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :prod

        function :worker do
          handler 'functions/worker.handler'
          runtime 'ruby3.3'
          infer_permissions true
        end
      end

      fn = app.functions.first
      expect(fn.infer_permissions?).to be true
      expect(fn.infer_permissions_mode).to eq('replace')

      template = Veltrunode::Compiler::CloudFormation.compile(app, context: { source_dir: tmp_dir })
      role = template.dig('Resources', 'WorkerFunctionRole')
      statements = role.dig('Properties', 'Policies', 0, 'PolicyDocument', 'Statement')

      inferred_stmt = statements.find { |s| s['Sid'] == 'InferredS3LeastPrivilege' }
      expect(inferred_stmt).not_to be_nil
      expect(inferred_stmt['Effect']).to eq('Allow')
      expect(inferred_stmt['Action']).to eq(%w[s3:GetObject s3:PutObject])
      expect(inferred_stmt['Resource']).to eq(['arn:aws:s3:::invoices-bucket/*'])

      # Does not grant any wildcard or unrelated S3 actions
      all_actions = statements.flat_map { |s| Array(s['Action']) }
      expect(all_actions).not_to include('s3:*', 's3:DeleteObject', 's3:ListBucket')
    end

    it 'supports permit { least_privilege } block syntax and defaults { infer_permissions true }' do
      write_file('functions/py_job.py', <<~PYTHON)
        import boto3
        def run(event, context):
            sqs = boto3.client('sqs')
            sqs.send_message(QueueUrl='https://sqs.ap-northeast-1.amazonaws.com/123/q', MessageBody='ok')
      PYTHON

      app = Veltrunode::DSL.application('py-app') do
        aws region: 'ap-northeast-1'
        stage :dev

        defaults do
          infer_permissions true
        end

        function :job do
          handler 'functions/py_job.run'
          runtime 'python3.12'
        end
      end

      template = Veltrunode::Compiler::CloudFormation.compile(app, context: { source_dir: tmp_dir })
      statements = template.dig('Resources', 'JobFunctionRole', 'Properties', 'Policies', 0, 'PolicyDocument',
                                'Statement')
      sqs_stmt = statements.find { |s| Array(s['Action']).include?('sqs:SendMessage') }
      expect(sqs_stmt).not_to be_nil
      expect(sqs_stmt['Action']).to eq(['sqs:SendMessage'])
    end

    it 'supports merge mode to combine explicit permit capabilities with inferred actions' do
      write_file('functions/hybrid.rb', <<~RUBY)
        require 'aws-sdk-s3'
        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.put_object(bucket: 'out-bkt', key: 'x', body: 'y')
        end
      RUBY

      app = Veltrunode::DSL.application('hybrid-app') do
        aws region: 'ap-northeast-1'
        stage :dev

        function :hybrid do
          handler 'functions/hybrid.handler'
          runtime 'ruby3.3'
          permit do
            read_parameter name: '/app/config'
            auto_infer :merge
          end
        end
      end

      template = Veltrunode::Compiler::CloudFormation.compile(app, context: { source_dir: tmp_dir })
      statements = template.dig('Resources', 'HybridFunctionRole', 'Properties', 'Policies', 0, 'PolicyDocument',
                                'Statement')
      all_actions = statements.flat_map { |s| Array(s['Action']) }
      expect(all_actions).to include('ssm:GetParameter', 'ssm:GetParameters', 's3:PutObject')
    end

    it 'writes inferred least-privilege policy to template.yml and manifest.json in Build::Pipeline' do
      write_file('functions/sync.rb', <<~RUBY)
        require 'aws-sdk-s3'
        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.get_object(bucket: 'sync-bkt', key: 'k')
          s3.put_object(bucket: 'sync-bkt', key: 'k2', body: 'ok')
        end
      RUBY

      app = Veltrunode::DSL.application('build-iam-app') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :dev

        function :sync do
          handler 'functions/sync.handler'
          runtime 'ruby3.3'
          infer_permissions true
        end
      end

      out_dir = File.join(tmp_dir, 'build')
      # Stub archiver zip write to avoid rubyzip dependency in sandbox if needed
      allow(Veltrunode::Build::FunctionPackager).to receive(:package).and_return(
        Veltrunode::Build::PackageResult.new(
          function_name: 'sync',
          zip_path: File.join(out_dir, 'sync.zip'),
          sha256: 'abc123',
          bytesize: 100,
          entries: ['functions/sync.rb']
        )
      )

      result = Veltrunode::Build::Pipeline.execute(
        app,
        source_dir: tmp_dir,
        output_dir: out_dir,
        no_cache: true
      )

      statements = result.template_data.dig('Resources', 'SyncFunctionRole', 'Properties', 'Policies', 0,
                                            'PolicyDocument', 'Statement')
      s3_stmt = statements.find { |s| s['Sid'] == 'InferredS3LeastPrivilege' }
      expect(s3_stmt['Action']).to eq(%w[s3:GetObject s3:PutObject])
      expect(s3_stmt['Resource']).to eq(['arn:aws:s3:::sync-bkt/*'])

      manifest_policy = result.manifest_data.dig('inferred_iam_policies', 'sync')
      expect(manifest_policy).not_to be_nil
      expect(manifest_policy['Statement'].first['Action']).to eq(%w[s3:GetObject s3:PutObject])
    end
  end

  describe 'Validation::Engine integration' do
    it 'emits VLT-IAM-MISSING-ACTION and VLT-IAM-EXCESSIVE-ACTION warnings during validation' do
      write_file('functions/app.rb', <<~RUBY)
        require 'aws-sdk-s3'
        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.get_object(bucket: 'my-bkt', key: 'in')
          s3.put_object(bucket: 'my-bkt', key: 'out', body: 'ok')
        end
      RUBY

      app = Veltrunode::DSL.application('audit-app') do
        aws region: 'ap-northeast-1'
        stage :dev

        function :app do
          handler 'functions/app.handler'
          runtime 'ruby3.3'
          permit do
            allow actions: ['s3:DeleteObject'], resources: ['arn:aws:s3:::my-bkt/*']
          end
        end
      end

      diagnostics = Veltrunode::Validation::Engine.run(app, source_dir: tmp_dir)
      missing = diagnostics.find { |d| d.code == 'VLT-IAM-MISSING-ACTION' }
      excessive = diagnostics.find { |d| d.code == 'VLT-IAM-EXCESSIVE-ACTION' }

      expect(missing).not_to be_nil
      expect(missing.severity).to eq(:warning)
      expect(missing.evidence['missing_actions']).to eq(%w[s3:GetObject s3:PutObject])

      expect(excessive).not_to be_nil
      expect(excessive.severity).to eq(:warning)
      expect(excessive.evidence['excessive_actions']).to eq(['s3:DeleteObject'])
    end

    it 'suppresses missing-action warnings when infer_permissions true automatically supplies them' do
      write_file('functions/auto.rb', <<~RUBY)
        require 'aws-sdk-s3'
        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.get_object(bucket: 'auto-bkt', key: 'in')
        end
      RUBY

      app = Veltrunode::DSL.application('auto-app') do
        aws region: 'ap-northeast-1'
        stage :dev

        function :auto do
          handler 'functions/auto.handler'
          runtime 'ruby3.3'
          infer_permissions true
        end
      end

      diagnostics = Veltrunode::Validation::Engine.run(app, source_dir: tmp_dir)
      expect(diagnostics.map(&:code)).not_to include('VLT-IAM-MISSING-ACTION', 'VLT-IAM-EXCESSIVE-ACTION')
    end
  end

  describe 'CLI integration (veltrunode iam infer / validate)' do
    let(:veltrunodefile_path) { File.join(tmp_dir, 'Veltrunodefile') }

    before do
      write_file('functions/media.rb', <<~RUBY)
        require 'aws-sdk-s3'

        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.get_object(bucket: 'media-assets', key: 'a.png')
          s3.put_object(bucket: 'media-assets', key: 'b.png', body: 'bin')
        end
      RUBY

      write_file('Veltrunodefile', <<~RUBY)
        Veltrunode.application('media-app') do
          aws region: 'ap-northeast-1', account: '123456789012'
          stage :dev

          function :media do
            handler 'functions/media.handler'
            runtime 'ruby3.3'
            permit do
              allow actions: ['s3:*'], resources: ['*']
            end
          end
        end
      RUBY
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

    it 'renders inferred actions, generated IAM policy, and excessive permission warnings in text mode' do
      code, out, _err = run_cli('iam', 'infer', '--file', veltrunodefile_path)

      expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
      expect(out).to include('Veltrunode IAM Least-Privilege Inference Report')
      expect(out).to include('Function: media (ruby) [NEEDS ATTENTION]')
      expect(out).to include('Inferred Actions: s3:GetObject, s3:PutObject')
      expect(out).to include('Excessive Actions: s3:*')
      expect(out).to include('[WARN] [VLT-IAM-EXCESSIVE-ACTION]')
      expect(out).to include('"s3:GetObject"')
      expect(out).to include('"s3:PutObject"')
    end

    it 'outputs only the generated IAM Policy JSON when --policy-only is specified' do
      code, out, _err = run_cli('iam', 'infer', 'media', '--file', veltrunodefile_path, '--policy-only')

      expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
      policy = JSON.parse(out)
      expect(policy['Version']).to eq('2012-10-17')
      expect(policy['Statement'].first['Action']).to eq(%w[s3:GetObject s3:PutObject])
      expect(policy['Statement'].first['Resource']).to eq(['arn:aws:s3:::media-assets/*'])
    end

    it 'exits with EXIT_POLICY_VIOLATION (8) in --strict mode with structured JSON diagnostics' do
      code, _out, err = run_cli('iam', 'infer', '--file', veltrunodefile_path, '--strict', '--format', 'json')

      expect(code).to eq(Veltrunode::CLI::EXIT_POLICY_VIOLATION)
      parsed = JSON.parse(err)
      expect(parsed['status']).to eq('error')
      expect(parsed.dig('data', 'compliant')).to be false
      expect(parsed['diagnostics'].map { |d| d['code'] }).to include('VLT-IAM-EXCESSIVE-ACTION')
    end

    it 'outputs VLT-IAM-EXCESSIVE-ACTION warning during veltrunode validate' do
      code, out, _err = run_cli('validate', '--file', veltrunodefile_path)

      expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
      expect(out).to include('[WARN] [VLT-IAM-EXCESSIVE-ACTION]')
      expect(out).to include('Validation successful.')
    end

    it 'documents iam infer and options in CLI help' do
      code, out, _err = run_cli('--help')

      expect(code).to eq(Veltrunode::CLI::EXIT_SUCCESS)
      expect(out).to include('iam infer [FUNCTION]')
      expect(out).to include('--policy-only')
      expect(out).to include('--strict')
    end
  end
end
