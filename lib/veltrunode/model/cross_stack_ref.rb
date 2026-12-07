# frozen_string_literal: true

require_relative '../compiler/logical_id'
require_relative '../validation'

module Veltrunode
  module Model
    # 他スタックの CloudFormation Output/Export を参照するための値オブジェクト (Fn::ImportValue)
    class CrossStackRef
      attr_reader :stack, :output, :export_name

      def initialize(stack:, output:, export_name: nil)
        @stack = normalize_string(stack)
        @output = normalize_string(output)
        @export_name = normalize_string(export_name)

        validate!
        freeze
      end

      def output_key
        Compiler::LogicalId.pascalize(@output)
      end

      def resolve_export_name(application: nil, stack_map: {})
        return @export_name if @export_name

        target_stack = stack_map[@stack] || stack_map[@stack.to_sym]
        if target_stack.respond_to?(:export_name_for)
          return target_stack.export_name_for(@output, application: application)
        end

        if application
          prefix = "#{application.name}-#{application.stage}-#{@stack}"
          "#{prefix}-#{output_key}"
        else
          "#{@stack}-#{output_key}"
        end
      end

      def to_cfn(application: nil, stack_map: {})
        { 'Fn::ImportValue' => resolve_export_name(application: application, stack_map: stack_map) }
      end

      def to_h
        data = {
          'stack' => @stack,
          'output' => @output,
          'output_key' => output_key
        }
        data['export_name'] = @export_name if @export_name
        data
      end

      def ==(other)
        other.is_a?(CrossStackRef) &&
          @stack == other.stack &&
          @output == other.output &&
          @export_name == other.export_name
      end
      alias eql? ==

      def hash
        [@stack, @output, @export_name].hash
      end

      def inspect
        "import_value(:#{@stack}, :#{@output})"
      end

      private

      def normalize_string(val)
        return nil if val.nil?

        s = val.to_s.strip
        s.empty? ? nil : s.freeze
      end

      def validate!
        raise ValidationError, 'CrossStackRef stack name is required' if @stack.nil?
        raise ValidationError, 'CrossStackRef output key is required' if @output.nil?
      end
    end

    # スタックから明示的に Export する CloudFormation Output 定義
    class StackExport
      attr_reader :name, :value, :export_name, :description

      def initialize(name:, value:, export_name: nil, description: nil)
        @name = normalize_string(name)
        @value = freeze_value(value)
        @export_name = normalize_string(export_name)
        @description = normalize_string(description)

        validate!
        freeze
      end

      def output_key
        Compiler::LogicalId.pascalize(@name)
      end

      def resolved_export_name_cfn(stack_name_override: nil)
        return @export_name if @export_name
        return "#{stack_name_override}-#{output_key}" if stack_name_override

        { 'Fn::Sub' => "${AWS::StackName}-#{output_key}" }
      end

      def to_h
        data = {
          'name' => @name,
          'output_key' => output_key,
          'value' => serialize_value(@value)
        }
        data['export_name'] = @export_name if @export_name
        data['description'] = @description if @description
        data
      end

      private

      def normalize_string(val)
        return nil if val.nil?

        s = val.to_s.strip
        s.empty? ? nil : s.freeze
      end

      def freeze_value(val)
        case val
        when Hash
          val.each_with_object({}) { |(k, v), memo| memo[k.to_s.freeze] = freeze_value(v) }.freeze
        when Array
          val.map { |item| freeze_value(item) }.freeze
        when String
          val.dup.freeze
        else
          val.frozen? ? val : val.freeze
        end
      end

      def serialize_value(val)
        if val.respond_to?(:to_h) && !val.is_a?(Hash)
          val.to_h
        elsif val.respond_to?(:name) && !val.is_a?(String)
          { 'ref' => val.name.to_s }
        else
          val
        end
      end

      def validate!
        raise ValidationError, 'StackExport name is required' if @name.nil?
        raise ValidationError, "StackExport '#{@name}' requires a value" if @value.nil?
      end
    end
  end
end
