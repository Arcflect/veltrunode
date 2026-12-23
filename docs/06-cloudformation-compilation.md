# CloudFormation コンパイル (CloudFormation Compilation)

CloudFormationは本ツールのプライマリなデプロイ形式です。コンパイラは、独自の状態で表現された中間表現ではなく、標準のAWSリソースを出力します。

## 出力されるファイル群 (Outputs)

- `build/template.yml`: デプロイ可能なCloudFormationテンプレート。
- `build/manifest.json`: 正規化されたアプリケーションモデル、アーティファクトのハッシュ値、IAMの展開結果、およびコンパイラのバージョン情報。
- `build/artifacts/functions/*.zip`: 関数のデプロイパッケージ。
- `build/artifacts/layers/*.zip`: Layerのデプロイパッケージ。

## 決定性 (Determinism)

論理ID（Logical ID）は、ドキュメント化された安定した変換ルールを使用して、シンボリック名から生成されます。マップのキーはソートされ、コンテンツベースのハッシュ値出力からタイムスタンプは除外されます。また、ZIPファイルのエントリ内のタイムスタンプは可能な限り正規化されます。

## 論理ID (Logical ID) の生成ルール

CloudFormation の論理ID（Logical ID）は、`Veltrunode::Compiler::LogicalId` モジュールにより、シンボリック名から決定論的かつ安定したルールで生成されます。ルールが変更されると CloudFormation リソースの置換（Replacement）が発生するため、変換規則の安定性が保証されています。

### 変換規則

1. **PascalCase 変換**:
   - シンボリック名（Symbol または String）を単語区切り文字（`_`, `-`, `.`, `/`, スペース等）で分割し、各単語の先頭を大文字にして連結します（例: `:runtime_gems` → `RuntimeGems`）。
2. **リソース型ごとのサフィックス付与**:
   - リソースの種類に応じたサフィックスを付与します。
   - シンボリック名が既に該当サフィックスで終わっている場合、二重付与は行われません（例: `convert_function` → `ConvertFunction`）。
3. **決定性と一意性**:
   - 同一のシンボリック名およびリソース型からは常に同一の論理IDが生成されます。
   - 同一シンボリック名であってもリソース型（Function, Layer, Schedule 等）ごとに異なる論理IDが生成され、名前空間の衝突を防止します。

### リソース種別と変換例

| リソース種別 | シンボリック名例 | 生成される論理ID | 説明 |
| :--- | :--- | :--- | :--- |
| **Function** | `:convert` | `ConvertFunction` | Lambda 関数 (`AWS::Lambda::Function`) |
| **Layer** | `:runtime_gems` | `RuntimeGemsLayer` | Lambda Layer 論理名 |
| **LayerVersion** | `:runtime_gems` | `RuntimeGemsLayerVersion` | Lambda Layer バージョン (`AWS::Lambda::LayerVersion`) |
| **Schedule** | `:nightly` | `NightlySchedule` | EventBridge スケジュール (`AWS::Scheduler::Schedule`) |
| **Queue** | `:nightly_dlq` | `NightlyDlqQueue` | SQS キュー (`AWS::SQS::Queue`) |
| **LogGroup** | `:convert` | `ConvertFunctionLogGroup` | CloudWatch ロググループ (`AWS::Logs::LogGroup`) |
| **SubscriptionFilter** | `:convert` | `ConvertFunctionSubscriptionFilter` | CloudWatch Logs サブスクリプションフィルター (`AWS::Logs::SubscriptionFilter`) |
| **SubscriptionFilter (名前付き)** | `:convert` (`:opensearch`) | `ConvertFunctionOpensearchSubscriptionFilter` | 名前付きサブスクリプションフィルター (`AWS::Logs::SubscriptionFilter`) |
| **Lambda Permission** | `:convert` | `ConvertFunctionLogsPermission` | CloudWatch Logs からの Lambda 呼び出し権限 (`AWS::Lambda::Permission`) |
| **IAM Role (Logs Delivery)** | `:convert` | `ConvertFunctionLogsRole` | CloudWatch Logs から Kinesis/Firehose への配信ロール (`AWS::IAM::Role`) |
| **Alarm** | `:convert` (errors) | `ConvertFunctionErrorsAlarm` | CloudWatch アラーム (`AWS::CloudWatch::Alarm`) |
| **DLQ Alarm** | `:nightly_dlq` | `NightlyDlqQueueAlarm` | SQS DLQ メッセージ監視アラーム (`AWS::CloudWatch::Alarm`) |
| **IAM Role (Lambda)** | `:convert` | `ConvertFunctionRole` | Lambda 実行ロール (`AWS::IAM::Role`) |
| **IAM Role (Scheduler)** | `:nightly` | `NightlyScheduleRole` | Scheduler 呼び出しロール (`AWS::IAM::Role`) |
| **EventInvokeConfig** | `:convert` | `ConvertFunctionEventInvokeConfig` | Lambda 非同期呼び出し設定 (`AWS::Lambda::EventInvokeConfig`) |
| **EventSourceMapping** | `:worker` (`:orders`) | `WorkerFunctionOrdersEventSourceMapping` | Lambda イベントソースマッピング (`AWS::Lambda::EventSourceMapping`) |
| **SNS Subscription** | `:notify` (`:order_events`) | `NotifyFunctionOrderEventsSnsSubscription` | SNS サブスクリプション (`AWS::SNS::Subscription`) |
| **SNS Lambda Permission** | `:notify` (`:order_events`) | `NotifyFunctionOrderEventsSnsPermission` | SNS からの Lambda 呼び出し権限 (`AWS::Lambda::Permission`) |
| **S3 Bucket** | `:uploads` | `UploadsBucket` | S3 バケット (`AWS::S3::Bucket`) |
| **S3 Lambda Permission** | `:convert` (`:uploads`) | `ConvertFunctionUploadsS3Permission` | S3 からの Lambda 呼び出し権限 (`AWS::Lambda::Permission`) |
| **Dashboard** | `:default` (`:operations`) | `Dashboard` (`OperationsDashboard`) | CloudWatch メトリクスダッシュボード (`AWS::CloudWatch::Dashboard`) |
| **CodeDeploy Application** | (アプリ共通) | `ServerlessDeploymentApplication` | CodeDeploy Lambda アプリケーション (`AWS::CodeDeploy::Application`) |
| **CodeDeploy DeploymentGroup** | `:api` | `ApiFunctionDeploymentGroup` | CodeDeploy デプロイメントグループ (`AWS::CodeDeploy::DeploymentGroup`) |
| **CodeDeploy Service Role** | (アプリ共通) | `CodeDeployServiceRole` | CodeDeploy サービスロール (`AWS::IAM::Role`) |
| **Lambda Version** | `:api` | `ApiFunctionVersion` / `ApiFunctionVersion<Hash>` | コードハッシュ連動 Lambda バージョン (`AWS::Lambda::Version`) |
| **Lambda Alias** | `:api` (`live`, `current`) | `ApiFunctionAliasLive` / `ApiFunctionAliasCurrent` | トラフィック重み付け (`RoutingConfig`) 対象 Lambda エイリアス (`AWS::Lambda::Alias`) |

## CloudWatch アラームのコンパイルと通知パラメータ (CloudWatch Alarms Compilation)

Lambda 関数で定義された `alarms` 設定は、`Veltrunode::Compiler::CloudFormation::AlarmCompiler` により `AWS::CloudWatch::Alarm` リソースとしてコンパイルされます。

- **論理ID**: `#{FunctionName}#{Metric}Alarm` 形式（例: `ConvertFunctionErrorsAlarm`, `ConvertFunctionDurationAlarm`, `ConvertFunctionThrottlesAlarm`）。
- **ターゲット関数紐付け**: `Dimensions` の `FunctionName` プロパティに `{ 'Ref' => FunctionLogicalId }` が設定され、Lambda 関数への参照依存が自動的に解決されます。
- **SNS 通知先パラメータ化**: アラーム通知先（`AlarmActions`）にシンボルや `ref(...)` でパラメータ名が指定された場合、CloudFormation テンプレートの `Parameters` に該当パラメータ（例: `AlertTopic: { Type: String, ... }`）が自動登録されます。リテラル ARN（`arn:aws:sns:...`）が指定された場合はそのまま展開されます。

