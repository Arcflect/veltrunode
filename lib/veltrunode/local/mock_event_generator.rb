# frozen_string_literal: true

require 'base64'
require 'digest'
require 'fileutils'
require 'json'
require 'securerandom'
require 'time'
require 'uri'

module Veltrunode
  module Local
    # `veltrunode invoke local` 向けの標準 AWS イベントペイロード JSON を生成・カスタマイズするジェネレータ。
    class MockEventGenerator
      DEFAULT_REGION = 'ap-northeast-1'
      DEFAULT_ACCOUNT_ID = '123456789012'
      MAX_RECORDS = 100

      HTTP_METHODS = %w[GET POST PUT PATCH DELETE HEAD OPTIONS ANY].freeze

      SERVICE_CATALOG = {
        's3:put' => {
          aliases: %w[s3 s3:object-created s3:putobject],
          description: 'Amazon S3 ObjectCreated:Put event notification',
          parameters: %w[bucket key size etag event_name region account_id records]
        },
        'sqs:receive' => {
          aliases: %w[sqs sqs:message],
          description: 'Amazon SQS Lambda event source mapping batch payload',
          parameters: %w[queue body message_id message_group_id deduplication_id attributes region account_id records]
        },
        'apigw:v2' => {
          aliases: %w[apigw apigw:http http-api http_api],
          description: 'Amazon API Gateway HTTP API (Payload Format Version 2.0) request event',
          parameters: %w[method path route_key query path_params headers body base64 stage api_id host region
                         account_id]
        },
        'scheduler:trigger' => {
          aliases: %w[scheduler eventbridge eventbridge:schedule eventbridge:scheduled],
          description: 'Amazon EventBridge Scheduler / Scheduled Event trigger payload',
          parameters: %w[schedule_name schedule_group source detail_type detail time region account_id]
        }
      }.freeze

      # 生成結果ラッパー
      Result = Struct.new(:service, :payload, :metadata, keyword_init: true) do
        def to_json_string(compact: false)
          compact ? "#{JSON.generate(payload)}\n" : "#{JSON.pretty_generate(payload)}\n"
        end

        def write(output_path, compact: false)
          path_str = output_path.to_s
          FileUtils.mkdir_p(File.dirname(File.expand_path(path_str)))
          File.write(path_str, to_json_string(compact: compact))
          path_str
        end

        def to_h
          {
            'service' => service,
            'event' => payload,
            'metadata' => metadata
          }
        end
      end

      class << self
        def supported_services
          SERVICE_CATALOG.keys
        end

        def service_catalog
          SERVICE_CATALOG.map do |name, info|
            {
              'service' => name,
              'aliases' => info[:aliases],
              'description' => info[:description],
              'parameters' => info[:parameters]
            }
          end
        end

        def resolve_service(raw_name)
          normalized = raw_name.to_s.strip.downcase
          if normalized.empty?
            raise ArgumentError,
                  "Service name is required. Supported services: #{supported_services.join(', ')}."
          end

          return normalized if SERVICE_CATALOG.key?(normalized)

          matched = SERVICE_CATALOG.find { |_k, v| v[:aliases].include?(normalized) }
          return matched.first if matched

          raise ArgumentError,
                "Unsupported mock event service '#{raw_name}'. " \
                "Supported services: #{supported_services.join(', ')}."
        end

        def generate(service, **)
          new(service, **).generate
        end

        def write(service, output_path, compact: false, **)
          result = service.is_a?(Result) ? service : generate(service, **)
          result.write(output_path, compact: compact)
          result
        end

        def parse_key_value_pairs(entries, separator: '=')
          Array(entries).each_with_object({}) do |entry, memo|
            if entry.is_a?(Hash)
              entry.each { |k, v| memo[k.to_s] = v.to_s }
              next
            end

            str = entry.to_s
            sep = select_separator(str, separator)
            key, val = str.split(sep, 2)
            if key.nil? || key.strip.empty? || val.nil?
              raise ArgumentError, "Invalid key-value parameter '#{entry}'. Expected 'key#{separator}value'."
            end

            memo[key.strip] = val.strip
          end
        end

        private

        def select_separator(str, preferred)
          return preferred if str.include?(preferred)
          return '=' if preferred == ':' && str.include?('=')

          preferred
        end
      end

      attr_reader :service, :params

      def initialize(service, **options)
        @service = self.class.resolve_service(service)
        @params = normalize_options(options)
      end

      def generate
        payload = case @service
                  when 's3:put'
                    build_s3_put_event
                  when 'sqs:receive'
                    build_sqs_receive_event
                  when 'apigw:v2'
                    build_apigw_v2_event
                  when 'scheduler:trigger'
                    build_scheduler_trigger_event
                  else
                    raise ArgumentError, "Unsupported mock event service '#{@service}'."
                  end

        Result.new(
          service: @service,
          payload: payload,
          metadata: {
            'region' => region,
            'account_id' => account_id,
            'generated_at' => event_time.iso8601
          }
        )
      end

      private

      def normalize_options(options)
        merged = {}
        options.each do |k, v|
          next if v.nil?

          merged[k.to_s.tr('-', '_')] = v
        end

        if merged['params']
          extra = self.class.parse_key_value_pairs(merged.delete('params'), separator: '=')
          extra.each do |k, v|
            norm_k = k.tr('-', '_')
            merged[norm_k] = v unless merged.key?(norm_k)
          end
        end

        merged
      end

      def region
        val = @params['region'].to_s.strip
        val.empty? ? DEFAULT_REGION : val
      end

      def account_id
        val = @params['account_id'].to_s.strip
        return DEFAULT_ACCOUNT_ID if val.empty?
        return val if val.match?(/\A\d{12}\z/)

        raise ArgumentError, "Invalid --account-id '#{val}'. Expected 12-digit AWS account ID."
      end

      def event_time
        @event_time ||= begin
          raw = @params['time'].to_s.strip
          raw.empty? ? Time.now.utc : Time.iso8601(raw).utc
        rescue ArgumentError
          raise ArgumentError, "Invalid --time '#{@params['time']}'. Expected ISO 8601 timestamp."
        end
      end

      def records_count
        raw = @params['records'] || @params['count']
        return 1 if raw.nil? || raw.to_s.strip.empty?

        count = Integer(raw.to_s, 10)
        unless count.between?(1, MAX_RECORDS)
          raise ArgumentError, "Invalid --records '#{raw}'. Expected integer between 1 and #{MAX_RECORDS}."
        end

        count
      rescue ArgumentError => e
        raise e if e.message.include?('--records')

        raise ArgumentError, "Invalid --records '#{raw}'. Expected integer between 1 and #{MAX_RECORDS}."
      end

      def build_s3_put_event
        bucket_name = non_empty_param('bucket', default: 'example-bucket')
        explicit_key = @params['key'].to_s.strip
        size = parse_non_negative_int(@params['size'], flag_name: '--size', default: 1024)
        event_name = non_empty_param('event_name', default: 'ObjectCreated:Put')
        count = records_count

        records = Array.new(count) do |idx|
          raw_key = resolve_s3_key(explicit_key, idx, count)
          encoded_key = encode_s3_object_key(raw_key)
          etag = resolve_s3_etag(bucket_name, raw_key, idx)

          {
            'eventVersion' => '2.1',
            'eventSource' => 'aws:s3',
            'awsRegion' => region,
            'eventTime' => event_time.iso8601(3),
            'eventName' => event_name,
            'userIdentity' => { 'principalId' => "AWS:AIDA#{account_id}" },
            'requestParameters' => { 'sourceIPAddress' => '127.0.0.1' },
            'responseElements' => {
              'x-amz-request-id' => format('VLT%013X', idx + 1),
              'x-amz-id-2' => Base64.strict_encode64("veltrunode-mock-s3-#{idx + 1}")
            },
            's3' => {
              's3SchemaVersion' => '1.0',
              'configurationId' => 'veltrunode-mock-event',
              'bucket' => {
                'name' => bucket_name,
                'ownerIdentity' => { 'principalId' => "A3NL1KOZZKExample#{idx}" },
                'arn' => "arn:aws:s3:::#{bucket_name}"
              },
              'object' => {
                'key' => encoded_key,
                'size' => size,
                'eTag' => etag,
                'sequencer' => format('%016X', (event_time.to_i * 1000) + idx)
              }
            }
          }
        end

        { 'Records' => records }
      end

      def resolve_s3_key(explicit_key, idx, count)
        return explicit_key unless explicit_key.empty?

        count == 1 ? 'uploads/sample.json' : "uploads/sample-#{idx + 1}.json"
      end

      def encode_s3_object_key(raw_key)
        cleaned = raw_key.sub(%r{\A/+}, '')
        cleaned.split('/', -1).map { |seg| URI.encode_www_form_component(seg) }.join('/')
      end

      def resolve_s3_etag(bucket_name, raw_key, idx)
        explicit = @params['etag'].to_s.strip
        return explicit unless explicit.empty?

        Digest::MD5.hexdigest("#{bucket_name}/#{raw_key}/#{idx}")
      end

      def build_sqs_receive_event
        queue_name = non_empty_param('queue', fallback_key: 'queue_name', default: 'example-queue')
        raw_body = @params.key?('body') ? @params['body'] : @params['message']
        body_str = normalize_body_string(raw_body, default: '{"message":"hello from sqs"}')
        custom_attrs = build_sqs_message_attributes(@params['attributes'] || @params['attr'])
        fifo = queue_name.end_with?('.fifo') ||
               !@params['message_group_id'].to_s.strip.empty? ||
               !@params['deduplication_id'].to_s.strip.empty?
        count = records_count
        sent_ms = (event_time.to_f * 1000).to_i

        records = Array.new(count) do |idx|
          msg_id = resolve_sqs_message_id(idx, count)
          attrs = {
            'ApproximateReceiveCount' => '1',
            'SentTimestamp' => (sent_ms + idx).to_s,
            'SenderId' => "AIDA#{account_id}",
            'ApproximateFirstReceiveTimestamp' => (sent_ms + idx + 15).to_s
          }
          if fifo
            attrs['MessageGroupId'] = non_empty_param('message_group_id', default: 'default-group')
            attrs['MessageDeduplicationId'] = non_empty_param(
              'deduplication_id',
              default: Digest::SHA256.hexdigest("#{msg_id}-#{idx}")[0, 16]
            )
            attrs['SequenceNumber'] = format('%020d', 18_849_496_460_467_696_128 + idx)
          end

          {
            'messageId' => msg_id,
            'receiptHandle' => Base64.strict_encode64("veltrunode-mock-receipt:#{queue_name}:#{msg_id}"),
            'body' => body_str,
            'attributes' => attrs,
            'messageAttributes' => custom_attrs,
            'md5OfBody' => Digest::MD5.hexdigest(body_str),
            'eventSource' => 'aws:sqs',
            'eventSourceARN' => "arn:aws:sqs:#{region}:#{account_id}:#{queue_name}",
            'awsRegion' => region
          }
        end

        { 'Records' => records }
      end

      def resolve_sqs_message_id(idx, count)
        explicit = @params['message_id'].to_s.strip
        return SecureRandom.uuid if explicit.empty?

        count == 1 ? explicit : "#{explicit}-#{idx + 1}"
      end

      def build_sqs_message_attributes(raw_attrs)
        return {} if raw_attrs.nil? || (raw_attrs.respond_to?(:empty?) && raw_attrs.empty?)

        pairs = self.class.parse_key_value_pairs(raw_attrs, separator: '=')
        pairs.each_with_object({}) do |(k, v), memo|
          memo[k] = {
            'stringValue' => v,
            'stringListValues' => [],
            'binaryListValues' => [],
            'dataType' => 'String'
          }
        end
      end

      def normalize_body_string(val, default:)
        return default if val.nil?
        return JSON.generate(val) if val.is_a?(Hash) || val.is_a?(Array)

        val.to_s
      end

      def build_apigw_v2_event
        http_method = resolve_http_method
        raw_path, inline_query = split_path_and_query(non_empty_param('path', default: '/items'))
        query_params = merge_query_parameters(inline_query, @params['query'])
        raw_query = query_params.empty? ? '' : URI.encode_www_form(query_params)
        path_params = parse_optional_pairs(@params['path_params'] || @params['path_param'], separator: '=')

        stage = non_empty_param('stage', default: '$default')
        api_id = non_empty_param('api_id', default: 'veltrunode01')
        domain = non_empty_param('host', default: "#{api_id}.execute-api.#{region}.amazonaws.com")
        route_key = non_empty_param('route_key', default: "#{http_method} #{raw_path}")
        body_raw = @params.key?('body') ? normalize_body_string(@params['body'], default: nil) : nil
        base64_encoded = truthy?(@params['base64'])
        body_val = body_raw && base64_encoded ? Base64.strict_encode64(body_raw) : body_raw
        headers = build_apigw_headers(domain, body_raw)

        event = {
          'version' => '2.0',
          'routeKey' => route_key,
          'rawPath' => raw_path,
          'rawQueryString' => raw_query,
          'headers' => headers,
          'requestContext' => {
            'accountId' => account_id,
            'apiId' => api_id,
            'domainName' => domain,
            'domainPrefix' => domain.split('.').first,
            'http' => {
              'method' => http_method,
              'path' => raw_path,
              'protocol' => 'HTTP/1.1',
              'sourceIp' => '127.0.0.1',
              'userAgent' => headers['user-agent']
            },
            'requestId' => SecureRandom.uuid,
            'routeKey' => route_key,
            'stage' => stage,
            'time' => event_time.strftime('%d/%b/%Y:%H:%M:%S +0000'),
            'timeEpoch' => (event_time.to_f * 1000).to_i
          },
          'isBase64Encoded' => base64_encoded
        }
        event['queryStringParameters'] = query_params unless query_params.empty?
        event['pathParameters'] = path_params unless path_params.empty?
        event['body'] = body_val unless body_val.nil?
        event
      end

      def resolve_http_method
        raw = non_empty_param('method', fallback_key: 'http_method', default: 'GET').upcase
        return raw if HTTP_METHODS.include?(raw)

        raise ArgumentError, "Invalid --method '#{raw}'. Supported methods: #{HTTP_METHODS.join(', ')}."
      end

      def split_path_and_query(raw_path)
        path_part, query_part = raw_path.split('?', 2)
        normalized = path_part.to_s.strip
        normalized = '/items' if normalized.empty?
        normalized = "/#{normalized}" unless normalized.start_with?('/')
        [normalized, query_part]
      end

      def merge_query_parameters(inline_query, extra_query)
        merged = {}
        URI.decode_www_form(inline_query).each { |k, v| merged[k] = v } if inline_query && !inline_query.empty?

        Array(extra_query).each do |entry|
          if entry.is_a?(Hash)
            entry.each { |k, v| merged[k.to_s] = v.to_s }
          elsif entry.to_s.include?('&') && !entry.to_s.start_with?('{')
            URI.decode_www_form(entry.to_s).each { |k, v| merged[k] = v }
          else
            merged.merge!(self.class.parse_key_value_pairs([entry], separator: '='))
          end
        end
        merged
      end

      def build_apigw_headers(domain, body_raw)
        defaults = {
          'accept' => 'application/json',
          'host' => domain,
          'user-agent' => 'veltrunode-mock-event/1.0',
          'x-forwarded-for' => '127.0.0.1',
          'x-forwarded-port' => '443',
          'x-forwarded-proto' => 'https'
        }
        defaults['content-type'] = 'application/json' unless body_raw.nil? || body_raw.empty?

        custom = parse_optional_pairs(@params['headers'] || @params['header'], separator: ':')
        custom.each { |k, v| defaults[k.downcase] = v }
        defaults
      end

      def build_scheduler_trigger_event
        sched_name = non_empty_param('schedule_name', fallback_key: 'schedule', default: nil) ||
                     non_empty_param('rule', default: 'example-schedule')
        sched_group = non_empty_param('schedule_group', default: 'default')
        source = non_empty_param('source', default: 'aws.scheduler')
        detail_type = non_empty_param('detail_type', default: 'Scheduled Event')
        detail = parse_scheduler_detail(@params.key?('detail') ? @params['detail'] : @params['payload'])
        resource_arn = if source == 'aws.events'
                         "arn:aws:events:#{region}:#{account_id}:rule/#{sched_name}"
                       else
                         "arn:aws:scheduler:#{region}:#{account_id}:schedule/#{sched_group}/#{sched_name}"
                       end

        {
          'version' => '0',
          'id' => SecureRandom.uuid,
          'detail-type' => detail_type,
          'source' => source,
          'account' => account_id,
          'time' => event_time.iso8601,
          'region' => region,
          'resources' => [resource_arn],
          'detail' => detail
        }
      end

      def parse_scheduler_detail(raw)
        return {} if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)
        return raw if raw.is_a?(Hash) || raw.is_a?(Array)

        JSON.parse(raw.to_s)
      rescue JSON::ParserError => e
        raise ArgumentError, "Invalid JSON for --detail: #{e.message}"
      end

      def parse_optional_pairs(raw, separator: '=')
        return {} if raw.nil? || (raw.respond_to?(:empty?) && raw.empty?)

        self.class.parse_key_value_pairs(raw, separator: separator)
      end

      def truthy?(val)
        return true if val == true

        %w[true 1 yes on].include?(val.to_s.strip.downcase)
      end

      def non_empty_param(key, fallback_key: nil, default: nil)
        val = @params[key].to_s.strip
        val = @params[fallback_key].to_s.strip if val.empty? && fallback_key
        val.empty? ? default : val
      end

      def parse_non_negative_int(raw, flag_name:, default:)
        return default if raw.nil? || raw.to_s.strip.empty?

        val = Integer(raw.to_s, 10)
        raise ArgumentError, "Invalid #{flag_name} '#{raw}': must be >= 0." if val.negative?

        val
      rescue ArgumentError => e
        raise e if e.message.include?(flag_name)

        raise ArgumentError, "Invalid #{flag_name} '#{raw}'. Expected non-negative integer."
      end
    end
  end
end
