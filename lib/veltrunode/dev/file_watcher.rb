# frozen_string_literal: true

require 'find'

module Veltrunode
  module Dev
    # 外部 gem 依存ゼロで動作する高速ポーリング型ファイル変更ウォッチャー
    class FileWatcher
      IGNORED_DIRECTORIES = %w[
        .git
        node_modules
        build
        .veltrunode
        tmp
        coverage
        .bundle
        .cache
        vendor
      ].freeze

      WATCHED_EXTENSIONS = %w[
        .rb .py .js .mjs .cjs .ts .mts .cts .json .yml .yaml
      ].freeze

      ChangeSet = Struct.new(:added, :modified, :deleted, keyword_init: true) do
        def empty?
          added.empty? && modified.empty? && deleted.empty?
        end

        def all_changed
          (added + modified + deleted).uniq.sort
        end

        def existing_changed
          (added + modified).uniq.sort
        end

        def to_h
          {
            'added' => added,
            'modified' => modified,
            'deleted' => deleted
          }
        end
      end

      attr_reader :source_dir, :interval, :extra_files

      def initialize(source_dir:, interval: 0.25, extra_files: [])
        @source_dir = File.expand_path(source_dir.to_s)
        @interval = [interval.to_f, 0.05].max
        @extra_files = Array(extra_files).compact.map { |f| File.expand_path(f.to_s, @source_dir) }.uniq
        @snapshot = take_snapshot
        @running = false
        @thread = nil
      end

      # 1 回分の差分チェックを実行し、変更セットを返す（テストやオンデマンドチェックでも利用可能）
      def poll_once
        current = take_snapshot
        added = []
        modified = []
        deleted = []

        current.each do |path, sig|
          if !@snapshot.key?(path)
            added << path
          elsif @snapshot[path] != sig
            modified << path
          end
        end

        @snapshot.each_key do |path|
          deleted << path unless current.key?(path)
        end

        @snapshot = current
        ChangeSet.new(added: added.sort, modified: modified.sort, deleted: deleted.sort)
      end

      def start(&on_change)
        return if @running

        @running = true
        @thread = Thread.new do
          while @running
            sleep @interval
            break unless @running

            changes = poll_once
            on_change.call(changes) if !changes.empty? && on_change
          end
        rescue StandardError
          # バックグラウンド監視スレッド異常で開発サーバー本体を落とさない
          retry if @running
        end
      end

      def stop
        @running = false
        @thread&.join(1)
        @thread = nil
      end

      def running?
        @running
      end

      def tracked_files
        @snapshot.keys.sort
      end

      private

      def take_snapshot
        snap = {}

        if File.directory?(@source_dir)
          Find.find(@source_dir) do |abs_path|
            if File.directory?(abs_path) && abs_path != @source_dir
              basename = File.basename(abs_path)
              Find.prune if IGNORED_DIRECTORIES.include?(basename)
              next
            end

            next unless File.file?(abs_path)
            next unless watched_file?(abs_path)

            stat = safe_stat(abs_path)
            snap[abs_path] = file_signature(stat) if stat
          end
        end

        @extra_files.each do |abs_path|
          next unless File.file?(abs_path)

          stat = safe_stat(abs_path)
          snap[abs_path] = file_signature(stat) if stat
        end

        snap
      end

      def file_signature(stat)
        [stat.mtime.tv_sec, stat.mtime.tv_nsec, stat.size]
      end

      def watched_file?(abs_path)
        basename = File.basename(abs_path)
        return true if basename == 'Veltrunodefile' || basename.start_with?('.env')

        ext = File.extname(basename).downcase
        WATCHED_EXTENSIONS.include?(ext)
      end

      def safe_stat(path)
        File.stat(path)
      rescue StandardError
        nil
      end
    end
  end
end
