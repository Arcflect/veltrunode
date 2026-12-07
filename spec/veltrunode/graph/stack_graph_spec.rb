# frozen_string_literal: true

require 'spec_helper'
require 'veltrunode/dsl'
require 'veltrunode/graph/stack_graph'
require 'veltrunode/validation/engine'

RSpec.describe Veltrunode::Graph::StackGraph do
  describe 'DSL parsing and topological ordering' do
    let(:application) do
      Veltrunode::DSL.application('enterprise-app') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :prod

        stack :app, depends_on: %i[network data] do
          function :api do
            handler 'api.handler'
            runtime 'ruby3.3'
            vpc_reference subnet_ids: [ref(:private_subnet_a)],
                          security_group_ids: [import_value(:network, :shared_storage_lambda_security_group_id)]
            environment EFS_AP_ARN: import_value(:network, :shared_storage_access_point_arn),
                        TABLE_NAME: import_value(:data, :orders_table_name)
          end
        end

        stack :data, depends_on: :network do
          export :orders_table_name, value: 'orders-prod', description: 'Orders table name'
        end

        stack :network do
          managed_file_system :shared_storage do
            vpc_id ref(:vpc_id)
            subnet_ids [ref(:private_subnet_a), ref(:private_subnet_b)]
            local_path '/mnt/shared'
          end
        end
      end
    end

    it 'parses multi-stack DSL definitions and resolves deterministic deploy and destroy orders' do
      expect(application.multi_stack?).to be true
      expect(application.stacks.size).to eq(3)
      expect(application.stacks[:network].cloudformation_stack_name(application)).to eq('enterprise-app-prod-network')
      expect(application.stacks[:app].depends_on).to eq(%w[network data])

      graph = described_class.build(application)
      expect(graph.deploy_order.map(&:name)).to eq(%w[network data app])
      expect(graph.destroy_order.map(&:name)).to eq(%w[app data network])
    end

    it 'infers implicit stack dependencies from import_value references even without explicit depends_on' do
      app = Veltrunode::DSL.application('inferred-deps-app') do
        stage :staging

        stack :app do
          function :worker do
            handler 'worker.handler'
            runtime 'ruby3.3'
            environment SHARED_ARN: import_value(:network, :shared_storage_access_point_arn)
          end
        end

        stack :network do
          export :shared_storage_access_point_arn,
                 value: 'arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-123'
        end
      end

      graph = described_class.build(app)
      expect(app.stacks[:app].all_dependencies).to eq(['network'])
      expect(graph.deploy_order.map(&:name)).to eq(%w[network app])
      expect(graph.destroy_order.map(&:name)).to eq(%w[app network])
    end

    it 'computes targeted deploy_order_for and destroy_order_for slices' do
      graph = described_class.build(application)

      expect(graph.deploy_order_for(:data, include_dependencies: true).map(&:name)).to eq(%w[network data])
      expect(graph.deploy_order_for(:data, include_dependencies: false).map(&:name)).to eq(%w[data])
      expect(graph.destroy_order_for(:network, include_dependents: true).map(&:name)).to eq(%w[app data network])
      expect(graph.destroy_order_for(:app, include_dependents: false).map(&:name)).to eq(%w[app])
    end
  end

  describe 'validation and error diagnostics' do
    it 'detects missing referenced stacks with VLT-REF-STACK-001' do
      app = Veltrunode::DSL.application('missing-dep-app') do
        stage :dev
        stack :app, depends_on: :nonexistent_network do
          function :api do
            handler 'api.handler'
            runtime 'ruby3.3'
          end
        end
      end

      diags = Veltrunode::Validation::Engine.run(app)
      expect(diags.map(&:code)).to include('VLT-REF-STACK-001')
    end

    it 'detects circular dependencies between stacks with VLT-GRAPH-STACK-CYCLE' do
      app = Veltrunode::DSL.application('cycle-app') do
        stage :dev
        stack :a, depends_on: :b do
          export :out_a, value: 'a'
        end
        stack :b, depends_on: :a do
          export :out_b, value: 'b'
        end
      end

      expect do
        described_class.build(app)
      end.to raise_error(Veltrunode::ValidationError, /Circular stack dependency/)

      diags = Veltrunode::Validation::Engine.run(app)
      expect(diags.map(&:code)).to include('VLT-GRAPH-STACK-CYCLE')
    end

    it 'detects duplicate stack definitions with VLT-DSL-STACK-DUPLICATE' do
      app = Veltrunode::DSL.application('dup-stack-app') do
        stage :dev
        stack :network do
          export :v1, value: '1'
        end
        stack :network do
          export :v2, value: '2'
        end
      end

      diags = Veltrunode::Validation::Engine.run(app)
      expect(diags.map(&:code)).to include('VLT-DSL-STACK-DUPLICATE')
    end

    it 'rejects nested stack definitions inside a stack block' do
      expect do
        Veltrunode::DSL.application('nested-app') do
          stack :outer do
            stack :inner do
              export :x, value: '1'
            end
          end
        end
      end.to raise_error(Veltrunode::ValidationError, /Nested stack definitions/)
    end
  end
end