## SQS デッドレターキュー (DLQ) メッセージ監視アラームのコンパイル (SQS DLQ Alarm Compilation)

Schedule の `dlq` 設定で `alarm: true` を指定した場合、Veltrunode が管理する SQS キューに対し、`Veltrunode::Compiler::CloudFormation::DlqAlarmCompiler` により `AWS::CloudWatch::Alarm` リソースが自動生成されます。

- **論理ID**: `#{QueueLogicalId}Alarm` 形式（例: `NightlyDlqQueueAlarm`）。
- **アラーム名のプレフィックス規約 (`AlarmName`)**:
  スタック名に基づいたプレフィックス規約 `{ 'Fn::Sub' => "${AWS::StackName}-#{LogicalId}" }`（例: `${AWS::StackName}-NightlyDlqQueueAlarm`）を統一適用し、CloudWatch コンソールや複数環境デプロイ時における一貫性と識別性を保証します。
- **即時発報メトリクス仕様**:
  - **MetricName**: `ApproximateNumberOfMessagesVisible`（可視メッセージ数）
  - **Namespace**: `AWS/SQS`
  - **Dimensions**: `QueueName` に `{ 'Fn::GetAtt' => [QueueLogicalId, 'QueueName'] }`
  - **Threshold**: `0`（`ComparisonOperator`: `GreaterThanThreshold`）
  - **即時検知**: `Period: 60`（1分）、`EvaluationPeriods: 1`、`Statistic: Maximum`、`TreatMissingData: notBreaching` により、DLQ にメッセージが到着した直後（最短1分）に即時発報されます。
- **SNS 通知先パラメータ化**:
  `topic`（例: `topic: ref(:alert_topic)`）が指定された場合、CloudFormation テンプレートの `Parameters` に該当パラメータが自動登録され、`AlarmActions` に通知先が設定されます。

## CloudWatch Logs サブスクリプションフィルターのコンパイルとクロスサービス権限 (Subscription Filter Compilation)

Lambda 関数の `logs` 設定で定義された `subscription_filter` は、`Veltrunode::Compiler::CloudFormation::SubscriptionFilterCompiler` により `AWS::Logs::SubscriptionFilter` リソースおよび必要な実行権限リソースとしてコンパイルされます。

- **論理ID**:
  - デフォルト: `#{FunctionName}SubscriptionFilter`
  - 名前付き: `#{FunctionName}#{FilterName}SubscriptionFilter`
- **対象ロググループ紐付け**: `LogGroupName` に `{ 'Ref' => FunctionLogGroupLogicalId }` が設定されます。
- **クロスサービス実行権限の自動生成**:
  - **Lambda 宛先**:
    CloudWatch Logs が宛先 Lambda 関数を呼び出すための `AWS::Lambda::Permission`（Action: `lambda:InvokeFunction`、Principal: `logs.${AWS::Region}.amazonaws.com`、SourceArn: LogGroup の ARN）が自動生成されます。また、権限生成完了前にフィルターが作られることによるエラーを防ぐため、`SubscriptionFilter` に `DependsOn` が設定されます。
  - **Kinesis / Firehose 宛先**:
    宛先 ARN から自動判定（または `destination_type` 指定）され、明示的な `role_arn` が指定されていない場合は、CloudWatch Logs がストリームにレコードを書き込むための `AWS::IAM::Role`（Service: `logs.${AWS::Region}.amazonaws.com`、アクション: `kinesis:PutRecord*` または `firehose:PutRecord*`）が自動生成されます。
- **宛先・ロール ARN のパラメータ化**:
  宛先や `role_arn` にパラメータ名や Ref が指定された場合、CloudFormation テンプレートの `Parameters` に該当パラメータが自動登録されます。

## X-Ray Active Tracing および ADOT のコンパイル (Tracing Configuration)

Lambda 関数で `tracing: :active` または `tracing: :pass_through`（または `defaults` ブロックでの指定）を設定した場合、`Veltrunode::Compiler::CloudFormation::FunctionCompiler` および `RoleCompiler` により以下のリソース定義が自動構成されます。

- **TracingConfig の生成**:
  `AWS::Lambda::Function` の `Properties.TracingConfig` に `{ 'Mode' => 'Active' }` または `{ 'Mode' => 'PassThrough' }` が設定されます。
- **X-Ray 書込権限の自動付与**:
  Lambda 実行ロール（`AWS::IAM::Role`）の `Properties.ManagedPolicyArns` に、AWS 管理ポリシー `arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess` が自動的に追加されます。
- **AWS Distro for OpenTelemetry (ADOT) レイヤー自動アタッチ**:
  `tracing: :adot` を指定した場合、Active Tracing の有効化に加えて、対象関数のランタイムおよびアーキテクチャ（`x86_64` / `arm64`）に対応した公式 ADOT Lambda レイヤー（`aws-otel-...`）が `Properties.Layers` に自動的にアタッチされます。また、ゼロコード計装に必要な環境変数 `AWS_LAMBDA_EXEC_WRAPPER: '/opt/otel-instrument'` も自動設定されます（カスタム ADOT レイヤー ARN の指定も可能です）。

## Lambda Insights 拡張モニタリングのコンパイル (Lambda Insights Configuration)

Lambda 関数で `insights: true`（または `defaults` ブロックでの指定）を設定した場合、`Veltrunode::Compiler::CloudFormation::FunctionCompiler` および `RoleCompiler` により詳細システムメトリクス（CPU、メモリ、ネットワーク等）を収集するための拡張機能と権限が自動構成されます。

- **Lambda Insights 拡張レイヤーの自動アタッチ**:
  関数のアーキテクチャ（`x86_64` または `arm64`）に応じた公式 Lambda Insights 拡張レイヤーが `Properties.Layers` に自動追加されます。
  - `x86_64`: `{ 'Fn::Sub' => 'arn:aws:lambda:${AWS::Region}:580247275435:layer:LambdaInsightsExtension:53' }`
  - `arm64`: `{ 'Fn::Sub' => 'arn:aws:lambda:${AWS::Region}:580247275435:layer:LambdaInsightsExtension-Arm64:31' }`
  - リージョン自動解決: 中国リージョン（`cn-*`）や AWS GovCloud（`us-gov-*`）環境では、各パーティションおよび対応する専用 AWS アカウント ID（中国: `018784642996`、GovCloud: `519776269227`）が自動解決されます。
- **バージョンおよびカスタムレイヤー指定**:
  - `insights version: 45`: 特定のレイヤーバージョンを指定可能。
  - `insights layer_arn: "arn:..."`: カスタムの Lambda Insights レイヤー ARN を直接指定可能。
- **個別関数のオプトアウト**:
  `defaults` で `insights true` を有効化している場合でも、個別関数で `insights false` を設定することで Lambda Insights をオプトアウトできます。
- **IAM 実行権限の自動付与**:
  Lambda 実行ロール（`AWS::IAM::Role`）の `Properties.ManagedPolicyArns` に、AWS 管理ポリシー `arn:aws:iam::aws:policy/CloudWatchLambdaInsightsExecutionRolePolicy` が自動的に追加されます。

## Lambda 非同期呼び出し設定のコンパイル (EventInvokeConfig Compilation)

Lambda 関数で `async_invoke`（または `defaults` ブロックでの指定）を設定した場合、`Veltrunode::Compiler::CloudFormation::EventInvokeConfigCompiler` および `RoleCompiler` により `AWS::Lambda::EventInvokeConfig` リソースおよび必要な実行権限が自動構成されます。

- **論理ID**: `#{FunctionName}EventInvokeConfig`（例: `ConvertFunctionEventInvokeConfig`）。
- **リソースプロパティ (`Properties`)**:
  - `FunctionName`: `{ 'Ref' => FunctionLogicalId }`
  - `Qualifier`: デフォルトは `'$LATEST'`
  - `MaximumRetryAttempts`: 指定された最大リトライ回数（0〜2）
  - `MaximumEventAgeInSeconds`: 指定されたイベント最大有効期限（60〜21,600秒）
  - `DestinationConfig`: `OnSuccess` および `OnFailure` 送信先設定
