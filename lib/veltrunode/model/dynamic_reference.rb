# frozen_string_literal: true

module Veltrunode
  module Model
    # AWS Secrets Manager / SSM Parameter Store の CloudFormation 動的参照を表す不変値オブジェクト
    #
    # CloudFormation テンプレートには生シークレットではなく安全な動的参照トークン
    # ({{resolve:secretsmanager:...}} / {{resolve:ssm:...}} / {{resolve:ssm-secure:...}}) を展開し、
    # RoleCompiler が対象シークレット/パラメータのみに対する最小権限 IAM ポリシーを自動付与します。
    class DynamicReference
      SERVICES = %i[secretsmanager ssm ssm_secure].freeze

      attr_reader :service,
                  :name,
                  :json_key,
                  :version_stage,
                  :version_id,
                  :version,
                  :kms_key_id

      class << self
        def secret(secret_id, key: nil, json_key: nil, version_stage: nil, version_id: nil,
                   kms_key: nil, kms_key_id: nil)
          new(
            service: :secretsmanager,
            name: secret_id,
            json_key: json_key || key,
            version_stage: version_stage,
            version_id: version_id,
            kms_key_id: kms_key_id || kms_key
          )
        end

        def parameter(param_name, version: nil, secure: false, kms_key: nil, kms_key_id: nil)
          new(
            service: secure ? :ssm_secure : :ssm,
            name: param_name,
            version: version,
            kms_key_id: kms_key_id || kms_key
          )
        end

        def secure_parameter(param_name, version: nil, kms_key: nil, kms_key_id: nil)
          parameter(param_name, version: version, secure: true, kms_key: kms_key, kms_key_id: kms_key_id)
        end
      end

      def initialize(
        service:,
        name:,
        json_key: nil,
        version_stage: nil,
        version_id: nil,
        version: nil,
        kms_key_id: nil
      )
        @service = normalize_service(service)
        @name = normalize_required_name(name, @service)
        @json_key = normalize_optional_string(json_key)
        @version_stage = normalize_optional_string(version_stage)
        @version_id = normalize_optional_string(version_id)
        @version = normalize_version(version)
        @kms_key_id = normalize_optional_string(kms_key_id)

        validate_options!
        freeze
      end

      def dynamic_reference?
        true
      end

      def secrets_manager?
        @service == :secretsmanager
      end

      def ssm?
        @service == :ssm || @service == :ssm_secure
      end

      def ssm_secure?
        @service == :ssm_secure
      end

      # CloudFormation 動的参照トークン ({{resolve:...}}) を生成します
      def to_cfn_string
        if secrets_manager?
          build_secrets_manager_token
        else
          build_ssm_token
        end
      end
      alias to_s to_cfn_string

      # この動的参照に必要な最小限の IAM アクション配列を返します
      def required_iam_actions
        actions = secrets_manager? ? ['secretsmanager:GetSecretValue'] : ['ssm:GetParameter']
        actions << 'kms:Decrypt' if @kms_key_id
        actions
      end

      # 対象シークレット/パラメータのみにスコープされた IAM Resource (ARN 文字列 または Fn::Sub Hash) を返します
      def iam_resource_arn
        return @name if @name.start_with?('arn:')

        if secrets_manager?
          { 'Fn::Sub' => "arn:${AWS::Partition}:secretsmanager:${AWS::Region}:${AWS::AccountId}:secret:#{@name}-??????" }
        else
          param_path = @name.sub(%r{\A/}, '')
          { 'Fn::Sub' => "arn:${AWS::Partition}:ssm:${AWS::Region}:${AWS::AccountId}:parameter/#{param_path}" }
        end
      end

      def to_h
        data = {
          'service' => @service.to_s,
          'name' => @name,
          'resolve' => to_cfn_string
        }
        data['json_key'] = @json_key if @json_key
        data['version_stage'] = @version_stage if @version_stage
        data['version_id'] = @version_id if @version_id
        data['version'] = @version if @version
        data['kms_key_id'] = @kms_key_id if @kms_key_id
        data
      end

      def ==(other)
        other.is_a?(DynamicReference) &&
          @service == other.service &&
          @name == other.name &&
          @json_key == other.json_key &&
          @version_stage == other.version_stage &&
          @version_id == other.version_id &&
          @version == other.version &&
          @kms_key_id == other.kms_key_id
      end
      alias eql? ==

      def hash
        [@service, @name, @json_key, @version_stage, @version_id, @version, @kms_key_id].hash
      end

      private

      def build_secrets_manager_token
        if @json_key.nil? && @version_stage.nil? && @version_id.nil?
          "{{resolve:secretsmanager:#{@name}}}"
        elsif @version_stage.nil? && @version_id.nil?
          "{{resolve:secretsmanager:#{@name}:SecretString:#{@json_key}}}"
        elsif @version_id.nil?
          "{{resolve:secretsmanager:#{@name}:SecretString:#{@json_key}:#{@version_stage}}}"
        else
          "{{resolve:secretsmanager:#{@name}:SecretString:#{@json_key}:#{@version_stage}:#{@version_id}}}"
        end
      end

      def build_ssm_token
        prefix = ssm_secure? ? 'ssm-secure' : 'ssm'
        if @version
          "{{resolve:#{prefix}:#{@name}:#{@version}}}"
        else
          "{{resolve:#{prefix}:#{@name}}}"
        end
      end

      def normalize_service(raw)
        sym = raw.to_s.strip.downcase.tr('-', '_').to_sym
        return sym if SERVICES.include?(sym)

        raise ValidationError, "Unsupported dynamic reference service: #{raw.inspect}"
      end

      def normalize_required_name(raw, service)
        str = raw.to_s.strip
        if str.empty?
          label = service == :secretsmanager ? 'secret()' : 'parameter()'
          raise ValidationError, "#{label} requires a non-empty secret ID or parameter name."
        end

        str.freeze
      end

      def normalize_optional_string(raw)
        return nil if raw.nil?

        str = raw.to_s.strip
        str.empty? ? nil : str.freeze
      end

      def normalize_version(raw)
        return nil if raw.nil?

        valid = (raw.is_a?(Integer) && raw.positive?) || raw.to_s.strip.match?(/\A[1-9]\d*\z/)
        raise ValidationError, "SSM parameter version must be a positive integer (got: #{raw.inspect})." unless valid

        raw.to_i
      end

      def validate_options!
        return unless @name.include?('{{') || @name.include?('}}')

        raise ValidationError, "Dynamic reference name must not contain CloudFormation resolve braces: '#{@name}'."
      end
    end
  end
end
