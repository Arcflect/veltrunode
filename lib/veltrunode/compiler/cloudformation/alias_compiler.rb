# frozen_string_literal: true

require 'base64'
require 'yaml'
require_relative '../logical_id'
require_relative 'function_compiler'
require_relative '../../model/function_alias'

module Veltrunode
  module Compiler
    module CloudFormation
      # コードハッシュに基づく Lambda Version (AWS::Lambda::Version) の自動発行および
      # Lambda Alias (AWS::Lambda::Alias) とトラフィック重み付け (RoutingConfig) のコンパイラ
      class AliasCompiler
        attr_reader :function, :context

        class << self
          def compile(function, context: {})
            new(function, context: context).to_h
          end

          def to_yaml(function, context: {})
            new(function, context: context).to_yaml
          end

          def version_logical_id_for(function_name, code_hash: nil)
            LogicalId.for_function_version(function_name, code_hash: code_hash)
          end

          def alias_logical_id_for(function_name, alias_name = Model::FunctionAlias::DEFAULT_ALIAS_NAME)
            LogicalId.for_function_alias(function_name, alias_name)
          end
        end

        def initialize(function, context: {})
          @function = function
          @context = freeze_hash(context)
        end

        def to_h
          return {} unless target_function?

          fn_name = extract_function_name
          fn_id = FunctionCompiler.logical_id_for(fn_name)
          code_hash = resolve_code_hash(fn_name)
          code_sha256_b64 = resolve_code_sha256_base64(fn_name)
          ver_id = self.class.version_logical_id_for(fn_name, code_hash: code_hash)

          resources = {}
          resources[ver_id] = build_version_resource(fn_name, fn_id, code_hash, code_sha256_b64)

          new_version_ref = { 'Fn::GetAtt' => [ver_id, 'Version'] }
          extract_aliases.each do |alias_obj|
            alias_id = self.class.alias_logical_id_for(fn_name, alias_obj.name)
            resources[alias_id] = build_alias_resource(fn_id, alias_obj, new_version_ref)
          end

          deep_sort_keys(resources)
        end

        def to_yaml
          YAML.dump(to_h)
        end

        def resolved_version_logical_id
          fn_name = extract_function_name
          self.class.version_logical_id_for(fn_name, code_hash: resolve_code_hash(fn_name))
        end

        private

        def target_function?
          (@function.respond_to?(:versioning?) && @function.versioning?) ||
            (@function.respond_to?(:aliases?) && @function.aliases?) ||
            (@function.respond_to?(:snap_start_enabled?) && @function.snap_start_enabled?)
        end

        def extract_function_name
          @function.respond_to?(:logical_name) ? @function.logical_name.to_s : @function.to_s
        end

        def extract_aliases
          @function.respond_to?(:aliases) ? Array(@function.aliases) : []
        end

        def resolve_code_hash(fn_name)
          hashes_map = @context[:function_code_hashes] || @context['function_code_hashes']
          if hashes_map.is_a?(Hash)
            entry = hashes_map[fn_name] || hashes_map[fn_name.to_sym]
            extracted = extract_hash_value(entry)
            return extracted if extracted
          end

          direct_ctx = @context[:code_hash] || @context['code_hash']
          return direct_ctx.to_s.strip if direct_ctx && !direct_ctx.to_s.strip.empty?

          if @function.respond_to?(:versioning) && @function.versioning.is_a?(Hash)
            v_hash = @function.versioning['code_hash'] || @function.versioning[:code_hash]
            return v_hash.to_s.strip if v_hash && !v_hash.to_s.strip.empty?
          end

          alias_hash = extract_aliases.filter_map(&:code_hash).first
          return alias_hash if alias_hash

          nil
        end

        def extract_hash_value(entry)
          case entry
          when Hash
            val = entry[:content_hash] || entry['content_hash'] || entry[:sha256] || entry['sha256']
            val && !val.to_s.strip.empty? ? val.to_s.strip : nil
          when String
            entry.strip.empty? ? nil : entry.strip
          end
        end

        def resolve_code_sha256_base64(fn_name)
          hashes_map = @context[:function_code_hashes] || @context['function_code_hashes']
          return nil unless hashes_map.is_a?(Hash)

          entry = hashes_map[fn_name] || hashes_map[fn_name.to_sym]
          return nil unless entry.is_a?(Hash)

          explicit_b64 = entry[:code_sha256] || entry['code_sha256']
          return explicit_b64.to_s if explicit_b64 && !explicit_b64.to_s.strip.empty?

          hex_sha = entry[:sha256] || entry['sha256']
          return nil unless hex_sha.is_a?(String) && hex_sha.match?(/\A[0-9a-fA-F]{64}\z/)

          Base64.strict_encode64([hex_sha].pack('H*'))
        end

        def build_version_resource(fn_name, fn_id, code_hash, code_sha256_b64)
          props = {
            'FunctionName' => { 'Ref' => fn_id }
          }

          desc = resolve_version_description(fn_name, code_hash)
          props['Description'] = desc if desc
          props['CodeSha256'] = code_sha256_b64 if code_sha256_b64

          resource = {
            'Type' => 'AWS::Lambda::Version',
            'Properties' => props
          }
          resource['DeletionPolicy'] = 'Retain' if retain_version?
          resource
        end

        def resolve_version_description(fn_name, code_hash)
          if @function.respond_to?(:versioning) && @function.versioning.is_a?(Hash)
            explicit = @function.versioning['description'] || @function.versioning[:description]
            return explicit.to_s if explicit && !explicit.to_s.strip.empty?
          end

          alias_desc = extract_aliases.filter_map(&:version_description).first
          return alias_desc if alias_desc

          snap_enabled = @function.respond_to?(:snap_start_enabled?) && @function.snap_start_enabled?
          if code_hash
            prefix = snap_enabled ? 'SnapStart version published' : 'Version published'
            return "#{prefix} for #{fn_name} (code hash: #{code_hash[0, 12]})"
          end

          return "SnapStart version published for #{fn_name}" if snap_enabled

          nil
        end

        def retain_version?
          if @function.respond_to?(:versioning) && @function.versioning.is_a?(Hash)
            val = if @function.versioning.key?('retain')
                    @function.versioning['retain']
                  elsif @function.versioning.key?(:retain)
                    @function.versioning[:retain]
                  end
            return val ? true : false unless val.nil?
          end

          aliases = extract_aliases
          return aliases.all?(&:retain_version?) unless aliases.empty?

          true
        end

        def build_alias_resource(fn_id, alias_obj, new_version_ref)
          props = {
            'FunctionName' => { 'Ref' => fn_id },
            'FunctionVersion' => alias_obj.resolve_function_version(new_version_ref),
            'Name' => alias_obj.name
          }
          props['Description'] = alias_obj.description if alias_obj.description

          routing_cfg = alias_obj.to_routing_config(new_version_ref: new_version_ref)
          props['RoutingConfig'] = routing_cfg if routing_cfg

          if alias_obj.provisioned_concurrency?
            props['ProvisionedConcurrencyConfig'] = {
              'ProvisionedConcurrentExecutions' => alias_obj.provisioned_concurrency
            }
          end

          {
            'Type' => 'AWS::Lambda::Alias',
            'Properties' => props
          }
        end

        def freeze_hash(hash)
          return {}.freeze if hash.nil?

          hash.transform_values { |v| v.is_a?(Hash) ? freeze_hash(v) : v }.freeze
        end

        def deep_sort_keys(obj)
          case obj
          when Hash
            obj.keys.sort_by(&:to_s).to_h do |k|
              [k.to_s, deep_sort_keys(obj[k])]
            end
          when Array
            obj.map { |item| deep_sort_keys(item) }
          else
            obj
          end
        end
      end
    end
  end
end
