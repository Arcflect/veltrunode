# frozen_string_literal: true

require 'irb'
require 'json'
require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'veltrunode/cli'
require 'veltrunode/dsl'
require 'veltrunode/local/console_runner'

RSpec.describe Veltrunode::Local::ConsoleRunner do
  def capture_cli(argv)
    stdout = StringIO.new
    stderr = StringIO.new
    orig_out = $stdout
    orig_err = $stderr
    $stdout = stdout
    $stderr = stderr
    exit_code = Veltrunode::CLI::Router.run(argv)
    [exit_code, stdout.string, stderr.string]
  ensure
    $stdout = orig_out
    $stderr = orig_err
  end

  def create_sample_project(dir)
    FileUtils.mkdir_p(File.join(dir, 'lib'))
    FileUtils.mkdir_p(File.join(dir, 'src'))
    FileUtils.mkdir_p(File.join(dir, 'vendor', 'bundle', 'ruby', '3.3.0', 'gems', 'demo_helper-1.0.0', 'lib'))
    FileUtils.mkdir_p(File.join(dir, '.veltrunode', 'build', 'layers', 'ruby', 'gems', '3.3.0', 'gems',
                                'layer_util-0.2.0', 'lib'))

    File.write(
      File.join(dir, 'vendor', 'bundle', 'ruby', '3.3.0', 'gems', 'demo_helper-1.0.0', 'lib', 'demo_helper.rb'),
      "module DemoHelper; def self.tag(str); \"demo:\#{str}\"; end; end\n"
    )
    File.write(
      File.join(dir, '.veltrunode', 'build', 'layers', 'ruby', 'gems', '3.3.0', 'gems', 'layer_util-0.2.0', 'lib',
                'layer_util.rb'),
      "module LayerUtil; def self.version; '0.2.0'; end; end\n"
    )
    File.write(
      File.join(dir, 'lib', 'order_model.rb'),
      <<~RUBY
        class ConsoleTestOrderModel
          def self.describe(id)
            "order-\#{id}-\#{ENV.fetch('APP_ENV_TAG', 'none')}"
          end
        end
      RUBY
    )
    File.write(
      File.join(dir, 'src', 'orders.rb'),
      <<~RUBY
        def console_orders_handler(event:, context:)
          require 'demo_helper'
          require 'layer_util'
          {
            'order' => ConsoleTestOrderModel.describe(event['order_id'] || 'default'),
            'helper' => DemoHelper.tag(LayerUtil.version),
            'bucket' => event.dig('Records', 0, 's3', 'bucket', 'name'),
            'fn' => context.function_name,
            'api_key' => ENV.fetch('API_KEY', nil),
            'db_host' => ENV.fetch('DB_HOST', nil),
            'efs_dir' => ENV.fetch('VELTRUNODE_EFS_LOCAL_DIR', nil)
          }
        end
      RUBY
    )
    File.write(
      File.join(dir, 'src', 'billing.rb'),
      <<~RUBY
        def console_billing_handler(event, context)
          { 'service' => ENV.fetch('SERVICE_NAME', nil), 'fn' => context.function_name, 'keys' => event.keys }
        end
      RUBY
    )
    File.write(File.join(dir, '.env'), "DB_HOST=localhost.db\nAPI_KEY=local-secret-token\n")
    File.write(File.join(dir, '.env.staging'), "DB_HOST=staging.db\n")
  end

  let(:sample_app) do
    Veltrunode.application 'shop-console' do
      aws region: 'ap-northeast-1', account: '123456789012'
      stage :dev
      runtime ruby: '3.3', architecture: :arm64

      efs_mount :shared_data,
                local_path: '/mnt/shared',
                arn: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-0123456789abcdef0'

      function :orders do
        handler 'src/orders.console_orders_handler'
        memory 512
        timeout 30
        mount :shared_data
        env APP_ENV_TAG: 'v1', API_KEY: 'placeholder', DB_HOST: 'default.db'
      end

      function :billing do
        handler 'src/billing.console_billing_handler'
        memory 256
        env SERVICE_NAME: 'billing-core'
      end
    end
  end

  describe 'environment, Bundler/Layer loading, code loading, and cleanup' do
    it 'expands Veltrunodefile + .env + EFS into ENV, loads Gems/Layers/code, and restores state cleanly' do
      Dir.mktmpdir do |dir|
        create_sample_project(dir)
        orig_load_path = $LOAD_PATH.dup

        res = described_class.start(
          sample_app,
          function_name: 'orders',
          source_dir: dir,
          stage: 'staging',
          mock_event: 's3:put',
          eval_code: 'invoke'
        )

        expect(res.application_name).to eq('shop-console')
        expect(res.stage).to eq('staging')
        expect(res.function_name).to eq('orders')
        expect(res.loaded_env_files).to include('.env', '.env.staging')
        expect(res.loaded_files).to include('lib/order_model.rb', 'src/orders.rb')

        out = res.eval_result
        expect(out['order']).to eq('order-default-v1')
        expect(out['helper']).to eq('demo:0.2.0')
        expect(out['bucket']).to eq('example-bucket')
        expect(out['fn']).to eq('orders')
        expect(out['api_key']).to eq('local-secret-token')
        expect(out['db_host']).to eq('staging.db')
        expect(out['efs_dir']).to include('.veltrunode/efs/shared_data')

        # Ensure ENV, $LOAD_PATH, and top-level Event/Context constants are restored after exit
        expect(ENV.key?('APP_ENV_TAG')).to be(false)
        expect(ENV.key?('DB_HOST')).to be(false)
        expect(Object.const_defined?(:Event, false)).to be(false)
        expect(Object.const_defined?(:Context, false)).to be(false)
        expect($LOAD_PATH).to eq(orig_load_path)
      end
    end

    it 'provides Event / Context objects, IRB workspace compatibility, env masking, reload!, and select_function' do
      Dir.mktmpdir do |dir|
        create_sample_project(dir)
        out_io = StringIO.new
        captured = {}

        launcher = lambda do |session, shell_name, prompt|
          captured[:shell] = shell_name
          captured[:prompt] = prompt
          captured[:workspace_eval] = IRB::WorkSpace.new(session.session_binding).evaluate(
            nil,
            '[Event.is_a?(Hash), Context.function_name, Context.get_remaining_time_in_millis > 0]'
          )
          captured[:masked_env] = session.env
          captured[:revealed_env] = session.env(reveal: true)

          # Mock event switching via helper
          session.mock_event!('apigw:v2', method: 'POST', path: '/checkout')
          captured[:switched_event_path] = Event['rawPath']

          # Hot reload modified .env and Ruby code
          File.write(File.join(dir, '.env'), "DB_HOST=reloaded.db\nAPI_KEY=updated-secret\n")
          reload_info = session.reload!
          captured[:reloaded] = reload_info['reloaded']
          captured[:reloaded_db_host] = ENV.fetch('DB_HOST', nil)

          # Switch function inside multi-function console
          session.select_function(:billing)
          captured[:billing_fn] = Context.function_name
          captured[:billing_result] = session.invoke

          session.help
        end

        res = described_class.start(
          sample_app,
          function_name: 'orders',
          source_dir: dir,
          output: out_io,
          shell_launcher: launcher
        )

        expect(res.shell).to eq(:irb)
        expect(captured[:shell]).to eq(:irb)
        expect(captured[:prompt]).to eq('veltrunode(shop-console:dev:orders)')
        expect(captured[:workspace_eval]).to eq([true, 'orders', true])
        expect(captured[:masked_env]['API_KEY']).to eq('[FILTERED]')
        expect(captured[:revealed_env]['API_KEY']).to eq('local-secret-token')
        expect(captured[:switched_event_path]).to eq('/checkout')
        expect(captured[:reloaded]).to be(true)
        expect(captured[:reloaded_db_host]).to eq('reloaded.db')
        expect(captured[:billing_fn]).to eq('billing')
        expect(captured[:billing_result]['service']).to eq('billing-core')
        expect(captured[:billing_result]['fn']).to eq('billing')

        banner_and_help = out_io.string
        expect(banner_and_help).to include('Veltrunode Console (shop-console / dev)')
        expect(banner_and_help).to include('Veltrunode Console Helpers:')
      end
    end

    it 'loads initial event from --event JSON file and falls back to IRB when Pry is unavailable' do
      Dir.mktmpdir do |dir|
        create_sample_project(dir)
        ev_file = File.join(dir, 'custom_event.json')
        File.write(ev_file, JSON.generate('order_id' => 'ORD-777'))

        res = described_class.start(
          sample_app,
          function_name: 'orders',
          source_dir: dir,
          event_file: ev_file,
          eval_code: 'invoke'
        )
        expect(res.eval_result['order']).to eq('order-ORD-777-v1')

        # Pry fallback test
        runner = described_class.new(sample_app, function_name: 'orders', source_dir: dir, shell: 'pry',
                                                 output: StringIO.new)
        allow(runner).to receive(:require).and_call_original
        allow(runner).to receive(:require).with('pry').and_raise(LoadError, 'cannot load such file -- pry')
        allow(runner).to receive(:launch_irb).and_return(:irb)

        fallback_res = runner.start
        expect(fallback_res.shell).to eq(:irb)
        expect(fallback_res.warnings.join("\n")).to include('Pry gem is not installed; falling back to IRB.')
      end
    end

    it 'supports app-wide console when function name is omitted and handles broken files safely' do
      Dir.mktmpdir do |dir|
        create_sample_project(dir)
        File.write(File.join(dir, 'lib', 'broken.rb'), "raise 'boom during load'\n")

        res = described_class.start(
          sample_app,
          source_dir: dir,
          eval_code: '[function.nil?, functions.map(&:logical_name).sort, ENV["SERVICE_NAME"]]'
        )

        expect(res.function_name).to be_nil
        expect(res.eval_result).to eq([true, %w[billing orders], 'billing-core'])
        expect(res.warnings.join("\n")).to include('Failed to load lib/broken.rb: boom during load')
      end
    end
  end

  describe 'CLI integration (veltrunode console)' do
    it 'runs --eval in console context, supports --format json, validates errors, and registers in --help/completion' do
      Dir.mktmpdir do |dir|
        create_sample_project(dir)
        vf = File.join(dir, 'Veltrunodefile')
        File.write(vf, <<~RUBY)
          Veltrunode.application 'cli-console-app' do
            aws region: 'ap-northeast-1'
            stage :dev
            runtime ruby: '3.3'

            function :orders do
              handler 'src/orders.console_orders_handler'
              memory 512
              env APP_ENV_TAG: 'cli-tag'
            end
          end
        RUBY

        code1, out1, err1 = capture_cli([
                                          'console', 'orders',
                                          '--file', vf,
                                          '--mock-event', 's3:put',
                                          '-e', 'invoke'
                                        ])
        expect(code1).to eq(0)
        expect(err1).to be_empty
        parsed1 = JSON.parse(out1)
        expect(parsed1['order']).to eq('order-default-cli-tag')
        expect(parsed1['bucket']).to eq('example-bucket')
        expect(parsed1['fn']).to eq('orders')

        code2, out2, err2 = capture_cli([
                                          'console',
                                          '--file', vf,
                                          '--format', 'json',
                                          '-e', 'Context.function_name'
                                        ])
        expect(code2).to eq(0)
        expect(err2).to be_empty
        envelope = JSON.parse(out2)
        expect(envelope['status']).to eq('success')
        expect(envelope['command']).to eq('console')
        expect(envelope.dig('data', 'function_name')).to eq('orders')
        expect(envelope.dig('data', 'eval_result')).to eq('orders')

        # Unknown function name returns EXIT_INVALID_INPUT (2)
        code_err, _out_err, err_msg = capture_cli(['console', 'nonexistent', '--file', vf, '-e', '1'])
        expect(code_err).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
        expect(err_msg).to include("Function 'nonexistent' not found")

        # Invalid --shell returns EXIT_INVALID_INPUT (2)
        code_sh, _out_sh, err_sh = capture_cli(['console', '--file', vf, '--shell', 'fish', '-e', '1'])
        expect(code_sh).to eq(Veltrunode::CLI::EXIT_INVALID_INPUT)
        expect(err_sh).to include('--shell')

        # Help and shell completion include console
        code_help, out_help, = capture_cli(['--help'])
        expect(code_help).to eq(0)
        expect(out_help).to include('console [FUNCTION]')

        bash_comp = Veltrunode::CLI::CompletionGenerator.generate('bash')
        expect(bash_comp).to include('console')
        expect(bash_comp).to include('--mock-event')
      end
    end
  end
end
