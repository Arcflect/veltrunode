# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'time'
require_relative 'package_result'
require_relative 'layer_package_result'
require_relative 'cache/s3_remote'

module Veltrunode
  module Build
    class Cache
      DEFAULT_CACHE_DIR = '.veltrunode/cache'
      DEFAULT_MAX_SIZE_MB = 5000
      DEFAULT_PRUNE_AFTER_DAYS = 30
      BYTES_PER_MB = 1024 * 1024
      SECONDS_PER_DAY = 86_400
      HEX_HASH_PATTERN = /\A[0-9a-f]{64}\z/i

      # LRU Prune 実行結果を保持する値オブジェクト
      class PruneResult
        attr_reader :cache_dir,
                    :max_size_mb,
                    :max_size_bytes,
                    :prune_after_days,
                    :total_entries_before,
                    :total_entries_after,
                    :total_bytes_before,
                    :total_bytes_after,
                    :freed_bytes,
                    :pruned_count,
                    :expired_count,
                    :lru_evicted_count,
                    :pruned_entries,
                    :retained_entries

        def initialize(
          cache_dir:,
          dry_run: false,
          max_size_mb: nil,
          max_size_bytes: nil,
          prune_after_days: nil,
          total_entries_before: 0,
          total_entries_after: 0,
          total_bytes_before: 0,
          total_bytes_after: 0,
          freed_bytes: 0,
          pruned_count: 0,
          expired_count: 0,
          lru_evicted_count: 0,
          pruned_entries: [],
          retained_entries: []
        )
          @cache_dir = cache_dir.to_s.freeze
          @dry_run = dry_run ? true : false
          @max_size_mb = max_size_mb
          @max_size_bytes = max_size_bytes
          @prune_after_days = prune_after_days
          @total_entries_before = total_entries_before.to_i
          @total_entries_after = total_entries_after.to_i
          @total_bytes_before = total_bytes_before.to_i
          @total_bytes_after = total_bytes_after.to_i
          @freed_bytes = freed_bytes.to_i
          @pruned_count = pruned_count.to_i
          @expired_count = expired_count.to_i
          @lru_evicted_count = lru_evicted_count.to_i
          @pruned_entries = Array(pruned_entries).freeze
          @retained_entries = Array(retained_entries).freeze
          freeze
        end

        def dry_run?
          @dry_run
        end

        def [](key)
          h = to_h
          h[key.to_s] || h[key.to_sym]
        end

        def to_h
          {
            'cache_dir' => @cache_dir,
            'dry_run' => @dry_run,
            'max_size_mb' => @max_size_mb,
            'max_size_bytes' => @max_size_bytes,
            'prune_after_days' => @prune_after_days,
            'total_entries_before' => @total_entries_before,
            'total_entries_after' => @total_entries_after,
            'total_bytes_before' => @total_bytes_before,
            'total_bytes_after' => @total_bytes_after,
            'freed_bytes' => @freed_bytes,
            'pruned_count' => @pruned_count,
            'expired_count' => @expired_count,
            'lru_evicted_count' => @lru_evicted_count,
            'pruned_entries' => @pruned_entries,
            'retained_entries' => @retained_entries
          }
        end
      end

      class << self
        def fetch(content_hash, output_path, cache_dir: nil, cache_config: nil, remote_config: nil, s3_client: nil)
          new(
            cache_dir: cache_dir,
            cache_config: cache_config || remote_config,
            s3_client: s3_client
          ).fetch(content_hash, output_path)
        end

        def store(content_hash, package_or_layer_result, cache_dir: nil, cache_config: nil, remote_config: nil,
                  s3_client: nil)
          new(
            cache_dir: cache_dir,
            cache_config: cache_config || remote_config,
            s3_client: s3_client
          ).store(content_hash, package_or_layer_result)
        end

        def prune(
          cache_dir: nil,
          cache_config: nil,
          max_size_mb: nil,
          max_size_bytes: nil,
          prune_after_days: nil,
          dry_run: false,
          now: Time.now
        )
          new(
            cache_dir: cache_dir,
            cache_config: cache_config
          ).prune(
            max_size_mb: max_size_mb,
            max_size_bytes: max_size_bytes,
            prune_after_days: prune_after_days,
            dry_run: dry_run,
            now: now
          )
        end

        def clear(cache_dir: nil)
          new(cache_dir: cache_dir).clear
        end
      end

      attr_reader :cache_dir, :cache_config, :s3_remote

      def initialize(cache_dir: nil, cache_config: nil, remote_config: nil, s3_client: nil)
        @cache_dir = File.expand_path(cache_dir || DEFAULT_CACHE_DIR)
        @cache_config = cache_config || remote_config || {}
        s3_opts = extract_s3_config(@cache_config)
        @s3_remote = (S3Remote.new(bucket: s3_opts[:bucket], prefix: s3_opts[:prefix], s3_client: s3_client) if s3_opts)
      end

      def fetch(content_hash, output_path)
        key = content_hash.to_s
        return nil unless key.match?(HEX_HASH_PATTERN)

        local_result = fetch_from_local(key, output_path)
        return local_result if local_result

        return nil unless @s3_remote

        remote_data = @s3_remote.fetch(key, @cache_dir, output_path)
        return nil unless remote_data

        data, actual_sha256 = remote_data
        touch_entry_access_time!(key)
        restore_result(data, output_path, key, actual_sha256)
      end

      def store(content_hash, package_or_layer_result)
        key = content_hash.to_s
        return unless key.match?(HEX_HASH_PATTERN)
        return unless package_or_layer_result && File.file?(package_or_layer_result.zip_path)

        FileUtils.mkdir_p(@cache_dir)

        cache_zip_path = zip_path_for(key)
        cache_json_path = json_path_for(key)

        FileUtils.cp(package_or_layer_result.zip_path, cache_zip_path)

        now = Time.now
        metadata = build_metadata(package_or_layer_result, key, now: now)
        File.write(cache_json_path, JSON.pretty_generate(metadata))
        File.utime(now, now, cache_zip_path, cache_json_path)

        @s3_remote&.store(key, cache_zip_path, cache_json_path)
      end

      def prune(
        max_size_mb: nil,
        max_size_bytes: nil,
        prune_after_days: nil,
        dry_run: false,
        now: Time.now
      )
        resolved_days = resolve_prune_after_days(prune_after_days)
        resolved_mb = resolve_max_size_mb(max_size_mb)
        resolved_max_bytes = resolve_max_size_bytes(max_size_bytes, resolved_mb)

        unless File.directory?(@cache_dir)
          return PruneResult.new(
            cache_dir: @cache_dir,
            dry_run: dry_run,
            max_size_mb: resolved_mb,
            max_size_bytes: resolved_max_bytes,
            prune_after_days: resolved_days
          )
        end

        clean_orphan_metadata_files! unless dry_run
        entries = scan_cache_entries
        total_entries_before = entries.size
        total_bytes_before = entries.sum { |e| e[:size_bytes] }

        pruned = []
        remaining = []
        expired_count = 0
        lru_evicted_count = 0

        cutoff_time = resolved_days&.positive? ? (now - (resolved_days.to_f * SECONDS_PER_DAY)) : nil

        entries.each do |entry|
          if cutoff_time && entry[:last_accessed_at] < cutoff_time
            delete_entry_files!(entry) unless dry_run
            pruned << format_prune_entry(entry, 'expired')
            expired_count += 1
          else
            remaining << entry
          end
        end

        # LRU 順序（最終アクセス日時が古い順、同一時刻は content_hash 昇順）でソート
        remaining.sort_by! { |e| [e[:last_accessed_at].to_f, e[:content_hash]] }
        current_bytes = remaining.sum { |e| e[:size_bytes] }

        if resolved_max_bytes && resolved_max_bytes >= 0
          while current_bytes > resolved_max_bytes && remaining.any?
            victim = remaining.shift
            delete_entry_files!(victim) unless dry_run
            current_bytes -= victim[:size_bytes]
            pruned << format_prune_entry(victim, 'lru_capacity')
            lru_evicted_count += 1
          end
        end

        freed_bytes = pruned.sum { |e| e['size_bytes'] }

        PruneResult.new(
          cache_dir: @cache_dir,
          dry_run: dry_run,
          max_size_mb: resolved_mb,
          max_size_bytes: resolved_max_bytes,
          prune_after_days: resolved_days,
          total_entries_before: total_entries_before,
          total_entries_after: remaining.size,
          total_bytes_before: total_bytes_before,
          total_bytes_after: current_bytes,
          freed_bytes: freed_bytes,
          pruned_count: pruned.size,
          expired_count: expired_count,
          lru_evicted_count: lru_evicted_count,
          pruned_entries: pruned,
          retained_entries: remaining.map { |e| format_prune_entry(e, 'retained') }
        )
      end

      def clear
        return unless File.directory?(@cache_dir)

        FileUtils.rm_rf(@cache_dir)
      end

      private

      def fetch_from_local(key, output_path)
        cache_zip_path = zip_path_for(key)
        cache_json_path = json_path_for(key)

        return nil unless File.file?(cache_zip_path) && File.file?(cache_json_path)

        begin
          data = JSON.parse(File.read(cache_json_path))
        rescue JSON::ParserError
          invalidate!(key)
          return nil
        end

        recorded_sha256 = data['sha256']
        actual_sha256 = Digest::SHA256.file(cache_zip_path).hexdigest

        if recorded_sha256 != actual_sha256
          # Cache poisoning or corruption detected
          invalidate!(key)
          return nil
        end

        touch_entry_access_time!(key)

        FileUtils.mkdir_p(File.dirname(output_path))
        FileUtils.cp(cache_zip_path, output_path)

        restore_result(data, output_path, key, actual_sha256)
      end

      def touch_entry_access_time!(key, now: Time.now)
        zip_file = zip_path_for(key)
        json_file = json_path_for(key)
        File.utime(now, now, zip_file) if File.file?(zip_file)
        File.utime(now, now, json_file) if File.file?(json_file)
      rescue StandardError
        nil
      end

      def resolve_max_size_mb(explicit_mb)
        return nil if explicit_mb == false

        cfg = @cache_config.is_a?(Hash) ? symbolize_keys(@cache_config) : {}
        raw = explicit_mb.nil? ? cfg[:max_size_mb] : explicit_mb
        return nil if raw == false

        val = raw.nil? ? DEFAULT_MAX_SIZE_MB : raw.to_f
        val.positive? ? val : DEFAULT_MAX_SIZE_MB
      end

      def resolve_max_size_bytes(explicit_bytes, resolved_mb)
        return explicit_bytes.to_i if explicit_bytes

        cfg = @cache_config.is_a?(Hash) ? symbolize_keys(@cache_config) : {}
        return cfg[:max_size_bytes].to_i if cfg[:max_size_bytes]

        resolved_mb ? (resolved_mb.to_f * BYTES_PER_MB).to_i : nil
      end

      def resolve_prune_after_days(explicit_days)
        return nil if explicit_days == false

        cfg = @cache_config.is_a?(Hash) ? symbolize_keys(@cache_config) : {}
        raw = explicit_days.nil? ? cfg[:prune_after_days] : explicit_days
        return nil if raw == false

        val = raw.nil? ? DEFAULT_PRUNE_AFTER_DAYS : raw.to_f
        val.positive? ? val : DEFAULT_PRUNE_AFTER_DAYS
      end

      def clean_orphan_metadata_files!
        Dir.glob(File.join(@cache_dir, '*.json')).each do |json_file|
          hash = File.basename(json_file, '.json')
          zip_file = zip_path_for(hash)
          FileUtils.rm_f(json_file) unless File.file?(zip_file)
        end
      end

      def scan_cache_entries
        Dir.glob(File.join(@cache_dir, '*.zip')).filter_map do |zip_file|
          next unless File.file?(zip_file)

          hash = File.basename(zip_file, '.zip')
          json_file = json_path_for(hash)
          {
            content_hash: hash,
            zip_path: zip_file,
            json_path: json_file,
            size_bytes: File.size(zip_file),
            last_accessed_at: File.mtime(zip_file)
          }
        end
      end

      def delete_entry_files!(entry)
        FileUtils.rm_f(entry[:zip_path])
        FileUtils.rm_f(entry[:json_path]) if entry[:json_path]
      end

      def format_prune_entry(entry, reason)
        {
          'content_hash' => entry[:content_hash],
          'size_bytes' => entry[:size_bytes],
          'last_accessed_at' => entry[:last_accessed_at].utc.iso8601,
          'reason' => reason
        }
      end

      def extract_s3_config(config)
        return nil if config.nil? || !config.is_a?(Hash)

        hash = symbolize_keys(config)
        s3 = hash.dig(:remote, :s3) || hash[:s3] || (hash[:bucket] ? hash : nil)
        return nil unless s3.is_a?(Hash)

        bucket = s3[:bucket].to_s.strip
        return nil if bucket.empty?

        { bucket: bucket, prefix: s3[:prefix] }
      end

      def zip_path_for(content_hash)
        File.join(@cache_dir, "#{content_hash}.zip")
      end

      def json_path_for(content_hash)
        File.join(@cache_dir, "#{content_hash}.json")
      end

      def invalidate!(content_hash)
        FileUtils.rm_f(zip_path_for(content_hash))
        FileUtils.rm_f(json_path_for(content_hash))
      end

      def build_metadata(result, content_hash, now: Time.now)
        ts = now.utc.iso8601
        if result.respond_to?(:layer_name)
          {
            'type' => 'layer',
            'content_hash' => content_hash,
            'sha256' => result.sha256,
            'layer_name' => result.layer_name,
            'compressed_size' => result.compressed_size,
            'uncompressed_size' => result.uncompressed_size,
            'size_diagnostics' => result.size_diagnostics,
            'entries' => result.entries,
            'diagnostics' => serialize_diagnostics(result.diagnostics),
            'created_at' => ts,
            'last_accessed_at' => ts
          }
        else
          {
            'type' => 'function',
            'content_hash' => content_hash,
            'sha256' => result.sha256,
            'function_name' => result.function_name,
            'bytesize' => result.bytesize,
            'entries' => result.entries,
            'diagnostics' => serialize_diagnostics(result.diagnostics),
            'created_at' => ts,
            'last_accessed_at' => ts
          }
        end
      end

      def serialize_diagnostics(diagnostics)
        Array(diagnostics).map do |d|
          d.respond_to?(:to_h) ? d.to_h : d
        end
      end

      def restore_result(data, output_path, content_hash, actual_sha256)
        if data['type'] == 'layer'
          LayerPackageResult.new(
            layer_name: data['layer_name'],
            zip_path: output_path,
            content_hash: content_hash,
            sha256: actual_sha256,
            compressed_size: data['compressed_size'],
            uncompressed_size: data['uncompressed_size'],
            size_diagnostics: symbolize_keys(data['size_diagnostics']),
            entries: data['entries'],
            diagnostics: data['diagnostics'] || [],
            cached: true
          )
        else
          PackageResult.new(
            function_name: data['function_name'],
            zip_path: output_path,
            content_hash: content_hash,
            sha256: actual_sha256,
            bytesize: data['bytesize'],
            entries: data['entries'],
            diagnostics: data['diagnostics'] || [],
            cached: true
          )
        end
      end

      def symbolize_keys(obj)
        case obj
        when Hash
          obj.each_with_object({}) do |(k, v), memo|
            memo[k.to_sym] = symbolize_keys(v)
          end
        when Array
          obj.map { |v| symbolize_keys(v) }
        else
          obj
        end
      end
    end
  end
end