- **送信先連携と IAM 実行権限の自動付与**:
  送信先（`on_success` / `on_failure`）が設定された場合、対象サービスに応じた IAM 権限が Lambda 実行ロール（`AWS::IAM::Role`）へ自動的に付与されます。
  - **SQS**: `sqs:SendMessage`
  - **SNS**: `sns:Publish`
  - **EventBridge**: `events:PutEvents`
  - **Lambda**: `lambda:InvokeFunction`
- **送信先パラメータ化**:
  送信先にシンボル名や Ref が指定された場合、CloudFormation テンプレートの `Parameters`（例: `FailedEventsQueueArn: { Type: String, ... }`）に自動登録されます。リテラル ARN（`arn:aws:...`）が指定された場合はそのまま展開されます。

## SQS イベントソースマッピングのコンパイルと IAM 権限の自動付与 (SQS Event Source Mapping Compilation)

Lambda 関数で `event_source sqs: ...`（または `defaults` ブロックでの指定）を設定した場合、`Veltrunode::Compiler::CloudFormation::EventSourceMappingCompiler` および `RoleCompiler` により `AWS::Lambda::EventSourceMapping` リソースおよび必要な実行権限が自動構成されます。

- **論理ID**: `#{FunctionName}#{SourceIdentifier}EventSourceMapping`（例: `WorkerFunctionOrdersEventSourceMapping`、識別子がない場合は `WorkerFunctionEventSourceMapping`）。
- **リソースプロパティ (`Properties`)**:
  - `EventSourceArn`: 対象 SQS キューの ARN。シンボル指定時は `{ 'Fn::GetAtt' => [QueueLogicalId, 'Arn'] }`、ARN 指定時はその文字列。
  - `FunctionName`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`。
  - `BatchSize`: 1 バッチあたりのメッセージ件数（指定時のみ設定、1〜10,000）。
  - `MaximumBatchingWindowInSeconds`: バッチ待機ウィンドウ秒数（指定時のみ設定、0〜300秒）。
  - `FunctionResponseTypes`: `report_batch_item_failures: true` 指定時に `['ReportBatchItemFailures']` を自動構成。
  - `Enabled`: マッピングの有効状態（指定時、またはデフォルト `true`）。
- **SQS 読込・削除権限の自動付与**:
  `event_source` が定義された関数では、Lambda 実行ロール（`AWS::IAM::Role`）のインラインポリシーに以下のステートメントが自動的に追加されます。
  - **Action**:
    - `sqs:ReceiveMessage`
    - `sqs:DeleteMessage`
    - `sqs:GetQueueAttributes`
  - **Resource**: 対象キューの ARN（複数キュー指定時はすべて含まれます）。

## SNS トピックサブスクリプションと呼び出し権限のコンパイル (SNS Subscription & Permission Compilation)

Lambda 関数で `event_source sns: ...`（または `defaults` ブロックでの指定）を設定した場合、`Veltrunode::Compiler::CloudFormation::SnsSubscriptionCompiler` により `AWS::SNS::Subscription` リソースおよび SNS による呼び出し許可 `AWS::Lambda::Permission` リソースが自動構成されます。

- **論理ID**:
  - **Subscription**: `#{FunctionName}#{TopicIdentifier}SnsSubscription`（例: `OrderNotifierFunctionOrderEventsTopicSnsSubscription`、識別子がない場合は `OrderNotifierFunctionSnsSubscription`）。
  - **Lambda Permission**: `#{FunctionName}#{TopicIdentifier}SnsPermission`（例: `OrderNotifierFunctionOrderEventsTopicSnsPermission`、識別子がない場合は `OrderNotifierFunctionSnsPermission`）。
- **`AWS::SNS::Subscription` プロパティ (`Properties`)**:
  - `Protocol`: `'lambda'`
  - `Endpoint`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`
  - `TopicArn`: 対象 SNS トピックの ARN。リテラル ARN（`arn:aws:sns:...`）指定時はその文字列、シンボルや `ref(:topic)` 指定時は `{ 'Ref' => TopicParamKey }`。
  - `FilterPolicy`: `filter_policy` 指定時にフィルタポリシー JSON オブジェクトを展開。
  - `FilterPolicyScope`: `filter_policy_scope` 指定時に `'MessageAttributes'` または `'MessageBody'` を設定。
- **`AWS::Lambda::Permission` の自動付与**:
  SNS トピックが対象 Lambda 関数をプッシュ呼び出しできるよう、以下のプロパティを持つ `AWS::Lambda::Permission` が自動生成されます。
  - `Action`: `'lambda:InvokeFunction'`
  - `FunctionName`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`
  - `Principal`: `'sns.amazonaws.com'`
  - `SourceArn`: 対象 SNS トピックの ARN（`TopicArn` と同一の値または `{ 'Ref' => TopicParamKey }`）。
- **SNS トピック ARN のパラメータ化**:
  トピックにシンボルや `ref(...)` が指定された場合、CloudFormation テンプレートの `Parameters`（例: `OrderEventsTopic: { Type: String, Description: "SNS topic ARN for OrderEventsTopic" }`）に自動登録されます。

## S3 バケットイベント通知と循環依存回避のコンパイル (S3 Bucket Notification & Circular Dependency Avoidance)

Lambda 関数で `event_source s3: { bucket: ..., events: [...], filter: ... }` を設定した場合、`Veltrunode::Compiler::CloudFormation::S3NotificationCompiler` により S3 バケット通知設定および `AWS::Lambda::Permission` がコンパイルされます。

### 循環依存（Circular Dependency）を回避するコンパイル戦略

CloudFormation において `AWS::S3::Bucket` の `NotificationConfiguration.LambdaConfigurations` はターゲット Lambda 関数の ARN（`Fn::GetAtt: [FunctionLogicalId, Arn]`）を参照し、かつバケット作成時の通知先検証を通過するために `AWS::Lambda::Permission` が先に存在していること（`DependsOn: [PermissionLogicalId]`）を要求します。
ここで、もし `AWS::Lambda::Permission` の `SourceArn` に `{ 'Fn::GetAtt' => [BucketLogicalId, 'Arn'] }` や `{ 'Ref' => BucketLogicalId }` を指定してしまうと、`Bucket -> Permission -> Bucket` の循環依存（Circular Dependency）が発生して CloudFormation のデプロイが失敗します。

Veltrunode では以下のコンパイル戦略により循環依存を完全に排除します。

1. **マネージドバケット (`bucket: :uploads` 等のシンボル/識別名指定)**:
   - **`AWS::S3::Bucket` (論理ID: `UploadsBucket`)**:
     - `BucketName`: `{ 'Fn::Sub' => '${AWS::StackName}-uploads' }`（スタック名と正規化バケット名から決定論的に導出）
     - `DependsOn`: `['ConvertFunctionUploadsS3Permission']`（単方向依存のみを定義）
     - `NotificationConfiguration.LambdaConfigurations`: `Event`、`Function` (`Fn::GetAtt`)、および `Filter.S3Key.Rules` (`prefix` / `suffix`) を展開。同一バケットに対する複数関数・複数トリガーは単一の `AWS::S3::Bucket` リソースへマージされます。
   - **`AWS::Lambda::Permission` (論理ID: `ConvertFunctionUploadsS3Permission`)**:
     - `Action`: `'lambda:InvokeFunction'`
     - `FunctionName`: `{ 'Fn::GetAtt' => ['ConvertFunction', 'Arn'] }`
     - `Principal`: `'s3.amazonaws.com'`
     - `SourceAccount`: `{ 'Ref' => 'AWS::AccountId' }`
     - `SourceArn`: `{ 'Fn::Sub' => 'arn:aws:s3:::${AWS::StackName}-uploads' }`（`UploadsBucket` への `Ref` / `Fn::GetAtt` を一切持たず、決定論的バケット名から ARN を直接構成することで依存グラフを非巡回 `Function -> Permission -> Bucket` に保ちます）。
