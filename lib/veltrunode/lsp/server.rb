# frozen_string_literal: true

require 'uri'
require_relative 'transport'
require_relative 'dsl_catalog'
require_relative 'document_analyzer'

module Veltrunode
  module LSP
    # Veltrunodefile 向けの Language Server Protocol (LSP 3.17) サーバー。
    # Neovim, IntelliJ (LSP4IJ), Helix, Zed, VS Code 等の任意のエディタから stdio JSON-RPC 2.0 経由で接続し、
    # textDocument/diagnostic (Pull + Push publishDiagnostics), completion, hover, definition, documentSymbol を提供する。
    class Server
      JSONRPC_VERSION = '2.0'
      ERR_PARSE = -32_700
      ERR_METHOD_NOT_FOUND = -32_601
      ERR_INTERNAL = -32_603

      attr_reader :documents, :shutdown_requested, :exit_code

      def initialize(input: $stdin, output: $stdout, logger: nil, transport: nil)
        @transport = transport || Transport.new(input: input, output: output, logger: logger)
        @logger = logger
        @documents = {}
        @workspace_root = nil
        @shutdown_requested = false
        @running = false
        @exit_code = 0
      end

      # メインの JSON-RPC メッセージループを実行し、終了コード（0 または 1）を返す。
      def run
        @running = true
        while @running
          message = @transport.read_message
          break if message.nil?

          handle_message(message)
        end
        @exit_code
      end

      # 単一の JSON-RPC メッセージを処理する（ユニットテストからも直接呼び出し可能）
      def handle_message(message)
        unless message.is_a?(Hash)
          send_error(nil, ERR_PARSE, 'Invalid JSON-RPC payload.')
          return
        end

        if message.key?('_parse_error')
          send_error(nil, ERR_PARSE, "Parse error: #{message['_parse_error']}")
          return
        end

        id = message['id']
        method_name = message['method'].to_s
        params = message['params'] || {}

        dispatch(id, method_name, params)
      rescue StandardError => e
        @logger&.call("!!! Internal error handling #{message['method']}: #{e.class}: #{e.message}")
        send_error(message['id'], ERR_INTERNAL, "Internal error: #{e.message}") unless message['id'].nil?
      end

      private

      def dispatch(id, method_name, params)
        case method_name
        when 'initialize'
          handle_initialize(id, params)
        when 'initialized', '$/cancelRequest', '$/setTrace'
          nil
        when 'shutdown'
          @shutdown_requested = true
          send_result(id, nil)
        when 'exit'
          @exit_code = @shutdown_requested ? 0 : 1
          @running = false
        when 'textDocument/didOpen'
          handle_did_open(params)
        when 'textDocument/didChange'
          handle_did_change(params)
        when 'textDocument/didSave'
          handle_did_save(params)
        when 'textDocument/didClose'
          handle_did_close(params)
        when 'textDocument/diagnostic'
          handle_diagnostic(id, params)
        when 'textDocument/completion'
          handle_completion(id, params)
        when 'textDocument/hover'
          handle_hover(id, params)
        when 'textDocument/definition'
          handle_definition(id, params)
        when 'textDocument/documentSymbol'
          handle_document_symbol(id, params)
        else
          send_error(id, ERR_METHOD_NOT_FOUND, "Method not found: #{method_name}") unless id.nil?
        end
      end

      def handle_initialize(id, params)
        root_uri = params['rootUri'] || params['rootPath']
        @workspace_root = uri_to_path(root_uri) if root_uri

        send_result(
          id,
          {
            'capabilities' => server_capabilities,
            'serverInfo' => {
              'name' => 'veltrunode-lsp',
              'version' => defined?(Veltrunode::VERSION) ? Veltrunode::VERSION : '0.1.0'
            }
          }
        )
      end

      def server_capabilities
        {
          'textDocumentSync' => {
            'openClose' => true,
            'change' => 1, # Full document sync
            'save' => { 'includeText' => true }
          },
          'diagnosticProvider' => {
            'identifier' => 'veltrunode',
            'interFileDependencies' => false,
            'workspaceDiagnostics' => false
          },
          'completionProvider' => {
            'resolveProvider' => false,
            'triggerCharacters' => [':', ' ', '.', "'", '"']
          },
          'hoverProvider' => true,
          'definitionProvider' => true,
          'documentSymbolProvider' => true
        }
      end

      def handle_did_open(params)
        doc = params['textDocument'] || {}
        uri = doc['uri'].to_s
        return if uri.empty?

        @documents[uri] = doc['text'].to_s
        publish_diagnostics(uri)
      end

      def handle_did_change(params)
        doc = params['textDocument'] || {}
        uri = doc['uri'].to_s
        return if uri.empty?

        changes = Array(params['contentChanges'])
        return if changes.empty?

        current = @documents[uri].to_s
        changes.each do |change|
          current = apply_content_change(current, change)
        end
        @documents[uri] = current
        publish_diagnostics(uri)
      end

      def handle_did_save(params)
        doc = params['textDocument'] || {}
        uri = doc['uri'].to_s
        return if uri.empty?

        @documents[uri] = params['text'].to_s if params.key?('text') && !params['text'].nil?
        publish_diagnostics(uri)
      end

      def handle_did_close(params)
        doc = params['textDocument'] || {}
        uri = doc['uri'].to_s
        return if uri.empty?

        @documents.delete(uri)
        send_notification('textDocument/publishDiagnostics', { 'uri' => uri, 'diagnostics' => [] })
      end

      def handle_diagnostic(id, params)
        uri = params.dig('textDocument', 'uri').to_s
        analyzer = analyzer_for(uri)
        items = analyzer ? analyzer.diagnose : []
        send_result(id, { 'kind' => 'full', 'items' => items })
      end

      def handle_completion(id, params)
        uri = params.dig('textDocument', 'uri').to_s
        pos = params['position'] || {}
        analyzer = analyzer_for(uri)
        items = analyzer ? analyzer.completion_at(pos['line'].to_i, pos['character'].to_i) : []
        send_result(id, { 'isIncomplete' => false, 'items' => items })
      end

      def handle_hover(id, params)
        uri = params.dig('textDocument', 'uri').to_s
        pos = params['position'] || {}
        analyzer = analyzer_for(uri)
        hover = analyzer&.hover_at(pos['line'].to_i, pos['character'].to_i)
        send_result(id, hover)
      end

      def handle_definition(id, params)
        uri = params.dig('textDocument', 'uri').to_s
        pos = params['position'] || {}
        analyzer = analyzer_for(uri)
        location = analyzer&.definition_at(uri, pos['line'].to_i, pos['character'].to_i)
        send_result(id, location)
      end

      def handle_document_symbol(id, params)
        uri = params.dig('textDocument', 'uri').to_s
        analyzer = analyzer_for(uri)
        symbols = analyzer ? analyzer.document_symbols : []
        send_result(id, symbols)
      end

      def publish_diagnostics(uri)
        analyzer = analyzer_for(uri)
        diags = analyzer ? analyzer.diagnose : []
        send_notification('textDocument/publishDiagnostics', { 'uri' => uri, 'diagnostics' => diags })
      end

      def analyzer_for(uri)
        text = resolve_document_text(uri)
        return nil if text.nil?

        path = uri_to_path(uri)
        filename = path || 'Veltrunodefile'
        source_dir = resolve_source_dir(path)
        DocumentAnalyzer.new(text: text, filename: filename, source_dir: source_dir)
      end

      def resolve_document_text(uri)
        return @documents[uri] if @documents.key?(uri)

        path = uri_to_path(uri)
        return File.read(path, encoding: 'UTF-8') if path && File.file?(path)

        nil
      rescue StandardError
        nil
      end

      def resolve_source_dir(file_path)
        if file_path && File.directory?(File.dirname(file_path))
          File.dirname(file_path)
        elsif @workspace_root && File.directory?(@workspace_root)
          @workspace_root
        end
      end

      def uri_to_path(raw_uri)
        return nil if raw_uri.nil? || raw_uri.to_s.strip.empty?

        str = raw_uri.to_s
        return str unless str.start_with?('file://')

        parsed = URI.parse(str)
        decoded = URI.decode_www_form_component(parsed.path.to_s)
        decoded = decoded[1..] if decoded.match?(%r{\A/[A-Za-z]:/})
        decoded
      rescue URI::InvalidURIError
        str.delete_prefix('file://')
      end

      def apply_content_change(current_text, change)
        return change['text'].to_s unless change.is_a?(Hash) && change['range'].is_a?(Hash)

        lines = current_text.split("\n", -1)
        start_pos = change['range']['start'] || {}
        end_pos = change['range']['end'] || {}
        s_line = start_pos['line'].to_i.clamp(0, [lines.size - 1, 0].max)
        e_line = end_pos['line'].to_i.clamp(0, [lines.size - 1, 0].max)
        prefix = (lines[s_line] || '')[0, start_pos['character'].to_i].to_s
        suffix = (lines[e_line] || '')[end_pos['character'].to_i..].to_s

        before_lines = s_line.positive? ? lines[0...s_line] : []
        after_lines = lines[(e_line + 1)..] || []
        replaced = "#{prefix}#{change['text']}#{suffix}"
        (before_lines + [replaced] + after_lines).join("\n")
      end

      def send_result(id, result)
        @transport.write_message(
          'jsonrpc' => JSONRPC_VERSION,
          'id' => id,
          'result' => result
        )
      end

      def send_error(id, code, message)
        @transport.write_message(
          'jsonrpc' => JSONRPC_VERSION,
          'id' => id,
          'error' => { 'code' => code, 'message' => message.to_s }
        )
      end

      def send_notification(method_name, params)
        @transport.write_message(
          'jsonrpc' => JSONRPC_VERSION,
          'method' => method_name,
          'params' => params
        )
      end
    end
  end
end
