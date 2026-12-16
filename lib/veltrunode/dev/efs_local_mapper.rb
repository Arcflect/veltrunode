# frozen_string_literal: true

require 'fileutils'
require 'json'

module Veltrunode
  module Dev
    # Lambda 関数の EFS マウント定義をローカルディレクトリへ自動マッピング・準備するヘルパー
    class EfsLocalMapper
      DEFAULT_RELATIVE_BASE = File.join('.veltrunode', 'efs')

      MountMapping = Struct.new(:name, :lambda_path, :local_dir, keyword_init: true) do
        def to_h
          {
            'name' => name,
            'lambda_path' => lambda_path,
            'local_dir' => local_dir
          }
        end
      end

      attr_reader :source_dir, :base_dir

      def initialize(source_dir:, base_dir: nil)
        @source_dir = File.expand_path(source_dir.to_s)
        @base_dir = if base_dir && !base_dir.to_s.strip.empty?
                      File.expand_path(base_dir.to_s, @source_dir)
                    else
                      File.join(@source_dir, DEFAULT_RELATIVE_BASE)
                    end
      end

      # アプリケーション全体の全マウント定義に対してローカルディレクトリを用意して返す
      def prepare_application(application)
        app_mounts = application.respond_to?(:mounts) ? Array(application.mounts) : []
        mount_lookup = build_mount_lookup(app_mounts)

        mappings = {}
        app_mounts.each do |m|
          name = m.symbolic_name.to_s
          lambda_path = m.respond_to?(:local_path) ? m.local_path.to_s : "/mnt/#{name}"
          mappings[name] = ensure_local_mapping(name, lambda_path)
        end

        Array(application.respond_to?(:functions) ? application.functions : []).each do |fn|
          mappings_for_function(fn, mount_lookup: mount_lookup).each do |mp|
            mappings[mp.name] ||= mp
          end
        end

        mappings.values.sort_by(&:name)
      end

      # 指定された Lambda 関数に紐付く EFS ローカルマッピング一覧を返す
      def mappings_for_function(function, application: nil, mount_lookup: nil)
        return [] unless function.respond_to?(:mounts) && !Array(function.mounts).empty?

        lookup = mount_lookup || build_mount_lookup(application.respond_to?(:mounts) ? Array(application.mounts) : [])

        Array(function.mounts).filter_map do |entry|
          name, lambda_path = extract_mount_name_and_path(entry, lookup)
          next if name.nil? || name.empty?

          ensure_local_mapping(name, lambda_path || "/mnt/#{name}")
        end.uniq(&:name)
      end

      # 関数実行時に注入する EFS ローカルパス環境変数 Hash を構築する
      def env_vars_for_function(function, application: nil)
        mappings = mappings_for_function(function, application: application)
        return {} if mappings.empty?

        env = {
          'VELTRUNODE_EFS_LOCAL_DIR' => mappings.first.local_dir,
          'VELTRUNODE_EFS_MOUNTS_JSON' => JSON.generate(mappings.to_h { |m| [m.lambda_path, m.local_dir] })
        }

        mappings.each do |m|
          env_suffix = m.name.upcase.gsub(/[^A-Z0-9]+/, '_')
          env["VELTRUNODE_EFS_DIR_#{env_suffix}"] = m.local_dir
        end

        env
      end

      private

      def build_mount_lookup(app_mounts)
        app_mounts.each_with_object({}) do |m, memo|
          next unless m.respond_to?(:symbolic_name)

          memo[m.symbolic_name.to_s] = m
        end
      end

      def extract_mount_name_and_path(entry, lookup)
        case entry
        when Hash
          name = (entry[:name] || entry['name'] || entry[:symbolic_name] || entry['symbolic_name'] ||
                  entry[:mount] || entry['mount']).to_s.strip
          explicit_path = entry[:local_path] || entry['local_path'] || entry[:path] || entry['path']
          app_mount = lookup[name]
          resolved_path = explicit_path || (app_mount.respond_to?(:local_path) ? app_mount.local_path : nil)
          [name, resolved_path&.to_s]
        else
          raw = entry.respond_to?(:symbolic_name) ? entry.symbolic_name.to_s : entry.to_s
          name, explicit_path = raw.include?(':') ? raw.split(':', 2) : [raw, nil]
          app_mount = lookup[name]
          resolved_path = explicit_path || (app_mount.respond_to?(:local_path) ? app_mount.local_path : nil)
          [name.strip, resolved_path&.to_s]
        end
      end

      def ensure_local_mapping(name, lambda_path)
        safe_dir_name = name.gsub(/[^a-zA-Z0-9._-]/, '_')
        local_dir = File.join(@base_dir, safe_dir_name)
        FileUtils.mkdir_p(local_dir)
        MountMapping.new(name: name, lambda_path: lambda_path, local_dir: local_dir)
      end
    end
  end
end
