# frozen_string_literal: true

require_relative 'base_builder'

module Veltrunode
  module DSL
    # キャッシュ設定用 DSL ビルダー
    class CacheBuilder < BaseBuilder
      def initialize(initial = {})
        super()
        @remote_config = initial[:remote] || initial['remote'] || {}
        @max_size_mb = initial[:max_size_mb] || initial['max_size_mb']
        @prune_after_days = initial[:prune_after_days] || initial['prune_after_days']
      end

      def remote(s3: nil, &)
        if block_given?
          builder = RemoteCacheBuilder.new
          builder.instance_eval(&)
          @remote_config = builder.build
        elsif s3
          @remote_config = { s3: s3 }
        end
      end

      def max_size_mb(val)
        @max_size_mb = val
      end
      alias max_size max_size_mb

      def prune_after_days(val)
        @prune_after_days = val
      end
      alias max_age_days prune_after_days
      alias ttl_days prune_after_days

      def build
        res = {}
        res[:remote] = @remote_config unless @remote_config.nil? || @remote_config.empty?
        res[:max_size_mb] = @max_size_mb unless @max_size_mb.nil?
        res[:prune_after_days] = @prune_after_days unless @prune_after_days.nil?
        res
      end
    end

    # リモートキャッシュ設定用 DSL ビルダー
    class RemoteCacheBuilder < BaseBuilder
      def initialize
        super
        @s3_config = {}
      end

      def s3(bucket: nil, prefix: nil)
        @s3_config[:bucket] = bucket if bucket
        @s3_config[:prefix] = prefix if prefix
      end

      def build
        { s3: @s3_config }
      end
    end
  end
end
