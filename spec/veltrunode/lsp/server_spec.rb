# frozen_string_literal: true

require 'json'
require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'veltrunode'

RSpec.describe Veltrunode::LSP::Server do
  def encode_frame(payload)
    body = JSON.generate(payload).encode(Encoding::UTF_8)
    "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
  end

  def decode_all_frames(raw_output)
    io = StringIO.new(raw_output)
    transport = Veltrunode::LSP::Transport.new(input: io, output: StringIO.new)
    messages = []
    while (msg = transport.read_message)
      messages << msg
    end
    messages
  end

  def run_lsp_session(requests)
    input = StringIO.new(requests.map { |r| encode_frame(r) }.join)
    output = StringIO.new
    server = described_class.new(input: input, output: output)
    exit_code = server.run
    [exit_code, decode_all_frames(output.string)]
  end

  let(:valid_veltrunodefile) do
    <<~RUBY
      Veltrunode.application 'doc-converter' do
        aws region: 'ap-northeast-1', account: '123456789012'
        runtime ruby: '3.3', architecture: :arm64

        layer :runtime_gems do
          bundle lockfile: 'Gemfile.lock', without: %i[development test]
          retain latest: 5
        end

        efs_mount :workspace do
          existing_access_point arn: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-0123456789abcdef0'
          local_path '/mnt/workspace'
        end

        http_api do
          get '/convert', to: :convert
        end

        function :convert do
          handler 'functions/convert.handler'
          memory 1024
          timeout 60
          vpc_reference subnet_ids: ['subnet-12345678'], security_group_ids: ['sg-12345678']
          attach_layer :runtime_gems
          mount :workspace
          env DB_PASS: secret('/app/db/password')
        end

        schedule :nightly do
          target :convert
          cron '0 3 * * ? *'
        end
      end
    RUBY
  end

  describe Veltrunode::LSP::Transport do
    it 'reads and writes UTF-8 Content-Length framed JSON-RPC messages accurately' do
      out = StringIO.new
      writer = described_class.new(input: StringIO.new, output: out)
      writer.write_message('jsonrpc' => '2.0', 'id' => 1, 'result' => { 'note' => '日本語テスト' })

      reader = described_class.new(input: StringIO.new(out.string), output: StringIO.new)
      msg = reader.read_message
      expect(msg['id']).to eq(1)
      expect(msg.dig('result', 'note')).to eq('日本語テスト')
      expect(reader.read_message).to be_nil
    end
  end

  describe 'diagnostics (textDocument/diagnostic and publishDiagnostics)' do
    let(:doc_uri) { 'file:///workspace/Veltrunodefile' }

    it 'reports zero diagnostics for valid Veltrunodefile and detects syntax, unknown DSL, and ref errors' do
      # 1. Valid file
      code, msgs = run_lsp_session([
                                     { 'jsonrpc' => '2.0', 'id' => 1, 'method' => 'initialize', 'params' => {} },
                                     { 'jsonrpc' => '2.0', 'method' => 'textDocument/didOpen',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri,
                                                                         'text' => valid_veltrunodefile } } },
                                     { 'jsonrpc' => '2.0', 'id' => 2, 'method' => 'textDocument/diagnostic',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri } } },
                                     { 'jsonrpc' => '2.0', 'id' => 3, 'method' => 'shutdown' },
                                     { 'jsonrpc' => '2.0', 'method' => 'exit' }
                                   ])

      expect(code).to eq(0)
      init_resp = msgs.find { |m| m['id'] == 1 }
      expect(init_resp.dig('result', 'capabilities', 'diagnosticProvider', 'identifier')).to eq('veltrunode')
      expect(init_resp.dig('result', 'capabilities', 'hoverProvider')).to be(true)
      expect(init_resp.dig('result', 'capabilities', 'definitionProvider')).to be(true)

      diag_resp = msgs.find { |m| m['id'] == 2 }
      expect(diag_resp.dig('result', 'kind')).to eq('full')
      expect(diag_resp.dig('result', 'items')).to eq([])

      # 2. Syntax error
      broken_syntax = "Veltrunode.application 'broken' do\n  function :api do\n    memory (\n  end\nend\n"
      _c2, msgs2 = run_lsp_session([
                                     { 'jsonrpc' => '2.0', 'method' => 'textDocument/didOpen',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri,
                                                                         'text' => broken_syntax } } },
                                     { 'jsonrpc' => '2.0', 'id' => 10, 'method' => 'textDocument/diagnostic',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri } } }
                                   ])
      syntax_items = msgs2.find { |m| m['id'] == 10 }.dig('result', 'items')
      expect(syntax_items.size).to eq(1)
      expect(syntax_items.first['code']).to eq('VLT-DSL-SYNTAX')
      expect(syntax_items.first['severity']).to eq(1)

      # 3. Unknown DSL keyword (VLT-DSL-001) + live fix via didChange
      unknown_dsl = <<~RUBY
        Veltrunode.application 'typo-app' do
          function :api do
            handler 'api.handler'
            unknown_dsl_option 123
          end
        end
      RUBY
      fixed_dsl = unknown_dsl.sub('unknown_dsl_option 123', 'memory 512')

      _c3, msgs3 = run_lsp_session([
                                     { 'jsonrpc' => '2.0', 'method' => 'textDocument/didOpen',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri, 'text' => unknown_dsl } } },
                                     { 'jsonrpc' => '2.0', 'id' => 11, 'method' => 'textDocument/diagnostic',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri } } },
                                     { 'jsonrpc' => '2.0', 'method' => 'textDocument/didChange',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                     'contentChanges' => [{ 'text' => fixed_dsl }] } },
                                     { 'jsonrpc' => '2.0', 'id' => 12, 'method' => 'textDocument/diagnostic',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri } } }
                                   ])
      err_items = msgs3.find { |m| m['id'] == 11 }.dig('result', 'items')
      expect(err_items.first['code']).to eq('VLT-DSL-001')
      expect(err_items.first.dig('range', 'start', 'line')).to eq(3)

      fixed_items = msgs3.find { |m| m['id'] == 12 }.dig('result', 'items')
      expect(fixed_items).to eq([])

      # 4. Unresolved reference (VLT-REF-*)
      missing_ref = <<~RUBY
        Veltrunode.application 'ref-err-app' do
          function :api do
            handler 'api.handler'
            attach_layer :missing_layer
          end
        end
      RUBY
      _c4, msgs4 = run_lsp_session([
                                     { 'jsonrpc' => '2.0', 'method' => 'textDocument/didOpen',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri, 'text' => missing_ref } } },
                                     { 'jsonrpc' => '2.0', 'id' => 13, 'method' => 'textDocument/diagnostic',
                                       'params' => { 'textDocument' => { 'uri' => doc_uri } } }
                                   ])
      ref_items = msgs4.find { |m| m['id'] == 13 }.dig('result', 'items')
      expect(ref_items).not_to be_empty
      expect(ref_items.first['code']).to start_with('VLT-REF-')
      expect(ref_items.first.dig('range', 'start', 'line')).to eq(3)
    end
  end

  describe 'completion, hover, definition jump, and document symbols' do
    let(:doc_uri) { 'file:///workspace/Veltrunodefile' }

    it 'provides scope-aware DSL keyword completion, reference completion, and enum value completion' do
      editable_doc = <<~RUBY
        Veltrunode.application 'comp-app' do
          aws region: 'ap-northeast-1'

          layer :runtime_gems do
            bundle lockfile: 'Gemfile.lock'
          end

          efs_mount :workspace do
            existing_access_point arn: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-0123456789abcdef0'
            local_path '/mnt/workspace'
          end

          function :convert do
            handler 'convert.handler'
            attach_layer :ru
            mount :wo
            architecture :ar
            mem
          end

          schedule :nightly do
            target :co
            cron '0 3 * * ? *'
          end
        end
      RUBY

      _code, msgs = run_lsp_session([
                                      { 'jsonrpc' => '2.0', 'method' => 'textDocument/didOpen',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri,
                                                                          'text' => editable_doc } } },
                                      { 'jsonrpc' => '2.0', 'id' => 1, 'method' => 'textDocument/completion',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 14, 'character' => 20 } } },
                                      { 'jsonrpc' => '2.0', 'id' => 2, 'method' => 'textDocument/completion',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 15, 'character' => 13 } } },
                                      { 'jsonrpc' => '2.0', 'id' => 3, 'method' => 'textDocument/completion',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 16, 'character' => 20 } } },
                                      { 'jsonrpc' => '2.0', 'id' => 4, 'method' => 'textDocument/completion',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 17, 'character' => 7 } } },
                                      { 'jsonrpc' => '2.0', 'id' => 5, 'method' => 'textDocument/completion',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 21, 'character' => 14 } } }
                                    ])

      layer_items = msgs.find { |m| m['id'] == 1 }.dig('result', 'items')
      expect(layer_items.map { |i| i['label'] }).to eq([':runtime_gems'])
      expect(layer_items.first['insertText']).to eq('runtime_gems')

      mount_items = msgs.find { |m| m['id'] == 2 }.dig('result', 'items')
      expect(mount_items.map { |i| i['label'] }).to eq([':workspace'])

      arch_items = msgs.find { |m| m['id'] == 3 }.dig('result', 'items')
      expect(arch_items.map { |i| i['label'] }).to eq([':arm64'])
      expect(arch_items.first['insertText']).to eq('arm64')

      kw_items = msgs.find { |m| m['id'] == 4 }.dig('result', 'items')
      expect(kw_items.map { |i| i['label'] }).to eq(['memory'])
      expect(kw_items.first['insertTextFormat']).to eq(2)

      fn_items = msgs.find { |m| m['id'] == 5 }.dig('result', 'items')
      expect(fn_items.map { |i| i['label'] }).to eq([':convert'])
    end

    it 'provides Markdown hover docs for DSL keywords and symbol references, plus go-to-definition and symbols' do
      _code, msgs = run_lsp_session([
                                      { 'jsonrpc' => '2.0', 'method' => 'textDocument/didOpen',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri,
                                                                          'text' => valid_veltrunodefile } } },
                                      # Hover on `memory` keyword (line 20)
                                      { 'jsonrpc' => '2.0', 'id' => 1, 'method' => 'textDocument/hover',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 20, 'character' => 6 } } },
                                      # Hover on `secret` helper (line 25)
                                      { 'jsonrpc' => '2.0', 'id' => 2, 'method' => 'textDocument/hover',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 25, 'character' => 20 } } },
                                      # Hover on `:runtime_gems` reference (line 23)
                                      { 'jsonrpc' => '2.0', 'id' => 3, 'method' => 'textDocument/hover',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 23, 'character' => 22 } } },
                                      # Go-to-definition from `attach_layer :runtime_gems` (line 23 -> line 4)
                                      { 'jsonrpc' => '2.0', 'id' => 4, 'method' => 'textDocument/definition',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 23, 'character' => 22 } } },
                                      # Go-to-definition from `mount :workspace` (line 24 -> line 9)
                                      { 'jsonrpc' => '2.0', 'id' => 5, 'method' => 'textDocument/definition',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 24, 'character' => 14 } } },
                                      # Go-to-definition from `get '/convert', to: :convert` (line 15 -> line 18)
                                      { 'jsonrpc' => '2.0', 'id' => 6, 'method' => 'textDocument/definition',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri },
                                                      'position' => { 'line' => 15, 'character' => 26 } } },
                                      # Document symbols
                                      { 'jsonrpc' => '2.0', 'id' => 7, 'method' => 'textDocument/documentSymbol',
                                        'params' => { 'textDocument' => { 'uri' => doc_uri } } }
                                    ])

      mem_hover = msgs.find { |m| m['id'] == 1 }.dig('result', 'contents', 'value')
      expect(mem_hover).to include('memory(megabytes)', '128', '10240')

      sec_hover = msgs.find { |m| m['id'] == 2 }.dig('result', 'contents', 'value')
      expect(sec_hover).to include('secretsmanager:GetSecretValue')

      ref_hover = msgs.find { |m| m['id'] == 3 }.dig('result', 'contents', 'value')
      expect(ref_hover).to include('**layer** `:runtime_gems`', 'defined at line 5', 'Gemfile.lock')

      layer_loc = msgs.find { |m| m['id'] == 4 }['result']
      expect(layer_loc['uri']).to eq(doc_uri)
      expect(layer_loc.dig('range', 'start', 'line')).to eq(4)

      mount_loc = msgs.find { |m| m['id'] == 5 }['result']
      expect(mount_loc.dig('range', 'start', 'line')).to eq(9)

      fn_loc = msgs.find { |m| m['id'] == 6 }['result']
      expect(fn_loc.dig('range', 'start', 'line')).to eq(18)

      symbols = msgs.find { |m| m['id'] == 7 }['result']
      expect(symbols.map { |s| s['name'] }).to include('doc-converter', 'runtime_gems', 'workspace', 'convert',
                                                       'nightly')
    end
  end

  describe 'protocol errors and CLI integration (veltrunode lsp)' do
    it 'returns JSON-RPC -32601 for unknown requests and exits 1 if exit precedes shutdown' do
      code, msgs = run_lsp_session([
                                     { 'jsonrpc' => '2.0', 'id' => 99, 'method' => 'veltrunode/unknownMethod' },
                                     { 'jsonrpc' => '2.0', 'method' => 'exit' }
                                   ])
      expect(code).to eq(1)
      err_resp = msgs.find { |m| m['id'] == 99 }
      expect(err_resp.dig('error', 'code')).to eq(-32_601)
    end

    it 'starts over stdio via `veltrunode lsp`, writes debug log, and registers in help and completion' do
      Dir.mktmpdir do |dir|
        log_path = File.join(dir, 'lsp.log')
        raw_in = [
          { 'jsonrpc' => '2.0', 'id' => 1, 'method' => 'initialize', 'params' => {} },
          { 'jsonrpc' => '2.0', 'id' => 2, 'method' => 'shutdown' },
          { 'jsonrpc' => '2.0', 'method' => 'exit' }
        ].map { |r| encode_frame(r) }.join

        orig_in = $stdin
        orig_out = $stdout
        $stdin = StringIO.new(raw_in)
        $stdout = StringIO.new
        begin
          code = Veltrunode::CLI::Router.run(['lsp', '--stdio', '--log-file', log_path])
          out_str = $stdout.string
        ensure
          $stdin = orig_in
          $stdout = orig_out
        end

        expect(code).to eq(0)
        frames = decode_all_frames(out_str)
        expect(frames.find { |m| m['id'] == 1 }.dig('result', 'serverInfo', 'name')).to eq('veltrunode-lsp')
        expect(File.file?(log_path)).to be(true)
        expect(File.read(log_path)).to include('initialize')

        help_io = StringIO.new
        orig_out2 = $stdout
        $stdout = help_io
        begin
          Veltrunode::CLI::Router.run(['--help'])
        ensure
          $stdout = orig_out2
        end
        expect(help_io.string).to include('lsp')
        expect(Veltrunode::CLI::CompletionGenerator.generate('zsh')).to include('lsp:')
      end
    end
  end
end
