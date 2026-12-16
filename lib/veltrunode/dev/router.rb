# frozen_string_literal: true

require 'base64'
require 'json'
require 'securerandom'
require 'time'
require 'uri'

module Veltrunode
  module Dev
    # Application モデル（HTTP API / REST API / Function URL / 関数定義）から
    # ローカル開発サーバー用ルーティングテーブルを構築し、
    # HTTP リクエスト ↔ Lambda イベント / レスポンスの相互変換を行うルーター
    class Router
      Route = Struct.new(:http_method, :path, :target_function, :source, :payload_format, :priority,
                         keyword_init: true) do
        def route_key
          return '$default' if path == '$default'

          "#{http_method} #{path}"
        end

        def to_h
          {
            'method' => http_method,
            'path' => path,
            'target_function' => target_function,
            'source' => source.to_s,
            'payload_format' => payload_format.to_s
          }
        end
      end

      MatchResult = Struct.new(:route, :function, :path_parameters, keyword_init: true)

      attr_reader :application, :routes

      def initialize(application)
        @application = application
        @functions_by_name = Array(application.respond_to?(:functions) ? application.functions : [])
                             .to_h { |fn| [fn.logical_name.to_s, fn] }
        @routes = build_routes.freeze
      end

      def match(http_method, raw_path)
        method_up = http_method.to_s.strip.upcase
        clean_path = normalize_request_path(raw_path)

        candidates = @routes.filter_map do |route|
          next unless method_matches?(route.http_method, method_up)

          params = match_path(route.path, clean_path)
          next unless params

          fn = @functions_by_name[route.target_function.to_s]
          next unless fn

          [route, fn, params]
        end

        return nil if candidates.empty?

        best_route, best_fn, best_params = candidates.min_by do |(route, _fn, _params)|
          [route.priority, specificity_rank(route)]
        end

        MatchResult.new(route: best_route, function: best_fn, path_parameters: best_params)
      end

      def build_lambda_event(match_result:, method:, path:, query: '', headers: {}, body: '', host: '127.0.0.1:3000')
        query_params = parse_query_string(query)
        norm_headers = normalize_headers(headers)
        clean_path = normalize_request_path(path)
        req_id = SecureRandom.uuid
        now = Time.now.utc

        if match_result.route.payload_format == :v1
          build_v1_event(
            method: method,
            path: clean_path,
            query_params: query_params,
            path_params: match_result.path_parameters,
            headers: norm_headers,
            body: body,
            req_id: req_id,
            now: now,
            host: host
          )
        else
          build_v2_event(
            route: match_result.route,
            method: method,
            path: clean_path,
            raw_query: query.to_s,
            query_params: query_params,
            path_params: match_result.path_parameters,
            headers: norm_headers,
            body: body,
            req_id: req_id,
            now: now,
            host: host
          )
        end
      end

      def format_lambda_response(raw_result)
        if raw_result.is_a?(Hash) && (raw_result.key?('statusCode') || raw_result.key?(:statusCode))
          status_code = (raw_result['statusCode'] || raw_result[:statusCode]).to_i
          status_code = 200 if status_code < 100 || status_code > 599
          raw_headers = raw_result['headers'] || raw_result[:headers] || {}
          headers = raw_headers.is_a?(Hash) ? raw_headers.transform_keys(&:to_s).transform_values(&:to_s) : {}

          raw_body = raw_result.key?('body') ? raw_result['body'] : raw_result[:body]
          is_b64 = raw_result['isBase64Encoded'] || raw_result[:isBase64Encoded]
          body_str = if raw_body.nil?
                       ''
                     elsif is_b64
                       Base64.decode64(raw_body.to_s)
                     elsif raw_body.is_a?(String)
                       raw_body
                     else
                       JSON.generate(raw_body)
                     end

          unless headers.keys.any? { |k| k.casecmp?('content-type') }
            headers['Content-Type'] = raw_body.is_a?(String) ? 'text/plain; charset=utf-8' : 'application/json'
          end

          { status: status_code, headers: headers, body: body_str }
        elsif raw_result.is_a?(String)
          { status: 200, headers: { 'Content-Type' => 'text/plain; charset=utf-8' }, body: raw_result }
        else
          { status: 200, headers: { 'Content-Type' => 'application/json' }, body: JSON.generate(raw_result) }
        end
      end

      private

      def build_routes
        list = []

        # 1. API Gateway HTTP API (v2) ルート
        http_apis = @application.respond_to?(:http_apis) ? Array(@application.http_apis) : []
        http_apis.each do |api|
          Array(api.routes).each do |r|
            fmt = r.payload_format_version == '1.0' ? :v1 : :v2
            list << Route.new(
              http_method: r.method.to_s.upcase,
              path: r.path.to_s,
              target_function: r.target_function.to_s,
              source: :http_api,
              payload_format: fmt,
              priority: 1
            )
          end
        end

        # 2. API Gateway REST API (v1) メソッド
        rest_apis = @application.respond_to?(:rest_apis) ? Array(@application.rest_apis) : []
        rest_apis.each do |api|
          Array(api.methods).each do |m|
            next unless m.path && !m.path.to_s.empty?

            list << Route.new(
              http_method: m.method.to_s.upcase,
              path: m.path.to_s,
              target_function: m.target_function.to_s,
              source: :rest_api,
              payload_format: :v1,
              priority: 2
            )
          end
        end

        has_api_routes = !list.empty?

        # 3. Lambda Function URL エンドポイント
        @functions_by_name.each do |fn_name, fn|
          next unless fn.respond_to?(:function_url?) && fn.function_url?

          list << Route.new(
            http_method: 'ANY', path: "/#{fn_name}", target_function: fn_name,
            source: :function_url, payload_format: :v2, priority: 3
          )
          list << Route.new(
            http_method: 'ANY', path: "/#{fn_name}/{proxy+}", target_function: fn_name,
            source: :function_url, payload_format: :v2, priority: 3
          )
        end

        # 4. 全関数のダイレクトローカル実行エンドポイント (/functions/<name>)
        @functions_by_name.each_key do |fn_name|
          list << Route.new(
            http_method: 'ANY', path: "/functions/#{fn_name}", target_function: fn_name,
            source: :function, payload_format: :v2, priority: 4
          )
          list << Route.new(
            http_method: 'ANY', path: "/functions/#{fn_name}/{proxy+}", target_function: fn_name,
            source: :function, payload_format: :v2, priority: 4
          )
        end

        # 5. API ルート未定義かつ単一関数の場合はルート '/' へ自動マウント
        if !has_api_routes && @functions_by_name.size == 1
          only_name = @functions_by_name.keys.first
          list << Route.new(
            http_method: 'ANY', path: '/', target_function: only_name,
            source: :default_function, payload_format: :v2, priority: 5
          )
        end

        list
      end

      def normalize_request_path(raw_path)
        p = raw_path.to_s.strip
        return '/' if p.empty?

        p = "/#{p}" unless p.start_with?('/')
        p.length > 1 ? p.sub(%r{/+\z}, '') : p
      end

      def method_matches?(route_method, req_method)
        route_method == 'ANY' || route_method == req_method
      end

      def match_path(pattern, req_path)
        return {} if pattern == '$default'

        norm_pat = normalize_request_path(pattern)
        return {} if norm_pat == req_path

        pat_segments = norm_pat.split('/').reject(&:empty?)
        req_segments = req_path.split('/').reject(&:empty?)
        params = {}

        pat_segments.each_with_index do |seg, idx|
          if seg.start_with?('{') && seg.end_with?('+}')
            param_name = seg[1..-3]
            return nil if idx >= req_segments.size

            params[param_name] = req_segments[idx..].join('/')
            return params
          elsif seg.start_with?('{') && seg.end_with?('}')
            param_name = seg[1..-2]
            return nil if idx >= req_segments.size

            params[param_name] = URI.decode_www_form_component(req_segments[idx])
          elsif req_segments[idx] != seg
            return nil
          end
        end

        pat_segments.size == req_segments.size ? params : nil
      end

      def specificity_rank(route)
        return [3, 0, 0] if route.path == '$default'

        has_proxy = route.path.include?('+}') ? 2 : 0
        param_count = route.path.scan(/\{[^}]+\}/).size
        method_rank = route.http_method == 'ANY' ? 1 : 0
        [has_proxy, param_count, method_rank]
      end

      def parse_query_string(query)
        return {} if query.nil? || query.to_s.strip.empty?

        URI.decode_www_form(query.to_s).to_h
      rescue ArgumentError
        {}
      end

      def normalize_headers(headers)
        return {} unless headers.is_a?(Hash)

        headers.each_with_object({}) { |(k, v), memo| memo[k.to_s.downcase] = v.to_s }
      end

      def build_v2_event(route:, method:, path:, raw_query:, query_params:, path_params:, headers:, body:,
                         req_id:, now:, host:)
        event = {
          'version' => '2.0',
          'routeKey' => route.route_key,
          'rawPath' => path,
          'rawQueryString' => raw_query,
          'headers' => headers,
          'requestContext' => {
            'accountId' => '000000000000',
            'apiId' => 'veltrunode-local',
            'domainName' => host,
            'http' => {
              'method' => method.to_s.upcase,
              'path' => path,
              'protocol' => 'HTTP/1.1',
              'sourceIp' => '127.0.0.1',
              'userAgent' => headers['user-agent'] || 'veltrunode-dev'
            },
            'requestId' => req_id,
            'routeKey' => route.route_key,
            'stage' => @application.respond_to?(:stage) ? @application.stage.to_s : 'dev',
            'time' => now.iso8601,
            'timeEpoch' => (now.to_f * 1000).to_i
          },
          'isBase64Encoded' => false
        }
        event['queryStringParameters'] = query_params unless query_params.empty?
        event['pathParameters'] = path_params unless path_params.empty?
        event['body'] = body unless body.nil? || body.empty?
        event
      end

      def build_v1_event(method:, path:, query_params:, path_params:, headers:, body:, req_id:, now:, host:)
        {
          'resource' => path,
          'path' => path,
          'httpMethod' => method.to_s.upcase,
          'headers' => headers,
          'queryStringParameters' => query_params.empty? ? nil : query_params,
          'pathParameters' => path_params.empty? ? nil : path_params,
          'stageVariables' => nil,
          'requestContext' => {
            'accountId' => '000000000000',
            'apiId' => 'veltrunode-local',
            'domainName' => host,
            'httpMethod' => method.to_s.upcase,
            'path' => path,
            'requestId' => req_id,
            'stage' => @application.respond_to?(:stage) ? @application.stage.to_s : 'dev',
            'requestTimeEpoch' => (now.to_f * 1000).to_i
          },
          'body' => body.nil? || body.empty? ? nil : body,
          'isBase64Encoded' => false
        }
      end
    end
  end
end
