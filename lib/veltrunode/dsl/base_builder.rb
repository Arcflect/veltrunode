# frozen_string_literal: true

require_relative '../diagnostics/diagnostic'
require_relative '../deprecation'
require_relative '../model/cross_stack_ref'
require_relative '../model/dynamic_reference'

module Veltrunode
  module DSL
    class BaseBuilder
      extend Deprecation::Helper

      def method_missing(name, *args)
        diagnostic = Diagnostics::Diagnostic.new(
          code: 'VLT-DSL-001',
          severity: :error,
          summary: "Undefined DSL method '#{name}' called in #{self.class.name.split('::').last}.",
          suggested_action: 'Check Veltrunodefile syntax for typos or unsupported DSL methods.',
          evidence: { 'method_name' => name.to_s, 'args' => args.map(&:to_s) }
        )
        raise ValidationError.new("Undefined DSL method '#{name}' (VLT-DSL-001)", diagnostics: [diagnostic])
      end

      def respond_to_missing?(_name, _include_private = false)
        false
      end

      private

      def env(name, secret: false)
        val = ENV.fetch(name.to_s, nil)
        secret ? SecretValue.new(val) : val
      end

      def ref(symbol)
        Reference.new(symbol)
      end

      def import_value(stack_name, output_key, export_name: nil)
        Model::CrossStackRef.new(stack: stack_name, output: output_key, export_name: export_name)
      end
      alias stack_output import_value
      alias from_stack import_value

      def secret(secret_id, key: nil, json_key: nil, version_stage: nil, version_id: nil,
                 kms_key: nil, kms_key_id: nil)
        Model::DynamicReference.secret(
          secret_id,
          key: key,
          json_key: json_key,
          version_stage: version_stage,
          version_id: version_id,
          kms_key: kms_key,
          kms_key_id: kms_key_id
        )
      end
      alias secrets_manager secret
      alias secretsmanager secret

      def parameter(param_name, version: nil, secure: false, kms_key: nil, kms_key_id: nil)
        Model::DynamicReference.parameter(
          param_name,
          version: version,
          secure: secure,
          kms_key: kms_key,
          kms_key_id: kms_key_id
        )
      end
      alias ssm_parameter parameter
      alias ssm_param parameter

      def secure_parameter(param_name, version: nil, kms_key: nil, kms_key_id: nil)
        Model::DynamicReference.secure_parameter(
          param_name,
          version: version,
          kms_key: kms_key,
          kms_key_id: kms_key_id
        )
      end
      alias ssm_secure secure_parameter
    end
  end
end
