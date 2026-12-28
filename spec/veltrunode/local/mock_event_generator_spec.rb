# frozen_string_literal: true

require 'base64'
require 'digest'
require 'json'
require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'veltrunode/cli'
require 'veltrunode/local/mock_event_generator'

RSpec.describe Veltrunode::Local::MockEventGenerator do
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

  describe 's3:put event generation' do
    it 'generates standard S3 ObjectCreated:Put event JSON with customizable parameters' do
      res = described_class.generate(
        's3:put',
        bucket: 'invoices-prod',
        key: '2026/12/invoice report.pdf',
        size: 4096,
        etag: '0123456789abcdef0123456789abcdef',
        region: 'us-west-2',
        account_id: '111122223333',
        time: '2026-12-28T10:00:00Z'
      )

      expect(res.service).to eq('s3:put')
      records = res.payload['Records']
      expect(records.size).to eq(1)

      rec = records.first
      expect(rec['eventVersion']).to eq('2.1')
      expect(rec['eventSource']).to eq('aws:s3')
      expect(rec['eventName']).to eq('ObjectCreated:Put')
      expect(rec['awsRegion']).to eq('us-west-2')
      expect(rec['eventTime']).to eq('2026-12-28T10:00:00.000Z')
      expect(rec.dig('s3', 'bucket', 'name')).to eq('invoices-prod')
      expect(rec.dig('s3', 'bucket', 'arn')).to eq('arn:aws:s3:::invoices-prod')
      expect(rec.dig('s3', 'object', 'key')).to eq('2026/12/invoice+report.pdf')
      expect(rec.dig('s3', 'object', 'size')).to eq(4096)
      expect(rec.dig('s3', 'object', 'eTag')).to eq('0123456789abcdef0123456789abcdef')
    end

    it 'supports multiple S3 records and service aliases' do
      res = described_class.generate('s3', bucket: 'batch-bkt', records: 3)
      expect(res.service).to eq('s3:put')
      keys = res.payload['Records'].map { |r| r.dig('s3', 'object', 'key') }
      expect(keys).to eq(%w[uploads/sample-1.json uploads/sample-2.json uploads/sample-3.json])
    end
  end

  describe 'sqs:receive event generation' do
    it 'generates standard SQS batch event with accurate MD5 and custom messageAttributes' do
      body = '{"orderId":"ORD-99","amount":2500}'
      res = described_class.generate(
        'sqs:receive',
        queue: 'order-events',
        body: body,
        message_id: 'msg-001',
        attributes: ['traceId=abc-123', 'priority=high'],
        region: 'ap-northeast-1',
        account_id: '999988887777',
        time: '2026-12-28T12:00:00Z'
      )

      expect(res.service).to eq('sqs:receive')
      rec = res.payload['Records'].first
      expect(rec['messageId']).to eq('msg-001')
      expect(rec['body']).to eq(body)
      expect(rec['md5OfBody']).to eq(Digest::MD5.hexdigest(body))
      expect(rec['eventSource']).to eq('aws:sqs')
      expect(rec['eventSourceARN']).to eq('arn:aws:sqs:ap-northeast-1:999988887777:order-events')
      expect(rec.dig('messageAttributes', 'traceId', 'stringValue')).to eq('abc-123')
      expect(rec.dig('messageAttributes', 'priority', 'dataType')).to eq('String')
    end

    it 'automatically populates FIFO attributes for .fifo queues and supports batch records' do
      res = described_class.generate(
        'sqs',
        queue: 'payments.fifo',
        message_group_id: 'tenant-1',
        deduplication_id: 'dedup-xyz',
        records: 2
      )

      expect(res.service).to eq('sqs:receive')
      expect(res.payload['Records'].size).to eq(2)
      attrs = res.payload['Records'].first['attributes']
      expect(attrs['MessageGroupId']).to eq('tenant-1')
      expect(attrs['MessageDeduplicationId']).to eq('dedup-xyz')
      expect(attrs['SequenceNumber']).to match(/\A\d{20}\z/)
    end
  end

  describe 'apigw:v2 event generation' do
    it 'generates API Gateway HTTP API Payload Format 2.0 event with query, path params, headers, and body' do
      res = described_class.generate(
        'apigw:v2',
        method: 'post',
        path: '/v1/users/42?role=admin&active=true',
        query: ['page=2'],
        path_params: ['id=42'],
        headers: ['X-Api-Key: secret-token', 'Authorization=Bearer xyz'],
        body: '{"name":"Alice"}',
        stage: 'prod',
        api_id: 'abc12345',
        time: '2026-12-28T09:30:00Z'
      )

      ev = res.payload
      expect(ev['version']).to eq('2.0')
      expect(ev['routeKey']).to eq('POST /v1/users/42')
      expect(ev['rawPath']).to eq('/v1/users/42')
      expect(ev['queryStringParameters']).to eq('role' => 'admin', 'active' => 'true', 'page' => '2')
      expect(ev['rawQueryString']).to include('role=admin', 'page=2')
      expect(ev['pathParameters']).to eq('id' => '42')
      expect(ev['headers']['x-api-key']).to eq('secret-token')
      expect(ev['headers']['authorization']).to eq('Bearer xyz')
      expect(ev['headers']['content-type']).to eq('application/json')
      expect(ev['body']).to eq('{"name":"Alice"}')
      expect(ev['isBase64Encoded']).to be(false)
      expect(ev.dig('requestContext', 'http', 'method')).to eq('POST')
      expect(ev.dig('requestContext', 'stage')).to eq('prod')
      expect(ev.dig('requestContext', 'apiId')).to eq('abc12345')
    end

    it 'encodes body as Base64 when base64 option is enabled and rejects invalid HTTP methods' do
      res = described_class.generate('apigw:v2', method: 'PUT', path: '/upload', body: 'raw-bytes', base64: true)
      expect(res.payload['isBase64Encoded']).to be(true)
      expect(res.payload['body']).to eq(Base64.strict_encode64('raw-bytes'))

      expect do
        described_class.generate('apigw:v2', method: 'TRACE')
      end.to raise_error(ArgumentError, /--method/)
    end
  end

  describe 'scheduler:trigger event generation' do
    it 'generates EventBridge Scheduler trigger payload with parsed JSON detail' do
      res = described_class.generate(
        'scheduler:trigger',
        schedule_name: 'nightly-billing',
        schedule_group: 'finance',
        detail: '{"dryRun":false,"batchSize":500}',
        region: 'ap-northeast-1',
        account_id: '123456789012',
        time: '2026-12-28T03:00:00Z'
      )

      ev = res.payload
      expect(ev['version']).to eq('0')
      expect(ev['source']).to eq('aws.scheduler')
      expect(ev['detail-type']).to eq('Scheduled Event')
      expect(ev['time']).to eq('2026-12-28T03:00:00Z')
      expect(ev['resources']).to eq(['arn:aws:scheduler:ap-northeast-1:123456789012:schedule/finance/nightly-billing'])
      expect(ev['detail']).to eq('dryRun' => false, 'batchSize' => 500)
    end

    it 'formats EventBridge rule ARN when source is aws.events and validates JSON detail' do
      res = described_class.generate('eventbridge', schedule_name: 'daily-sync', source: 'aws.events')
      expect(res.service).to eq('scheduler:trigger')
      expect(res.payload['resources']).to eq(['arn:aws:events:ap-northeast-1:123456789012:rule/daily-sync'])

      expect do
        described_class.generate('scheduler:trigger', detail: '{invalid json')
      end.to raise_error(ArgumentError, /Invalid JSON for --detail/)
    end
  end

  describe 'generic parameters, file writing, and validation' do
    it 'supports generic --param overrides and writes JSON files creating parent directories' do
      Dir.mktmpdir do |dir|
        out_path = File.join(dir, 'events', 'custom-s3.json')
        result = described_class.write(
          's3:put',
          out_path,
          compact: true,
          params: ['bucket=param-bucket', 'key=nested/item.txt', 'size=2048']
        )

        expect(File.file?(out_path)).to be(true)
        raw = File.read(out_path)
        expect(raw.lines.size).to eq(1)
        parsed = JSON.parse(raw)
        expect(parsed.dig('Records', 0, 's3', 'bucket', 'name')).to eq('param-bucket')
        expect(parsed.dig('Records', 0, 's3', 'object', 'key')).to eq('nested/item.txt')
        expect(parsed.dig('Records', 0, 's3', 'object', 'size')).to eq(2048)
        expect(result.payload).to eq(parsed)
      end
    end

    it 'raises ArgumentError on unsupported service, invalid account ID, time, or record count' do
      expect { described_class.generate('dynamodb:insert') }.to raise_error(ArgumentError, /Unsupported mock event/)
      expect { described_class.generate('s3:put', account_id: '123') }.to raise_error(ArgumentError, /--account-id/)
      expect { described_class.generate('s3:put', time: 'not-a-time') }.to raise_error(ArgumentError, /--time/)
      expect { described_class.generate('s3:put', records: 0) }.to raise_error(ArgumentError, /--records/)
    end
  end

  describe 'CLI integration (veltrunode mock event) and invoke local interoperability' do
    it 'outputs valid JSON to stdout for all 4 services and writes to file with --output' do
      code_s3, out_s3, err_s3 = capture_cli([
                                              'mock', 'event', 's3:put',
                                              '--bucket', 'cli-bucket',
                                              '--key', 'raw/data.csv',
                                              '--compact'
                                            ])
      expect(code_s3).to eq(0)
      expect(err_s3).to be_empty
      expect(out_s3.lines.size).to eq(1)
      expect(JSON.parse(out_s3).dig('Records', 0, 's3', 'bucket', 'name')).to eq('cli-bucket')

      code_sqs, out_sqs, = capture_cli(['mock', 'event', 'sqs:receive', '--queue', 'jobs-q', '--body', 'ping'])
      expect(code_sqs).to eq(0)
      expect(JSON.parse(out_sqs).dig('Records', 0, 'eventSourceARN')).to end_with(':jobs-q')

      code_api, out_api, = capture_cli([
                                         'mock', 'event', 'apigw:v2',
                                         '--method', 'GET',
                                         '--path', '/health',
                                         '--header', 'X-Env: staging'
                                       ])
      expect(code_api).to eq(0)
      parsed_api = JSON.parse(out_api)
      expect(parsed_api['rawPath']).to eq('/health')
      expect(parsed_api.dig('headers', 'x-env')).to eq('staging')

      code_sch, out_sch, = capture_cli([
                                         'mock', 'event', 'scheduler:trigger',
                                         '--schedule-name', 'hourly-report',
                                         '--detail', '{"window":"1h"}'
                                       ])
      expect(code_sch).to eq(0)
      expect(JSON.parse(out_sch)['detail']).to eq('window' => '1h')

      Dir.mktmpdir do |dir|
        target = File.join(dir, 'mock', 'apigw.json')
        code_f, out_f, err_f = capture_cli(['mock', 'event', 'apigw:v2', '--path', '/orders', '-o', target])
        expect(code_f).to eq(0)
        expect(err_f).to be_empty
        expect(out_f).to include("Mock event (apigw:v2) written to: #{target}")
        expect(JSON.parse(File.read(target))['rawPath']).to eq('/orders')
      end
    end

    it 'supports --format json schema, --list, error exit code 2, --help, and shell completions' do
      code_j, out_j, = capture_cli(['mock', 'event', 's3:put', '--bucket', 'json-bkt', '--format', 'json'])
      expect(code_j).to eq(0)
      envelope = JSON.parse(out_j)
      expect(envelope['status']).to eq('success')
      expect(envelope['command']).to eq('mock event')
      expect(envelope.dig('data', 'service')).to eq('s3:put')
      expect(envelope.dig('data', 'event', 'Records', 0, 's3', 'bucket', 'name')).to eq('json-bkt')

      code_list, out_list, = capture_cli(['mock', 'event', '--list'])
      expect(code_list).to eq(0)
      expect(out_list).to include('s3:put', 'sqs:receive', 'apigw:v2', 'scheduler:trigger')

      code_err, _out_err, err_msg = capture_cli(['mock', 'event', 'unknown:svc'])
      expect(code_err).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
      expect(err_msg).to include('Unsupported mock event service')

      code_help, out_help, = capture_cli(['--help'])
      expect(code_help).to eq(0)
      expect(out_help).to include('mock event SERVICE')

      zsh_script = Veltrunode::CLI::CompletionGenerator.generate('zsh')
      expect(zsh_script).to include('s3\\:put:', 'sqs\\:receive:', 'apigw\\:v2:', 'scheduler\\:trigger:')
    end

    it 'pipes generated mock event directly into invoke local via --event - and via saved JSON file' do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, 'handler.rb'), <<~RUBY)
          def process(event:, context:)
            rec = event['Records'].first
            {
              'bucket' => rec.dig('s3', 'bucket', 'name'),
              'key' => rec.dig('s3', 'object', 'key'),
              'fn' => context.function_name
            }
          end
        RUBY

        vf = File.join(dir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application 'mock-e2e' do
            aws region: 'ap-northeast-1'
            runtime ruby: '3.3'

            function :processor do
              handler 'handler.process'
              memory 256
            end
          end
        RUBY

        # 1. Generate mock S3 event to stdout and pipe to invoke local --event -
        gen_code, event_json, = capture_cli([
                                              'mock', 'event', 's3:put',
                                              '--bucket', 'pipe-bucket',
                                              '--key', 'events/hello.json'
                                            ])
        expect(gen_code).to eq(0)

        inv_code, inv_out, inv_err = capture_cli(
          ['invoke', 'local', 'processor', '--file', vf, '--event', '-'],
          stdin_str: event_json
        )
        expect(inv_code).to eq(0)
        expect(inv_err).to be_empty
        expect(JSON.parse(inv_out)).to eq(
          'bucket' => 'pipe-bucket',
          'key' => 'events/hello.json',
          'fn' => 'processor'
        )

        # 2. Save mock S3 event to file and invoke local --event <file>
        event_file = File.join(dir, 'events', 's3.json')
        file_code, = capture_cli([
                                   'mock', 'event', 's3:put',
                                   '--bucket', 'file-bucket',
                                   '--key', 'inbox/item.json',
                                   '--output', event_file
                                 ])
        expect(file_code).to eq(0)

        inv2_code, inv2_out, inv2_err = capture_cli([
                                                      'invoke', 'local', 'processor',
                                                      '--file', vf,
                                                      '--event', event_file
                                                    ])
        expect(inv2_code).to eq(0)
        expect(inv2_err).to be_empty
        expect(JSON.parse(inv2_out)['bucket']).to eq('file-bucket')
      end
    end
  end
end
