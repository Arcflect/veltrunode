# frozen_string_literal: true

require 'json'

module Veltrunode
  module LSP
    # LSP (Language Server Protocol) 用の JSON-RPC 2.0 Content-Length フレーミング入出力トランスポート。
    # 外部 Gem に依存せず、UTF-8 バイト長を厳密に扱ってエディタクライアントと stdio 通信する。
    class Transport
      HEADER_SEPARATOR = "\r\n\r\n"

      attr_reader :input, :output, :logger

      def initialize(input: $stdin, output: $stdout, logger: nil)
        @input = input
        @output = output
        @logger = logger
        @input.binmode if @input.respond_to?(:binmode)
        @output.binmode if @output.respond_to?(:binmode)
      end

      # 次の JSON-RPC メッセージを 1 件読み込んで Hash として返す。EOF 到達時は nil を返す。
      def read_message
        headers = read_headers
        return nil if headers.nil?

        content_length = headers['content-length']&.to_i
        raise Veltrunode::Error, 'Missing Content-Length header in LSP message.' unless content_length&.positive?

        body = @input.read(content_length)
        return nil if body.nil? || body.bytesize < content_length

        body_utf8 = body.force_encoding(Encoding::UTF_8)
        message = JSON.parse(body_utf8)
        log("<<< #{body_utf8}")
        message
      rescue JSON::ParserError => e
        log("!!! JSON parse error: #{e.message}")
        { '_parse_error' => e.message }
      end

      # Hash を JSON-RPC 2.0 フレーム（Content-Length ヘッダ付き）として書き出す。
      def write_message(payload)
        body = JSON.generate(payload)
        body_bytes = body.encode(Encoding::UTF_8)
        frame = "Content-Length: #{body_bytes.bytesize}#{HEADER_SEPARATOR}#{body_bytes}"
        @output.write(frame)
        @output.flush if @output.respond_to?(:flush)
        log(">>> #{body_bytes}")
        frame
      end

      private

      def read_headers
        headers = {}
        loop do
          line = @input.gets("\n")
          return nil if line.nil?

          stripped = line.chomp.chomp("\r")
          break if stripped.empty?

          colon = stripped.index(':')
          next unless colon&.positive?

          key = stripped[0...colon].strip.downcase
          value = stripped[(colon + 1)..].to_s.strip
          headers[key] = value
        end
        headers.empty? ? nil : headers
      end

      def log(text)
        return unless @logger

        @logger.call(text)
      end
    end
  end
end
