# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'tmpdir'
require 'veltrunode/dsl'
require 'veltrunode/cli'
require 'veltrunode/build/pipeline'
require 'veltrunode/deploy/pipeline'
require 'veltrunode/destroy/pipeline'

RSpec.describe 'Multi-stack Deployment, Reverse Destroy, and Build Orchestration' do
  let(:application) do
    Veltrunode::DSL.application('enterprise-app') do
      aws region: 'ap-northeast-1', account: '123456789012'
      stage :prod

      # 意図的に依存元を先に定義し、トポロジカルソート順で並べ替わることを検証
      stack :app, depends_on: %i[network data] do
        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
          environment EFS_AP_ARN: import_value(:network, :shared_storage_access_point_arn),
                      TABLE_NAME: import_value(:data, :orders_table_name)
        end
      end

      stack :data, depends_on: :network do
        export :orders_table_name, value: 'orders-prod'
      end

      stack :network do
        managed_file_system :shared_storage do
          vpc_id ref(:vpc_id)
          subnet_ids [ref(:private_subnet_a)]
          local_path '/mnt/shared'
        end
      end
    end
  end

  describe Veltrunode::Deploy::MultiStackOrchestrator do
    it 'deploys stacks in topological order via Deploy::Pipeline.execute' do
      deployed = []

      deployer = lambda do |stack_app, stack:, **_rest|
        deployed << { logical: stack.name, cfn_stack: stack_app.effective_stack_name, stage: stack_app.stage }
        Veltrunode::Deploy::DeployResult.new(
          status: :success,
          exit_code: 0,
          message: "Deployed #{stack_app.effective_stack_name}",
          stack_name: stack_app.effective_stack_name,
          outputs: { 'StackKey' => stack.name }
        )
      end

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: { stack_deployer: deployer }
      )

      expect(result).to be_a(Veltrunode::Deploy::MultiStackDeployResult)
      expect(result).to be_success
      expect(result.exit_code).to eq(0)
      expect(result.deploy_order).to eq(%w[network data app])
      expect(deployed).to eq([
                               { logical: 'network', cfn_stack: 'enterprise-app-prod-network', stage: 'prod' },
                               { logical: 'data', cfn_stack: 'enterprise-app-prod-data', stage: 'prod' },
                               { logical: 'app', cfn_stack: 'enterprise-app-prod-app', stage: 'prod' }
                             ])
      expect(result.outputs.keys).to eq(%w[network data app])
    end

    it 'stops deploying downstream stacks immediately when an upstream stack fails' do
      deployed = []

      deployer = lambda do |stack_app, stack:, **_rest|
        deployed << stack.name
        if stack.name == 'data'
          Veltrunode::Deploy::DeployResult.new(
            status: :error,
            exit_code: Veltrunode::Deploy::Pipeline::EXIT_DEPLOY_FAILED,
            message: 'Data stack failed',
            stack_name: stack_app.effective_stack_name
          )
        else
          Veltrunode::Deploy::DeployResult.new(
            status: :success,
            exit_code: 0,
            message: 'OK',
            stack_name: stack_app.effective_stack_name
          )
        end
      end

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: { stack_deployer: deployer }
      )

      expect(result).not_to be_success
      expect(result.exit_code).to eq(Veltrunode::Deploy::Pipeline::EXIT_DEPLOY_FAILED)
      expect(result.failed_stack).to eq('data')
      expect(deployed).to eq(%w[network data])
      expect(deployed).not_to include('app')
    end

    it 'supports deploying a specific target stack and its dependencies with --stack' do
      deployed = []
      deployer = lambda do |stack_app, stack:, **_rest|
        deployed << stack.name
        Veltrunode::Deploy::DeployResult.new(status: :success, stack_name: stack_app.effective_stack_name)
      end

      result = Veltrunode::Deploy::Pipeline.execute(
        application,
        options: { stack: 'data', stack_deployer: deployer }
      )

      expect(result).to be_success
      expect(deployed).to eq(%w[network data])
    end
  end

  describe Veltrunode::Destroy::MultiStackOrchestrator do
    it 'destroys stacks in reverse topological order via Destroy::Pipeline.execute' do
      destroyed = []

      runner = lambda do |stack_app, stack:, **_rest|
        destroyed << { logical: stack.name, cfn_stack: stack_app.effective_stack_name }
        Veltrunode::Destroy::DestroyResult.new(
          status: :success,
          exit_code: 0,
          message: "Deleted #{stack_app.effective_stack_name}",
          stack_name: stack_app.effective_stack_name
        )
      end

      result = Veltrunode::Destroy::Pipeline.execute(
        application,
        options: { stack_destroyer_runner: runner }
      )

      expect(result).to be_a(Veltrunode::Destroy::MultiStackDestroyResult)
      expect(result).to be_success
      expect(result.destroy_order).to eq(%w[app data network])
      expect(destroyed).to eq([
                                { logical: 'app', cfn_stack: 'enterprise-app-prod-app' },
                                { logical: 'data', cfn_stack: 'enterprise-app-prod-data' },
                                { logical: 'network', cfn_stack: 'enterprise-app-prod-network' }
                              ])
    end

    it 'aborts destroying upstream stacks if a dependent stack fails to delete' do
      destroyed = []

      runner = lambda do |stack_app, stack:, **_rest|
        destroyed << stack.name
        if stack.name == 'app'
          Veltrunode::Destroy::DestroyResult.new(
            status: :error,
            exit_code: Veltrunode::Destroy::Pipeline::EXIT_DESTROY_FAILED,
            message: 'Delete cancelled',
            stack_name: stack_app.effective_stack_name
          )
        else
          Veltrunode::Destroy::DestroyResult.new(status: :success, stack_name: stack_app.effective_stack_name)
        end
      end

      result = Veltrunode::Destroy::Pipeline.execute(
        application,
        options: { stack_destroyer_runner: runner }
      )

      expect(result).not_to be_success
      expect(result.failed_stack).to eq('app')
      expect(destroyed).to eq(['app'])
      expect(destroyed).not_to include('network')
    end
  end

  describe 'Multi-stack Build::Pipeline' do
    it 'generates per-stack templates under build/stacks/<name>/template.yml and root manifest.json' do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, 'api.rb'), "def handler(event:, context:); { ok: true }; end\n")

        app_build = Veltrunode::DSL.application('build-multi-app') do
          stage :dev

          stack :network do
            export :shared_bucket_name, value: 'my-shared-bucket'
          end

          stack :app, depends_on: :network do
            function :api do
              handler 'api.handler'
              runtime 'ruby3.3'
              environment BUCKET_NAME: import_value(:network, :shared_bucket_name)
            end
          end
        end

        out_dir = File.join(dir, 'build')
        allow(Veltrunode::Build::SizeDiagnostics).to receive(:analyze).and_return(nil)
        allow(Veltrunode::Build::FunctionPackager).to receive(:package) do |function:, output_dir:, **_rest|
          zip_path = File.join(output_dir, "#{function.logical_name}.zip")
          FileUtils.mkdir_p(output_dir)
          File.write(zip_path, 'stub-zip')
          Veltrunode::Build::PackageResult.new(
            function_name: function.logical_name,
            zip_path: zip_path,
            sha256: 'abc123',
            content_hash: 'abc123',
            bytesize: 8,
            entries: ['api.rb']
          )
        end

        build_res = Veltrunode::Build::Pipeline.execute(
          app_build,
          source_dir: dir,
          output_dir: out_dir,
          check_aws: false,
          check_manifest: false
        )

        expect(build_res.multi_stack?).to be true
        expect(build_res.stack_results.keys).to eq(%w[network app])
        expect(File.exist?(File.join(out_dir, 'stacks', 'network', 'template.yml'))).to be true
        expect(File.exist?(File.join(out_dir, 'stacks', 'app', 'template.yml'))).to be true
        expect(File.exist?(File.join(out_dir, 'manifest.json'))).to be true

        app_tpl = build_res.stack_results['app'].template_data
        expect(app_tpl['Resources']['ApiFunction']['Properties']['Environment']['Variables']['BUCKET_NAME']).to eq(
          { 'Fn::ImportValue' => 'build-multi-app-dev-network-SharedBucketName' }
        )
      end
    end
  end

  describe 'CLI multi-stack deploy & destroy integration' do
    let(:stdout) { StringIO.new }
    let(:stderr) { StringIO.new }

    before do
      allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
      allow($stdout).to receive(:print) { |val| stdout.print(val) }
      allow($stdout).to receive(:flush)
      allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
      allow(Veltrunode::SettingsLoader).to receive(:load).and_return(application)
    end

    it 'passes --stack option and renders multi-stack summaries in text and JSON for deploy and destroy' do
      deploy_res = Veltrunode::Deploy::MultiStackDeployResult.new(
        status: :success,
        exit_code: 0,
        message: 'Multi-stack deployment succeeded for 2 stack(s): network -> data.',
        deploy_order: %w[network data],
        stack_results: {
          'network' => Veltrunode::Deploy::DeployResult.new(status: :success, stack_name: 'enterprise-app-prod-network',
                                                            message: 'OK'),
          'data' => Veltrunode::Deploy::DeployResult.new(status: :success, stack_name: 'enterprise-app-prod-data',
                                                         message: 'OK')
        }
      )

      captured_deploy_opts = nil
      allow(Veltrunode::Deploy::Pipeline).to receive(:execute) do |_app, **kwargs|
        captured_deploy_opts = kwargs[:options]
        deploy_res
      end

      code = Veltrunode::CLI::Router.run(['deploy', '--stack', 'data'])
      expect(code).to eq(0)
      expect(captured_deploy_opts[:stack]).to eq('data')
      expect(stdout.string).to include('Multi-Stack Summary:')
      expect(stdout.string).to include('Deploy Order: network -> data')

      destroy_res = Veltrunode::Destroy::MultiStackDestroyResult.new(
        status: :success,
        exit_code: 0,
        message: 'Multi-stack destroy succeeded in reverse dependency order: app -> data -> network.',
        destroy_order: %w[app data network],
        stack_results: {
          'app' => Veltrunode::Destroy::DestroyResult.new(status: :success, stack_name: 'enterprise-app-prod-app',
                                                          message: 'Deleted'),
          'data' => Veltrunode::Destroy::DestroyResult.new(status: :success, stack_name: 'enterprise-app-prod-data',
                                                           message: 'Deleted'),
          'network' => Veltrunode::Destroy::DestroyResult.new(status: :success,
                                                              stack_name: 'enterprise-app-prod-network',
                                                              message: 'Deleted')
        }
      )
      allow(Veltrunode::Destroy::Pipeline).to receive(:execute).and_return(destroy_res)

      stdout.truncate(0)
      stdout.rewind
      destroy_code = Veltrunode::CLI::Router.run(['destroy', '--format', 'json'])
      expect(destroy_code).to eq(0)
      parsed = JSON.parse(stdout.string)
      expect(parsed['status']).to eq('success')
      expect(parsed['data']['multi_stack']['destroy_order']).to eq(%w[app data network])
    end
  end
end