2. **外部/既存バケット (`bucket: ref(:external_bucket)` または `bucket: 'arn:aws:s3:::...'`)**:
   - 既存インフラストラクチャを CloudFormation 管理下にインポートしない原則に従い、`AWS::S3::Bucket` リソースは生成せず、`AWS::Lambda::Permission` のみを生成します。
   - `ref(:external_bucket)` 指定時は CloudFormation `Parameters` に `ExternalBucket` (`Type: String`) を自動登録し、`SourceArn` を `{ 'Fn::Sub' => 'arn:aws:s3:::${ExternalBucket}' }` で解決します。

## DynamoDB Streams イベントソースマッピングと IAM 権限の自動付与 (DynamoDB Streams Event Source Mapping Compilation)

Lambda 関数で `event_source dynamodb_stream: ...`（または `defaults` ブロックでの指定）を設定した場合、`Veltrunode::Compiler::CloudFormation::EventSourceMappingCompiler` および `RoleCompiler` により `AWS::Lambda::EventSourceMapping` リソースおよびストリーム読み取りに必要な IAM 実行権限が自動構成されます。

- **論理ID**: `#{FunctionName}#{StreamIdentifier}EventSourceMapping`（例: テーブル `Orders` のストリーム ARN 指定時は `OrderProjectorFunctionOrdersEventSourceMapping`、`ref(:audit_stream_arn)` 指定時は `OrderProjectorFunctionAuditStreamArnEventSourceMapping`）。
- **`AWS::Lambda::EventSourceMapping` プロパティ (`Properties`)**:
  - `EventSourceArn`: 対象 DynamoDB Streams の ARN。リテラル ARN 指定時はその文字列、`ref(:stream_arn)` やシンボル指定時は `{ 'Ref' => StreamParamKey }`。
  - `FunctionName`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`。
  - `StartingPosition`: `'LATEST'`（`:latest` 指定時またはデフォルト）または `'TRIM_HORIZON'`（`:trim_horizon` 指定時）。
  - `BatchSize`: 1 バッチあたりのレコード件数（指定時のみ設定、1〜10,000）。
  - `MaximumBatchingWindowInSeconds`: バッチ待機ウィンドウ秒数（指定時のみ設定、0〜300秒）。
  - `FunctionResponseTypes`: `report_batch_item_failures: true` 指定時に `['ReportBatchItemFailures']` を設定。
  - `Enabled`: マッピングの有効状態（デフォルト `true`）。
- **ストリーム読み取り IAM 権限の自動付与**:
  `dynamodb_stream` が定義された関数では、Lambda 実行ロール（`AWS::IAM::Role`）のインラインポリシーに以下のステートメントが自動的に追加されます。
  - **Action**:
    - `dynamodb:GetRecords`
    - `dynamodb:GetShardIterator`
    - `dynamodb:DescribeStream`
    - `dynamodb:ListStreams`
  - **Resource**: 対象 DynamoDB Streams の ARN（または `{ 'Ref' => StreamParamKey }`）。
- **ストリーム ARN のパラメータ化**:
  ストリームに `ref(:stream_arn)` やシンボルが指定された場合、CloudFormation テンプレートの `Parameters`（例: `AuditStreamArn: { Type: String, Description: "DynamoDB stream ARN for AuditStreamArn" }`）に自動登録されます。

## Kinesis Data Streams イベントソースマッピングと IAM 権限の自動付与 (Kinesis Data Streams Event Source Mapping Compilation)

Lambda 関数で `event_source kinesis_stream: ...`（または `kinesis_stream: { ... }` / `defaults` ブロックでの指定）を設定した場合、`Veltrunode::Compiler::CloudFormation::EventSourceMappingCompiler` および `RoleCompiler` により `AWS::Lambda::EventSourceMapping` リソースおよび Kinesis ストリーム読み取りに必要な IAM 実行権限が自動構成されます。

- **論理ID**: `#{FunctionName}#{StreamIdentifier}EventSourceMapping`（例: ストリーム `clickstream-events` の ARN 指定時は `StreamProcessorFunctionClickstreamEventsEventSourceMapping`、`ref(:kinesis_stream_arn)` 指定時は `StreamProcessorFunctionKinesisStreamArnEventSourceMapping`）。
- **`AWS::Lambda::EventSourceMapping` プロパティ (`Properties`)**:
  - `EventSourceArn`: 対象 Kinesis Data Streams の ARN。リテラル ARN 指定時はその文字列、`ref(:stream_arn)` やシンボル指定時は `{ 'Ref' => StreamParamKey }`。
  - `FunctionName`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`。
  - `StartingPosition`: `'LATEST'`（`:latest` 指定時またはデフォルト）または `'TRIM_HORIZON'`（`:trim_horizon` 指定時）。
  - `BatchSize`: 1 バッチあたりのレコード件数（指定時のみ設定、1〜10,000）。
  - `ParallelizationFactor`: 各シャードから同時並行で処理するバッチ数（並列化係数、指定時のみ設定、1〜10）。
  - `BisectBatchOnFunctionError`: 関数がエラーを返した際にバッチを 2 分割してリトライする設定（指定時のみ設定、`true` / `false`）。
  - `MaximumBatchingWindowInSeconds`: バッチ待機ウィンドウ秒数（指定時のみ設定、0〜300秒）。
  - `FunctionResponseTypes`: `report_batch_item_failures: true` 指定時に `['ReportBatchItemFailures']` を設定。
  - `Enabled`: マッピングの有効状態（デフォルト `true`）。
- **Kinesis 読み取り IAM 権限の自動付与**:
  `kinesis_stream` が定義された関数では、Lambda 実行ロール（`AWS::IAM::Role`）のインラインポリシーに以下のステートメントが自動的に追加されます。
  - **Action**:
    - `kinesis:GetRecords`
    - `kinesis:GetShardIterator`
    - `kinesis:DescribeStream`
    - `kinesis:DescribeStreamSummary`
    - `kinesis:ListShards`
    - `kinesis:ListStreams`
  - **Resource**: 対象 Kinesis Data Streams の ARN（または `{ 'Ref' => StreamParamKey }`）。
- **ストリーム ARN のパラメータ化**:
  ストリームに `ref(:kinesis_stream_arn)` やシンボルが指定された場合、CloudFormation テンプレートの `Parameters`（例: `KinesisStreamArn: { Type: String, Description: "Kinesis stream ARN for KinesisStreamArn" }`）に自動登録されます。

## Amazon MSK / Amazon MQ イベントソースマッピングと VPC・認証連携のコンパイル (MSK & MQ Event Source Mapping Compilation)

Lambda 関数で `event_source msk: ...`（または `kafka:`）および `event_source mq: ...`（または `amazon_mq:` / `activemq:` / `rabbitmq:`）を設定した場合、`Veltrunode::Compiler::CloudFormation::EventSourceMappingCompiler` および `RoleCompiler` により `AWS::Lambda::EventSourceMapping` リソース、Secrets Manager 認証連携、および VPC 内ブローカー接続に必要な IAM 権限が自動構成されます。

- **論理ID**: `#{FunctionName}#{BrokerOrClusterIdentifier}EventSourceMapping`（例: MSK クラスタ `orders-cluster` 指定時は `MskOrderConsumerFunctionOrdersClusterEventSourceMapping`、MQ ブローカー `orders-mq` 指定時は `MqConsumerFunctionOrdersMqEventSourceMapping`）。
- **`AWS::Lambda::EventSourceMapping` プロパティ (`Properties`)**:
  - `EventSourceArn`: 対象 MSK クラスタ ARN または Amazon MQ ブローカー ARN（`ref(:param)` 指定時は `{ 'Ref' => ParamKey }`）。
  - `FunctionName`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`。
  - `Topics`（MSK 指定時）: 購読対象の Kafka トピック名配列（例: `['orders.created', 'orders.paid']`）。
  - `Queues`（MQ 指定時）: 購読対象の ActiveMQ / RabbitMQ キュー（またはトピック）名配列（例: `['orders.fulfillment']`）。
  - `StartingPosition`: MSK では `'LATEST'`（デフォルト）または `'TRIM_HORIZON'`。MQ でも明示指定時に設定されます。
  - `AmazonManagedKafkaEventSourceConfig`: MSK で `consumer_group_id` 指定時に `{ 'ConsumerGroupId' => consumer_group_id }` を設定。
  - `SourceAccessConfigurations`:
    - **Secrets Manager 認証 (`secret`)**:
      - MSK のデフォルト `Type`: `'SASL_SCRAM_512_AUTH'`（`auth_type` で `'SASL_SCRAM_256_AUTH'`, `'CLIENT_CERTIFICATE_TLS_AUTH'`, `'BASIC_AUTH'` 等に変更可能）
      - MQ のデフォルト `Type`: `'BASIC_AUTH'`
      - `URI`: シークレット ARN または `{ 'Ref' => SecretParamKey }`
    - **RabbitMQ 仮想ホスト (`virtual_host`)**: `{ 'Type' => 'VIRTUAL_HOST', 'URI' => virtual_host }`
    - **VPC サブネット / セキュリティグループ (`subnet_ids` / `security_group_ids`)**: イベントソースに直接指定された場合、`VPC_SUBNET`（`subnet:<id>`）および `VPC_SECURITY_GROUP`（`security_group:<id>`）エントリを展開します。
- **ブローカー・Secrets Manager・VPC IAM 権限の自動付与**:
  - **MSK 権限**: `kafka:DescribeCluster`, `kafka:DescribeClusterV2`, `kafka:GetBootstrapBrokers`, `kafka-cluster:Connect`, `kafka-cluster:DescribeCluster`, `kafka-cluster:DescribeTopic`, `kafka-cluster:ReadData`, `kafka-cluster:DescribeGroup`, `kafka-cluster:AlterGroup`（対象クラスタ ARN にスコープ限定）
  - **MQ 権限**: `mq:DescribeBroker`（対象ブローカー ARN にスコープ限定）
  - **Secrets Manager 権限**: `secretsmanager:GetSecretValue`（指定された認証シークレット ARN にスコープ限定）
  - **VPC ネットワークインターフェース (ENI) 権限**: `ec2:CreateNetworkInterface`, `ec2:DescribeNetworkInterfaces`, `ec2:DescribeVpcs`, `ec2:DeleteNetworkInterface`, `ec2:DescribeSubnets`, `ec2:DescribeSecurityGroups`
- **CloudFormation `Parameters` の自動登録**:
  `cluster`、`broker`、および `secret` に `ref(:param)` やシンボルが指定された場合、それぞれテンプレートの `Parameters` に自動登録されます。

## EventBridge ルールとカスタムイベントバストリガーのコンパイル (EventBridge Rule Compilation)

Lambda 関数で `rule: { bus: ..., pattern: { ... }, state: ... }`（または `event_source rule:`）を設定した場合、`Veltrunode::Compiler::CloudFormation::EventRuleCompiler` により `AWS::Events::Rule` および `AWS::Lambda::Permission` リソースが自動構成されます。

- **論理ID**:
  - ルール: `#{FunctionName}#{RuleIdentifier}EventRule`（識別子省略時は `#{FunctionName}EventRule`）
  - 呼び出し許可: `#{FunctionName}#{RuleIdentifier}EventsPermission`（識別子省略時は `#{FunctionName}EventsPermission`）
