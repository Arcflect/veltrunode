# frozen_string_literal: true

require 'fileutils'
require 'time'
require_relative 'lsp/transport'
require_relative 'lsp/dsl_catalog'
require_relative 'lsp/document_analyzer'
require_relative 'lsp/server'

module Veltrunode
  # Veltrunodefile 向け Language Server Protocol (LSP) 実装ファサード。
  module LSP
    class << self
      def start(input: $stdin, output: $stdout, log_file: nil)
        logger = build_file_logger(log_file)
        Server.new(input: input, output: output, logger: logger).run
      ensure
        @log_io&.close
        @log_io = nil
      end

      private

      def build_file_logger(log_file)
        path = log_file.to_s.strip
        return nil if path.empty?

        FileUtils.mkdir_p(File.dirname(File.expand_path(path)))
        @log_io = File.open(path, 'a')
        @log_io.sync = true
        ->(msg) { @log_io.puts("[#{Time.now.utc.iso8601}] #{msg}") }
      end
    end
  end
end
