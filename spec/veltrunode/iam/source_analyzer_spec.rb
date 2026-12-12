# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'veltrunode/iam'
require 'veltrunode/model/function'

RSpec.describe Veltrunode::IAM::SourceAnalyzer do
  describe 'Ruby static analysis (aws-sdk-*)' do
    it 'detects Aws::S3::Client get_object, put_object, delete_object, and list_objects_v2 calls' do
      code = <<~RUBY
        require 'aws-sdk-s3'

        def handler(event:, context:)
          s3 = Aws::S3::Client.new(region: 'ap-northeast-1')
          obj = s3.get_object(bucket: 'orders-bucket', key: 'in/order.json')
          s3.put_object(bucket: 'orders-bucket', key: 'out/result.json', body: obj.body.read)
          s3.list_objects_v2(bucket: 'orders-bucket', prefix: 'in/')
          # s3.delete_object(bucket: 'orders-bucket', key: 'should-be-ignored.json')
        end
      RUBY

      calls = described_class.analyze_source(code, language: :ruby, file: 'app.rb')
      actions = calls.flat_map(&:iam_actions).uniq.sort

      expect(actions).to eq(%w[s3:GetObject s3:ListBucket s3:PutObject])
      expect(actions).not_to include('s3:DeleteObject')

      get_call = calls.find { |c| c.sdk_method == 'get_object' }
      expect(get_call.service).to eq('s3')
      expect(get_call.line).to eq(5)
      expect(get_call.resource_hint).to eq('type' => 's3_bucket', 'value' => 'orders-bucket')
    end

    it 'does not extract interpolated dynamic strings as static resource hints' do
      code = <<~'RUBY'
        require 'aws-sdk-s3'
        def handler(event:, context:)
          s3 = Aws::S3::Client.new
          s3.get_object(bucket: "#{ENV['STAGE']}-orders", key: 'a.json')
        end
      RUBY

      calls = described_class.analyze_source(code, language: :ruby, file: 'dyn.rb')
      expect(calls.size).to eq(1)
      expect(calls.first.iam_actions).to eq(['s3:GetObject'])
      expect(calls.first.resource_hint).to be_nil
    end

    it 'detects Aws::S3::Resource bucket/object high-level calls and inline Client calls' do
      code = <<~RUBY
        require 'aws-sdk-s3'
        require 'aws-sdk-dynamodb'

        def handler(event:, context:)
          res = Aws::S3::Resource.new
          bucket = res.bucket('reports-bucket')
          bucket.object('daily.csv').upload_file('/tmp/daily.csv')
          bucket.objects(prefix: 'archive/')
          Aws::DynamoDB::Client.new.get_item(table_name: 'users', key: { 'id' => '1' })
          Aws::DynamoDB::Client.new.put_item(table_name: 'users', item: { 'id' => '2' })
        end
      RUBY

      calls = described_class.analyze_source(code, language: :ruby, file: 'worker.rb')
      actions = calls.flat_map(&:iam_actions).uniq.sort

      expect(actions).to eq(%w[dynamodb:GetItem dynamodb:PutItem s3:ListBucket s3:PutObject])
      ddb_call = calls.find { |c| c.sdk_method == 'get_item' }
      expect(ddb_call.resource_hint).to eq('type' => 'dynamodb_table', 'value' => 'users')
    end

    it 'detects SQS, SNS, SSM, SecretsManager, and KMS calls in Ruby' do
      code = <<~RUBY
        require 'aws-sdk-sqs'
        require 'aws-sdk-sns'
        require 'aws-sdk-ssm'
        require 'aws-sdk-secretsmanager'
        require 'aws-sdk-kms'

        def run
          @sqs ||= Aws::SQS::Client.new
          @sqs.send_message(queue_url: 'https://sqs.ap-northeast-1.amazonaws.com/123/jobs', message_body: 'hi')
          sns = Aws::SNS::Client.new
          sns.publish(topic_arn: 'arn:aws:sns:ap-northeast-1:123456789012:alerts', message: 'ok')
          ssm = Aws::SSM::Client.new
          ssm.get_parameter(name: '/prod/api_key', with_decryption: true)
          sm = Aws::SecretsManager::Client.new
          sm.get_secret_value(secret_id: 'prod/db')
          kms = Aws::KMS::Client.new
          kms.decrypt(ciphertext_blob: 'abc')
        end
      RUBY

      calls = described_class.analyze_source(code, language: :ruby, file: 'multi.rb')
      actions = calls.flat_map(&:iam_actions).uniq.sort

      expect(actions).to eq(%w[
                              kms:Decrypt
                              secretsmanager:GetSecretValue
                              sns:Publish
                              sqs:SendMessage
                              ssm:GetParameter
                            ])
    end

    it 'follows require_relative dependencies when analyzing a function directory' do
      Dir.mktmpdir('veltrunode_iam_rb_') do |dir|
        FileUtils.mkdir_p(File.join(dir, 'src'))
        File.write(File.join(dir, 'src', 'storage.rb'), <<~RUBY)
          require 'aws-sdk-s3'
          class Storage
            def save(data)
              client = Aws::S3::Client.new
              client.put_object(bucket: 'archive-bkt', key: 'k', body: data)
            end
          end
        RUBY
        File.write(File.join(dir, 'src', 'handler.rb'), <<~RUBY)
          require_relative 'storage'
          def call(event:, context:)
            Storage.new.save(event.to_s)
          end
        RUBY

        fn = Veltrunode::Model::Function.new(:processor, handler: 'src/handler.call', runtime: 'ruby3.3')
        result = described_class.analyze_function(fn, source_dir: dir)

        expect(result.language).to eq(:ruby)
        expect(result.analyzed_files).to eq(%w[src/handler.rb src/storage.rb])
        expect(result.inferred_actions).to eq(['s3:PutObject'])
      end
    end
  end

  describe 'Python static analysis (boto3)' do
    it 'detects boto3 client, resource Table, and S3 helper calls while ignoring comments/docstrings' do
      code = <<~PYTHON
        import boto3

        """
        Example:
            s3.delete_bucket(Bucket='should-not-detect')
        """

        def lambda_handler(event, context):
            s3 = boto3.client('s3')
            s3.get_object(Bucket='py-bucket', Key='data.json')
            s3.upload_file('/tmp/out.txt', 'py-bucket', 'out.txt')
            # s3.delete_object(Bucket='py-bucket', Key='ignored')

            ddb = boto3.resource('dynamodb')
            table = ddb.Table('orders')
            table.put_item(Item={'id': '1'})
            table.query(KeyConditionExpression='id = :v')

            sqs = boto3.client('sqs')
            sqs.send_message(QueueUrl='https://sqs.example/q', MessageBody='hello')
      PYTHON

      calls = described_class.analyze_source(code, language: :python, file: 'app.py')
      actions = calls.flat_map(&:iam_actions).uniq.sort

      expect(actions).to eq(%w[
                              dynamodb:PutItem
                              dynamodb:Query
                              s3:GetObject
                              s3:PutObject
                              sqs:SendMessage
                            ])
    end

    it 'supports boto3.Session and inline boto3.client calls' do
      code = <<~PYTHON
        import boto3

        def handler(event, context):
            session = boto3.Session(region_name='ap-northeast-1')
            ssm = session.client('ssm')
            ssm.get_parameters_by_path(Path='/app/prod')
            boto3.client('secretsmanager').get_secret_value(SecretId='my-secret')
      PYTHON

      calls = described_class.analyze_source(code, language: :python, file: 'session.py')
      expect(calls.flat_map(&:iam_actions).uniq.sort).to eq(%w[
                                                              secretsmanager:GetSecretValue
                                                              ssm:GetParametersByPath
                                                            ])
    end
  end

  describe 'JavaScript / TypeScript static analysis (AWS SDK v3 & v2)' do
    it 'detects AWS SDK v3 Command instantiations for S3, DynamoDB DocumentClient, and SQS' do
      code = <<~TS
        import { S3Client, GetObjectCommand, PutObjectCommand } from '@aws-sdk/client-s3';
        import { DynamoDBDocumentClient, GetCommand, UpdateCommand } from '@aws-sdk/lib-dynamodb';
        import { SQSClient, SendMessageCommand } from '@aws-sdk/client-sqs';

        const s3 = new S3Client({});
        const sqs = new SQSClient({});

        export const handler = async (event: any) => {
          // new DeleteObjectCommand({ Bucket: 'ignored', Key: 'k' });
          /*
           * new DeleteBucketCommand({ Bucket: 'ignored' });
           */
          await s3.send(new GetObjectCommand({ Bucket: 'ts-bucket', Key: 'in.json' }));
          await s3.send(new PutObjectCommand({ Bucket: 'ts-bucket', Key: 'out.json', Body: '{}' }));
          await doc.send(new GetCommand({ TableName: 'accounts', Key: { id: '1' } }));
          await doc.send(new UpdateCommand({ TableName: 'accounts', Key: { id: '1' } }));
          await sqs.send(new SendMessageCommand({ QueueUrl: 'https://sqs/q', MessageBody: 'ok' }));
        };
      TS

      calls = described_class.analyze_source(code, language: :javascript, file: 'src/handler.ts')
      actions = calls.flat_map(&:iam_actions).uniq.sort

      expect(actions).to eq(%w[
                              dynamodb:GetItem
                              dynamodb:UpdateItem
                              s3:GetObject
                              s3:PutObject
                              sqs:SendMessage
                            ])
    end

    it 'detects AWS SDK v2 client method calls and CommonJS require imports' do
      code = <<~JS
        const AWS = require('aws-sdk');
        const s3 = new AWS.S3();
        const ddb = new AWS.DynamoDB.DocumentClient();

        exports.handler = async () => {
          await s3.getObject({ Bucket: 'legacy-bkt', Key: 'a.txt' }).promise();
          await s3.copyObject({ Bucket: 'legacy-bkt', CopySource: 'legacy-bkt/a.txt', Key: 'b.txt' }).promise();
          await ddb.put({ TableName: 'events', Item: { id: '1' } }).promise();
          await new AWS.SNS().publish({ TopicArn: 'arn:aws:sns:ap-northeast-1:123:topic', Message: 'm' }).promise();
        };
      JS

      calls = described_class.analyze_source(code, language: :javascript, file: 'index.js')
      actions = calls.flat_map(&:iam_actions).uniq.sort

      expect(actions).to eq(%w[
                              dynamodb:PutItem
                              s3:GetObject
                              s3:PutObject
                              sns:Publish
                            ])
    end

    it 'follows relative JS/TS imports for bundled node functions' do
      Dir.mktmpdir('veltrunode_iam_ts_') do |dir|
        FileUtils.mkdir_p(File.join(dir, 'src'))
        File.write(File.join(dir, 'src', 'repo.ts'), <<~TS)
          import { DynamoDBClient, QueryCommand } from '@aws-sdk/client-dynamodb';
          export const queryUsers = (c: DynamoDBClient) => c.send(new QueryCommand({ TableName: 'users' }));
        TS
        File.write(File.join(dir, 'src', 'handler.ts'), <<~TS)
          import { queryUsers } from './repo';
          import { S3Client, HeadObjectCommand } from '@aws-sdk/client-s3';
          export const handler = async () => {
            const s3 = new S3Client({});
            await s3.send(new HeadObjectCommand({ Bucket: 'meta-bkt', Key: 'x' }));
            return queryUsers({} as any);
          };
        TS

        fn = Veltrunode::Model::Function.new(:api, runtime: 'nodejs20.x', entry: 'src/handler.ts')
        result = described_class.analyze_function(fn, source_dir: dir)

        expect(result.language).to eq(:javascript)
        expect(result.analyzed_files).to eq(%w[src/handler.ts src/repo.ts])
        expect(result.inferred_actions).to eq(%w[dynamodb:Query s3:GetObject])
      end
    end
  end
end