- **`AWS::Events::Rule` プロパティ (`Properties`)**:
  - `EventPattern`: 指定されたイベントパターンハッシュ（キー・シンボル値を文字列に正規化）
  - `EventBusName`: `bus` 指定時のみ設定（リテラルバス名/ARN または `ref(:bus_param)` 指定時は `{ 'Ref' => BusParamKey }`）
  - `State`: `'ENABLED'`（`:enabled` 指定時またはデフォルト）または `'DISABLED'`（`state: :disabled` 指定時）
  - `Targets`: `[{ 'Arn' => { 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }, 'Id' => "#{FunctionLogicalId}Target" }]`
- **`AWS::Lambda::Permission` プロパティ (`Properties`)**:
  - `Action`: `'lambda:InvokeFunction'`
  - `FunctionName`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`
  - `Principal`: `'events.amazonaws.com'`
  - `SourceArn`: `{ 'Fn::GetAtt' => [RuleLogicalId, 'Arn'] }`

## API Gateway HTTP API (v2) リソース群のコンパイル (HTTP API v2 Compilation)

Application レベルで `http_api` を設定した場合、`Veltrunode::Compiler::CloudFormation::HttpApiCompiler` により以下の CloudFormation リソース群および `Outputs` が自動生成されます。

- **`AWS::ApiGatewayV2::Api`** (`HttpApi` または `#{Name}HttpApi`):
  - `Name`: `{ 'Fn::Sub' => "${AWS::StackName}-#{ApiLogicalId}" }`
  - `ProtocolType`: `'HTTP'`
  - `CorsConfiguration`: `cors` 指定時に `AllowOrigins`, `AllowMethods`, `AllowHeaders`, `ExposeHeaders`, `MaxAge`, `AllowCredentials` を展開
- **`AWS::ApiGatewayV2::Stage`** (`HttpApiStage` または `#{ApiLogicalId}#{Stage}Stage`):
  - `ApiId`: `{ 'Ref' => ApiLogicalId }`
  - `StageName`: `'$default'`（デフォルト）または指定ステージ名
  - `AutoDeploy`: `true`（デフォルト）
- **`AWS::ApiGatewayV2::Integration`** (`#{ApiLogicalId}#{Function}Integration`、ターゲット関数単位で重複排除):
  - `ApiId`: `{ 'Ref' => ApiLogicalId }`
  - `IntegrationType`: `'AWS_PROXY'`
  - `IntegrationUri`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`
  - `PayloadFormatVersion`: `'2.0'`（デフォルト）
- **`AWS::ApiGatewayV2::Route`** (`#{ApiLogicalId}#{Method}#{Path}Route`):
  - `ApiId`: `{ 'Ref' => ApiLogicalId }`
  - `RouteKey`: `"#{Method} #{Path}"`（例: `"GET /users"`, `"POST /users"`）
  - `Target`: `{ 'Fn::Join' => ['/', ['integrations', { 'Ref' => IntegrationLogicalId }]] }`
- **`AWS::Lambda::Permission`** (`#{FunctionLogicalId}#{ApiLogicalId}Permission`、ターゲット関数単位で重複排除):
  - `Action`: `'lambda:InvokeFunction'`
  - `FunctionName`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`
  - `Principal`: `'apigateway.amazonaws.com'`
  - `SourceArn`: `{ 'Fn::Sub' => "arn:aws:execute-api:${AWS::Region}:${AWS::AccountId}:${#{ApiLogicalId}}/*/*" }`
- **エンドポイント出力 (`Outputs.HttpApiUrl`)**:
  - `{ 'Fn::GetAtt' => [ApiLogicalId, 'ApiEndpoint'] }` を `Outputs` に出力します。

## API Gateway REST API (v1) リソース群のコンパイル (REST API v1 Compilation)

Application レベルで `rest_api` を設定した場合、`Veltrunode::Compiler::CloudFormation::RestApiCompiler` により以下の CloudFormation リソース群が自動生成されます。

- **既存 REST API の保護と `AWS::ApiGateway::RestApi`**:
  - `rest_api_id` が指定されている場合は既存インフラストラクチャ保護ルールに従い、`AWS::ApiGateway::RestApi` は生成せず、指定された `RestApiId`（リテラルまたは `Ref`）を参照します。
  - `rest_api_id` が省略された場合（`openapi` 指定時など）は、`AWS::ApiGateway::RestApi`（`RestApi` または `#{Name}RestApi`）を生成し、`Body` または `BodyS3Location` を設定します。
