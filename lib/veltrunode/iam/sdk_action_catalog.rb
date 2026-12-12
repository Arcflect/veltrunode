# frozen_string_literal: true

module Veltrunode
  module IAM
    # AWS SDK (Ruby / Python boto3 / JavaScript v2 & v3) のサービスクライアント・メソッドを
    # 最小権限の IAM Action へ決定論的にマッピングするカタログ
    module SdkActionCatalog
      CATALOG_VERSION = '1.0.0'

      # サービス名・パッケージ名・クラス名の別名 → 正規サービス識別子
      SERVICE_ALIASES = {
        's3' => 's3',
        'aws-sdk-s3' => 's3',
        'client-s3' => 's3',
        '@aws-sdk/client-s3' => 's3',
        'dynamodb' => 'dynamodb',
        'dynamodbdocument' => 'dynamodb',
        'dynamodbdocumentclient' => 'dynamodb',
        'documentclient' => 'dynamodb',
        'aws-sdk-dynamodb' => 'dynamodb',
        'client-dynamodb' => 'dynamodb',
        '@aws-sdk/client-dynamodb' => 'dynamodb',
        'lib-dynamodb' => 'dynamodb',
        '@aws-sdk/lib-dynamodb' => 'dynamodb',
        'sqs' => 'sqs',
        'aws-sdk-sqs' => 'sqs',
        'client-sqs' => 'sqs',
        '@aws-sdk/client-sqs' => 'sqs',
        'sns' => 'sns',
        'aws-sdk-sns' => 'sns',
        'client-sns' => 'sns',
        '@aws-sdk/client-sns' => 'sns',
        'ssm' => 'ssm',
        'aws-sdk-ssm' => 'ssm',
        'client-ssm' => 'ssm',
        '@aws-sdk/client-ssm' => 'ssm',
        'secretsmanager' => 'secretsmanager',
        'secrets_manager' => 'secretsmanager',
        'aws-sdk-secretsmanager' => 'secretsmanager',
        'client-secrets-manager' => 'secretsmanager',
        '@aws-sdk/client-secrets-manager' => 'secretsmanager',
        'lambda' => 'lambda',
        'aws-sdk-lambda' => 'lambda',
        'client-lambda' => 'lambda',
        '@aws-sdk/client-lambda' => 'lambda',
        'events' => 'events',
        'eventbridge' => 'events',
        'cloudwatchevents' => 'events',
        'aws-sdk-eventbridge' => 'events',
        'aws-sdk-cloudwatchevents' => 'events',
        'client-eventbridge' => 'events',
        '@aws-sdk/client-eventbridge' => 'events',
        'ses' => 'ses',
        'sesv2' => 'ses',
        'aws-sdk-ses' => 'ses',
        'aws-sdk-sesv2' => 'ses',
        'client-ses' => 'ses',
        'client-sesv2' => 'ses',
        '@aws-sdk/client-ses' => 'ses',
        '@aws-sdk/client-sesv2' => 'ses',
        'kms' => 'kms',
        'aws-sdk-kms' => 'kms',
        'client-kms' => 'kms',
        '@aws-sdk/client-kms' => 'kms',
        'kinesis' => 'kinesis',
        'aws-sdk-kinesis' => 'kinesis',
        'client-kinesis' => 'kinesis',
        '@aws-sdk/client-kinesis' => 'kinesis',
        'states' => 'states',
        'stepfunctions' => 'states',
        'sfn' => 'states',
        'aws-sdk-states' => 'states',
        'client-sfn' => 'states',
        '@aws-sdk/client-sfn' => 'states',
        'cloudwatch' => 'cloudwatch',
        'aws-sdk-cloudwatch' => 'cloudwatch',
        'client-cloudwatch' => 'cloudwatch',
        '@aws-sdk/client-cloudwatch' => 'cloudwatch',
        'logs' => 'logs',
        'cloudwatchlogs' => 'logs',
        'cloudwatch_logs' => 'logs',
        'aws-sdk-cloudwatchlogs' => 'logs',
        'client-cloudwatch-logs' => 'logs',
        '@aws-sdk/client-cloudwatch-logs' => 'logs',
        'sts' => 'sts',
        'aws-sdk-core' => 'sts',
        'client-sts' => 'sts',
        '@aws-sdk/client-sts' => 'sts',
        'bedrock' => 'bedrock',
        'bedrockruntime' => 'bedrock',
        'bedrock-runtime' => 'bedrock',
        'bedrock_runtime' => 'bedrock',
        'aws-sdk-bedrockruntime' => 'bedrock',
        'client-bedrock-runtime' => 'bedrock',
        '@aws-sdk/client-bedrock-runtime' => 'bedrock'
      }.freeze

      # サービス別: snake_case SDK メソッド名 => 必要な IAM Action 配列
      SERVICE_METHOD_ACTIONS = {
        's3' => {
          'get_object' => ['s3:GetObject'],
          'head_object' => ['s3:GetObject'],
          'download_file' => ['s3:GetObject'],
          'download_fileobj' => ['s3:GetObject'],
          'get_object_attributes' => ['s3:GetObjectAttributes'],
          'get_object_tagging' => ['s3:GetObjectTagging'],
          'get_object_acl' => ['s3:GetObjectAcl'],
          'put_object' => ['s3:PutObject'],
          'upload_file' => ['s3:PutObject'],
          'upload_fileobj' => ['s3:PutObject'],
          'put_object_tagging' => ['s3:PutObjectTagging'],
          'put_object_acl' => ['s3:PutObjectAcl'],
          'copy_object' => ['s3:GetObject', 's3:PutObject'],
          'copy' => ['s3:GetObject', 's3:PutObject'],
          'delete_object' => ['s3:DeleteObject'],
          'delete_objects' => ['s3:DeleteObject'],
          'delete_object_tagging' => ['s3:DeleteObjectTagging'],
          'list_objects' => ['s3:ListBucket'],
          'list_objects_v2' => ['s3:ListBucket'],
          'list_object_versions' => ['s3:ListBucketVersions'],
          'head_bucket' => ['s3:ListBucket'],
          'create_bucket' => ['s3:CreateBucket'],
          'delete_bucket' => ['s3:DeleteBucket'],
          'list_buckets' => ['s3:ListAllMyBuckets'],
          'get_bucket_location' => ['s3:GetBucketLocation'],
          'get_bucket_tagging' => ['s3:GetBucketTagging'],
          'create_multipart_upload' => ['s3:PutObject'],
          'upload_part' => ['s3:PutObject'],
          'complete_multipart_upload' => ['s3:PutObject'],
          'abort_multipart_upload' => ['s3:AbortMultipartUpload'],
          'list_parts' => ['s3:ListMultipartUploadParts'],
          'list_multipart_uploads' => ['s3:ListBucketMultipartUploads'],
          'restore_object' => ['s3:RestoreObject'],
          'select_object_content' => ['s3:GetObject']
        }.freeze,
        'dynamodb' => {
          'get_item' => ['dynamodb:GetItem'],
          'get' => ['dynamodb:GetItem'],
          'put_item' => ['dynamodb:PutItem'],
          'put' => ['dynamodb:PutItem'],
          'update_item' => ['dynamodb:UpdateItem'],
          'update' => ['dynamodb:UpdateItem'],
          'delete_item' => ['dynamodb:DeleteItem'],
          'delete' => ['dynamodb:DeleteItem'],
          'query' => ['dynamodb:Query'],
          'scan' => ['dynamodb:Scan'],
          'batch_get_item' => ['dynamodb:BatchGetItem'],
          'batch_get' => ['dynamodb:BatchGetItem'],
          'batch_write_item' => ['dynamodb:BatchWriteItem'],
          'batch_write' => ['dynamodb:BatchWriteItem'],
          'transact_get_items' => ['dynamodb:GetItem'],
          'transact_get' => ['dynamodb:GetItem'],
          'transact_write_items' => ['dynamodb:PutItem', 'dynamodb:UpdateItem', 'dynamodb:DeleteItem'],
          'transact_write' => ['dynamodb:PutItem', 'dynamodb:UpdateItem', 'dynamodb:DeleteItem'],
          'describe_table' => ['dynamodb:DescribeTable'],
          'list_tables' => ['dynamodb:ListTables'],
          'execute_statement' => ['dynamodb:PartiQLSelect', 'dynamodb:PartiQLInsert',
                                  'dynamodb:PartiQLUpdate', 'dynamodb:PartiQLDelete']
        }.freeze,
        'sqs' => {
          'send_message' => ['sqs:SendMessage'],
          'send_message_batch' => ['sqs:SendMessage'],
          'receive_message' => ['sqs:ReceiveMessage'],
          'delete_message' => ['sqs:DeleteMessage'],
          'delete_message_batch' => ['sqs:DeleteMessage'],
          'change_message_visibility' => ['sqs:ChangeMessageVisibility'],
          'change_message_visibility_batch' => ['sqs:ChangeMessageVisibility'],
          'get_queue_url' => ['sqs:GetQueueUrl'],
          'get_queue_attributes' => ['sqs:GetQueueAttributes'],
          'set_queue_attributes' => ['sqs:SetQueueAttributes'],
          'purge_queue' => ['sqs:PurgeQueue'],
          'list_queues' => ['sqs:ListQueues']
        }.freeze,
        'sns' => {
          'publish' => ['sns:Publish'],
          'publish_batch' => ['sns:Publish'],
          'subscribe' => ['sns:Subscribe'],
          'unsubscribe' => ['sns:Unsubscribe'],
          'confirm_subscription' => ['sns:ConfirmSubscription'],
          'get_topic_attributes' => ['sns:GetTopicAttributes'],
          'list_topics' => ['sns:ListTopics'],
          'list_subscriptions_by_topic' => ['sns:ListSubscriptionsByTopic']
        }.freeze,
        'ssm' => {
          'get_parameter' => ['ssm:GetParameter'],
          'get_parameters' => ['ssm:GetParameters'],
          'get_parameters_by_path' => ['ssm:GetParametersByPath'],
          'put_parameter' => ['ssm:PutParameter'],
          'delete_parameter' => ['ssm:DeleteParameter'],
          'delete_parameters' => ['ssm:DeleteParameters'],
          'describe_parameters' => ['ssm:DescribeParameters'],
          'send_command' => ['ssm:SendCommand']
        }.freeze,
        'secretsmanager' => {
          'get_secret_value' => ['secretsmanager:GetSecretValue'],
          'put_secret_value' => ['secretsmanager:PutSecretValue'],
          'create_secret' => ['secretsmanager:CreateSecret'],
          'update_secret' => ['secretsmanager:UpdateSecret'],
          'delete_secret' => ['secretsmanager:DeleteSecret'],
          'describe_secret' => ['secretsmanager:DescribeSecret'],
          'list_secrets' => ['secretsmanager:ListSecrets'],
          'rotate_secret' => ['secretsmanager:RotateSecret']
        }.freeze,
        'lambda' => {
          'invoke' => ['lambda:InvokeFunction'],
          'invoke_async' => ['lambda:InvokeAsync'],
          'get_function' => ['lambda:GetFunction'],
          'get_function_configuration' => ['lambda:GetFunctionConfiguration'],
          'list_functions' => ['lambda:ListFunctions'],
          'update_function_configuration' => ['lambda:UpdateFunctionConfiguration']
        }.freeze,
        'events' => {
          'put_events' => ['events:PutEvents'],
          'put_rule' => ['events:PutRule'],
          'put_targets' => ['events:PutTargets'],
          'delete_rule' => ['events:DeleteRule'],
          'remove_targets' => ['events:RemoveTargets'],
          'describe_rule' => ['events:DescribeRule']
        }.freeze,
        'ses' => {
          'send_email' => ['ses:SendEmail'],
          'send_raw_email' => ['ses:SendRawEmail'],
          'send_templated_email' => ['ses:SendTemplatedEmail'],
          'send_bulk_templated_email' => ['ses:SendBulkTemplatedEmail'],
          'send_bulk_email' => ['ses:SendBulkEmail']
        }.freeze,
        'kms' => {
          'encrypt' => ['kms:Encrypt'],
          'decrypt' => ['kms:Decrypt'],
          'generate_data_key' => ['kms:GenerateDataKey'],
          'generate_data_key_without_plaintext' => ['kms:GenerateDataKeyWithoutPlaintext'],
          're_encrypt' => ['kms:ReEncryptFrom', 'kms:ReEncryptTo'],
          'describe_key' => ['kms:DescribeKey'],
          'sign' => ['kms:Sign'],
          'verify' => ['kms:Verify']
        }.freeze,
        'kinesis' => {
          'put_record' => ['kinesis:PutRecord'],
          'put_records' => ['kinesis:PutRecords'],
          'get_records' => ['kinesis:GetRecords'],
          'get_shard_iterator' => ['kinesis:GetShardIterator'],
          'describe_stream' => ['kinesis:DescribeStream'],
          'describe_stream_summary' => ['kinesis:DescribeStreamSummary'],
          'list_shards' => ['kinesis:ListShards']
        }.freeze,
        'states' => {
          'start_execution' => ['states:StartExecution'],
          'start_sync_execution' => ['states:StartSyncExecution'],
          'stop_execution' => ['states:StopExecution'],
          'describe_execution' => ['states:DescribeExecution'],
          'send_task_success' => ['states:SendTaskSuccess'],
          'send_task_failure' => ['states:SendTaskFailure'],
          'send_task_heartbeat' => ['states:SendTaskHeartbeat']
        }.freeze,
        'cloudwatch' => {
          'put_metric_data' => ['cloudwatch:PutMetricData'],
          'get_metric_data' => ['cloudwatch:GetMetricData'],
          'get_metric_statistics' => ['cloudwatch:GetMetricStatistics'],
          'list_metrics' => ['cloudwatch:ListMetrics'],
          'describe_alarms' => ['cloudwatch:DescribeAlarms']
        }.freeze,
        'logs' => {
          'create_log_group' => ['logs:CreateLogGroup'],
          'create_log_stream' => ['logs:CreateLogStream'],
          'put_log_events' => ['logs:PutLogEvents'],
          'filter_log_events' => ['logs:FilterLogEvents'],
          'get_log_events' => ['logs:GetLogEvents'],
          'start_query' => ['logs:StartQuery'],
          'get_query_results' => ['logs:GetQueryResults']
        }.freeze,
        'sts' => {
          'assume_role' => ['sts:AssumeRole'],
          'assume_role_with_web_identity' => ['sts:AssumeRoleWithWebIdentity'],
          'get_caller_identity' => ['sts:GetCallerIdentity']
        }.freeze,
        'bedrock' => {
          'invoke_model' => ['bedrock:InvokeModel'],
          'invoke_model_with_response_stream' => ['bedrock:InvokeModelWithResponseStream'],
          'converse' => ['bedrock:InvokeModel'],
          'converse_stream' => ['bedrock:InvokeModelWithResponseStream']
        }.freeze
      }.freeze

      # Ruby Aws::S3::Resource / Python boto3 S3 Resource の高水準オブジェクトメソッド
      S3_RESOURCE_OBJECT_METHODS = {
        'get' => ['s3:GetObject'],
        'download_file' => ['s3:GetObject'],
        'download_fileobj' => ['s3:GetObject'],
        'exists?' => ['s3:GetObject'],
        'head' => ['s3:GetObject'],
        'load' => ['s3:GetObject'],
        'put' => ['s3:PutObject'],
        'upload_file' => ['s3:PutObject'],
        'upload_fileobj' => ['s3:PutObject'],
        'upload_stream' => ['s3:PutObject'],
        'copy_from' => ['s3:GetObject', 's3:PutObject'],
        'copy_to' => ['s3:GetObject', 's3:PutObject'],
        'delete' => ['s3:DeleteObject']
      }.freeze

      S3_RESOURCE_BUCKET_METHODS = {
        'objects' => ['s3:ListBucket'],
        'exists?' => ['s3:ListBucket'],
        'load' => ['s3:ListBucket'],
        'put_object' => ['s3:PutObject'],
        'upload_file' => ['s3:PutObject'],
        'upload_fileobj' => ['s3:PutObject'],
        'download_file' => ['s3:GetObject'],
        'download_fileobj' => ['s3:GetObject'],
        'delete_objects' => ['s3:DeleteObject'],
        'clear!' => ['s3:ListBucket', 's3:DeleteObject']
      }.freeze

      # バケットレベル ARN (arn:aws:s3:::bucket) が必要な S3 アクション
      S3_BUCKET_LEVEL_ACTIONS = %w[
        s3:ListBucket
        s3:ListBucketVersions
        s3:ListBucketMultipartUploads
        s3:CreateBucket
        s3:DeleteBucket
        s3:GetBucketLocation
        s3:GetBucketTagging
      ].freeze

      # リソース ARN に常に '*' が必要なサービスアカウント/リスト系アクション
      GLOBAL_WILDCARD_ACTIONS = %w[
        s3:ListAllMyBuckets
        dynamodb:ListTables
        sqs:ListQueues
        sns:ListTopics
        secretsmanager:ListSecrets
        lambda:ListFunctions
        cloudwatch:PutMetricData
        cloudwatch:ListMetrics
        sts:GetCallerIdentity
      ].freeze

      # AWS SDK v3 のクライアントクラス名 → 正規サービス名
      JS_V3_CLIENT_SERVICES = {
        'S3Client' => 's3',
        'S3' => 's3',
        'DynamoDBClient' => 'dynamodb',
        'DynamoDB' => 'dynamodb',
        'DynamoDBDocumentClient' => 'dynamodb',
        'DynamoDBDocument' => 'dynamodb',
        'SQSClient' => 'sqs',
        'SQS' => 'sqs',
        'SNSClient' => 'sns',
        'SNS' => 'sns',
        'SSMClient' => 'ssm',
        'SSM' => 'ssm',
        'SecretsManagerClient' => 'secretsmanager',
        'SecretsManager' => 'secretsmanager',
        'LambdaClient' => 'lambda',
        'Lambda' => 'lambda',
        'EventBridgeClient' => 'events',
        'EventBridge' => 'events',
        'SESClient' => 'ses',
        'SES' => 'ses',
        'SESv2Client' => 'ses',
        'SESv2' => 'ses',
        'KMSClient' => 'kms',
        'KMS' => 'kms',
        'KinesisClient' => 'kinesis',
        'Kinesis' => 'kinesis',
        'SFNClient' => 'states',
        'SFN' => 'states',
        'CloudWatchClient' => 'cloudwatch',
        'CloudWatch' => 'cloudwatch',
        'CloudWatchLogsClient' => 'logs',
        'CloudWatchLogs' => 'logs',
        'STSClient' => 'sts',
        'STS' => 'sts',
        'BedrockRuntimeClient' => 'bedrock',
        'BedrockRuntime' => 'bedrock'
      }.freeze

      # @aws-sdk/lib-dynamodb の短縮コマンド名
      DYNAMODB_DOC_COMMANDS = {
        'GetCommand' => 'get_item',
        'PutCommand' => 'put_item',
        'UpdateCommand' => 'update_item',
        'DeleteCommand' => 'delete_item',
        'QueryCommand' => 'query',
        'ScanCommand' => 'scan',
        'BatchGetCommand' => 'batch_get_item',
        'BatchWriteCommand' => 'batch_write_item',
        'TransactGetCommand' => 'transact_get_items',
        'TransactWriteCommand' => 'transact_write_items'
      }.freeze

      class << self
        # サービス名・パッケージ名・クラス名を正規化する
        def normalize_service(raw)
          return nil if raw.nil?

          key = raw.to_s.strip.downcase
          return SERVICE_ALIASES[key] if SERVICE_ALIASES.key?(key)

          compact = key.gsub(%r{\A@aws-sdk/}, '').sub(/\Aaws-sdk-/, '').sub(/\Aclient-/, '').delete('-_')
          SERVICE_ALIASES[compact] || SERVICE_ALIASES[key.delete('-_')]
        end

        # camelCase / PascalCase / snake_case を snake_case メソッド名へ正規化
        def normalize_method_name(raw)
          return '' if raw.nil?

          str = raw.to_s.strip
          str.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
             .gsub(/([a-z\d])([A-Z])/, '\1_\2')
             .tr('-', '_')
             .downcase
        end

        # サービス名 + SDK メソッド名から IAM Action 配列を解決する
        def resolve(service, method_name, resource_kind: :client)
          svc = normalize_service(service)
          return [] unless svc

          normalized = normalize_method_name(method_name)
          if svc == 's3' && resource_kind == :s3_object
            return S3_RESOURCE_OBJECT_METHODS[normalized] || []
          elsif svc == 's3' && resource_kind == :s3_bucket
            return S3_RESOURCE_BUCKET_METHODS[normalized] || SERVICE_METHOD_ACTIONS['s3'][normalized] || []
          end

          SERVICE_METHOD_ACTIONS.dig(svc, normalized) || []
        end

        # AWS SDK for JavaScript v3 の Command クラス名から { service:, sdk_method:, actions: } を解決
        def resolve_js_command(command_class, service_hint: nil)
          cmd = command_class.to_s.strip
          return nil unless cmd.end_with?('Command')

          if DYNAMODB_DOC_COMMANDS.key?(cmd)
            sdk_method = DYNAMODB_DOC_COMMANDS[cmd]
            return {
              service: 'dynamodb',
              sdk_method: sdk_method,
              actions: resolve('dynamodb', sdk_method)
            }
          end

          base = cmd.delete_suffix('Command')
          sdk_method = normalize_method_name(base)

          if service_hint
            svc = normalize_service(service_hint)
            if svc
              actions = resolve(svc, sdk_method)
              return { service: svc, sdk_method: sdk_method, actions: actions } unless actions.empty?
            end
          end

          # service_hint がない場合は全サービスから一意に一致するものを検索
          matches = []
          SERVICE_METHOD_ACTIONS.each do |svc, methods|
            matches << [svc, methods[sdk_method]] if methods.key?(sdk_method)
          end
          return nil unless matches.size == 1

          svc, actions = matches.first
          { service: svc, sdk_method: sdk_method, actions: actions }
        end

        # IAM Action がワイルドカードを含むか判定
        def wildcard_action?(action)
          action.to_s.include?('*')
        end

        # 付与されたアクションパターン (例: 's3:*', 's3:Get*', '*') が必要アクションをカバーするか判定
        def action_matches?(granted_pattern, required_action)
          pat = granted_pattern.to_s.strip
          req = required_action.to_s.strip
          return false if pat.empty? || req.empty?
          return true if pat == '*' || pat.casecmp?(req)

          regex_str = Regexp.escape(pat).gsub('\*', '.*').gsub('\?', '.')
          Regexp.new("\\A#{regex_str}\\z", Regexp::IGNORECASE).match?(req)
        end

        # S3 バケット名リテラルからアクションに応じた ARN を構築
        def s3_arn_for_action(action, bucket_name)
          return '*' if GLOBAL_WILDCARD_ACTIONS.include?(action)
          return "arn:aws:s3:::#{bucket_name}" if S3_BUCKET_LEVEL_ACTIONS.include?(action)

          "arn:aws:s3:::#{bucket_name}/*"
        end

        def supported_services
          SERVICE_METHOD_ACTIONS.keys
        end
      end
    end
  end
end
