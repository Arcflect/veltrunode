# frozen_string_literal: true

module Veltrunode
  module Model
    # Lambda エイリアスおよびトラフィック重み付け (RoutingConfig) 設定モデル
    class FunctionAlias
      DEFAULT_ALIAS_NAME = 'live'

      attr_reader :name,
                  :description,
                  :function_version,
                  :base_version,
                  :canary_weight,
                  :additional_version_weights,
                  :provisioned_concurrency,
                  :version_description,
                  :retain_version,
                  :code_hash

      def self.from(val)
        return nil if val.nil? || val == false
        return val if val.is_a?(self)

        case val
        when String, Symbol
          new(name: val)
        when Hash
          kwargs = val.each_with_object({}) { |(k, v), memo| memo[k.to_sym] = v }
          kwargs[:name] ||= DEFAULT_ALIAS_NAME
          new(**kwargs)
        else
          raise ValidationError, "Invalid function alias configuration: #{val.class}"
        end
      end

      def initialize(
        name: DEFAULT_ALIAS_NAME,
        description: nil,
        function_version: nil,
        version: nil,
        base_version: nil,
        previous_version: nil,
        canary_weight: nil,
        new_version_weight: nil,
        canary_percent: nil,
        additional_version_weights: nil,
        routing_config: nil,
        weights: nil,
        provisioned_concurrency: nil,
        version_description: nil,
        retain_version: true,
        code_hash: nil
      )
        @name = normalize_name(name)
        @description = normalize_optional_string(description)
        @function_version = normalize_optional_version(function_version || version)
        @base_version = normalize_optional_version(base_version || previous_version)
        @canary_weight = normalize_canary_weight(
          canary_weight.nil? ? new_version_weight : canary_weight,
          canary_percent
        )
        raw_weights = additional_version_weights || routing_config || weights
        @additional_version_weights = normalize_additional_weights(raw_weights)
        @provisioned_concurrency = normalize_provisioned_concurrency(provisioned_concurrency)
        @version_description = normalize_optional_string(version_description)
        @retain_version = retain_version ? true : false
        @code_hash = normalize_optional_string(code_hash)

        validate_routing_weights!
        freeze
      end

      def retain_version?
        @retain_version
      end

      def canary_routing?
        !@canary_weight.nil?
      end

      def routing_config?
        canary_routing? || !@additional_version_weights.empty?
      end

      def provisioned_concurrency?
        !@provisioned_concurrency.nil?
      end

      # CloudFormation の AWS::Lambda::Alias Properties.FunctionVersion を解決
      def resolve_function_version(new_version_ref)
        return @base_version if canary_routing? && @base_version
        return @function_version if @function_version

        new_version_ref
      end

      # CloudFormation の AWS::Lambda::Alias Properties.RoutingConfig を生成
      def to_routing_config(new_version_ref:)
        return nil unless routing_config?

        entries = []

        if canary_routing?
          if @base_version || @additional_version_weights.empty?
            # 既存バージョン (@base_version) を主とし、新バージョンに @canary_weight (例: 0.1 = 10%) を配分
            entries << {
              'FunctionVersion' => new_version_ref,
              'FunctionWeight' => @canary_weight
            }
          else
            entries.concat(format_additional_entries(new_version_ref))
          end
        end

        if !canary_routing? || (@base_version && !@additional_version_weights.empty?)
          entries.concat(format_additional_entries(new_version_ref))
        end

        return nil if entries.empty?

        { 'AdditionalVersionWeights' => entries }
      end

      private

      def format_additional_entries(new_version_ref)
        @additional_version_weights.map do |item|
          ver = resolve_weight_version(item['version'], new_version_ref)
          {
            'FunctionVersion' => ver,
            'FunctionWeight' => item['weight']
          }
        end
      end

      def resolve_weight_version(ver, new_version_ref)
        return ver if ver.is_a?(Hash)
        return new_version_ref if %w[new latest_published published].include?(ver.to_s.downcase)

        ver.to_s
      end

      def normalize_name(raw)
        str = raw.to_s.strip
        raise ValidationError, 'Lambda alias name cannot be empty' if str.empty?
        unless str.match?(/\A(?!^[0-9]+$)[a-zA-Z0-9_-]+\z/)
          raise ValidationError,
                "Invalid Lambda alias name '#{str}'. Must contain only alphanumeric characters, hyphens or underscores."
        end

        str.freeze
      end

      def normalize_optional_string(raw)
        return nil if raw.nil?

        str = raw.to_s.strip
        str.empty? ? nil : str.freeze
      end

      def normalize_optional_version(raw)
        return nil if raw.nil?
        return raw.dup.freeze if raw.is_a?(Hash)

        str = raw.to_s.strip
        str.empty? ? nil : str.freeze
      end

      def normalize_canary_weight(raw_weight, raw_percent)
        if !raw_weight.nil?
          validate_weight_number!(raw_weight)
        elsif !raw_percent.nil?
          pct = Float(raw_percent)
          if pct.negative? || pct > 100.0
            raise ValidationError, "canary_percent must be between 0 and 100, got #{raw_percent}"
          end

          (pct / 100.0).round(4)
        end
      rescue ArgumentError, TypeError
        raise ValidationError, "Invalid canary weight/percent value: #{raw_weight || raw_percent}"
      end

      def normalize_additional_weights(raw)
        return [].freeze if raw.nil?

        list = case raw
               when Hash
                 if raw.key?(:additional_version_weights) || raw.key?('additional_version_weights') ||
                    raw.key?(:AdditionalVersionWeights) || raw.key?('AdditionalVersionWeights')
                   inner = raw[:additional_version_weights] || raw['additional_version_weights'] ||
                           raw[:AdditionalVersionWeights] || raw['AdditionalVersionWeights']
                   return normalize_additional_weights(inner)
                 elsif raw.key?(:version) || raw.key?('version') ||
                       raw.key?(:function_version) || raw.key?('function_version') ||
                       raw.key?('FunctionVersion')
                   [raw]
                 else
                   raw.map { |k, v| { version: k, weight: v } }
                 end
               when Array
                 raw
               else
                 raise ValidationError, "Invalid routing_config / additional_version_weights: #{raw.class}"
               end

        list.map do |entry|
          raise ValidationError, "Each routing weight entry must be a Hash, got #{entry.class}" unless entry.is_a?(Hash)

          ver = entry[:version] || entry['version'] ||
                entry[:function_version] || entry['function_version'] ||
                entry[:FunctionVersion] || entry['FunctionVersion']
          w = entry[:weight] || entry['weight'] ||
              entry[:function_weight] || entry['function_weight'] ||
              entry[:FunctionWeight] || entry['FunctionWeight']
          raise ValidationError, 'Routing weight entry requires version' if ver.nil? || ver.to_s.strip.empty?

          {
            'version' => ver.is_a?(Hash) ? ver.dup.freeze : ver.to_s.strip.freeze,
            'weight' => validate_weight_number!(w)
          }.freeze
        end.freeze
      end

      def validate_weight_number!(val)
        raise ValidationError, 'FunctionWeight is required' if val.nil?

        f = Float(val)
        raise ValidationError, "FunctionWeight must be between 0.0 and 1.0, got #{val}" if f.negative? || f > 1.0

        f.round(4)
      rescue ArgumentError, TypeError
        raise ValidationError, "Invalid FunctionWeight '#{val}': must be a number between 0.0 and 1.0"
      end

      def validate_routing_weights!
        total = @additional_version_weights.sum { |e| e['weight'] }
        total += @canary_weight if canary_routing? && (@base_version || @additional_version_weights.empty?)
        return unless total > 1.0 + 1e-9

        raise ValidationError,
              "Total AdditionalVersionWeights (#{total.round(4)}) cannot exceed 1.0 for alias '#{@name}'."
      end

      def normalize_provisioned_concurrency(val)
        return nil if val.nil?

        int_val = Integer(val)
        raise ValidationError, "provisioned_concurrency must be positive, got #{val}" unless int_val.positive?

        int_val
      rescue ArgumentError, TypeError
        raise ValidationError, "Invalid provisioned_concurrency '#{val}'"
      end
    end
  end
end
