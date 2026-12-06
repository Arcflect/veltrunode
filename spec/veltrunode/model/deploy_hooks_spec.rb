# frozen_string_literal: true

require 'spec_helper'
require 'veltrunode/dsl'
require 'veltrunode/model/deploy_hooks'
require 'veltrunode/compiler/manifest'

RSpec.describe Veltrunode::Model::DeployHooks do
  describe Veltrunode::Model::DeployHook do
    it 'creates immutable shell and callable hooks with sensible defaults' do
      pre = described_class.new(event: :pre_deploy, command: 'bundle exec rails db:migrate')
      post = described_class.new(event: :post_deploy, command: ['./scripts/smoke.sh', '--strict'], timeout: 60)
      fail_hook = described_class.new(event: :on_failure, name: :notify, callable: ->(_ctx) { true })

      expect(pre).to be_frozen
      expect(pre.event).to eq('pre_deploy')
      expect(pre.shell?).to be true
      expect(pre.callable?).to be false
      expect(pre.timeout).to eq(300.0)
      expect(pre.continue_on_error?).to be false
      expect(pre.rollback_on_failure?).to be false

      expect(post.event).to eq('post_deploy')
      expect(post.command).to eq(['./scripts/smoke.sh', '--strict'])
      expect(post.timeout).to eq(60.0)
      expect(post.rollback_on_failure?).to be true

      expect(fail_hook.event).to eq('on_failure')
      expect(fail_hook.name).to eq('notify')
      expect(fail_hook.callable?).to be true
      expect(fail_hook.to_h['callable']).to eq('<Proc>')
    end

    it 'filters execution by stages and except options' do
      hook = described_class.new(
        event: :pre_deploy,
        command: 'echo migrate',
        stages: %i[prod staging],
        except: [:staging]
      )

      expect(hook.applies_to_stage?('prod')).to be true
      expect(hook.applies_to_stage?('staging')).to be false
      expect(hook.applies_to_stage?('dev')).to be false
    end

    it 'raises ValidationError on invalid event, missing command/callable, or non-positive timeout' do
      expect do
        described_class.new(event: :invalid_event, command: 'echo hi')
      end.to raise_error(Veltrunode::ValidationError, /Invalid deploy hook event/)

      expect do
        described_class.new(event: :pre_deploy)
      end.to raise_error(Veltrunode::ValidationError, /requires either a shell command or a callable/)

      expect do
        described_class.new(event: :pre_deploy, command: 'echo hi', timeout: 0)
      end.to raise_error(Veltrunode::ValidationError, /timeout must be > 0/)
    end
  end

  describe 'DSL integration via Veltrunode::DSL.application' do
    it 'parses hooks block with pre_deploy, post_deploy, and on_failure definitions' do
      app = Veltrunode::DSL.application('billing-api') do
        aws region: 'ap-northeast-1', account: '123456789012'
        stage :prod

        function :api do
          handler 'api.handler'
          runtime 'ruby3.3'
        end

        hooks do
          pre_deploy 'bundle exec rails db:migrate', timeout: 120, env: { 'LOCK_TIMEOUT' => '10s' }
          post_deploy './scripts/clear_cache.sh', name: :clear_cache
          post_deploy :smoke_test do |ctx|
            !ctx[:stack_name].nil?
          end
          on_failure './scripts/notify_slack.sh'
          rollback_on_post_deploy_failure true
        end
      end

      expect(app.hooks?).to be true
      expect(app.hooks.pre_deploy.size).to eq(1)
      expect(app.hooks.post_deploy.size).to eq(2)
      expect(app.hooks.on_failure.size).to eq(1)
      expect(app.hooks.rollback_on_post_deploy_failure?).to be true

      pre = app.hooks.pre_deploy.first
      expect(pre.command).to eq('bundle exec rails db:migrate')
      expect(pre.timeout).to eq(120.0)
      expect(pre.env).to eq({ 'LOCK_TIMEOUT' => '10s' })

      expect(app.hooks.post_deploy.map(&:name)).to eq(%w[clear_cache smoke_test])
      expect(app.hooks.on_failure.first.command).to eq('./scripts/notify_slack.sh')
    end

    it 'merges multiple hooks blocks and top-level shorthand declarations' do
      app = Veltrunode::DSL.application('multi-hooks-app') do
        pre_deploy './scripts/step1.sh'

        hooks do
          before_deploy './scripts/step2.sh'
          after_deploy './scripts/clear_cache.sh'
          on_error './scripts/alert.sh'
        end

        hooks post_deploy: './scripts/smoke.sh', rollback_on_post_deploy_failure: false
      end

      expect(app.hooks.pre_deploy.map(&:command)).to eq(['./scripts/step1.sh', './scripts/step2.sh'])
      expect(app.hooks.post_deploy.map(&:command)).to eq(['./scripts/clear_cache.sh', './scripts/smoke.sh'])
      expect(app.hooks.on_failure.map(&:command)).to eq(['./scripts/alert.sh'])
      expect(app.hooks.rollback_on_post_deploy_failure?).to be false
    end

    it 'disables hooks when hooks false is declared and preserves hooks across with_stage' do
      app_disabled = Veltrunode::DSL.application('no-hooks-app') do
        hooks do
          pre_deploy 'echo hi'
        end
        hooks false
      end
      expect(app_disabled.hooks?).to be false

      app_with_hooks = Veltrunode::DSL.application('cloned-hooks-app') do
        stage :prod
        hooks do
          pre_deploy 'echo migrate'
        end
      end
      cloned = app_with_hooks.with_stage('prod-green')
      expect(cloned.hooks?).to be true
      expect(cloned.hooks.pre_deploy.first.command).to eq('echo migrate')
    end

    it 'includes hooks metadata in compiled manifest only when hooks are defined' do
      app_with_hooks = Veltrunode::DSL.application('manifest-hooks-app') do
        stage :prod
        hooks do
          pre_deploy 'bundle exec rails db:migrate'
          post_deploy './scripts/smoke.sh'
        end
      end
      manifest = Veltrunode::Compiler::Manifest.to_h(application: app_with_hooks)
      expect(manifest['hooks']).to include('rollback_on_post_deploy_failure' => true)
      expect(manifest['hooks']['pre_deploy'].first['command']).to eq('bundle exec rails db:migrate')

      app_plain = Veltrunode::DSL.application('plain-app') do
        stage :dev
      end
      plain_manifest = Veltrunode::Compiler::Manifest.to_h(application: app_plain)
      expect(plain_manifest).not_to have_key('hooks')
    end
  end
end