- **`AWS::ApiGateway::Method`** (`#{ApiLogicalId}#{Method}#{Resource}Method`):
  - `RestApiId`: 既存の `RestApiId` または `{ 'Ref' => ApiLogicalId }`
  - `ResourceId`: 指定された `resource_id` / `root_resource_id`、または `{ 'Fn::GetAtt' => [ApiLogicalId, 'RootResourceId'] }`
  - `HttpMethod`: `'GET'`, `'POST'`, `'ANY'` 等
  - `AuthorizationType`: `'NONE'`（デフォルト）または `'CUSTOM'`, `'COGNITO_USER_POOLS'`, `'AWS_IAM'`（`AuthorizerId` 併用可）
  - `ApiKeyRequired`: `false`（デフォルト）または `true`
  - `Integration`: `Type: 'AWS_PROXY'`, `IntegrationHttpMethod: 'POST'`, `Uri: arn:aws:apigateway:${AWS::Region}:lambda:path/2015-03-31/functions/${FunctionArn}/invocations`
- **`AWS::Lambda::Permission`** (`#{FunctionLogicalId}#{ApiLogicalId}Permission`、ターゲット関数単位で重複排除):
  - `Action`: `'lambda:InvokeFunction'`
  - `FunctionName`: `{ 'Fn::GetAtt' => [FunctionLogicalId, 'Arn'] }`
  - `Principal`: `'apigateway.amazonaws.com'`
  - `SourceArn`: `arn:aws:execute-api:${AWS::Region}:${AWS::AccountId}:${RestApiId}/*/*/*`
- **`AWS::ApiGateway::Deployment` および `AWS::ApiGateway::Stage`**:
  - `Deployment` (`#{ApiLogicalId}Deployment`): 定義されたすべての `AWS::ApiGateway::Method` 論理IDを `DependsOn` に保持し、`RestApiId` と `StageName` を設定します。
  - `Stage` (`#{ApiLogicalId}Stage` または `#{ApiLogicalId}#{Stage}Stage`): `DeploymentId: { 'Ref' => DeploymentLogicalId }`、`RestApiId`、`StageName`（および任意の `TracingEnabled` / `Variables`）を設定します。

## 複数 EFS ファイルシステムマウントのコンパイルとセキュリティグループ集約 (Multiple EFS Mounts Compilation)

単一の Lambda 関数に対して複数の `efs_mount`（または `mount`）宣言や `efs_mounts` 配列を設定した場合、`FunctionCompiler`、`RoleCompiler`、`SecurityGroupCompiler`、および `TemplateCompiler` により以下の通り CloudFormation リソースへコンパイルされます。

- **`FileSystemConfigs` 配列の出力**:
  `AWS::Lambda::Function` の `Properties.FileSystemConfigs` に、マウントされたすべての EFS アクセスポイント設定（`Arn` および `LocalMountPath`）が配列として出力されます。コンパイル時にもローカルマウントパス（`/mnt/data`, `/mnt/shared` 等）の重複が検証され、重複が存在する場合は `ValidationError` を送出します。
- **`DependsOn` と IAM 権限の集約**:
  - マネージドアクセスポイント（`AWS::EFS::AccessPoint`）が複数マウントされている場合、すべてのアクセスポイントの論理ID（例: `CommonLibsAccessPoint`, `WorkDataAccessPoint`）が関数の `DependsOn` に追加されます。
  - Lambda 実行ロール（`AWS::IAM::Role`）の EFS ポリシー（`elasticfilesystem:ClientMount`, `elasticfilesystem:ClientWrite`）の `Resource` 配列に、マウントされたすべてのアクセスポイント ARN（または `Fn::GetAtt`）が集約されます。
- **セキュリティグループおよびルールの集約**:
  - 各 `efs_mount` に `security_group_helper` が設定されている場合、それぞれの Lambda 用・EFS 用セキュリティグループおよび NFS（TCP 2049）の Ingress / Egress ルールが生成され、対象 Lambda 関数の `Properties.VpcConfig.SecurityGroupIds` にはマウント対象のすべての Lambda セキュリティグループ参照（例: `Ref: CommonLibsLambdaSecurityGroup`, `Ref: WorkDataLambdaSecurityGroup`）が重複なく集約されます。

## フルマネージド EFS ファイルシステムとマウントターゲットのコンパイル (`managed_file_system` Compilation)

Application レベルまたは `efs_mount` 内で `managed_file_system` を定義した場合、`FileSystemCompiler`、`MountTargetCompiler`、`AccessPointCompiler`、`SecurityGroupCompiler`、`FunctionCompiler`、および `TemplateCompiler` により以下の CloudFormation リソース群が一括生成・関連付けされます。

- **`AWS::EFS::FileSystem` と削除保護 (`FileSystemCompiler`)**:
  - 論理ID: `#{MountName}FileSystem`（例: `SharedStorageFileSystem`）
  - **削除保護のデフォルト適用**: `DeletionPolicy: 'Retain'` および `UpdateReplacePolicy: 'Retain'` が標準で出力されます（`deletion_protection: false` や `deletion_policy: :delete` 指定時は `'Delete'` 等へ変更可能）。
- **サブネットごとの `AWS::EFS::MountTarget` 自動展開 (`MountTargetCompiler`)**:
  - 論理ID: `#{MountName}#{SubnetIdentifier}MountTarget`（例: `SharedStorageSubnet11112222MountTarget`, `SharedStoragePrivateSubnetBMountTarget`）
  - `FileSystemId`: `{ 'Ref' => "#{MountName}FileSystem" }`
  - `SubnetId`: 各サブネット ID または `{ 'Ref' => SubnetParamKey }`（`ref(:...)` 指定時は `Parameters` に `Type: 'AWS::EC2::Subnet::Id'` として自動登録）
  - `SecurityGroups`: `[{ 'Ref' => "#{MountName}EfsSecurityGroup" }]`（または明示指定されたセキュリティグループ）
- **Lambda 関数との関連付けの完全自動化 (`FunctionCompiler` / `TemplateCompiler` / `RoleCompiler`)**:
  - `VpcConfig` の自動推論: 関数側で `vpc_reference` を省略しても、マウント先の `managed_file_system` から `SubnetIds` および `SecurityGroupIds`（`Ref: #{MountName}LambdaSecurityGroup`）が自動設定されます。
  - `DependsOn` の自動構築: マウントターゲットが `available` になる前に Lambda が作成されてマウント失敗するのを防ぐため、`#{MountName}AccessPoint` に加えてすべての `AWS::EFS::MountTarget` 論理IDが関数の `DependsOn` に自動追加されます。
  - `Outputs`: `#{MountName}FileSystemId` および `#{MountName}AccessPointArn` がスタックの `Outputs` に出力されます。

## CloudWatch メトリクスダッシュボードのコンパイルと URL 出力 (CloudWatch Dashboard Compilation & Output)

Application レベルで `dashboard` を設定した場合、`Veltrunode::Compiler::CloudFormation::DashboardCompiler` により `AWS::CloudWatch::Dashboard` リソースが自動生成されます。

- **論理ID**: デフォルトは `Dashboard`、名前付きの場合は `#{Name}Dashboard`。
- **リソース名 (`DashboardName`)**: `{ 'Fn::Sub' => "${AWS::StackName}-Dashboard" }` または `{ 'Fn::Sub' => "${AWS::StackName}-#{LogicalId}" }`。
- **ウィジェットレイアウト (`DashboardBody`)**:
  幅 24 のグリッドシステムに基づき、各ウィジェット（幅 12, 高さ 6）が 2x2 で配置されます。
  - `Invocations` (呼び出し数、Stat: `Sum`)
  - `Errors` (エラー数、Stat: `Sum`)
  - `Duration` (所要時間、Stat: `Average`)
  - `ConcurrentExecutions` (同時実行数、Stat: `Maximum`)
  各ウィジェットの `metrics` プロパティには、アプリケーションで定義された全 Lambda 関数（`${FunctionName}`）が自動的に登録され、同一グラフ上で比較・監視できます。
- **デプロイ出力 (`Outputs.DashboardUrl`)**:
  CloudFormation の `Outputs` に論理名 `DashboardUrl` として CloudWatch コンソールの直接リンクが生成されます。
  - 値: `https://${AWS::Region}.console.aws.amazon.com/cloudwatch/home?region=${AWS::Region}#dashboards/dashboard/${Dashboard}`
