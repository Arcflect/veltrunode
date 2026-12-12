# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'veltrunode/iam'
require 'veltrunode/dsl'

RSpec.describe Veltrunode::IAM::PolicyInferrer do
  let(:tmp_dir) { Dir.mktmpdir('veltrunode_policy_inferrer_') }

  after do
    FileUtils.rm_rf(tmp_dir)
  end

  def write_source(rel_path, content)
    abs = File.join(tmp_dir, rel_path)
    FileUtils.mkdir_p(File.dirname(abs))
    File.write(abs, content)
  end

  describe 'least-privilege IAM policy generation' do
    it 'generates an IAM policy containing only detected aws-sdk-s3 actions with scoped bucket ARNs' do
      write_source('functions/s3_worker.rb', <<~RUBY)
        require 'aws-sdk-s3'

        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          data = s3.get_object(bucket: 'app-data-bucket', key: 'input.json').body.read
          s3.put_object(bucket: 'app-data-bucket', key: 'output.json', body: data)
          s3.list_objects_v2(bucket: 'app-data-bucket', prefix: 'input/')
        end
      RUBY

      app = Veltrunode::DSL.application('s3-app') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :dev
        function :worker do
          handler 'functions/s3_worker.handler'
          runtime 'ruby3.3'
        end
      end

      report = described_class.infer_application(app, source_dir: tmp_dir)
      fn_res = report.functions.first

      expect(fn_res.inferred_actions).to eq(%w[s3:GetObject s3:ListBucket s3:PutObject])
      policy = fn_res.inferred_policy
      expect(policy['Version']).to eq('2012-10-17')

      bucket_stmt = policy['Statement'].find { |s| s['Action'] == ['s3:ListBucket'] }
      object_stmt = policy['Statement'].find { |s| s['Action'] == %w[s3:GetObject s3:PutObject] }
      expect(bucket_stmt['Resource']).to eq(['arn:aws:s3:::app-data-bucket'])
      expect(object_stmt['Resource']).to eq(['arn:aws:s3:::app-data-bucket/*'])

      parsed_json = JSON.parse(fn_res.to_policy_json)
      expect(parsed_json).to eq(policy)
    end

    it 'falls back to wildcard resource when dynamic bucket references are used, keeping actions least-privilege' do
      write_source('functions/dyn_s3.rb', <<~RUBY)
        require 'aws-sdk-s3'
        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.get_object(bucket: ENV['DATA_BUCKET'], key: event['key'])
        end
      RUBY

      app = Veltrunode::DSL.application('dyn-app') do
        aws region: 'ap-northeast-1'
        stage :dev
        function :reader do
          handler 'functions/dyn_s3.handler'
          runtime 'ruby3.3'
        end
      end

      report = described_class.infer_application(app, source_dir: tmp_dir)
      stmt = report.functions.first.inferred_statements.first
      expect(stmt['Action']).to eq(['s3:GetObject'])
      expect(stmt['Resource']).to eq(['*'])
    end

    it 'generates distinct Sids when multiple statements exist for the same service' do
      write_source('functions/multi_bkt.rb', <<~RUBY)
        require 'aws-sdk-s3'
        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.get_object(bucket: 'source-bkt', key: 'a')
          s3.put_object(bucket: 'dest-bkt', key: 'b', body: 'x')
        end
      RUBY

      app = Veltrunode::DSL.application('multi-bkt') do
        aws region: 'ap-northeast-1'
        function :copier do
          handler 'functions/multi_bkt.handler'
          runtime 'ruby3.3'
        end
      end

      stmts = described_class.infer_application(app, source_dir: tmp_dir).functions.first.inferred_statements
      sids = stmts.map { |s| s['Sid'] }
      expect(sids.uniq.size).to eq(2)
    end
  end

  describe 'missing and excessive permission diagnostics' do
    it 'emits VLT-IAM-MISSING-ACTION warning when required SDK actions are not granted' do
      write_source('functions/uploader.rb', <<~RUBY)
        require 'aws-sdk-s3'
        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.get_object(bucket: 'assets-bkt', key: 'a')
          s3.put_object(bucket: 'assets-bkt', key: 'b', body: 'ok')
        end
      RUBY

      app = Veltrunode::DSL.application('missing-perm-app') do
        aws region: 'ap-northeast-1'
        stage :dev
        function :uploader do
          handler 'functions/uploader.handler'
          runtime 'ruby3.3'
          permit do
            allow actions: ['s3:GetObject'], resources: ['arn:aws:s3:::assets-bkt/*']
          end
        end
      end

      report = described_class.infer_application(app, source_dir: tmp_dir)
      fn_res = report.functions.first

      expect(fn_res.missing_actions).to eq(['s3:PutObject'])
      expect(fn_res.excessive_actions).to be_empty
      expect(fn_res).not_to be_least_privilege_compliant

      diag = fn_res.diagnostics.find { |d| d.code == 'VLT-IAM-MISSING-ACTION' }
      expect(diag).not_to be_nil
      expect(diag.severity).to eq(:warning)
      expect(diag.summary).to include('s3:PutObject')
      expect(diag.evidence['missing_actions']).to eq(['s3:PutObject'])
      expect(diag.evidence['call_sites']).to include('functions/uploader.rb:5 (s3.put_object)')
      expect(diag.evidence['suggested_policy']['Statement']).not_to be_empty
    end

    it 'emits VLT-IAM-EXCESSIVE-ACTION warning for overly broad wildcard s3:* and unused explicit actions' do
      write_source('functions/reader.rb', <<~RUBY)
        require 'aws-sdk-s3'
        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.get_object(bucket: 'assets-bkt', key: 'a')
        end
      RUBY

      app = Veltrunode::DSL.application('excessive-perm-app') do
        aws region: 'ap-northeast-1'
        stage :dev
        function :reader do
          handler 'functions/reader.handler'
          runtime 'ruby3.3'
          permit do
            allow actions: ['s3:*', 'dynamodb:DeleteItem'], resources: ['*']
          end
        end
      end

      report = described_class.infer_application(app, source_dir: tmp_dir)
      fn_res = report.functions.first

      expect(fn_res.missing_actions).to be_empty
      expect(fn_res.wildcard_actions).to eq(['s3:*'])
      expect(fn_res.excessive_actions).to eq(%w[dynamodb:DeleteItem s3:*])
      expect(fn_res).not_to be_least_privilege_compliant

      diag = fn_res.diagnostics.find { |d| d.code == 'VLT-IAM-EXCESSIVE-ACTION' }
      expect(diag).not_to be_nil
      expect(diag.severity).to eq(:warning)
      expect(diag.summary).to include('s3:*')
      expect(diag.suggested_action).to include('s3:GetObject')
      expect(diag.evidence['wildcard_actions']).to eq(['s3:*'])
      expect(diag.evidence['excessive_actions']).to eq(%w[dynamodb:DeleteItem s3:*])
    end

    it 'reports compliant with zero diagnostics when granted permissions exactly match inferred actions' do
      write_source('functions/exact.py', <<~PYTHON)
        import boto3
        def handler(event, context):
            s3 = boto3.client('s3')
            s3.get_object(Bucket='exact-bkt', Key='k')
            s3.put_object(Bucket='exact-bkt', Key='k2', Body=b'1')
      PYTHON

      app = Veltrunode::DSL.application('exact-app') do
        aws region: 'ap-northeast-1'
        stage :dev
        function :exact do
          handler 'functions/exact.handler'
          runtime 'python3.12'
          permit do
            allow actions: %w[s3:GetObject s3:PutObject], resources: ['arn:aws:s3:::exact-bkt/*']
          end
        end
      end

      report = described_class.infer_application(app, source_dir: tmp_dir)
      expect(report).to be_compliant
      expect(report.diagnostics).to be_empty
      expect(report.functions.first.language).to eq(:python)
    end

    it 'audits TypeScript Lambda functions using AWS SDK v3' do
      write_source('src/api.ts', <<~TS)
        import { S3Client, PutObjectCommand } from '@aws-sdk/client-s3';
        import { DynamoDBDocumentClient, GetCommand } from '@aws-sdk/lib-dynamodb';
        export const handler = async () => {
          const s3 = new S3Client({});
          await s3.send(new PutObjectCommand({ Bucket: 'uploads-bkt', Key: 'f.txt', Body: 'hi' }));
          await ddb.send(new GetCommand({ TableName: 'users', Key: { id: '1' } }));
        };
      TS

      app = Veltrunode::DSL.application('ts-app') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :dev
        function :api do
          runtime 'nodejs20.x'
          entry 'src/api.ts'
          permit do
            allow actions: ['s3:DeleteObject'], resources: ['arn:aws:s3:::uploads-bkt/*']
          end
        end
      end

      report = described_class.infer_application(app, source_dir: tmp_dir)
      fn_res = report.functions.first

      expect(fn_res.inferred_actions).to eq(%w[dynamodb:GetItem s3:PutObject])
      expect(fn_res.missing_actions).to eq(%w[dynamodb:GetItem s3:PutObject])
      expect(fn_res.excessive_actions).to eq(['s3:DeleteObject'])
      expect(fn_res.diagnostics.map(&:code)).to contain_exactly('VLT-IAM-MISSING-ACTION', 'VLT-IAM-EXCESSIVE-ACTION')

      ddb_stmt = fn_res.inferred_statements.find { |s| s['Action'] == ['dynamodb:GetItem'] }
      expect(ddb_stmt['Resource']).to eq(['arn:aws:dynamodb:ap-northeast-1:123456789012:table/users'])
    end
  end
end
