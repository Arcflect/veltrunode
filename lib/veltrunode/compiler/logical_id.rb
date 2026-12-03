# frozen_string_literal: true

module Veltrunode
  module Compiler
    # CloudFormation 論理ID (Logical ID) 生成モジュール
    #
    # シンボリック名（:convert, :runtime_gems 等）から一貫性・決定論性を持つ
    # CloudFormation 論理ID（ConvertFunction, RuntimeGemsLayerVersion 等）を生成します。
    module LogicalId
      module_function

      # シンボリック名を PascalCase 文字列へ変換します
      #
      # @param name [String, Symbol, nil] 変換対象のシンボリック名
      # @return [String] PascalCase に変換された文字列
      def pascalize(name)
        return '' if name.nil?

        name.to_s.split(/[^a-zA-Z0-9]+/).reject(&:empty?).map do |part|
          part[0].upcase + part[1..]
        end.join
      end

      # Lambda 関数の論理IDを生成します（サフィックス: Function）
      #
      # @param name [String, Symbol] 関数シンボリック名 (例: :convert)
      # @return [String] 論理ID (例: "ConvertFunction")
      def for_function(name)
        base = pascalize(name)
        base = 'Function' if base.empty?
        base.end_with?('Function') ? base : "#{base}Function"
      end

      # Lambda Layer の論理IDを生成します（サフィックス: Layer）
      #
      # @param name [String, Symbol] Layer シンボリック名 (例: :runtime_gems)
      # @return [String] 論理ID (例: "RuntimeGemsLayer")
      def for_layer(name)
        base = pascalize(name)
        base = 'Layer' if base.empty?
        base.end_with?('Layer') ? base : "#{base}Layer"
      end

      # Lambda LayerVersion の論理IDを生成します（サフィックス: LayerVersion）
      #
      # @param name [String, Symbol] Layer シンボリック名 (例: :runtime_gems)
      # @return [String] 論理ID (例: "RuntimeGemsLayerVersion")
      def for_layer_version(name)
        base = pascalize(name)
        base = 'LayerVersion' if base.empty?
        base.end_with?('LayerVersion') ? base : "#{base}LayerVersion"
      end

      # EventBridge Schedule の論理IDを生成します（サフィックス: Schedule）
      #
      # @param name [String, Symbol] スケジュールシンボリック名 (例: :nightly)
      # @return [String] 論理ID (例: "NightlySchedule")
      def for_schedule(name)
        base = pascalize(name)
        base = 'Schedule' if base.empty?
        base.end_with?('Schedule') ? base : "#{base}Schedule"
      end

      # SQS キューの論理IDを生成します（サフィックス: Queue）
      #
      # @param name [String, Symbol] キューシンボリック名 (例: :nightly_dlq)
      # @return [String] 論理ID (例: "NightlyDlqQueue")
      def for_queue(name)
        base = pascalize(name)
        base = 'Queue' if base.empty?
        base.end_with?('Queue') ? base : "#{base}Queue"
      end

      # S3 バケットの論理IDを生成します（サフィックス: Bucket）
      #
      # @param name [String, Symbol] バケットシンボリック名 (例: :uploads)
      # @return [String] 論理ID (例: "UploadsBucket")
      def for_bucket(name)
        base = pascalize(name)
        base = 'Bucket' if base.empty?
        base.end_with?('Bucket') ? base : "#{base}Bucket"
      end

      # CloudWatch LogGroup の論理IDを生成します（サフィックス: LogGroup）
      #
      # @param name [String, Symbol] 関数シンボリック名または論理名 (例: :convert)
      # @return [String] 論理ID (例: "ConvertFunctionLogGroup")
      def for_log_group(name)
        str = name.to_s
        return str if str.end_with?('LogGroup')

        "#{for_function(str)}LogGroup"
      end

      # Lambda 実行ロールの論理IDを生成します（サフィックス: FunctionRole または Role）
      #
      # @param name [String, Symbol] 関数シンボリック名 (例: :convert)
      # @return [String] 論理ID (例: "ConvertFunctionRole")
      def for_lambda_role(name)
        fn_id = for_function(name)
        fn_id.end_with?('Role') ? fn_id : "#{fn_id}Role"
      end

      # Scheduler 実行ロールの論理IDを生成します（サフィックス: ScheduleRole または Role）
      #
      # @param name [String, Symbol] スケジュールシンボリック名 (例: :nightly)
      # @return [String] 論理ID (例: "NightlyScheduleRole")
      def for_scheduler_role(name)
        sched_id = for_schedule(name)
        sched_id.end_with?('Role') ? sched_id : "#{sched_id}Role"
      end

      # IAM ロールの論理IDを生成します
      #
      # @param name [String, Symbol] ターゲットシンボリック名
      # @param type [:lambda, :scheduler, :backup] ロール種別
      # @return [String] 論理ID
      def for_role(name, type: :lambda)
        case type.to_sym
        when :scheduler
          for_scheduler_role(name)
        when :backup
          for_backup_role(name)
        else
          for_lambda_role(name)
        end
      end

      # リソース種別に応じた論理IDを汎用的に生成します
      #
      # @param name [String, Symbol] シンボリック名
      # @param type [Symbol, String] リソース種別 (:function, :layer, :layer_version, :schedule, :queue, :log_group, :role 等)
      # @return [String] 論理ID
      def for(name, type: :function)
        case type.to_sym
        when :function
          for_function(name)
        when :layer
          for_layer(name)
        when :layer_version
          for_layer_version(name)
        when :schedule
          for_schedule(name)
        when :queue
          for_queue(name)
        when :queue_alarm
          for_queue_alarm(name)
        when :log_group
          for_log_group(name)
        when :role, :lambda_role
          for_lambda_role(name)
        when :scheduler_role
          for_scheduler_role(name)
        when :access_point
          for_access_point(name)
        when :file_system, :efs_file_system
          for_file_system(name)
        when :mount_target, :efs_mount_target
          for_mount_target(name)
        when :replication_configuration, :efs_replication_configuration, :replication
          for_replication_configuration(name)
        when :backup_vault
          for_backup_vault(name)
        when :backup_plan
          for_backup_plan(name)
        when :backup_selection
          for_backup_selection(name)
        when :backup_role
          for_backup_role(name)
        when :efs_alarm
          for_efs_alarm(name, :burst_credit_balance)
        when :lambda_security_group
          for_lambda_security_group(name)
        when :efs_security_group
          for_efs_security_group(name)
        when :security_group_ingress
          for_security_group_ingress(name)
        when :security_group_egress
          for_security_group_egress(name)
        when :alarm, :cloudwatch_alarm
          suffix = 'Alarm'
          base = pascalize(name)
          base.end_with?(suffix) ? base : "#{base}#{suffix}"
        when :subscription_filter
          suffix = 'SubscriptionFilter'
          base = pascalize(name)
          base.end_with?(suffix) ? base : "#{base}#{suffix}"
        when :dashboard
          for_dashboard(name)
        when :event_invoke_config
          for_event_invoke_config(name)
        when :event_source_mapping
          for_event_source_mapping(name)
        when :sns_subscription
          for_sns_subscription(name)
        when :sns_permission
          for_sns_permission(name)
        when :bucket
          for_bucket(name)
        when :s3_permission
          for_s3_permission(name)
        when :event_rule, :rule
          for_event_rule(name)
        when :events_permission, :event_rule_permission
          for_events_permission(name)
        when :http_api
          for_http_api(name)
        when :http_api_stage
          for_http_api_stage(name)
        when :http_api_integration
          for_http_api_integration(name)
        when :http_api_permission
          for_http_api_permission(name)
        when :rest_api
          for_rest_api(name)
        when :rest_api_deployment
          for_rest_api_deployment(name)
        when :rest_api_stage
          for_rest_api_stage(name)
        when :rest_api_permission
          for_rest_api_permission(name)
        when :function_url
          for_function_url(name)
        when :function_url_permission
          for_function_url_permission(name)
        when :codedeploy_application
          for_codedeploy_application(name)
        when :codedeploy_role
          for_codedeploy_role(name)
        when :deployment_group
          for_deployment_group(name)
        when :function_version
          for_function_version(name)
        when :function_alias
          for_function_alias(name)
        else
          suffix = pascalize(type)
          base = pascalize(name)
          base = suffix if base.empty?
          base.end_with?(suffix) ? base : "#{base}#{suffix}"
        end
      end

      # EFS AccessPoint の論理IDを生成します（サフィックス: AccessPoint）
      #
      # @param name [String, Symbol] アクセスポイント名またはシンボリック名 (例: :shared_data)
      # @return [String] 論理ID (例: "SharedDataAccessPoint")
      def for_access_point(name)
        base = pascalize(name)
        base = 'AccessPoint' if base.empty?
        base.end_with?('AccessPoint') ? base : "#{base}AccessPoint"
      end

      # EFS FileSystem (AWS::EFS::FileSystem) の論理IDを生成します（サフィックス: FileSystem）
      #
      # @param name [String, Symbol, nil] ファイルシステム名またはシンボリック名 (例: :shared_data)
      # @return [String] 論理ID (例: "SharedDataFileSystem")
      def for_file_system(name = nil)
        base = pascalize(name)
        return 'FileSystem' if base.empty? || base == 'Default'
        return base if base.end_with?('FileSystem')

        "#{base}FileSystem"
      end
      alias for_efs_file_system for_file_system

      # EFS MountTarget (AWS::EFS::MountTarget) の論理IDを生成します（サフィックス: MountTarget）
      #
      # @param mount_name [String, Symbol, nil] ファイルシステムまたはマウント名 (例: :shared_storage)
      # @param subnet_identifier [String, Symbol, Object, nil] サブネットIDまたは参照 (例: 'subnet-11112222', :subnet_a)
      # @return [String] 論理ID (例: "SharedStorageSubnet11112222MountTarget")
      def for_mount_target(mount_name, subnet_identifier = nil)
        base = pascalize(mount_name)
        base = 'Efs' if base.empty? || base == 'Default'
        base = base.sub(/(?:FileSystem|MountTarget)\z/, '') unless %w[FileSystem MountTarget].include?(base)

        sub_raw = if subnet_identifier.is_a?(Hash)
                    subnet_identifier['Ref'] || subnet_identifier[:Ref] ||
                      subnet_identifier[:ref] || subnet_identifier['ref']
                  elsif !subnet_identifier.is_a?(Symbol) && subnet_identifier.respond_to?(:name)
                    subnet_identifier.name
                  else
                    subnet_identifier
                  end

        if sub_raw && !sub_raw.to_s.strip.empty?
          sub_part = pascalize(sub_raw)
          "#{base}#{sub_part}MountTarget"
        else
          base.end_with?('MountTarget') ? base : "#{base}MountTarget"
        end
      end
      alias for_efs_mount_target for_mount_target

      # EFS ReplicationConfiguration (AWS::EFS::ReplicationConfiguration) の論理IDを生成します
      #
      # @param name [String, Symbol, nil] ファイルシステムまたはマウント名 (例: :shared_data)
      # @return [String] 論理ID (例: "SharedDataReplicationConfiguration")
      def for_replication_configuration(name = nil)
        base = pascalize(name)
        return 'ReplicationConfiguration' if base.empty? || base == 'Default'
        return base if base.end_with?('ReplicationConfiguration')

        "#{base.sub(/FileSystem\z/, '')}ReplicationConfiguration"
      end
      alias for_efs_replication_configuration for_replication_configuration
      alias for_replication for_replication_configuration

      # AWS Backup Vault (AWS::Backup::BackupVault) の論理IDを生成します（サフィックス: BackupVault）
      #
      # @param name [String, Symbol, nil] ターゲット名 (例: :shared_data)
      # @return [String] 論理ID (例: "SharedDataBackupVault")
      def for_backup_vault(name = nil)
        base = pascalize(name)
        return 'BackupVault' if base.empty? || base == 'Default'
        return base if base.end_with?('BackupVault')

        "#{base}BackupVault"
      end

      # AWS Backup Plan (AWS::Backup::BackupPlan) の論理IDを生成します（サフィックス: BackupPlan）
      #
      # @param name [String, Symbol, nil] ターゲット名 (例: :shared_data)
      # @return [String] 論理ID (例: "SharedDataBackupPlan")
      def for_backup_plan(name = nil)
        base = pascalize(name)
        return 'BackupPlan' if base.empty? || base == 'Default'
        return base if base.end_with?('BackupPlan')

        "#{base}BackupPlan"
      end

      # AWS Backup Selection (AWS::Backup::BackupSelection) の論理IDを生成します（サフィックス: BackupSelection）
      #
      # @param name [String, Symbol, nil] ターゲット名 (例: :shared_data)
      # @return [String] 論理ID (例: "SharedDataBackupSelection")
      def for_backup_selection(name = nil)
        base = pascalize(name)
        return 'BackupSelection' if base.empty? || base == 'Default'
        return base if base.end_with?('BackupSelection')

        "#{base}BackupSelection"
      end

      # AWS Backup サービスロール (AWS::IAM::Role) の論理IDを生成します（サフィックス: BackupRole）
      #
      # @param name [String, Symbol, nil] ターゲット名 (例: :shared_data)
      # @return [String] 論理ID (例: "SharedDataBackupRole")
      def for_backup_role(name = nil)
        base = pascalize(name)
        return 'BackupRole' if base.empty? || base == 'Default'
        return base if base.end_with?('BackupRole')

        "#{base}BackupRole"
      end

      # Lambda 側 SecurityGroup の論理IDを生成します
      #
      # @param name [String, Symbol] シンボリック名 (例: :storage, :default)
      # @return [String] 論理ID (例: "StorageLambdaSecurityGroup", "LambdaSecurityGroup")
      def for_lambda_security_group(name)
        base = pascalize(name)
        return 'LambdaSecurityGroup' if base.empty? || base == 'Default'
        return base if base.end_with?('LambdaSecurityGroup')

        "#{base}LambdaSecurityGroup"
      end

      # EFS 側 SecurityGroup の論理IDを生成します
      #
      # @param name [String, Symbol] シンボリック名 (例: :storage, :default)
      # @return [String] 論理ID (例: "StorageEfsSecurityGroup", "EfsSecurityGroup")
      def for_efs_security_group(name)
        base = pascalize(name)
        return 'EfsSecurityGroup' if base.empty? || base == 'Default' || base == 'Efs'
        return base if base.end_with?('EfsSecurityGroup')

        if base.end_with?('SecurityGroup')
          "#{base.sub(/SecurityGroup\z/, '')}EfsSecurityGroup"
        else
          "#{base}EfsSecurityGroup"
        end
      end

      # EFS SecurityGroup Ingress ルールの論理IDを生成します
      #
      # @param name [String, Symbol] シンボリック名 (例: :storage, :default)
      # @return [String] 論理ID (例: "StorageEfsSecurityGroupIngress", "EfsSecurityGroupIngress")
      def for_security_group_ingress(name)
        base = pascalize(name)
        return 'EfsSecurityGroupIngress' if base.empty? || base == 'Default' || base == 'Efs'

        "#{base}EfsSecurityGroupIngress"
      end

      # Lambda SecurityGroup Egress ルールの論理IDを生成します
      #
      # @param name [String, Symbol] シンボリック名 (例: :storage, :default)
      # @return [String] 論理ID (例: "StorageLambdaSecurityGroupEgress", "LambdaSecurityGroupEgress")
      def for_security_group_egress(name)
        base = pascalize(name)
        return 'LambdaSecurityGroupEgress' if base.empty? || base == 'Default' || base == 'Efs'

        "#{base}LambdaSecurityGroupEgress"
      end

      # Lambda 関数の CloudWatch メトリクスアラームの論理IDを生成します
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :convert)
      # @param metric [String, Symbol] メトリクス種別 (例: :errors, :duration, :throttles)
      # @return [String] 論理ID (例: "ConvertFunctionErrorsAlarm")
      def for_function_alarm(function_name, metric)
        fn_id = for_function(function_name)
        metric_str = pascalize(metric)
        "#{fn_id}#{metric_str}Alarm"
      end

      # SQS キューの CloudWatch メトリクスアラームの論理IDを生成します（サフィックス: QueueAlarm または Alarm）
      #
      # @param queue_name [String, Symbol] キューシンボリック名または論理名 (例: :nightly_dlq)
      # @return [String] 論理ID (例: "NightlyDlqQueueAlarm")
      def for_queue_alarm(queue_name)
        base = pascalize(queue_name)
        return 'QueueAlarm' if base.empty?
        return base if base.end_with?('QueueAlarm')
        return "#{base}Alarm" if base.end_with?('Queue')

        "#{base}QueueAlarm"
      end

      # EFS ファイルシステムの CloudWatch メトリクスアラームの論理IDを生成します
      #
      # @param mount_name [String, Symbol, nil] マウントシンボリック名 (例: :shared_data)
      # @param metric [String, Symbol] メトリクス種別 (例: :burst_credit_balance, :percent_io_limit)
      # @return [String] 論理ID (例: "SharedDataBurstCreditBalanceAlarm", "SharedDataPercentIOLimitAlarm")
      def for_efs_alarm(mount_name, metric = :burst_credit_balance)
        base = pascalize(mount_name)
        base = 'Efs' if base.empty? || base == 'Default'
        metric_str = case metric.to_s.downcase
                     when 'burst_credit_balance', 'burstcreditbalance'
                       'BurstCreditBalance'
                     when 'percent_io_limit', 'percentiolimit', 'io_limit'
                       'PercentIOLimit'
                     else
                       pascalize(metric)
                     end
        suffix = metric_str.end_with?('Alarm') ? metric_str : "#{metric_str}Alarm"
        "#{base}#{suffix}"
      end

      # CloudWatch Logs サブスクリプションフィルターの論理IDを生成します
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :worker)
      # @param filter_name [String, Symbol, nil] フィルター名 (例: :errors, :default)
      # @return [String] 論理ID (例: "WorkerFunctionSubscriptionFilter", "WorkerFunctionErrorsSubscriptionFilter")
      def for_subscription_filter(function_name, filter_name = nil)
        fn_id = for_function(function_name)
        suffix = if filter_name.nil? || filter_name.to_sym == :default
                   'SubscriptionFilter'
                 else
                   "#{pascalize(filter_name)}SubscriptionFilter"
                 end
        "#{fn_id}#{suffix}"
      end

      # CloudWatch Logs -> Lambda 呼び出し権限 (AWS::Lambda::Permission) の論理IDを生成します
      def for_logs_permission(function_name, filter_name = nil)
        fn_id = for_function(function_name)
        suffix = if filter_name.nil? || filter_name.to_sym == :default
                   'LogsPermission'
                 else
                   "#{pascalize(filter_name)}LogsPermission"
                 end
        "#{fn_id}#{suffix}"
      end

      # CloudWatch Logs -> Kinesis/Firehose 配信ロール (AWS::IAM::Role) の論理IDを生成します
      def for_logs_role(function_name, filter_name = nil)
        fn_id = for_function(function_name)
        suffix = if filter_name.nil? || filter_name.to_sym == :default
                   'LogsRole'
                 else
                   "#{pascalize(filter_name)}LogsRole"
                 end
        "#{fn_id}#{suffix}"
      end

      # CloudWatch Dashboard の論理IDを生成します（サフィックス: Dashboard）
      #
      # @param name [String, Symbol, nil] ダッシュボード名 (例: :default, :metrics)
      # @return [String] 論理ID (例: "Dashboard", "MetricsDashboard")
      def for_dashboard(name = nil)
        base = pascalize(name)
        return 'Dashboard' if base.empty? || base == 'Default'
        return base if base.end_with?('Dashboard')

        "#{base}Dashboard"
      end

      # Lambda 関数の EventInvokeConfig の論理IDを生成します（サフィックス: EventInvokeConfig）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :convert)
      # @return [String] 論理ID (例: "ConvertFunctionEventInvokeConfig")
      def for_event_invoke_config(function_name)
        base = pascalize(function_name)
        return base if base.end_with?('EventInvokeConfig')

        fn_id = for_function(function_name)
        "#{fn_id}EventInvokeConfig"
      end

      # Lambda 関数の EventSourceMapping の論理IDを生成します（サフィックス: EventSourceMapping）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :worker)
      # @param source_identifier [String, Symbol, nil] キュー名または識別子 (例: :orders_queue)
      # @return [String] 論理ID (例: "WorkerFunctionOrdersQueueEventSourceMapping")
      def for_event_source_mapping(function_name, source_identifier = nil)
        fn_id = for_function(function_name)
        if source_identifier && !source_identifier.to_s.strip.empty?
          src_part = pascalize(source_identifier)
          "#{fn_id}#{src_part}EventSourceMapping"
        else
          "#{fn_id}EventSourceMapping"
        end
      end

      # SNS サブスクリプション (AWS::SNS::Subscription) の論理IDを生成します（サフィックス: SnsSubscription）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :notify)
      # @param topic_identifier [String, Symbol, nil] トピック名または識別子 (例: :order_events)
      # @return [String] 論理ID (例: "NotifyFunctionOrderEventsSnsSubscription")
      def for_sns_subscription(function_name, topic_identifier = nil)
        fn_id = for_function(function_name)
        if topic_identifier && !topic_identifier.to_s.strip.empty?
          topic_part = pascalize(topic_identifier)
          "#{fn_id}#{topic_part}SnsSubscription"
        else
          "#{fn_id}SnsSubscription"
        end
      end

      # SNS -> Lambda 呼び出し権限 (AWS::Lambda::Permission) の論理IDを生成します（サフィックス: SnsPermission）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :notify)
      # @param topic_identifier [String, Symbol, nil] トピック名または識別子 (例: :order_events)
      # @return [String] 論理ID (例: "NotifyFunctionOrderEventsSnsPermission")
      def for_sns_permission(function_name, topic_identifier = nil)
        fn_id = for_function(function_name)
        if topic_identifier && !topic_identifier.to_s.strip.empty?
          topic_part = pascalize(topic_identifier)
          "#{fn_id}#{topic_part}SnsPermission"
        else
          "#{fn_id}SnsPermission"
        end
      end

      # S3 -> Lambda 呼び出し権限 (AWS::Lambda::Permission) の論理IDを生成します（サフィックス: S3Permission）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :convert)
      # @param bucket_identifier [String, Symbol, nil] バケット名または識別子 (例: :uploads)
      # @return [String] 論理ID (例: "ConvertFunctionUploadsS3Permission")
      def for_s3_permission(function_name, bucket_identifier = nil)
        fn_id = for_function(function_name)
        if bucket_identifier && !bucket_identifier.to_s.strip.empty?
          bucket_part = pascalize(bucket_identifier)
          "#{fn_id}#{bucket_part}S3Permission"
        else
          "#{fn_id}S3Permission"
        end
      end

      # EventBridge ルール (AWS::Events::Rule) の論理IDを生成します（サフィックス: EventRule）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :order_handler)
      # @param rule_identifier [String, Symbol, nil] ルール名またはイベントバス識別子 (例: :orders_bus)
      # @return [String] 論理ID (例: "OrderHandlerFunctionOrdersBusEventRule")
      def for_event_rule(function_name, rule_identifier = nil)
        fn_id = for_function(function_name)
        if rule_identifier && !rule_identifier.to_s.strip.empty?
          rule_part = pascalize(rule_identifier).sub(/(?:Event)?Rule\z/, '')
          "#{fn_id}#{rule_part}EventRule"
        else
          "#{fn_id}EventRule"
        end
      end

      def for_rule(function_name, rule_identifier = nil)
        for_event_rule(function_name, rule_identifier)
      end

      # EventBridge -> Lambda 呼び出し権限 (AWS::Lambda::Permission) の論理IDを生成します（サフィックス: EventsPermission）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :order_handler)
      # @param rule_identifier [String, Symbol, nil] ルール名またはイベントバス識別子 (例: :orders_bus)
      # @return [String] 論理ID (例: "OrderHandlerFunctionOrdersBusEventsPermission")
      def for_events_permission(function_name, rule_identifier = nil)
        fn_id = for_function(function_name)
        if rule_identifier && !rule_identifier.to_s.strip.empty?
          rule_part = pascalize(rule_identifier).sub(/(?:Event)?Rule\z/, '')
          "#{fn_id}#{rule_part}EventsPermission"
        else
          "#{fn_id}EventsPermission"
        end
      end

      def for_event_rule_permission(function_name, rule_identifier = nil)
        for_events_permission(function_name, rule_identifier)
      end

      # API Gateway HTTP API (AWS::ApiGatewayV2::Api) の論理IDを生成します（サフィックス: HttpApi）
      #
      # @param name [String, Symbol, nil] API 名 (例: :default, :public)
      # @return [String] 論理ID (例: "HttpApi", "PublicHttpApi")
      def for_http_api(name = nil)
        base = pascalize(name)
        return 'HttpApi' if base.empty? || base == 'Default'
        return base if base.end_with?('HttpApi')

        "#{base.sub(/Api\z/, '')}HttpApi"
      end

      # API Gateway HTTP API Stage (AWS::ApiGatewayV2::Stage) の論理IDを生成します（サフィックス: Stage）
      #
      # @param api_name [String, Symbol, nil] API 名 (例: :default, :public)
      # @param stage_name [String, Symbol, nil] ステージ名 (例: '$default', 'v1')
      # @return [String] 論理ID (例: "HttpApiStage", "HttpApiV1Stage")
      def for_http_api_stage(api_name = nil, stage_name = nil)
        api_id = for_http_api(api_name)
        stg_str = stage_name.to_s.strip
        return "#{api_id}Stage" if stg_str.empty? || stg_str == '$default' || stg_str.casecmp('default').zero?

        stg_part = pascalize(stg_str).sub(/Stage\z/, '')
        "#{api_id}#{stg_part}Stage"
      end

      # API Gateway HTTP API Integration (AWS::ApiGatewayV2::Integration) の論理IDを生成します（サフィックス: Integration）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :list_users)
      # @param api_name [String, Symbol, nil] API 名 (例: :default)
      # @return [String] 論理ID (例: "HttpApiListUsersIntegration")
      def for_http_api_integration(function_name, api_name = nil)
        api_id = for_http_api(api_name)
        fn_part = pascalize(function_name).sub(/Function\z/, '')
        "#{api_id}#{fn_part}Integration"
      end

      # API Gateway HTTP API Route (AWS::ApiGatewayV2::Route) の論理IDを生成します（サフィックス: Route）
      #
      # @param method [String, Symbol] HTTP メソッド (例: :get, 'POST')
      # @param path [String] ルートパス (例: '/users', '/users/{id}')
      # @param api_name [String, Symbol, nil] API 名 (例: :default)
      # @return [String] 論理ID (例: "HttpApiGetUsersRoute", "HttpApiGetUsersIdRoute")
      def for_http_api_route(method, path, api_name = nil)
        api_id = for_http_api(api_name)
        method_part = pascalize(method.to_s.downcase)
        clean_path = path.to_s.gsub('$default', 'default')
        path_part = pascalize(clean_path)
        path_part = 'Root' if path_part.empty?
        "#{api_id}#{method_part}#{path_part}Route"
      end

      # API Gateway HTTP API -> Lambda 呼び出し権限 (AWS::Lambda::Permission) の論理IDを生成します（サフィックス: Permission）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :list_users)
      # @param api_name [String, Symbol, nil] API 名 (例: :default)
      # @return [String] 論理ID (例: "ListUsersFunctionHttpApiPermission")
      def for_http_api_permission(function_name, api_name = nil)
        fn_id = for_function(function_name)
        api_id = for_http_api(api_name)
        "#{fn_id}#{api_id}Permission"
      end

      # API Gateway REST API (AWS::ApiGateway::RestApi) の論理IDを生成します（サフィックス: RestApi）
      #
      # @param name [String, Symbol, nil] API 名 (例: :default, :corporate)
      # @return [String] 論理ID (例: "RestApi", "CorporateRestApi")
      def for_rest_api(name = nil)
        base = pascalize(name)
        return 'RestApi' if base.empty? || base == 'Default'
        return base if base.end_with?('RestApi')

        "#{base.sub(/Api\z/, '')}RestApi"
      end

      # API Gateway REST API Method (AWS::ApiGateway::Method) の論理IDを生成します（サフィックス: Method）
      #
      # @param method [String, Symbol] HTTP メソッド (例: :get, 'POST')
      # @param resource_identifier [String, Symbol] リソース識別子またはパス (例: '/users', 'users_resource')
      # @param api_name [String, Symbol, nil] API 名 (例: :default)
      # @return [String] 論理ID (例: "RestApiGetUsersMethod")
      def for_rest_api_method(method, resource_identifier, api_name = nil)
        api_id = for_rest_api(api_name)
        method_part = pascalize(method.to_s.downcase)
        clean_res = resource_identifier.to_s.gsub('$default', 'default')
        res_part = pascalize(clean_res)
        res_part = 'Root' if res_part.empty?
        "#{api_id}#{method_part}#{res_part}Method"
      end

      # API Gateway REST API Deployment (AWS::ApiGateway::Deployment) の論理IDを生成します（サフィックス: Deployment）
      #
      # @param api_name [String, Symbol, nil] API 名 (例: :default, :corporate)
      # @return [String] 論理ID (例: "RestApiDeployment", "CorporateRestApiDeployment")
      def for_rest_api_deployment(api_name = nil)
        api_id = for_rest_api(api_name)
        "#{api_id}Deployment"
      end

      # API Gateway REST API Stage (AWS::ApiGateway::Stage) の論理IDを生成します（サフィックス: Stage）
      #
      # @param api_name [String, Symbol, nil] API 名 (例: :default, :corporate)
      # @param stage_name [String, Symbol, nil] ステージ名 (例: 'prod', 'v1')
      # @return [String] 論理ID (例: "RestApiStage", "CorporateRestApiStage")
      def for_rest_api_stage(api_name = nil, stage_name = nil)
        api_id = for_rest_api(api_name)
        stg_str = stage_name.to_s.strip
        return "#{api_id}Stage" if stg_str.empty? || stg_str.casecmp('prod').zero? || stg_str.casecmp('default').zero?

        stg_part = pascalize(stg_str).sub(/Stage\z/, '')
        "#{api_id}#{stg_part}Stage"
      end

      # API Gateway REST API -> Lambda 呼び出し権限 (AWS::Lambda::Permission) の論理IDを生成します（サフィックス: Permission）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :list_users)
      # @param api_name [String, Symbol, nil] API 名 (例: :default)
      # @return [String] 論理ID (例: "ListUsersFunctionRestApiPermission")
      def for_rest_api_permission(function_name, api_name = nil)
        fn_id = for_function(function_name)
        api_id = for_rest_api(api_name)
        "#{fn_id}#{api_id}Permission"
      end

      # Lambda Function URL (AWS::Lambda::Url) の論理IDを生成します（サフィックス: Url）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :webhook)
      # @return [String] 論理ID (例: "WebhookFunctionUrl")
      def for_function_url(function_name)
        base = pascalize(function_name)
        return base if base.end_with?('FunctionUrl')

        fn_id = for_function(function_name)
        "#{fn_id}Url"
      end

      # Lambda Function URL パブリック呼び出し権限 (AWS::Lambda::Permission) の論理IDを生成します（サフィックス: UrlPermission）
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :webhook)
      # @return [String] 論理ID (例: "WebhookFunctionUrlPermission")
      def for_function_url_permission(function_name)
        base = pascalize(function_name)
        return base if base.end_with?('FunctionUrlPermission')

        fn_id = for_function(function_name)
        "#{fn_id}UrlPermission"
      end

      # CodeDeploy Application (AWS::CodeDeploy::Application) の論理IDを生成します
      #
      # @param name [String, Symbol, nil] アプリケーション識別子 (デフォルト: ServerlessDeploymentApplication)
      # @return [String] 論理ID
      def for_codedeploy_application(name = nil)
        base = pascalize(name)
        return 'ServerlessDeploymentApplication' if base.empty? || base == 'Default'
        return base if base.end_with?('DeploymentApplication')

        "#{base}DeploymentApplication"
      end

      # CodeDeploy サービスロール (AWS::IAM::Role) の論理IDを生成します
      #
      # @param name [String, Symbol, nil] 識別子 (デフォルト: CodeDeployServiceRole)
      # @return [String] 論理ID
      def for_codedeploy_role(name = nil)
        base = pascalize(name)
        return 'CodeDeployServiceRole' if base.empty? || base == 'Default'
        return base if base.end_with?('CodeDeployServiceRole')

        "#{base}CodeDeployServiceRole"
      end

      # CodeDeploy DeploymentGroup (AWS::CodeDeploy::DeploymentGroup) の論理IDを生成します
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :api)
      # @return [String] 論理ID (例: "ApiFunctionDeploymentGroup")
      def for_deployment_group(function_name)
        base = pascalize(function_name)
        return base if base.end_with?('DeploymentGroup')

        "#{for_function(function_name)}DeploymentGroup"
      end

      # Lambda Version (AWS::Lambda::Version) の論理IDを生成します
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :api)
      # @param code_hash [String, nil] コードハッシュ (指定時は先頭10文字をサフィックス付与しデプロイごとに新バージョンを発行)
      # @return [String] 論理ID (例: "ApiFunctionVersion" または "ApiFunctionVersionA1b2c3d4e5")
      def for_function_version(function_name, code_hash: nil)
        base = pascalize(function_name)
        version_base = base.end_with?('FunctionVersion') ? base : "#{for_function(function_name)}Version"
        return version_base if code_hash.nil?

        sanitized = code_hash.to_s.gsub(/[^a-zA-Z0-9]/, '')
        return version_base if sanitized.empty?

        short_hash = sanitized[0, 10]
        "#{version_base}#{short_hash[0].upcase}#{short_hash[1..]}"
      end

      # Lambda Alias (AWS::Lambda::Alias) の論理IDを生成します
      #
      # @param function_name [String, Symbol] 関数シンボリック名 (例: :api)
      # @param alias_name [String, Symbol] エイリアス名 (例: 'live')
      # @return [String] 論理ID (例: "ApiFunctionAliasLive")
      def for_function_alias(function_name, alias_name = 'live')
        fn_id = for_function(function_name)
        alias_part = pascalize(alias_name)
        alias_part = 'Live' if alias_part.empty?
        "#{fn_id}Alias#{alias_part}"
      end
    end
  end
end