- **CLI デプロイ出力**:
  `veltrunode deploy` の実行完了時に、コンソールへ `Dashboard URL: https://...` を表示します（JSON 出力時は `data.dashboard_url` に含まれます）。

## AWS CodeDeploy カナリア / リニアデプロイのコンパイル (`deployment_preference` Compilation)

Lambda 関数で `deployment_preference`（または `defaults` ブロックでの指定）を設定した場合、`Veltrunode::Compiler::CloudFormation::CodeDeployCompiler` により段階的トラフィックシフトと CloudWatch Alarm 連動自動ロールバックのための CloudFormation リソース群が自動生成されます。

### DSL 設定例 (`Veltrunodefile`)

```ruby
Veltrunode.application "payments-service" do
  aws region: "ap-northeast-1"
  stage :prod
  runtime ruby: "3.3"

  function :charge, deployment_preference: {
    type: "Canary10Percent5Minutes",
    alarms: %i[errors duration],
    hooks: { pre_traffic: :pre_check, post_traffic: :post_check }
  } do
    handler "charge.handler"
    alarms do
      errors threshold: 1
      duration threshold_ratio: 0.8
    end
  end
end
```

### 自動生成される CloudFormation リソース

- **`AWS::CodeDeploy::Application`** (`ServerlessDeploymentApplication`):
  - `ComputePlatform: 'Lambda'` としてアプリケーション内で 1 つ自動生成されます。
- **`AWS::IAM::Role`** (`CodeDeployServiceRole`、カスタム `role` 未指定時):
  - `codedeploy.amazonaws.com` からの AssumeRole ポリシーと `AWSCodeDeployRoleForLambda` 管理ポリシーを付与します。`pre_traffic` / `post_traffic` フックが指定されている場合は対象フック関数への `lambda:InvokeFunction` 権限も自動付与されます。
- **`AWS::Lambda::Version`** (`#{FunctionName}Version`) および **`AWS::Lambda::Alias`** (`#{FunctionName}Alias#{AliasName}`):
  - `DeletionPolicy: 'Retain'` 付きのバージョンと、トラフィック制御対象エイリアス（デフォルト名: `live`）を生成します。
  - エイリアスには `UpdatePolicy.CodeDeployLambdaAliasUpdate`（`ApplicationName`, `DeploymentGroupName`, 任意の `BeforeAllowTrafficHook` / `AfterAllowTrafficHook`）が自動設定されます。
- **`AWS::CodeDeploy::DeploymentGroup`** (`#{FunctionName}DeploymentGroup`):
  - `DeploymentConfigName`: プリセット名から `CodeDeployDefault.LambdaCanary10Percent5Minutes` / `CodeDeployDefault.LambdaLinear10PercentEvery1Minute` 等へ正規化出力されます。
  - `DeploymentStyle`: `{ DeploymentOption: 'WITH_TRAFFIC_CONTROL', DeploymentType: 'BLUE_GREEN' }`。
  - **CloudWatch Alarm 連動と自動ロールバック**:
    - `AlarmConfiguration`: `Enabled: true`、`Alarms` 配列に指定されたアラーム（関数内アラーム論理IDへの `Ref` 参照、外部アラーム名、または `ref(:...)` パラメータ参照）を展開します。
    - `AutoRollbackConfiguration`: `Enabled: true`、アラーム指定時は `Events: ['DEPLOYMENT_FAILURE', 'DEPLOYMENT_STOP_ON_ALARM', 'DEPLOYMENT_STOP_ON_REQUEST']` を自動構成し、デプロイ中のアラーム発報時に自動で旧バージョンへロールバックします。

## Lambda バージョニングとエイリアス・トラフィック重み付けのコンパイル (`AWS::Lambda::Version` / `AWS::Lambda::Alias`)

Lambda 関数で `versioning true`、`auto_publish_alias :live`、または `lambda_alias` ブロックを設定した場合、`Veltrunode::Compiler::CloudFormation::AliasCompiler` によりコードハッシュに連動したバージョン自動発行およびエイリアスの重み付けトラフィック分散（`RoutingConfig`）がコンパイルされます。

### DSL 設定例 (`Veltrunodefile`)

```ruby
Veltrunode.application "checkout-service" do
  aws region: "ap-northeast-1"
  stage :prod
  runtime ruby: "3.3"

  function :checkout do
    handler "checkout.handler"

    # 常に最新発行バージョンへ自動更新されるエイリアス
    lambda_alias :current

    # 既存バージョン 4 に 90%、新しく発行したバージョンに 10% を配分するカナリアエイリアス
    lambda_alias :live do
      description "Production live alias (10% canary)"
      base_version "4"
      canary_percent 10 # または canary_weight 0.1
    end
  end
end
```

### 自動生成される CloudFormation リソース

- **コードハッシュに基づく `AWS::Lambda::Version` 自動発行**:
  - `Build::Pipeline` から各関数の `content_hash` / `sha256` がコンパイラコンテキストへ渡され、論理IDが `#{FunctionName}Version#{CodeHash10}`（例: `CheckoutFunctionVersionA1b2c3d4e5`）として決定論的に生成されます。
  - コードが変更されるたびに新しい論理IDのバージョンリソースが発行され、旧バージョンは `DeletionPolicy: 'Retain'` により安全に保持されます。また、ZIP パッケージの SHA-256 ダイジェストから Base64 エンコードされた `CodeSha256` プロパティが出力されます。
- **エイリアス（`live`, `current` 等）の自動更新と `RoutingConfig` 制御 (`AWS::Lambda::Alias`)**:
  - 通常のエイリアス（`current` 等）は `FunctionVersion: { 'Fn::GetAtt' => [VersionLogicalId, 'Version'] }` として、デプロイごとに新バージョンへ自動更新されます。
  - カナリアトラフィック重み付け（`base_version` + `canary_percent` / `canary_weight`、または `additional_version_weights`）を設定した場合は、`Properties.RoutingConfig.AdditionalVersionWeights` に `{ 'FunctionVersion' => ..., 'FunctionWeight' => 0.1 }` が展開され、安全にトラフィックを段階配分できます。

## 変更セット (Change Sets)

`plan` コマンドはCloudFormationの変更セット（Change Set）を使用するため、ユーザーは実行前に変更内容を確認できます。リソースの置換（Replacement）や削除（Deletion）の影響は強調して表示されます。なお、計画（plan）がすべての実行時リスクを排除できると主張することはありません。

## 既存のインフラストラクチャ (Existing Infrastructure)

参照先には、リテラルARN、CloudFormationパラメータ、スタック出力（Export）、またはステージごとの値を指定できます。ユーザーが明確に本ツール側にリソース管理を要求しない限り、既存のEFS、VPC、サブネット、セキュリティグループ、キュー、およびS3バケットをCloudFormationスタック内にインポート（管理対象化）すべきではありません。

## S3 アーティファクトのアップロードと参照更新 (S3 Artifact Upload & Reference Updating)

Lambda 関数のデプロイパッケージおよび Layer バージョンのデプロイパッケージは、`Veltrunode::AWS::S3Uploader` を通じて指定された S3 バケットへアップロードされます。

### S3 キー命名規則
アーティファクトの S3 キーは、決定論的なコンテンツハッシュを含めることで重複アップロードを防止し、バージョニングされた一貫性を保ちます。

形式:
`veltrunode/<app>/<stage>/<hash>/<name>.zip`

- `<app>`: アプリケーション名（`application.name`）
- `<stage>`: デプロイステージ（例: `production`, `dev`）
- `<hash>`: ビルド成果物のコンテンツハッシュ（SHA-256）
- `<name>`: 関数名（`function.logical_name`）または Layer 名（`layer.name`）

### 重複アップロードのスキップ (Deduplication)
アップロード前に `head_object` API を実行し、同一コンテンツハッシュのオブジェクトが S3 上に既に存在する場合は実際のファイル転送をスキップします。これにより、変更のないパッケージの不要な転送コストやレイテンシを排除します。

### テンプレート参照の更新
アーティファクトがアップロードされると、生成された CloudFormation テンプレート（`build/template.yml`）内のリソース定義が自動的に更新されます。

