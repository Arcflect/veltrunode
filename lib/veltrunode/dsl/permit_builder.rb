# frozen_string_literal: true

require_relative 'base_builder'
require_relative '../model/capability'

module Veltrunode
  module DSL
    class PermitBuilder < BaseBuilder
      attr_reader :capabilities, :infer_permissions_config

      def initialize
        super
        @capabilities = []
        @infer_permissions_config = nil
      end

      def read_from_s3(bucket:, prefix: nil)
        @capabilities << Model::Capability.new(
          type: :read_from_s3,
          params: { bucket: bucket, prefix: prefix }.compact
        )
      end

      def write_to_s3(bucket:, prefix: nil)
        @capabilities << Model::Capability.new(
          type: :write_to_s3,
          params: { bucket: bucket, prefix: prefix }.compact
        )
      end

      def read_parameter(name: nil, path: nil)
        param_name = name || path
        @capabilities << Model::Capability.new(
          type: :read_parameter,
          params: { name: param_name }.compact
        )
      end

      def allow(actions:, resources: ['*'])
        @capabilities << Model::Capability.new(
          type: :custom,
          params: { actions: actions, resources: resources }.compact
        )
      end

      def custom(actions:, resources: ['*'])
        allow(actions: actions, resources: resources)
      end

      def auto_infer(enabled_or_opts = true, **kwargs) # rubocop:disable Style/OptionalBooleanParameter
        @infer_permissions_config = if enabled_or_opts == false
                                      false
                                    elsif enabled_or_opts.is_a?(Hash)
                                      enabled_or_opts.merge(kwargs)
                                    elsif enabled_or_opts.is_a?(Symbol) || enabled_or_opts.is_a?(String)
                                      { mode: enabled_or_opts }.merge(kwargs)
                                    elsif kwargs.empty?
                                      enabled_or_opts
                                    else
                                      { enabled: enabled_or_opts }.merge(kwargs)
                                    end
      end
      alias least_privilege auto_infer
      alias infer_from_source auto_infer
    end
  end
end
