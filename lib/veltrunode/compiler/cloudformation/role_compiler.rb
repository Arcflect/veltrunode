# frozen_string_literal: true

require 'yaml'
require_relative '../logical_id'
require_relative 'function_compiler'
require_relative '../../model/capability_expander'
require_relative '../../model/async_invoke_config'

module Veltrunode
  module Compiler
    module CloudFormation
      class RoleCompiler
        attr_reader :target, :type, :context

        class << self
          def compile(target, type: :lambda, **)
            new(target, type: type, **).to_h
          end

          def compile_lambda_role(function, **)
            new(function, type: :lambda, **).to_h
          end

          def compile_scheduler_role(schedule, **)
            new(schedule, type: :scheduler, **).to_h
          end

          def compile_backup_role(mount, **)
            new(mount, type: :backup, **).to_h
          end

          def to_yaml(target, type: :lambda, **)
            new(target, type: type, **).to_yaml
          end

          def to_yaml_lambda_role(function, **)
            new(function, type: :lambda, **).to_yaml
          end

          def to_yaml_scheduler_role(schedule, **)
            new(schedule, type: :scheduler, **).to_yaml
          end

          def to_yaml_backup_role(mount, **)
            new(mount, type: :backup, **).to_yaml
          end

          def logical_id_for_function(logical_name)
            LogicalId.for_lambda_role(logical_name)
          end

          def logical_id_for_schedule(schedule_name)
            LogicalId.for_scheduler_role(schedule_name)
          end

          def logical_id_for_backup(mount_name)
            LogicalId.for_backup_role(mount_name)
          end

          def pascalize(str)
            LogicalId.pascalize(str)
          end
        end

        def initialize(target, type: :lambda, context: {}, mount_map: {})
          @target = target
          @type = type.to_sym
          @context = freeze_hash(context)
          @mount_map = freeze_hash(mount_map)
        end

        def logical_id
          case type
          when :scheduler
            sch_name = extract_val(target, :name) || target.to_s
            self.class.logical_id_for_schedule(sch_name)
          when :backup
            mnt_name = extract_val(target, :symbolic_name) || extract_val(target, :name) || target.to_s
            self.class.logical_id_for_backup(mnt_name)
          else
            fn_name = extract_val(target, :logical_name) || target.to_s
            self.class.logical_id_for_function(fn_name)
          end
        end

        def resource_type
          'AWS::IAM::Role'
        end

        def properties
          case type
          when :scheduler
            build_scheduler_role_properties
          when :backup
            build_backup_role_properties
          else
            build_lambda_role_properties
          end
        end

        def resource_definition
          deep_sort_keys({
                           'Type' => resource_type,
                           'Properties' => properties
                         })
        end

        def to_h
          deep_sort_keys({
                           logical_id => resource_definition
                         })
        end

        def to_yaml
          YAML.dump(to_h)
        end

        private

        def build_lambda_role_properties
          fn_name = extract_val(target, :logical_name) || target.to_s
          fn_logical_id = FunctionCompiler.logical_id_for(fn_name)

          assume_role_policy = {
            'Version' => '2012-10-17',
            'Statement' => [
              {
                'Effect' => 'Allow',
                'Principal' => {
                  'Service' => 'lambda.amazonaws.com'
                },
                'Action' => 'sts:AssumeRole'
              }
            ]
          }

          statements = []

          # 基本ポリシー: CloudWatch Logs への書き込み権限
          log_group_arn = context[:log_group_arn] || context['log_group_arn'] ||
                          { 'Fn::GetAtt' => ["#{fn_logical_id}LogGroup", 'Arn'] }

          statements << {
            'Effect' => 'Allow',
            'Action' => ['logs:CreateLogStream', 'logs:PutLogEvents'],
            'Resource' => [log_group_arn]
          }

          # ケーパビリティおよびソースコード推論から展開されたIAMポリシー
          append_capability_and_inferred_statements(statements, fn_name)

          # 環境変数等の動的参照 (secret / parameter) に対する最小限の読み取り権限を自動付与
          if target.respond_to?(:dynamic_references?) && target.dynamic_references?
            statements.concat(build_dynamic_reference_statements(target.dynamic_references))
          end

          # EFSマウント時: elasticfilesystem:ClientMount, ClientWrite 権限および KMS 暗号化キー利用権限を追加
          mounts = extract_val(target, :mounts) || []
          if mounts && !mounts.empty?
            mount_arns = format_mount_arns(mounts)
            unless mount_arns.empty?
              statements << {
                'Effect' => 'Allow',
                'Action' => ['elasticfilesystem:ClientMount', 'elasticfilesystem:ClientWrite'],
                'Resource' => mount_arns
              }
            end

            kms_key_arns = format_mount_kms_key_arns(mounts)
            unless kms_key_arns.empty?
              statements << {
                'Effect' => 'Allow',
                'Action' => [
                  'kms:Decrypt',
                  'kms:DescribeKey',
                  'kms:Encrypt',
                  'kms:GenerateDataKey',
                  'kms:GenerateDataKeyWithoutPlaintext',
                  'kms:ReEncryptFrom',
                  'kms:ReEncryptTo'
                ],
                'Resource' => kms_key_arns
              }
            end
          end

          # 非同期呼び出し (EventInvokeConfig) の送信先 (OnSuccess/OnFailure) 権限を自動付与
          if target.respond_to?(:async_invoke?) && target.async_invoke? && target.async_invoke&.destination_config?
            dest_statements = build_async_destination_statements(target.async_invoke)
            statements.concat(dest_statements)
          end

          # SQS イベントソースマッピング (EventSourceMapping) 権限を自動付与
          if target.respond_to?(:event_sources) && target.event_sources&.any?(&:sqs?)
            sqs_statements = build_sqs_event_source_statements(target.event_sources)
            statements.concat(sqs_statements)
          end

          # DynamoDB Streams イベントソースマッピング (EventSourceMapping) 権限を自動付与
          if target.respond_to?(:event_sources) && target.event_sources&.any?(&:dynamodb_stream?)
            ddb_statements = build_dynamodb_stream_event_source_statements(target.event_sources)
            statements.concat(ddb_statements)
          end

          # Kinesis Data Streams イベントソースマッピング (EventSourceMapping) 権限を自動付与
          if target.respond_to?(:event_sources) && target.event_sources&.any?(&:kinesis_stream?)
            kinesis_statements = build_kinesis_stream_event_source_statements(target.event_sources)
            statements.concat(kinesis_statements)
          end

          # Amazon MSK イベントソースマッピング (EventSourceMapping) 権限を自動付与
          if target.respond_to?(:event_sources) &&
             target.event_sources&.any? { |s| s.respond_to?(:msk?) && s.msk? }
            statements.concat(build_msk_event_source_statements(target.event_sources))
          end

          # Amazon MQ イベントソースマッピング (EventSourceMapping) 権限を自動付与
          if target.respond_to?(:event_sources) &&
             target.event_sources&.any? { |s| s.respond_to?(:mq?) && s.mq? }
            statements.concat(build_mq_event_source_statements(target.event_sources))
          end

          # MSK / MQ ブローカー用の Secrets Manager 認証および VPC ネットワーク権限を自動付与
          if target.respond_to?(:event_sources) &&
             target.event_sources&.any? { |s| s.respond_to?(:broker?) && s.broker? }
            statements.concat(build_broker_vpc_and_secret_statements(target.event_sources))
          end

          policy = {
            'PolicyName' => "#{logical_id}Policy",
            'PolicyDocument' => {
              'Version' => '2012-10-17',
              'Statement' => statements
            }
          }

          managed_policies = []
          ctx_policies = context[:managed_policies] || context['managed_policies']
          managed_policies.concat(Array(ctx_policies)) if ctx_policies

          # X-Ray 書込権限 (AWSXRayDaemonWriteAccess) の自動付与
          if target.respond_to?(:tracing_enabled?) && target.tracing_enabled?
            managed_policies << 'arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess'
          end

          # Lambda Insights (CloudWatchLambdaInsightsExecutionRolePolicy) の自動付与
          if target.respond_to?(:insights_enabled?) && target.insights_enabled?
            managed_policies << 'arn:aws:iam::aws:policy/CloudWatchLambdaInsightsExecutionRolePolicy'
          end
          managed_policies.uniq!

          role_props = {
            'AssumeRolePolicyDocument' => assume_role_policy,
            'Policies' => [policy]
          }
          role_props['ManagedPolicyArns'] = managed_policies.sort unless managed_policies.empty?
          role_props
        end

        def build_scheduler_role_properties
          target_fn = extract_val(target, :target_function)
          target_arn = resolve_target_function_arn(target_fn)

          assume_role_policy = {
            'Version' => '2012-10-17',
            'Statement' => [
              {
                'Effect' => 'Allow',
                'Principal' => {
                  'Service' => 'scheduler.amazonaws.com'
                },
                'Action' => 'sts:AssumeRole'
              }
            ]
          }

          statements = [
            {
              'Effect' => 'Allow',
              'Action' => ['lambda:InvokeFunction'],
              'Resource' => [target_arn]
            }
          ]

          dlq = extract_val(target, :dlq)
          if dlq && !dlq.empty?
            dlq_arn = resolve_dlq_arn(dlq)
            statements << {
              'Effect' => 'Allow',
              'Action' => ['sqs:SendMessage'],
              'Resource' => [dlq_arn]
            }
          end

          policy = {
            'PolicyName' => "#{logical_id}Policy",
            'PolicyDocument' => {
              'Version' => '2012-10-17',
              'Statement' => statements
            }
          }

          {
            'AssumeRolePolicyDocument' => assume_role_policy,
            'Policies' => [policy]
          }
        end

        def build_backup_role_properties
          assume_role_policy = {
            'Version' => '2012-10-17',
            'Statement' => [
              {
                'Effect' => 'Allow',
                'Principal' => {
                  'Service' => 'backup.amazonaws.com'
                },
                'Action' => 'sts:AssumeRole'
              }
            ]
          }

          {
            'AssumeRolePolicyDocument' => assume_role_policy,
            'ManagedPolicyArns' => [
              'arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForBackup',
              'arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForRestores'
            ]
          }
        end

        def resolve_dlq_arn(dlq)
          return context[:dlq_arn] if context[:dlq_arn]
          return context['dlq_arn'] if context['dlq_arn']

          return dlq if dlq.is_a?(Hash)

          dlq_str = dlq.to_s
          if dlq_str.start_with?('arn:')
            dlq_str
          else
            q_id = self.class.pascalize(dlq_str)
            q_id = "#{q_id}Queue" unless q_id.end_with?('Queue')
            { 'Fn::GetAtt' => [q_id, 'Arn'] }
          end
        end

        def build_async_destination_statements(async_invoke)
          destinations = [
            async_invoke.on_success,
            async_invoke.on_failure
          ].compact

          dest_by_action = Hash.new { |h, k| h[k] = [] }

          destinations.each do |dest|
            action = resolve_async_destination_action(dest)
            arn = resolve_async_destination_arn(dest)
            dest_by_action[action] << arn if action && arn
          end

          dest_by_action.map do |action, resources|
            {
              'Effect' => 'Allow',
              'Action' => [action],
              'Resource' => resources.uniq
            }
          end
        end

        def build_sqs_event_source_statements(event_sources)
          sqs_sources = event_sources.select(&:sqs?)
          queue_arns = sqs_sources.map { |src| resolve_sqs_queue_arn(src.queue) }.compact.uniq
          return [] if queue_arns.empty?

          [
            {
              'Effect' => 'Allow',
              'Action' => [
                'sqs:ReceiveMessage',
                'sqs:DeleteMessage',
                'sqs:GetQueueAttributes'
              ],
              'Resource' => queue_arns
            }
          ]
        end

        def resolve_sqs_queue_arn(queue)
          return queue if queue.is_a?(Hash)

          q_str = queue.to_s.strip
          if queue.is_a?(Symbol) || (!q_str.empty? && !q_str.start_with?('arn:') && !q_str.include?(':'))
            q_id = LogicalId.for_queue(q_str)
            { 'Fn::GetAtt' => [q_id, 'Arn'] }
          else
            q_str
          end
        end

        def build_dynamodb_stream_event_source_statements(event_sources)
          ddb_sources = event_sources.select(&:dynamodb_stream?)
          stream_arns = ddb_sources.map { |src| resolve_dynamodb_stream_arn(src.stream) }.compact.uniq
          return [] if stream_arns.empty?

          [
            {
              'Effect' => 'Allow',
              'Action' => [
                'dynamodb:GetRecords',
                'dynamodb:GetShardIterator',
                'dynamodb:DescribeStream',
                'dynamodb:ListStreams'
              ],
              'Resource' => stream_arns
            }
          ]
        end

        def build_kinesis_stream_event_source_statements(event_sources)
          kin_sources = event_sources.select(&:kinesis_stream?)
          stream_arns = kin_sources.map { |src| resolve_dynamodb_stream_arn(src.stream) }.compact.uniq
          return [] if stream_arns.empty?

          [
            {
              'Effect' => 'Allow',
              'Action' => [
                'kinesis:GetRecords',
                'kinesis:GetShardIterator',
                'kinesis:DescribeStream',
                'kinesis:DescribeStreamSummary',
                'kinesis:ListShards',
                'kinesis:ListStreams'
              ],
              'Resource' => stream_arns
            }
          ]
        end

        def build_msk_event_source_statements(event_sources)
          msk_sources = event_sources.select { |s| s.respond_to?(:msk?) && s.msk? }
          cluster_arns = msk_sources.map { |src| resolve_dynamodb_stream_arn(src.cluster) }.compact.uniq
          return [] if cluster_arns.empty?

          [
            {
              'Effect' => 'Allow',
              'Action' => [
                'kafka:DescribeCluster',
                'kafka:DescribeClusterV2',
                'kafka:GetBootstrapBrokers',
                'kafka-cluster:Connect',
                'kafka-cluster:DescribeCluster',
                'kafka-cluster:DescribeTopic',
                'kafka-cluster:ReadData',
                'kafka-cluster:DescribeGroup',
                'kafka-cluster:AlterGroup'
              ],
              'Resource' => cluster_arns
            }
          ]
        end

        def build_mq_event_source_statements(event_sources)
          mq_sources = event_sources.select { |s| s.respond_to?(:mq?) && s.mq? }
          broker_arns = mq_sources.map { |src| resolve_dynamodb_stream_arn(src.broker) }.compact.uniq
          return [] if broker_arns.empty?

          [
            {
              'Effect' => 'Allow',
              'Action' => [
                'mq:DescribeBroker'
              ],
              'Resource' => broker_arns
            }
          ]
        end

        def build_broker_vpc_and_secret_statements(event_sources)
          broker_sources = event_sources.select { |s| s.respond_to?(:broker?) && s.broker? }
          return [] if broker_sources.empty?

          stmts = []
          secret_arns = broker_sources.filter_map do |src|
            resolve_dynamodb_stream_arn(src.secret) if src.respond_to?(:secret) && src.secret
          end.uniq

          unless secret_arns.empty?
            stmts << {
              'Effect' => 'Allow',
              'Action' => [
                'secretsmanager:GetSecretValue'
              ],
              'Resource' => secret_arns
            }
          end

          stmts << {
            'Effect' => 'Allow',
            'Action' => [
              'ec2:CreateNetworkInterface',
              'ec2:DescribeNetworkInterfaces',
              'ec2:DescribeVpcs',
              'ec2:DeleteNetworkInterface',
              'ec2:DescribeSubnets',
              'ec2:DescribeSecurityGroups'
            ],
            'Resource' => ['*']
          }

          stmts
        end

        def resolve_dynamodb_stream_arn(stream)
          if stream.is_a?(Hash)
            ref_key = stream[:ref] || stream['ref'] || stream[:Ref] || stream['Ref']
            return { 'Ref' => LogicalId.pascalize(ref_key) } if ref_key

            return stream
          end

          return { 'Ref' => LogicalId.pascalize(stream.name) } if !stream.is_a?(Symbol) && stream.respond_to?(:name)
          return { 'Ref' => LogicalId.pascalize(stream) } if stream.is_a?(Symbol)

          s_str = stream.to_s.strip
          if s_str.start_with?('arn:')
            s_str
          else
            { 'Ref' => s_str }
          end
        end

        def resolve_async_destination_action(dest)
          type = Model::AsyncInvokeConfig.destination_type(dest)
          case type
          when :sqs then 'sqs:SendMessage'
          when :sns then 'sns:Publish'
          when :event_bridge then 'events:PutEvents'
          when :lambda then 'lambda:InvokeFunction'
          else
            dest_str = dest.to_s
            if dest_str.include?(':sns:')
              'sns:Publish'
            elsif dest_str.include?(':events:')
              'events:PutEvents'
            elsif dest_str.include?(':lambda:')
              'lambda:InvokeFunction'
            else
              'sqs:SendMessage'
            end
          end
        end

        def resolve_async_destination_arn(dest)
          return dest if dest.is_a?(Hash)

          dest_str = dest.to_s.strip
          if dest.is_a?(Symbol) || (!dest_str.empty? && !dest_str.start_with?('arn:') && !dest_str.include?(':'))
            type = Model::AsyncInvokeConfig.destination_type(dest)
            case type
            when :sqs
              q_id = LogicalId.for_queue(dest_str)
              { 'Fn::GetAtt' => [q_id, 'Arn'] }
            when :lambda
              fn_id = LogicalId.for_function(dest_str)
              { 'Fn::GetAtt' => [fn_id, 'Arn'] }
            else
              param_key = LogicalId.pascalize(dest_str)
              param_key = "#{param_key}Arn" unless param_key.end_with?('Arn')
              { 'Ref' => param_key }
            end
          else
            dest_str
          end
        end

        def resolve_target_function_arn(target_fn)
          return context[:target_function_arn] if context[:target_function_arn]
          return context['target_function_arn'] if context['target_function_arn']

          target_str = target_fn.to_s
          if target_str.start_with?('arn:')
            target_str
          elsif present?(target_str)
            fn_logical_id = FunctionCompiler.logical_id_for(target_str)
            { 'Fn::GetAtt' => [fn_logical_id, 'Arn'] }
          else
            '*'
          end
        end

        def resolved_mount_map
          return @mount_map unless @mount_map.empty?

          ctx_mounts = context[:mount_map] || context['mount_map']
          return freeze_hash(ctx_mounts) if ctx_mounts.is_a?(Hash)

          {}
        end

        def format_mount_arns(mounts)
          Array(mounts).map do |mount_entry|
            raw_arn = extract_mount_arn(mount_entry)
            format_arn_or_ref(raw_arn)
          end.compact.uniq
        end

        def extract_mount_arn(mount_entry)
          if mount_entry.respond_to?(:access_point_source)
            mount_entry.access_point_source
          elsif mount_entry.is_a?(Hash)
            extract_hash_mount_arn(mount_entry)
          else
            extract_string_mount_arn(mount_entry)
          end
        end

        def extract_hash_mount_arn(mount_entry)
          raw = mount_entry[:arn] || mount_entry['arn'] || mount_entry['Arn'] ||
                mount_entry[:access_point_source] || mount_entry['access_point_source']
          return raw if raw

          name = mount_entry[:name] || mount_entry['name'] ||
                 mount_entry[:symbolic_name] || mount_entry['symbolic_name'] ||
                 mount_entry[:mount] || mount_entry['mount']
          return name unless name && resolved_mount_map.key?(name.to_s)

          m = resolved_mount_map[name.to_s]
          m.respond_to?(:access_point_source) ? m.access_point_source : m
        end

        def extract_string_mount_arn(mount_entry)
          entry_str = mount_entry.to_s
          mount_name = entry_str.include?(':') ? entry_str.split(':', 2).first : entry_str
          return mount_name unless resolved_mount_map.key?(mount_name)

          m = resolved_mount_map[mount_name]
          m.respond_to?(:access_point_source) ? m.access_point_source : m
        end

        def format_arn_or_ref(val)
          return nil if val.nil?
          return val if val.is_a?(Hash)

          val_str = val.to_s
          if val_str.start_with?('arn:')
            val_str
          elsif val.respond_to?(:name)
            { 'Fn::GetAtt' => ["#{self.class.pascalize(val.name)}AccessPoint", 'Arn'] }
          else
            { 'Fn::GetAtt' => ["#{self.class.pascalize(val_str)}AccessPoint", 'Arn'] }
          end
        end

        def format_mount_kms_key_arns(mounts)
          Array(mounts).map do |mount_entry|
            raw_kms = extract_mount_kms_key(mount_entry)
            format_kms_key_arn_or_ref(raw_kms)
          end.compact.uniq
        end

        def extract_mount_kms_key(mount_entry)
          if mount_entry.respond_to?(:kms_key_id) && mount_entry.kms_key_id
            mount_entry.kms_key_id
          elsif mount_entry.respond_to?(:managed_access_point) && mount_entry.managed_access_point&.kms_key_id
            mount_entry.managed_access_point.kms_key_id
          elsif mount_entry.is_a?(Hash)
            extract_hash_mount_kms_key(mount_entry)
          else
            extract_string_mount_kms_key(mount_entry)
          end
        end

        def extract_hash_mount_kms_key(mount_entry)
          raw = mount_entry[:kms_key_id] || mount_entry['kms_key_id'] ||
                mount_entry[:kms_key] || mount_entry['kms_key'] ||
                mount_entry[:kms_key_arn] || mount_entry['kms_key_arn'] ||
                mount_entry[:KmsKeyId] || mount_entry['KmsKeyId']
          return raw if raw

          ap = mount_entry[:managed_access_point] || mount_entry['managed_access_point']
          if ap
            return ap.kms_key_id if ap.respond_to?(:kms_key_id) && ap.kms_key_id

            if ap.is_a?(Hash)
              ap_kms = ap[:kms_key_id] || ap['kms_key_id'] || ap[:kms_key] || ap['kms_key'] ||
                       ap[:kms_key_arn] || ap['kms_key_arn']
              return ap_kms if ap_kms
            end
          end

          name = mount_entry[:name] || mount_entry['name'] ||
                 mount_entry[:symbolic_name] || mount_entry['symbolic_name'] ||
                 mount_entry[:mount] || mount_entry['mount']
          return nil unless name && resolved_mount_map.key?(name.to_s)

          extract_mount_kms_key(resolved_mount_map[name.to_s])
        end

        def extract_string_mount_kms_key(mount_entry)
          entry_str = mount_entry.to_s
          mount_name = entry_str.include?(':') ? entry_str.split(':', 2).first : entry_str
          return nil unless resolved_mount_map.key?(mount_name)

          extract_mount_kms_key(resolved_mount_map[mount_name])
        end

        def format_kms_key_arn_or_ref(raw_kms)
          return nil if raw_kms.nil?

          if raw_kms.is_a?(Hash)
            ref_sym = raw_kms[:ref] || raw_kms['ref']
            return { 'Ref' => LogicalId.pascalize(ref_sym) } if ref_sym

            ref_lit = raw_kms[:Ref] || raw_kms['Ref']
            return { 'Ref' => ref_lit.to_s } if ref_lit

            return raw_kms
          end

          return { 'Ref' => LogicalId.pascalize(raw_kms.name) } if !raw_kms.is_a?(Symbol) && raw_kms.respond_to?(:name)
          return { 'Ref' => LogicalId.pascalize(raw_kms) } if raw_kms.is_a?(Symbol)

          kms_str = raw_kms.to_s.strip
          return nil if kms_str.empty?
          return kms_str if kms_str.start_with?('arn:')

          if kms_str.start_with?('alias/')
            return { 'Fn::Sub' => "arn:${AWS::Partition}:kms:${AWS::Region}:${AWS::AccountId}:#{kms_str}" }
          end

          { 'Fn::Sub' => "arn:${AWS::Partition}:kms:${AWS::Region}:${AWS::AccountId}:key/#{kms_str}" }
        end

        def build_dynamic_reference_statements(dynamic_refs)
          stmts = []
          secret_arns = []
          ssm_arns = []
          kms_arns = []

          Array(dynamic_refs).each do |ref|
            next unless ref.respond_to?(:dynamic_reference?) && ref.dynamic_reference?

            if ref.secrets_manager?
              secret_arns << ref.iam_resource_arn
            elsif ref.ssm?
              ssm_arns << ref.iam_resource_arn
            end

            if ref.respond_to?(:kms_key_id) && ref.kms_key_id
              kms_arn = format_kms_key_arn_or_ref(ref.kms_key_id)
              kms_arns << kms_arn if kms_arn
            end
          end

          secret_arns = deduplicate_and_sort_resources(secret_arns)
          unless secret_arns.empty?
            stmts << {
              'Effect' => 'Allow',
              'Action' => ['secretsmanager:GetSecretValue'],
              'Resource' => secret_arns
            }
          end

          ssm_arns = deduplicate_and_sort_resources(ssm_arns)
          unless ssm_arns.empty?
            stmts << {
              'Effect' => 'Allow',
              'Action' => ['ssm:GetParameter'],
              'Resource' => ssm_arns
            }
          end

          kms_arns = deduplicate_and_sort_resources(kms_arns)
          unless kms_arns.empty?
            stmts << {
              'Effect' => 'Allow',
              'Action' => ['kms:Decrypt'],
              'Resource' => kms_arns
            }
          end

          stmts
        end

        def deduplicate_and_sort_resources(resources)
          resources.compact.uniq.sort_by(&:to_s)
        end

        def append_capability_and_inferred_statements(statements, fn_name)
          caps = extract_val(target, :iam_capabilities) || []
          inferred_stmts = resolve_inferred_iam_statements(fn_name)
          infer_enabled = target.respond_to?(:infer_permissions?) && target.infer_permissions?
          infer_mode = target.respond_to?(:infer_permissions_mode) ? target.infer_permissions_mode : 'replace'

          if infer_enabled && infer_mode == 'replace'
            statements.concat(inferred_stmts) unless inferred_stmts.empty?
            return
          end

          if caps && !caps.empty?
            expanded = Model::CapabilityExpander.expand_all(caps, context)
            statements.concat(expanded)
          end

          return if inferred_stmts.empty?
          return if infer_enabled && infer_mode == 'warn_only'

          statements.concat(inferred_stmts)
        end

        def resolve_inferred_iam_statements(fn_name)
          direct = context['inferred_statements'] || context[:inferred_statements]
          return Array(direct) if direct.is_a?(Array) && !direct.empty?

          map = context['inferred_iam_statements'] || context[:inferred_iam_statements]
          return [] unless map.is_a?(Hash)

          Array(map[fn_name.to_s] || map[fn_name.to_sym])
        end

        def extract_val(obj, method_name)
          return nil if obj.nil?

          if obj.respond_to?(method_name)
            obj.public_send(method_name)
          elsif obj.is_a?(Hash)
            obj[method_name.to_sym] || obj[method_name.to_s]
          end
        end

        def present?(val)
          return false if val.nil?
          return !val.empty? if val.respond_to?(:empty?)

          !val.to_s.strip.empty?
        end

        def deep_sort_keys(obj)
          case obj
          when Hash
            obj.keys.sort_by(&:to_s).to_h do |k|
              [k.to_s, deep_sort_keys(obj[k])]
            end
          when Array
            obj.map { |v| deep_sort_keys(v) }
          else
            obj
          end
        end

        def freeze_hash(hash)
          return {}.freeze if hash.nil?

          hash.each_with_object({}) do |(k, v), memo|
            memo[k.to_s] = v
          end.freeze
        end
      end
    end
  end
end