- **Lambda 関数 (`AWS::Lambda::Function`)**:
  `Properties.Code.S3Bucket` および `Properties.Code.S3Key` がアップロード先 S3 バケットおよび S3 キーで更新されます。
- **Lambda Layer (`AWS::Lambda::LayerVersion`)**:
  `Properties.Content.S3Bucket` および `Properties.Content.S3Key` がアップロード先 S3 バケットおよび S3 キーで更新されます。

### CLI での利用
ビルド時に `--bucket` オプションを指定することで、ビルド直後にアーティファクトのアップロードおよびテンプレート更新を自動実行できます。

```bash
veltrunode build --bucket my-deployment-bucket
```

また、`Veltrunodefile` の `aws` 設定ブロックで `artifact_bucket` を指定することも可能です。
```ruby
Veltrunode.application "my-app" do
  aws region: "ap-northeast-1", artifact_bucket: "my-deployment-bucket"
end
```

## マルチスタック構成とクロススタック参照 (Multi-Stack Export / ImportValue)

大規模なインフラ構成において、VPC / EFS などのネットワーク基盤層と Lambda アプリケーション層を個別の CloudFormation スタックへ分割する場合、`Veltrunodefile` 内に `stack` ブロックを宣言できます。

```ruby
Veltrunode.application "enterprise-app" do
  aws region: "ap-northeast-1", account: "123456789012"
  stage :prod

  stack :network do
    managed_file_system :shared_storage do
      vpc_id ref(:vpc_id)
      subnet_ids [ref(:private_subnet_a), ref(:private_subnet_b)]
      local_path "/mnt/shared"
    end

    export :private_subnet_a_id, value: ref(:private_subnet_a), description: "Primary private subnet ID"
  end

  stack :app, depends_on: :network do
    function :api do
      handler "api.handler"
      runtime "ruby3.3"
      vpc_reference subnet_ids: [import_value(:network, :private_subnet_a_id)],
                    security_group_ids: [import_value(:network, :shared_storage_lambda_security_group_id)]
      efs_mount :shared_storage,
                access_point_arn: import_value(:network, :shared_storage_access_point_arn),
                local_path: "/mnt/shared"
      environment EFS_AP_ARN: import_value(:network, :shared_storage_access_point_arn)
    end
  end
end
```

### スタック名および Export / ImportValue の決定論的命名規則

- **CloudFormation スタック名**: `"#{app.name}-#{app.stage}-#{stack.name}"`（例: `enterprise-app-prod-network`, `enterprise-app-prod-app`）。`stack_name:` オプションで明示指定も可能です。
- **自動・明示 Export**:
  - 各リソースの自動出力（`SharedStorageAccessPointArn`, `SharedStorageLambdaSecurityGroupId`, `ApiFunctionArn` 等）および `export :key, value: ...` 宣言は、`Outputs.<OutputKey>.Export.Name` として `{ 'Fn::Sub' => '${AWS::StackName}-<OutputKey>' }`（明示 `export_name:` 指定時はその値）でエクスポートされます。
- **`Fn::ImportValue` の解決**:
  - `import_value(:network, :shared_storage_access_point_arn)`（エイリアス: `stack_output`, `from_stack`）は、参照先スタックの決定論的スタック名と PascalCase 出力キーから `{ 'Fn::ImportValue' => 'enterprise-app-prod-network-SharedStorageAccessPointArn' }` へ自動的にコンパイルされます。
  - 明示的な `depends_on` が省略されていても、`import_value` から参照先スタックへの暗黙的な依存エッジが `StackGraph` へ自動登録されます。
- **ビルド成果物構造**:
  - マルチスタック構成の `veltrunode build` では、トポロジカルソート順に各スタックをコンパイルし、`build/stacks/<stack_name>/template.yml` および `build/stacks/<stack_name>/manifest.json` を生成するとともに、ルート `build/manifest.json` へ `stacks`、`deploy_order`、`destroy_order` を記録します。
- **自動デプロイ順と逆順破棄**:
  - `veltrunode deploy`: `StackGraph#deploy_order` のトポロジカルソート順（例: `network` → `app`）に各スタックを順次デプロイします。途中で失敗した場合は依存する後続スタックのデプロイを中断します。
  - `veltrunode destroy`: `StackGraph#destroy_order` の逆順（例: `app` → `network`）に各スタックを破棄します。依存元スタックの破棄に失敗した場合は、Export 参照を保護するため基盤スタックの破棄を中断します。

## Lambda SnapStart サポートとバージョン自動発行の強制 (AWS Lambda SnapStart)

SnapStart 対応ランタイム（Java 11/17/21/25、Python 3.12/3.13/3.14、.NET 8）の Lambda 関数に対して初期化スナップショットを有効化し、コールドスタート時間と実行課金を削減できます。

```ruby
Veltrunode.application "low-latency-api" do
  aws region: "ap-northeast-1", artifact_bucket: "low-latency-artifacts"
  stage :prod

  defaults do
    snap_start true
  end

  # キーワード引数またはブロック内で snap_start: true を指定可能
  function :order_api, runtime: "python3.12", snap_start: true do
    handler "order_api.handler"
    lambda_alias :live
  end

  function :java_worker do
    runtime java: "21"
    handler "com.example.Worker::handleRequest"
    snap_start true
  end

  # defaults で有効化している場合、個別関数で snap_start false により無効化可能
  function :legacy_ruby do
    runtime "ruby3.3"
    handler "legacy.handler"
    snap_start false
  end
end
```

### 自動生成される CloudFormation プロパティおよびリソース

- **`AWS::Lambda::Function` の `SnapStart` プロパティ**:
  - `snap_start: true`（または `snap_start apply_on: 'PublishedVersions'`）を設定すると、`Properties.SnapStart` に `{ 'ApplyOn' => 'PublishedVersions' }` が出力されます。
  - 明示的に無効化（`snap_start :none` / `snap_start apply_on: 'None'`）した場合は `{ 'ApplyOn' => 'None' }` が出力されます。未設定または `snap_start: false` の場合は `SnapStart` プロパティは出力されません。
- **バージョン自動発行（`Publish: true`）の強制**:
  - AWS Lambda SnapStart は発行済みバージョンに対してのみ機能するため、`snap_start: true` が指定された関数では `versioning` や `lambda_alias` の有無にかかわらず（`versioning: false` が併記されていても）バージョン自動発行が強制され、`AWS::Lambda::Version` リソース（`DeletionPolicy: 'Retain'`、およびビルド時の `CodeSha256`）が自動生成されます。
  - 発行済みバージョン ARN およびバージョン番号は、スタック `Outputs` に `#{FunctionLogicalId}VersionArn`（`{ 'Ref' => VersionLogicalId }`）および `#{FunctionLogicalId}Version`（`{ 'Fn::GetAtt' => [VersionLogicalId, 'Version'] }`）として自動エクスポートされます。
  - `lambda_alias` や CodeDeploy の `deployment_preference` を併用した場合、同一の `AWS::Lambda::Version` リソースへ自動的に紐付けられます。
- **マニフェスト出力**:
  - `build/manifest.json` の対象関数エントリへ `snap_start: { "apply_on": "PublishedVersions", "publish": true }` が記録されます。

### バリデーション警告 (Validation Diagnostics)

- **非対応ランタイムの警告 (`VLT-DSL-SNAPSTART-RUNTIME`)**:
  - `ruby3.3`、`nodejs20.x`、`python3.11`、`provided.al2023` などの非対応ランタイム、またはコンテナイメージ関数（`PackageType: Image`）で `snap_start: true` が指定された場合、`veltrunode validate` 実行時に重要度 `:warning` の診断メッセージおよび対応ランタイム一覧（`java11`, `java17`, `java21`, `java25`, `python3.12`, `python3.13`, `python3.14`, `dotnet8`）が出力されます。
- **非互換機能の警告 (`VLT-DSL-SNAPSTART-INCOMPATIBLE`)**:
  - AWS Lambda SnapStart で非サポートの EFS マウントまたは 512 MB を超える `ephemeral_storage` が `snap_start: true` と併用されている場合も、重要度 `:warning` で事前に通知されます。
