# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'json'
require 'tmpdir'
require 'veltrunode/cli'
require 'veltrunode/model'
require 'veltrunode/build/cache'

RSpec.describe 'CLI veltrunode cache prune' do
  let(:stdout) { StringIO.new }
  let(:stderr) { StringIO.new }
  let(:tmpdir) { Dir.mktmpdir('veltrunode-cache-prune-cli-') }
  let(:cache_dir) { File.join(tmpdir, '.veltrunode', 'cache') }
  let(:veltrunodefile_path) { File.join(tmpdir, 'Veltrunodefile') }

  let(:application) do
    Veltrunode::Model::Application.new(
      name: 'cache-prune-app',
      region: 'ap-northeast-1',
      stage: 'dev',
      cache: { max_size_mb: 2, prune_after_days: 30 }
    )
  end

  before do
    File.write(veltrunodefile_path, '# dummy Veltrunodefile')
    allow($stdout).to receive(:puts) { |val| stdout.puts(val) }
    allow($stdout).to receive(:print) { |val| stdout.print(val) }
    allow($stderr).to receive(:puts) { |val| stderr.puts(val) }
    allow(Veltrunode::SettingsLoader).to receive(:load).and_return(application)
  end

  after do
    FileUtils.rm_rf(tmpdir)
  end

  def populate_cache_entry(hash, size_bytes:, age_days: 0)
    cache = Veltrunode::Build::Cache.new(cache_dir: cache_dir)
    Dir.mktmpdir do |src|
      zip_path = File.join(src, 'pkg.zip')
      File.write(zip_path, 'a' * size_bytes)
      pkg = Veltrunode::Build::PackageResult.new(
        function_name: 'fn',
        zip_path: zip_path,
        content_hash: hash,
        sha256: Digest::SHA256.file(zip_path).hexdigest,
        bytesize: size_bytes,
        entries: ['app.rb'],
        diagnostics: []
      )
      cache.store(hash, pkg)
    end
    mtime = Time.now - (age_days * 86_400)
    File.utime(mtime, mtime, File.join(cache_dir, "#{hash}.zip"), File.join(cache_dir, "#{hash}.json"))
  end

  def run_cli(args)
    stdout.string.clear
    stderr.string.clear
    Veltrunode::CLI::Router.run(args)
  end

  describe 'テキスト出力モード（デフォルト）' do
    it '設定された max_size_mb および prune_after_days に基づき古いキャッシュを LRU 削除して結果を表示すること' do
      mb = 1024 * 1024
      hash_expired = 'a' * 64
      hash_old_lru = 'b' * 64
      hash_recent1 = 'c' * 64
      hash_recent2 = 'd' * 64

      populate_cache_entry(hash_expired, size_bytes: mb, age_days: 40)
      populate_cache_entry(hash_old_lru, size_bytes: mb, age_days: 10)
      populate_cache_entry(hash_recent1, size_bytes: mb, age_days: 2)
      populate_cache_entry(hash_recent2, size_bytes: mb, age_days: 1)

      code = run_cli(['cache', 'prune', '--file', veltrunodefile_path])

      expect(code).to eq(0)
      output = stdout.string
      expect(output).to include('Veltrunode Build Cache Prune Report')
      expect(output).to include('Entries Before:     4')
      expect(output).to include('Entries After:      2')
      expect(output).to include('Pruned Entries:     2 (Expired: 1, LRU Capacity: 1)')
      expect(File.exist?(File.join(cache_dir, "#{hash_expired}.zip"))).to be(false)
      expect(File.exist?(File.join(cache_dir, "#{hash_old_lru}.zip"))).to be(false)
      expect(File.exist?(File.join(cache_dir, "#{hash_recent1}.zip"))).to be(true)
      expect(File.exist?(File.join(cache_dir, "#{hash_recent2}.zip"))).to be(true)
    end

    it '--dry-run 指定時はファイルを削除せず削除候補のみ表示すること' do
      hash_expired = 'e' * 64
      populate_cache_entry(hash_expired, size_bytes: 2048, age_days: 45)

      code = run_cli(['cache', 'prune', '--dry-run', '--file', veltrunodefile_path])

      expect(code).to eq(0)
      expect(stdout.string).to include('Veltrunode Build Cache Prune Report [DRY-RUN]')
      expect(stdout.string).to include('Prune Candidates:')
      expect(File.exist?(File.join(cache_dir, "#{hash_expired}.zip"))).to be(true)
    end
  end

  describe 'JSON出力モード (--format json)' do
    it '共通スキーマに準拠した JSON を出力すること' do
      hash_expired = 'f' * 64
      populate_cache_entry(hash_expired, size_bytes: 4096, age_days: 35)

      code = run_cli(['cache', 'prune', '--format', 'json', '--file', veltrunodefile_path])

      expect(code).to eq(0)
      parsed = JSON.parse(stdout.string.strip)
      expect(parsed['command']).to eq('cache prune')
      expect(parsed['status']).to eq('success')
      expect(parsed['data']['pruned_count']).to eq(1)
      expect(parsed['data']['expired_count']).to eq(1)
      expect(parsed['data']['freed_bytes']).to eq(4096)
    end
  end
end
