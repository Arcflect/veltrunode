# frozen_string_literal: true

require 'json'
require_relative '../runner/lambda_context'
require_relative 'mock_event_generator'

module Veltrunode
  module Local
    # コンソール（IRB / Pry）内で提供するモックイベントオブジェクト。
    # Hash を継承しているため標準の Lambda イベント（event['Records'], event.dig(...) 等）として
    # そのままハンドラーへ渡せる一方、モック生成・差し替え用ヘルパーも備える。
    class ConsoleEvent < Hash
      attr_reader :service

      class << self
        def from(data = {}, service: nil)
          ev = new(service: service)
          ev.replace_payload(data, service: service)
          ev
        end

        def mock(service, **)
          res = MockEventGenerator.generate(service, **)
          from(res.payload, service: res.service)
        end
      end

      def initialize(service: nil)
        super()
        @service = service
      end

      def replace_payload(data, service: @service)
        clear
        @service = service
        return self unless data.is_a?(Hash)

        data.each { |k, v| self[k.to_s] = v }
        self
      end

      def mock!(service, **)
        res = MockEventGenerator.generate(service, **)
        replace_payload(res.payload, service: res.service)
      end

      def reset!
        clear
        @service = nil
        self
      end

      def to_json_pretty
        JSON.pretty_generate(to_h)
      end
    end

    # IRB / Pry セッションのバインディング対象（REPL の評価コンテキスト）。
    # `event` / `context` / `Event` / `Context` オブジェクトおよび `invoke`, `mock_event`, `reload!` 等の
    # デバッグ用ヘルパーメソッドを提供する。
    class ConsoleSession
      attr_reader :application,
                  :function,
                  :event,
                  :context,
                  :loaded_files,
                  :loaded_env_files,
                  :gem_paths,
                  :efs_mappings,
                  :warnings

      def initialize(
        application:,
        function: nil,
        event: nil,
        context: nil,
        env_vars: {},
        secret_keys: [],
        loaded_files: [],
        loaded_env_files: [],
        gem_paths: [],
        efs_mappings: [],
        warnings: [],
        invoker: nil,
        reloader: nil,
        function_selector: nil,
        output: $stdout
      )
        @application = application
        @function = function
        @event = event.is_a?(ConsoleEvent) ? event : ConsoleEvent.from(event || {})
        @context = context || build_default_context(application, function)
        @env_vars = env_vars.dup
        @secret_keys = Array(secret_keys).map(&:to_s)
        @loaded_files = Array(loaded_files).dup
        @loaded_env_files = Array(loaded_env_files).dup
        @gem_paths = Array(gem_paths).dup
        @efs_mappings = Array(efs_mappings).dup
        @warnings = Array(warnings).dup
        @invoker = invoker
        @reloader = reloader
        @function_selector = function_selector
        @output = output
      end

      # 現在の対象関数ハンドラーをモック Event / Context で即時呼び出す
      def invoke(custom_event = nil, custom_context = nil)
        raise Veltrunode::Error, 'No target function selected. Call `select_function(:name)` first.' unless @function
        raise Veltrunode::Error, 'Invoker is not configured for this console session.' unless @invoker

        ev = custom_event.nil? ? @event : normalize_event_arg(custom_event)
        ctx = custom_context || @context
        @invoker.call(@function, ev, ctx)
      end
      alias call invoke

      # 指定サービスの AWS モックイベントを新規生成して返す（現在の `event` は変更しない）
      def mock_event(service, **)
        ConsoleEvent.mock(service, **)
      end

      # 指定サービスの AWS モックイベントを生成し、現在の `event` を上書きする
      def mock_event!(service, **)
        @event.mock!(service, **)
      end

      # 新しい LambdaContext を生成して現在の `context` を更新する
      def reset_context!(**overrides)
        @context = build_default_context(@application, @function, **overrides)
      end

      # プロジェクトコードと .env 環境変数を再読み込みする
      def reload!
        return { 'reloaded' => false } unless @reloader

        info = @reloader.call
        if info.is_a?(Hash)
          @env_vars = info[:env_vars] if info.key?(:env_vars)
          @loaded_files = Array(info[:loaded_files]) if info.key?(:loaded_files)
          @loaded_env_files = Array(info[:loaded_env_files]) if info.key?(:loaded_env_files)
          @warnings = Array(info[:warnings]) if info.key?(:warnings)
        end
        { 'reloaded' => true, 'loaded_files' => @loaded_files.size, 'env_files' => @loaded_env_files.size }
      end

      # マルチ関数アプリにおいて対話セッション中に対象関数を切り替える
      def select_function(name)
        raise Veltrunode::Error, 'Function switching is not configured for this session.' unless @function_selector

        info = @function_selector.call(name.to_s)
        @function = info[:function]
        @env_vars = info[:env_vars] if info.key?(:env_vars)
        @context = info[:context] || build_default_context(@application, @function)
        @loaded_files = Array(info[:loaded_files]) if info.key?(:loaded_files)
        @function
      end

      # 展開済み環境変数のサマリーを返す（デフォルトでシークレット値はマスク）
      def env(reveal: false)
        @env_vars.each_with_object({}) do |(k, v), memo|
          masked = !reveal && secret_key?(k)
          memo[k] = masked ? '[FILTERED]' : v
        end
      end

      def functions
        return [] unless @application.respond_to?(:functions)

        fns = @application.functions.is_a?(Hash) ? @application.functions.values : Array(@application.functions)
        if @application.respond_to?(:stacks) && !Array(@application.stacks).empty?
          Array(@application.stacks).each do |st|
            next unless st.respond_to?(:functions)

            st_fns = st.functions.is_a?(Hash) ? st.functions.values : Array(st.functions)
            fns += st_fns
          end
        end
        fns.uniq { |f| f.logical_name.to_s }
      end

      def layers
        @application.respond_to?(:layers) ? Array(@application.layers) : []
      end

      # コンソール内で利用できるヘルパー一覧を表示する
      def help
        lines = [
          'Veltrunode Console Helpers:',
          '  event / Event              Current mock Lambda event Hash (supports event.mock!)',
          '  context / Context          Current mock AWS LambdaContext object',
          '  invoke(ev = event)         Invoke target function handler with event & context',
          "  mock_event('s3:put', ...)  Generate a mock AWS event (s3:put, sqs:receive, apigw:v2, scheduler:trigger)",
          "  mock_event!('apigw:v2')    Replace current `event` with a generated mock AWS event",
          '  env(reveal: false)         Show loaded ENV variables (secrets masked by default)',
          '  reload!                    Reload .env files and function/project Ruby source files',
          '  select_function(:name)     Switch active target function and update ENV/context',
          '  reset_context!             Refresh aws_request_id and remaining time on `context`',
          '  application / function     Inspect loaded Veltrunode Application / Function models'
        ]
        @output.puts(lines.join("\n"))
        nil
      end
      alias veltrunode_help help

      def session_binding
        binding
      end

      def inspect
        fn_label = @function ? @function.logical_name : 'app'
        "#<Veltrunode::ConsoleSession app=#{@application.name} stage=#{@application.stage} target=#{fn_label}>"
      end

      private

      def build_default_context(app, fn, **overrides)
        fn_name = fn ? fn.logical_name.to_s : app.name.to_s
        region = app.respond_to?(:region) && app.region ? app.region.to_s : 'ap-northeast-1'
        account = app.respond_to?(:account_constraint) && app.account_constraint ? app.account_constraint.to_s : nil
        account = '123456789012' if account.nil? || account.empty?
        stage = app.respond_to?(:stage) && app.stage ? app.stage.to_s : 'dev'
        mem = fn.respond_to?(:memory) && fn.memory ? fn.memory : 128
        timeout = fn.respond_to?(:timeout) && fn.timeout ? fn.timeout : 30
        arn = "arn:aws:lambda:#{region}:#{account}:function:#{app.name}-#{stage}-#{fn_name}"

        Veltrunode::Runner::LambdaContext.new(
          function_name: overrides[:function_name] || fn_name,
          memory_limit_in_mb: overrides[:memory_limit_in_mb] || mem,
          timeout: overrides[:timeout] || timeout,
          invoked_function_arn: overrides[:invoked_function_arn] || arn,
          aws_request_id: overrides[:aws_request_id]
        )
      end

      def normalize_event_arg(arg)
        return arg if arg.is_a?(Hash)
        return JSON.parse(arg) if arg.is_a?(String)

        arg
      end

      def secret_key?(key)
        k = key.to_s
        return true if @secret_keys.include?(k)

        k.match?(/(?:SECRET|PASSWORD|PASSWD|TOKEN|API_KEY|PRIVATE_KEY)/i)
      end
    end
  end
end
