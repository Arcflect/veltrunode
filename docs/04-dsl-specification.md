# Ruby DSL 仕様 (Ruby DSL Specification)

## 設定ファイル

デフォルトのファイル名: `Veltrunodefile`。`--file` オプションを使用してカスタムファイルを指定することもできます。

## 評価ルール

- DSL評価は制限されたコンテキストで行われ、決定論的（再現可能）であることが求められます。
- DSL評価の実行中にデプロイ処理が発生することはありません。
- ユーザーコード内で環境変数を明示的に読み取ることができます。秘密情報（シークレット）としてマークされた解決済みの値は、ログに出力されません。
- 定義されていない不明なメソッドが呼び出された場合は、即座にエラーとなります。

## アプリケーション設定例

```ruby
Veltrunode.application "document-converter" do
  aws region: "ap-northeast-1", account: "123456789012"
  runtime ruby: "3.4", architecture: :arm64

  defaults do
    logs retention_days: 30
    tags system: "document-converter", managed_by: "veltrunode"
  end

  layer :runtime_gems do
    bundle lockfile: "Gemfile.lock", without: %i[development test]
    include_gems %w[aws-sdk-s3 nokogiri]
    build_on :amazon_linux_2023
    retain latest: 5
  end

  efs_mount :workspace do
    existing_access_point arn: env("EFS_ACCESS_POINT_ARN")
    local_path "/mnt/workspace"
    expect_posix uid: 1000, gid: 1000
  end

  function :convert do
    handler "functions/convert.handler"
    memory 4096
    timeout 900
    ephemeral_storage 4096
    attach_layer :runtime_gems
    mount :workspace
    permit do
      read_from_s3 bucket: ref(:input_bucket)
      write_to_s3 bucket: ref(:output_bucket)
    end
    alarms do
      topic ref(:alert_topic)
      errors threshold: 1, period: 60
      duration threshold: 5000, statistic: "Average"
      throttles threshold: 2
    end
  end

  schedule :nightly do
    target :convert
    cron "0 1 * * ? *", timezone: "Asia/Tokyo"
    input source: "nightly"
    retry maximum_attempts: 2, maximum_event_age: 7200
    dead_letter_queue arn: env("SCHEDULER_DLQ_ARN")
  end
end
```

## CloudWatch メトリクスアラーム (CloudWatch Alarms)

`function` 内または `defaults` ブロックで `alarms` を定義することで、Lambda 関数のエラー、エラー率、レイテンシ（実行時間）、スロットルを監視する `AWS::CloudWatch::Alarm` リソースを自動生成できます。

### 推奨アラームプリセット (`alarms: :recommended`)

ベストプラクティスに基づいた標準的なアラームセットを一括で設定する `:recommended` プリセットを提供しています。

```ruby
Veltrunode.application "document-converter" do
  defaults do
    # アプリケーション全体の関数に推奨アラームプリセットを一括適用
    alarms :recommended, topic: ref(:alert_topic)
  end

  function :convert do
    handler "converter.handler"
    timeout 10
    # 自動展開されるアラーム:
    # 1. error_rate > 1% (CloudWatch Metric Math: 100 * (Errors / Invocations))
    # 2. throttles >= 1回
    # 3. duration > 8000ms (timeout 10秒の 80%)
  end

  function :heavy_batch do
    handler "batch.handler"
    timeout 30

    # プリセットの閾値を個別オーバーライド
    alarms :recommended do
      error_rate 5   # エラー率閾値を 5% に変更
      duration 20000 # Duration 閾値を 20,000ms に変更
    end
  end

  function :internal_job do
    handler "job.handler"
    # アラーム設定のオプトアウト（無効化）
    alarms false
  end
end
```

#### 推奨プリセットで自動展開されるアラーム一覧

| メトリクス | デフォルト閾値 | 比較演算子 | 説明 |
| :--- | :--- | :--- | :--- |
| **`error_rate`** | `> 1%` | `GreaterThanThreshold` | CloudWatch Metric Math (`100 * (e1 / MAX([i1, 1]))`) によりエラー率を算出 |
| **`throttles`** | `>= 1` | `GreaterThanOrEqualToThreshold` | 同時実行数制限やバーストクォータ超過によるスロットル発生を即時検知 |
| **`duration`** | `> timeout * 80%` | `GreaterThanThreshold` | 関数のタイムアウト秒数（ミリ秒換算）の 80% を超過した場合に検知 |

### アラーム個別定義とカスタマイズ

- **`topic`**: アラーム通知先 SNS トピック ARN（リテラル ARN または `ref(:param_or_resource)`）。
- **`error_rate`**: エラー率アラーム（Metric Math による数式監視、閾値は 0〜100%）。
- **`errors`**: エラー数アラーム（デフォルト統計: `Sum`）。
- **`duration`**: 実行時間アラーム（デフォルト統計: `Average`、閾値はミリ秒）。
- **`throttles`**: スロットル数アラーム（デフォルト統計: `Sum`）。
- **パラメータ指定**: `threshold`, `period`（秒数、10の倍数）, `evaluation_periods`, `statistic`, `comparison_operator`, `treat_missing_data` をカスタマイズ可能。

## Lambda Insights 拡張モニタリング (Lambda Insights)

`function` 内または `defaults` ブロックで `insights: true` を設定することで、CloudWatch Lambda Insights による詳細システムメトリクス（CPU、メモリ、ネットワークトラフィック等）の収集を有効化できます。

```ruby
Veltrunode.application "document-converter" do
  defaults do
    insights true # アプリケーション全体で Lambda Insights を有効化
  end

  function :convert do
    handler "converter.handler"
    runtime "nodejs20.x"
    architecture :arm64
  end

  function :lightweight do
    handler "simple.handler"
    runtime "python3.12"
    insights false # 個別関数でのオプトアウト
  end
end
```

- **`insights true` / `insights: true`**: 有効化（関数のアーキテクチャに応じた拡張レイヤーを自動アタッチし、必要な IAM 実行権限を自動付与）。
- **`insights version: 53`**: 拡張レイヤーの特定バージョンを指定。
- **`insights layer_arn: "arn:..."`**: カスタム拡張レイヤー ARN を指定。

## Lambda 非同期呼び出し設定 (Async Invoke Configuration)

非同期実行時の意図しない過剰リトライや古いイベントの滞留を防ぐため、`function` 内または `defaults` ブロックで `async_invoke` を指定し、リトライ回数やイベント有効期限、成功/失敗時の送信先（On-Success / On-Failure）を設定できます。

```ruby
Veltrunode.application "async-app" do
  defaults do
    # アプリケーション共通の非同期呼び出し制御
    async_invoke max_retries: 2, max_age_seconds: 3600
  end

  function :worker do
    handler "worker.handler"
    runtime "nodejs20.x"
  end

  function :critical_job do
    handler "critical.handler"
    runtime "ruby3.3"
    # 送信先連携（SQS / SNS / EventBridge / Lambda）および個別リトライ制御
    async_invoke max_retries: 1,
                 on_success: "arn:aws:sqs:ap-northeast-1:123456789012:success-queue",
                 on_failure: "arn:aws:sns:ap-northeast-1:123456789012:failure-topic"
  end

  function :sync_only do
    handler "sync.handler"
    runtime "python3.12"
    async_invoke false # 個別関数でのオプトアウト
  end
end
```

- **`max_retries` / `maximum_retry_attempts`**: 最大リトライ回数（0〜2）。
- **`max_age` / `max_age_seconds` / `maximum_event_age_in_seconds`**: イベント最大有効期限（秒数、60〜21,600秒）。
- **`on_success` / `on_failure`**: 成功時または失敗時のイベント送信先 ARN、参照（SQS キュー、SNS トピック、EventBridge イベントバス、Lambda 関数）。
- **個別関数のオプトアウト**: `defaults` で有効化している場合でも、`async_invoke false` を指定することで非同期呼び出し設定を無効化できます。

## SQS イベントソースマッピング (SQS Event Source Mapping)

SQS キューをトリガーとするワーカー関数において、バッチサイズやバッチ集約ウィンドウ、部分失敗（ReportBatchItemFailures）を制御する `AWS::Lambda::EventSourceMapping` を宣言的に定義できます。

```ruby
Veltrunode.application "sqs-worker-app" do
  defaults do
    # アプリケーション全体の標準バッチ設定（必要に応じて）
    event_source sqs: :orders,
                 batch_size: 10,
                 maximum_batching_window_in_seconds: 20,
                 report_batch_item_failures: true
  end

  # 1. ハッシュ形式の指定
  function :order_processor do
    handler "processor.handler"
    runtime "ruby3.3"
    event_source sqs: :orders,
                 batch_size: 50,
                 maximum_batching_window_in_seconds: 10,
                 report_batch_item_failures: true
  end

  # 2. 外部キュー ARN の指定とブロック構文
  function :external_worker do
    handler "external.handler"
    runtime "ruby3.3"
    event_source :sqs do
      queue "arn:aws:sqs:ap-northeast-1:123456789012:external-queue"
      batch_size 100
      batch_window 5
      report_batch_item_failures true
    end
  end

  # 3. defaults からのオプトアウト
  function :api_handler do
    handler "api.handler"
    runtime "ruby3.3"
    event_source false
  end
end
```

### パラメータ仕様

- **`queue` / `sqs`**: 対象の SQS キュー。スタック内シンボル（例: `:orders`）または完全な SQS キュー ARN（`arn:aws:sqs:...`）を指定します。
- **`batch_size`**: 1 回の呼び出しで関数に渡される最大メッセージ数（1〜10,000、デフォルト: AWS 標準の 10）。
- **`maximum_batching_window_in_seconds` / `batch_window`**: メッセージをバッチに蓄積するために待機する最大秒数（0〜300秒）。
- **`report_batch_item_failures`**: 部分バッチ応答を有効化（`true` の場合、`FunctionResponseTypes: ['ReportBatchItemFailures']` が設定され、バッチ内の一部の失敗メッセージのみを安全にリトライ可能）。
- **`enabled`**: イベントソースマッピングの有効/無効フラグ（デフォルト: `true`）。
- **自動 IAM 権限付与**: `event_source` が定義された関数には、SQS キューからの読込・削除に必要な権限（`sqs:ReceiveMessage`, `sqs:DeleteMessage`, `sqs:GetQueueAttributes`）が Lambda 実行ロールに自動付与されます。

## SNS トピックサブスクリプション (SNS Topic Subscription)

イベント駆動アーキテクチャにおいて SNS トピックからのプッシュ通知を Lambda で受信する場合、`event_source sns: ...` でトピック ARN または参照（`ref(:topic)` / シンボル）を指定することで、`AWS::SNS::Subscription` および呼び出し許可 `AWS::Lambda::Permission` を宣言的に定義できます。また、フィルタポリシー（`FilterPolicy`）によるイベントフィルタリングもサポートしています。

```ruby
Veltrunode.application "sns-subscriber-app" do
  # 1. ハッシュ形式の指定（トピック参照 + フィルタポリシー）
  function :order_notifier do
    handler "notifier.handler"
    runtime "ruby3.3"
    event_source sns: ref(:order_events_topic),
                 filter_policy: {
                   event_type: ["order_created", "order_cancelled"],
                   amount: [{ numeric: [">=", 1000] }]
                 }
  end

  # 2. 外部トピック ARN の指定とブロック構文
  function :audit_logger do
    handler "audit.handler"
    runtime "ruby3.3"
    event_source :sns do
      topic "arn:aws:sns:ap-northeast-1:123456789012:security-alerts"
      filter_policy severity: ["high", "critical"]
      filter_policy_scope :message_attributes
    end
  end
end
```

### パラメータ仕様

- **`topic` / `topic_arn` / `sns`**: 対象の SNS トピック。完全な SNS トピック ARN（`arn:aws:sns:...`）または `ref(:topic_name)` / シンボル（CloudFormation パラメータ参照）を指定します。
- **`filter_policy`**: サブスクリプションに適用するフィルタポリシー（`FilterPolicy`）を Hash で指定します。条件に合致するメッセージのみが Lambda 関数へ配信されます。
- **`filter_policy_scope`**: フィルタポリシーの評価対象スコープ（`MessageAttributes` または `MessageBody`、省略時は AWS デフォルトの `MessageAttributes`）。
- **自動呼び出し権限付与**: SNS サービス（`sns.amazonaws.com`）から対象 Lambda 関数を呼び出すための `AWS::Lambda::Permission`（`lambda:InvokeFunction`、`SourceArn`: 対象トピック ARN）が自動的に付与されます。

## S3 バケットイベント通知と Lambda トリガー (S3 Bucket Event Notification)

S3 バケットへのオブジェクト作成（`s3:ObjectCreated:*`）や削除（`s3:ObjectRemoved:*`）等を契機としたファイル処理パイプラインを構築する場合、`event_source s3: { bucket: ..., events: [...], filter: ... }` でバケット、イベント種別、およびキーのプレフィックス/サフィックスフィルタを指定して Lambda トリガーを自動設定できます。

```ruby
Veltrunode.application "s3-pipeline-app" do
  # 1. マネージド S3 バケットの指定（AWS::S3::Bucket 通知設定 + AWS::Lambda::Permission を自動生成）
  function :convert, event_source: {
    s3: {
      bucket: :uploads,
      events: ["s3:ObjectCreated:*"],
      filter: { prefix: "incoming/", suffix: ".jpg" }
    }
  } do
    handler "convert.handler"
    runtime "ruby3.3"
  end

  # 2. ブロック構文での指定
  function :video_transcoder do
    handler "transcode.handler"
    runtime "ruby3.3"
    event_source :s3 do
      bucket :uploads
      events "s3:ObjectCreated:Put", "s3:ObjectCreated:CompleteMultipartUpload"
      filter prefix: "videos/", suffix: ".mp4"
    end
  end

  # 3. 既存バケット（ref パラメータまたは ARN）の指定（AWS::Lambda::Permission のみ生成）
  function :archive do
    handler "archive.handler"
    runtime "ruby3.3"
    event_source s3: {
      bucket: ref(:external_archive_bucket),
      events: ["s3:ObjectCreated:*"]
    }
  end
end
```

### パラメータ仕様

- **`bucket` / `s3`**: 対象の S3 バケット。
  - スタック内シンボル（例: `:uploads`）またはバケット識別名を指定した場合は、Veltrunode 管理の `AWS::S3::Bucket`（通知設定 `NotificationConfiguration.LambdaConfigurations` 付き）および `AWS::Lambda::Permission` を生成します。
  - `ref(:bucket_name)` または完全な S3 バケット ARN（`arn:aws:s3:::...`）を指定した場合は、既存インフラストラクチャ保護ルールに従い `AWS::S3::Bucket` は生成せず、S3 からの呼び出しを許可する `AWS::Lambda::Permission` のみを生成します。
- **`events` / `event`**: トリガー対象の S3 イベント種別（文字列または配列、デフォルト: `['s3:ObjectCreated:*']`）。`s3:` プレフィックスで始まる有効なイベント名を指定します。
- **`filter` (`prefix` / `suffix`)**: S3 オブジェクトキーのフィルタ条件（`prefix`: プレフィックス、`suffix`: サフィックス）。`NotificationConfiguration.LambdaConfigurations[].Filter.S3Key.Rules` に展開されます。

## DynamoDB Streams イベントソースマッピング (DynamoDB Streams Event Source Mapping)

DynamoDB テーブルの変更ストリーム（DynamoDB Streams）を購読してリアクティブなデータ更新や集計を行う場合、`event_source dynamodb_stream: ...` でストリーム ARN または参照（`ref(:stream_arn)`）と読み取り開始位置（`starting_position: :latest / :trim_horizon`）を指定することで、`AWS::Lambda::EventSourceMapping` およびストリーム読み取りに必要な IAM 権限を自動構成できます。

```ruby
Veltrunode.application "ddb-stream-app" do
  # 1. ハッシュ形式の指定（ストリーム ARN + starting_position）
  function :order_projector do
    handler "projector.handler"
    runtime "ruby3.3"
    event_source dynamodb_stream: "arn:aws:dynamodb:ap-northeast-1:123456789012:table/Orders/stream/2026-01-01T00:00:00.000",
                 starting_position: :trim_horizon,
                 batch_size: 100,
                 maximum_batching_window_in_seconds: 5,
                 report_batch_item_failures: true
  end

  # 2. パラメータ参照とブロック構文での指定
  function :audit_aggregator do
    handler "aggregator.handler"
    runtime "ruby3.3"
    event_source :dynamodb_stream do
      stream ref(:audit_stream_arn)
      starting_position :latest
      batch_size 50
      batch_window 10
    end
  end
end
```

### パラメータ仕様

- **`stream` / `stream_arn` / `dynamodb_stream`**: 対象の DynamoDB Streams ARN（`arn:aws:dynamodb:...:table/<TableName>/stream/...`）または `ref(:stream_arn)` / シンボル（CloudFormation パラメータ参照）。
- **`starting_position`**: ストリームの読み取り開始位置。`:latest`（`'LATEST'`: 最新の変更レコードから読み取り、省略時のデフォルト）または `:trim_horizon`（`'TRIM_HORIZON'`: 利用可能な最古のレコードから読み取り）を指定します。
- **`batch_size`**: 1 回の呼び出しで関数に渡される最大レコード数（1〜10,000）。
- **`maximum_batching_window_in_seconds` / `batch_window`**: レコードをバッチに蓄積するために待機する最大秒数（0〜300秒）。
- **`report_batch_item_failures`**: 部分バッチ応答を有効化（`true` の場合、`FunctionResponseTypes: ['ReportBatchItemFailures']` を設定）。
- **`enabled`**: イベントソースマッピングの有効/無効フラグ（デフォルト: `true`）。
- **自動 IAM 権限付与**: `dynamodb_stream` が定義された関数には、ストリーム読み取りに必要な IAM 権限（`dynamodb:GetRecords`, `dynamodb:GetShardIterator`, `dynamodb:DescribeStream`, `dynamodb:ListStreams`）が Lambda 実行ロールに自動付与されます。

## Kinesis Data Streams イベントソースマッピング (Kinesis Data Streams Event Source Mapping)

リアルタイムストリーミングデータの高速バッチ処理を行う Lambda パイプラインを構築する場合、`event_source kinesis_stream: ...`（または `kinesis_stream: { ... }`）で Kinesis Data Streams の ARN（または `ref(:stream_arn)`）、バッチサイズ、並列化係数（`parallelization_factor`）、エラー時バッチ二分割（`bisect_batch_on_function_error`）を指定することで、`AWS::Lambda::EventSourceMapping` および Kinesis 読み取り IAM ポリシーを自動構成できます。

```ruby
Veltrunode.application "kinesis-stream-app" do
  # 1. ハッシュ形式・トップレベル kinesis_stream メソッドでの指定
  function :clickstream_processor do
    handler "processor.handler"
    runtime "ruby3.3"
    kinesis_stream stream: "arn:aws:kinesis:ap-northeast-1:123456789012:stream/clickstream-events",
                   starting_position: :trim_horizon,
                   batch_size: 500,
                   parallelization_factor: 5,
                   bisect_batch_on_function_error: true,
                   maximum_batching_window_in_seconds: 10,
                   report_batch_item_failures: true
  end

  # 2. パラメータ参照とブロック構文での指定
  function :metrics_ingestor do
    handler "ingestor.handler"
    runtime "ruby3.3"
    event_source :kinesis_stream do
      stream ref(:metrics_stream_arn)
      starting_position :latest
      batch_size 200
      parallelization_factor 4
      bisect_batch_on_function_error true
    end
  end
end
```

### パラメータ仕様

- **`stream` / `stream_arn` / `kinesis_stream`**: 対象の Kinesis Data Streams ARN（`arn:aws:kinesis:...:stream/<StreamName>`）または `ref(:stream_arn)` / シンボル（CloudFormation パラメータ参照）。
- **`starting_position`**: ストリームの読み取り開始位置。`:latest`（`'LATEST'`: 最新レコードから読み取り、省略時のデフォルト）または `:trim_horizon`（`'TRIM_HORIZON'`: シャード内の最古のレコードから読み取り）を指定します。
- **`batch_size`**: 1 回の呼び出しで関数に渡される最大レコード数（1〜10,000）。
- **`parallelization_factor`**: 1 シャードあたり同時並行で処理するバッチ数（並列化係数 `ParallelizationFactor`、1〜10 の整数）。
- **`bisect_batch_on_function_error`**: 関数がエラーを返した際にバッチを 2 分割してリトライするかどうか（`BisectBatchOnFunctionError`、`true` / `false`）。
- **`maximum_batching_window_in_seconds` / `batch_window`**: レコードをバッチに蓄積するために待機する最大秒数（0〜300秒）。
- **`report_batch_item_failures`**: 部分バッチ応答を有効化（`true` の場合、`FunctionResponseTypes: ['ReportBatchItemFailures']` を設定）。
- **`enabled`**: イベントソースマッピングの有効/無効フラグ（デフォルト: `true`）。
- **自動 IAM 権限付与**: `kinesis_stream` が定義された関数には、Kinesis Data Streams の読み取りに必要な IAM 権限（`kinesis:GetRecords`, `kinesis:GetShardIterator`, `kinesis:DescribeStream`, `kinesis:DescribeStreamSummary`, `kinesis:ListShards`, `kinesis:ListStreams`）が Lambda 実行ロールに自動付与されます。

## Amazon MSK (Kafka) / Amazon MQ (ActiveMQ / RabbitMQ) イベントソースマッピング (MSK & MQ Event Source Mapping)

エンタープライズのメッセージブローカー（Amazon MSK / Apache Kafka、Amazon MQ / ActiveMQ / RabbitMQ）からのイベント駆動処理を構築する場合、`event_source msk: ...`（または `msk do ... end`）および `event_source mq: ...`（または `mq do ... end`）を使用して、トピック/キュー名、Secrets Manager 認証シークレット、読み取り開始位置、および VPC 接続設定を宣言的に定義できます。

```ruby
Veltrunode.application "enterprise-broker-app" do
  # 1. Amazon MSK (Kafka) トリガーの定義
  function :msk_order_consumer do
    handler "msk_consumer.handler"
    runtime "ruby3.3"
    vpc_reference subnet_ids: ["subnet-11111111", "subnet-22222222"],
                  security_group_ids: ["sg-0123456789abcdef0"]
    event_source msk: {
      cluster: ref(:msk_cluster_arn),
      topics: ["orders.created", "orders.paid"],
      starting_position: :trim_horizon,
      secret: ref(:msk_scram_secret_arn),
      auth_type: :sasl_scram_512_auth,
      consumer_group_id: "orders-cg",
      batch_size: 200
    }
  end

  # 2. Amazon MQ (ActiveMQ / RabbitMQ) トリガーの定義
  function :mq_fulfillment_consumer do
    handler "mq_consumer.handler"
    runtime "ruby3.3"
    mq do
      broker ref(:mq_broker_arn)
      queues "orders.fulfillment"
      secret ref(:mq_basic_auth_secret_arn)
      virtual_host "/prod"
      batch_size 50
    end
  end
end
```

### パラメータ仕様

- **`cluster` / `cluster_arn` / `msk` / `kafka`**: 対象の Amazon MSK クラスタ ARN または `ref(:cluster_arn)`。
- **`broker` / `broker_arn` / `mq` / `amazon_mq`**: 対象の Amazon MQ ブローカー ARN または `ref(:broker_arn)`。
- **`topics` / `topic`**: 購読するトピック名（文字列または配列）。MSK では `Topics` プロパティに設定されます。
- **`queues` / `queue`**: 購読するキュー名（文字列または配列）。MQ では `Queues` プロパティに設定されます（MQ で `topic` / `topics` を指定した場合も宛先キューとして正規化されます）。
- **`secret` / `secret_arn` / `auth_secret` / `credentials`**: 認証に使用する AWS Secrets Manager シークレットの ARN または `ref(:secret_arn)`。`SourceAccessConfigurations` に展開され、Lambda 実行ロールに `secretsmanager:GetSecretValue` 権限が自動付与されます。
- **`auth_type` / `authentication_type`**: `SourceAccessConfigurations` の認証タイプ。MSK のデフォルトは `'SASL_SCRAM_512_AUTH'`（`:sasl_scram_256_auth`, `:client_certificate_tls_auth`, `:basic_auth` 等も指定可）、MQ のデフォルトは `'BASIC_AUTH'` です。
- **`starting_position`**: 読み取り開始位置（`:latest` または `:trim_horizon`、MSK のデフォルトは `'LATEST'`）。
- **`consumer_group_id` / `consumer_group`**: MSK コンシューマーグループ ID（`AmazonManagedKafkaEventSourceConfig.ConsumerGroupId`）。
- **`virtual_host` / `vhost`**: RabbitMQ ブローカーの仮想ホスト名（`SourceAccessConfigurations` の `VIRTUAL_HOST`）。
- **`subnet_ids` / `security_group_ids`**: VPC サブネットおよびセキュリティグループ ID（関数側の `vpc_reference` またはイベントソース側で設定可能。片方のみの不完全な設定は `VLT-DSL-VPC-001` として検証されます）。

## EventBridge カスタムイベントバストリガーとルールパターン (EventBridge Rule & Custom Event Bus)

定期実行の Scheduler だけでなく、カスタムイベントバス（またはデフォルトイベントバス）に送信されるドメインイベントを受信して起動する関数を構築する場合、`rule: { bus: ..., pattern: { source: [...], 'detail-type': [...] } }` で EventBridge ルールとイベントパターン（JSON マッチング）を記述し、`AWS::Events::Rule` および `AWS::Lambda::Permission` を自動生成できます。

```ruby
Veltrunode.application "eventbridge-app" do
  # 1. function キーワード引数での指定
  function :order_handler, rule: {
    bus: "custom-orders-bus",
    pattern: {
      source: ["myapp.orders"],
      "detail-type": ["OrderCreated", "OrderCompleted"]
    }
  } do
    handler "orders.handler"
    runtime "ruby3.3"
  end

  # 2. function ブロック内での rule 指定（state: :disabled サポート）
  function :billing_handler do
    handler "billing.handler"
    runtime "ruby3.3"
    rule bus: ref(:domain_bus),
         pattern: {
           source: ["myapp.billing"],
           "detail-type": ["InvoiceIssued"]
         },
         state: :disabled
  end
end
```

### パラメータ仕様

- **`bus` / `event_bus` / `event_bus_name`**: 対象の EventBridge イベントバス名、ARN、または `ref(:bus_param)`（CloudFormation パラメータ参照）。省略時は `default` イベントバスが使用されます。
- **`pattern` / `event_pattern`**: EventBridge のイベントパターン（`source`, `'detail-type'`, `detail` 等）を Hash で指定します。
- **`state`**: ルールの有効/無効フラグ。`:enabled`（`'ENABLED'`、デフォルト）または `:disabled`（`'DISABLED'`）を指定します。
- **自動呼び出し権限付与**: EventBridge（`events.amazonaws.com`）から対象 Lambda 関数を呼び出すための `AWS::Lambda::Permission`（`lambda:InvokeFunction`、`SourceArn`: ルールの ARN）が自動的に付与されます。

## API Gateway HTTP API (v2) とルート・CORS 定義 (HTTP API v2 & Routes)

サーバーレス API を迅速かつ安価に構築する場合、Application レベルで `http_api` ブロックを宣言することで、HTTP メソッドとパスのルート定義および CORS 設定から `AWS::ApiGatewayV2::Api`、`Stage`、`Integration`、`Route`、および `AWS::Lambda::Permission` を自動生成できます。

```ruby
Veltrunode.application "users-http-api" do
  http_api do
    cors allow_origins: ["https://example.com"],
         allow_methods: ["GET", "POST", "PUT", "DELETE", "OPTIONS"],
         allow_headers: ["Content-Type", "Authorization"],
         max_age: 86400,
         allow_credentials: true

    get "/users", to: :list_users
    post "/users", to: :create_user
    get "/users/{id}", to: :get_user
    put "/users/{id}", to: :update_user
    delete "/users/{id}", to: :delete_user
  end

  function :list_users do
    handler "users.list"
    runtime "ruby3.3"
  end

  function :create_user do
    handler "users.create"
    runtime "ruby3.3"
  end
end
```

### パラメータ仕様

- **ルート定義メソッド (`get`, `post`, `put`, `patch`, `delete`, `head`, `options`, `any`, `route`)**:
  - 第1引数にルートパス（例: `'/users'`, `'/users/{id}'`）、`to:`（エイリアス: `target:`, `function:`）にターゲット Lambda 関数名を指定します。
- **`cors`**:
  - `cors true`: 全オリジン・全メソッド・全ヘッダー（`'*'`）を許可する簡易指定。
  - ハッシュまたはブロック形式で `allow_origins`（`origins`）、`allow_methods`（`methods`）、`allow_headers`（`headers`）、`expose_headers`、`max_age`、`allow_credentials`（`credentials`）を指定可能。
- **`stage_name` / `auto_deploy`**:
  - デフォルトで `StageName: '$default'`、`AutoDeploy: true` の `AWS::ApiGatewayV2::Stage` が生成されます。

## API Gateway REST API (v1) と既存 API / OpenAPI 参照・統合 (REST API v1 & Existing API / OpenAPI Integration)

WAF 連携、プライベートエンドポイント、使用量プラン（API キー）などのエンタープライズ要件で API Gateway REST API (v1) が求められる場合、Application レベルで `rest_api` ブロックを宣言することで、既存の REST API ID・リソース ID の参照や OpenAPI スキーマからの統合定義を行い、`AWS::ApiGateway::Method`、`AWS::Lambda::Permission`、`AWS::ApiGateway::Deployment`、`AWS::ApiGateway::Stage` を自動生成できます。

```ruby
Veltrunode.application "enterprise-rest-api" do
  # 1. 既存 REST API ID とリソース ID の参照
  rest_api :corporate, rest_api_id: ref(:corporate_rest_api_id), stage_name: "prod" do
    tracing_enabled true
    stage_variables env: "production"

    get "/users", resource_id: ref(:users_resource_id), to: :list_users, api_key_required: true
    post "/users", resource_id: ref(:users_resource_id), to: :create_user,
                   authorization_type: :custom, authorizer_id: ref(:corp_authorizer_id)
  end

  # 2. OpenAPI スキーマ（S3 またはインライン）の参照・統合
  rest_api :openapi_gateway do
    openapi "s3://my-api-specs/openapi.yaml"
    stage "v1"

    get "/health", to: :health_check
  end

  function :list_users do
    handler "users.list"
    runtime "ruby3.3"
  end

  function :create_user do
    handler "users.create"
    runtime "ruby3.3"
  end
end
```

### パラメータ仕様

- **`rest_api_id` / `api_id`**: 既存の REST API ID（文字列または `ref(:param_name)`）。指定時は既存インフラストラクチャ保護ルールに従い `AWS::ApiGateway::RestApi` 本体を作成せず、その REST API に対して `Method`・`Deployment`・`Stage`・`Permission` を統合します。
- **`root_resource_id`**: デフォルトのリソース ID（メソッド単位で `resource_id` が省略された場合に使用）。
- **`openapi` / `openapi_spec` / `body`**: OpenAPI スキーマ定義（Hash、S3 URI `'s3://bucket/key'`、または `{ bucket: ..., key: ... }`）。`rest_api_id` 未指定時に `AWS::ApiGateway::RestApi` の `Body` または `BodyS3Location` として展開されます。
- **メソッド定義 (`get`, `post`, `put`, `patch`, `delete`, `head`, `options`, `any`, `method`)**:
  - `resource_id`: 紐付け先の API Gateway リソース ID（文字列または `ref(:resource_id)`）。
  - `to`（エイリアス: `target`, `function`）: 統合先の Lambda 関数名（`AWS_PROXY` 統合）。
  - `authorization_type`（デフォルト: `'NONE'`）、`authorizer_id`、`api_key_required`（デフォルト: `false`）を指定可能。
- **`stage_name` / `stage`**: デプロイメントステージ名（デフォルト: `'prod'`）。`AWS::ApiGateway::Deployment`（全 `Method` への `DependsOn` 付き）および `AWS::ApiGateway::Stage` を生成します。

## Lambda Function URL と CORS・認証設定 (Lambda Function URL & CORS / AuthType)

API Gateway を介さず、低レイテンシかつシンプルに Webhook やマイクロサービスエンドポイントを公開する場合、`function` または `defaults` ブロックで `function_url` を定義することで、`AWS::Lambda::Url`、パブリックアクセス用の `AWS::Lambda::Permission`（`auth_type: :none` 時）、およびデプロイ出力（`Outputs`）の URL エンドポイントを自動構成できます。

```ruby
Veltrunode.application "function-url-app" do
  # 1. function キーワード引数での指定（パブリック Webhook + CORS）
  function :webhook, function_url: {
    auth_type: :none,
    cors: {
      allow_origins: ["https://example.com"],
      allow_methods: ["POST", "OPTIONS"],
      allow_headers: ["Content-Type", "X-Signature"],
      max_age: 86400
    }
  } do
    handler "webhook.handler"
    runtime "ruby3.3"
  end

  # 2. function ブロック内での指定（IAM 認証 + レスポンスストリーミング）
  function :internal_rpc do
    handler "rpc.handler"
    runtime "ruby3.3"
    function_url do
      auth_type :aws_iam
      invoke_mode :response_stream
      cors do
        origins "https://internal.example.com"
        methods "GET", "POST"
        allow_credentials true
      end
    end
  end
end
```

### パラメータ仕様

- **`auth_type` / `auth`**: 認証種別。`:none`（`'NONE'`: パブリックアクセス、デフォルト）または `:aws_iam` / `:iam`（`'AWS_IAM'`: AWS IAM 署名付きリクエストのみ許可）を指定します。
  - `:none` 指定時は、`Principal: '*'`、`Action: 'lambda:InvokeFunctionUrl'`、`FunctionUrlAuthType: 'NONE'` の `AWS::Lambda::Permission` が自動付与されます。
  - `:aws_iam` 指定時は、パブリックアクセス用の `AWS::Lambda::Permission` は生成されません。
- **`cors`**: `true`（全許可）、またはハッシュ/ブロック形式で `allow_origins`（`origins`）、`allow_methods`（`methods`）、`allow_headers`（`headers`）、`expose_headers`、`max_age`、`allow_credentials`（`credentials`）を指定します。
- **`invoke_mode`**: 呼び出しモード（`:buffered` -> `'BUFFERED'` または `:response_stream` -> `'RESPONSE_STREAM'`）。
- **デプロイ出力 (`Outputs`)**: `#{FunctionLogicalId}Url`（例: `WebhookFunctionUrl`）として `{ 'Fn::GetAtt' => ['WebhookFunctionUrl', 'FunctionUrl'] }` が `Outputs` に出力されます。

## CloudWatch メトリクスダッシュボード (CloudWatch Dashboard)

Application レベルで `dashboard` を宣言することで、デプロイされた全 Lambda 関数の稼働状態を一目で把握できる `AWS::CloudWatch::Dashboard` リソースを自動生成できます。

### 簡易指定
```ruby
Veltrunode.application "document-converter" do
  dashboard true
end
```
- デフォルトで主要4メトリクス（呼び出し数 `Invocations`、エラー数 `Errors`、実行時間 `Duration`、同時実行数 `ConcurrentExecutions`）のウィジェットが 2x2 グリッドで自動配置されます。
- アプリケーション内のすべての Lambda 関数が同一グラフ上に色分け表示されます。

### 詳細ウィジェット定義
```ruby
Veltrunode.application "document-converter" do
  dashboard :operations do
    title "Operations Overview"
    period 60 # 集約期間（秒）

    # 個別ウィジェット指定またはカスタマイズ
    invocations stat: "Sum", period: 60
    errors stat: "Sum", title: "Invocation Errors"
    duration stat: "p95"
    concurrent_executions stat: "Maximum"
  end
end
```

## SQS デッドレターキュー監視アラーム (SQS DLQ Message Alarm)

`schedule` ブロック内で `dlq`（または `dead_letter_queue`）を定義する際、`alarm: true` を指定することで、DLQ にメッセージが蓄積されたことを検知する `AWS::CloudWatch::Alarm` リソースを自動生成できます。

```ruby
Veltrunode.application "document-converter" do
  schedule :nightly do
    target :convert
    cron "0 1 * * ? *", timezone: "Asia/Tokyo"
    input source: "nightly"
    retry maximum_attempts: 2, maximum_event_age: 7200

    # 1. 簡易指定（自動生成キュー + 即時アラーム発報）
    dlq :nightly_dlq, alarm: true, topic: ref(:alert_topic)

    # またはブロック構文
    # dlq :nightly_dlq do
    #   alarm true
    #   topic ref(:alert_topic)
    # end
  end
end
```

- **`alarm: true`**: `ApproximateNumberOfMessagesVisible > 0`（即時発報: Period 60秒、EvaluationPeriods 1、Statistic: Maximum）の CloudWatch Alarm を自動展開。
- **`topic`**: アラーム発報時の通知先 SNS トピック ARN または `ref(...)` 参照。
- **統一プレフィックス規約**: 生成されるアラームの `AlarmName` には、スタック名に基づいたプレフィックス `{ 'Fn::Sub' => "${AWS::StackName}-#{LogicalId}" }` が自動適用されます。

## EFS フルマネージドファイルシステム (`managed_file_system`)

アクセスポイントだけでなく、EFS ファイルシステム本体（`AWS::EFS::FileSystem`）、VPC サブネットごとのマウントターゲット（`AWS::EFS::MountTarget`）、および NFS 通信用セキュリティグループ群を一括でコード管理する場合、`managed_file_system` DSL を使用します。

```ruby
Veltrunode.application "stateful-pipeline" do
  managed_file_system :shared_storage do
    vpc_id ref(:vpc_id)
    subnet_ids ["subnet-11112222", ref(:private_subnet_b)]
    local_path "/mnt/shared"
    posix_user uid: 1000, gid: 1000
    root_directory path: "/shared", owner_uid: 1000, owner_gid: 1000, permissions: "0755"
    throughput_mode :elastic
    encrypted true
    deletion_policy :retain
    update_replace_policy :retain
  end

  function :worker do
    handler "worker.handler"
    # vpc_reference を個別指定しなくても、managed_file_system のサブネット・セキュリティグループおよび
    # AccessPoint / MountTarget への DependsOn・IAM 権限が自動的に関連付けられます
    mount :shared_storage
  end
end
```

### パラメータ仕様

- **`vpc_id` / `vpc`**: ファイルシステムおよびセキュリティグループを作成する VPC ID（`vpc-xxxx` または `ref(:vpc_id)`）。指定時は Lambda 用・EFS 用セキュリティグループおよび TCP 2049 ルールが自動生成されます。
- **`subnet_ids` / `subnets`**: `AWS::EFS::MountTarget` を展開するサブネット ID の配列（`subnet-xxxx` または `ref(:subnet_a)`）。指定されたすべてのサブネットに対してマウントターゲットが自動展開されます。
- **`deletion_policy` / `update_replace_policy` / `deletion_protection`**: `AWS::EFS::FileSystem` の削除保護設定。デフォルトで `DeletionPolicy: 'Retain'` および `UpdateReplacePolicy: 'Retain'` が適用され、スタック削除や置換による意図しないデータ消失を防止します（`deletion_protection: false` または `:delete`, `:snapshot` で変更可能）。
- **Lambda 関数との自動関連付け**: `function` 内で `mount :shared_storage` を宣言するだけで、`FileSystemConfigs`、`VpcConfig`（`SubnetIds` / `SecurityGroupIds`）、`DependsOn`（アクセスポイントおよび全マウントターゲット）、および IAM 実行ロール権限が完全自動で配線されます。

## Blue/Green デプロイメント設定 (Blue/Green Deployment)

大規模なデータベースマイグレーションや破壊的変更を伴うリリースにおいて、ダウンタイムや切り戻しリスクを最小化するため、Application レベルで `blue_green` ブロックを定義できます。稼働中（Active）環境を無傷のまま保持しつつ待機（Standby）環境を並行展開し、事前検証（スモークテスト／健全性確認フック）がすべて通過した後にのみトラフィックを切り替え、切り替え完了後に旧環境を自動クリーンアップ（Prune）します。

```ruby
Veltrunode.application "billing-api" do
  aws region: "ap-northeast-1", account: "123456789012"
  stage :prod

  function :api do
    handler "api.handler"
    runtime "ruby3.3"
  end

  function :health do
    handler "health.handler"
    runtime "ruby3.3"
  end

  blue_green do
    # Blue / Green のステージ名構成（省略時は stage に応じて "prod-blue" / "prod-green" を自動導出）
    blue_stage "prod-blue"
    green_stage "prod-green"
    active_stage :blue # 省略時は既存スタックまたは --active-stage オプションから自動検出

    # トラフィック切り替え前に待機環境へ実行する健全性確認フック（スモークテスト）
    health_check do
      http "/health", expect_status: 200, expect_body: { "ok" => true }, retries: 3, interval: 5, timeout: 10
      invoke :health, payload: { check: "db_migration" }, expect_status: 200
      command "bundle exec rspec spec/smoke"
      verify :custom_endpoint_check do |ctx|
        !ctx[:outputs]["ApiEndpoint"].nil?
      end
    end

    # トラフィック切り替え戦略（:alias / :route53 / :api_gateway / :custom）
    traffic_switch strategy: :alias, target_alias: :live, function: :api

    # 切り替え完了後の旧環境自動クリーンアップ（デフォルト: true）
    auto_prune true
    prune_delay_seconds 0
  end
end
```

### 簡易指定・ハッシュ指定

```ruby
Veltrunode.application "orders-api" do
  stage :prod

  # デフォルト構成（prod-blue / prod-green, strategy: :alias, auto_prune: true）
  blue_green true

  # またはハッシュ形式での個別指定
  # blue_green blue_stage: "prod-blue", green_stage: "prod-green", auto_prune: false
end
```

### パラメータ仕様

- **`blue_stage` / `green_stage`**（エイリアス: `blue`, `green`）: Blue 環境および Green 環境のステージ名。省略時はアプリケーションの `stage`（または `stage_prefix`）から `"#{stage}-blue"` / `"#{stage}-green"` が自動構成されます。同一のステージ名は指定できません。
- **`active_stage`**（エイリアス: `active`）: 現在本番トラフィックを処理している環境（`:blue` / `:green`、または対応するステージ名）。省略時はデプロイ実行時に既存スタックまたは CLI オプション `--active-stage` から自動判定され、初回デプロイ時は `:blue` へ展開されます。
- **`health_check`**（エイリアス: `smoke_test`, `pre_switch_hook`, `before_switch`）: トラフィック切り替え前に新展開（Standby）環境に対して実行される検証フック群。以下の 4 種別をサポートし、1 つでも失敗した場合はトラフィック切り替えと旧環境 Prune を即時中止します（診断コード `VLT-CFN-BG-HEALTHCHECK`）。
  - **`http`**: HTTP/HTTPS リクエスト検証。相対パス指定時は新スタックの `Outputs`（`ApiEndpoint` / `HttpApiEndpoint` / `FunctionUrl` 等）と自動結合されます。`method`, `headers`, `body`, `expect_status`（整数/配列/Range）, `expect_body`（文字列/Regexp/JSON Hash）, `retries`, `interval`, `timeout` を指定可能。
  - **`invoke`**（エイリアス: `lambda_invoke`, `function`）: 新環境に展開された Lambda 関数のテスト呼び出し。存在しない関数名を参照した場合は `validate` 時に `VLT-REF-BG-FUNCTION` エラーを報告します。
  - **`command`**（エイリアス: `shell`, `run`）: スモークテスト用シェルコマンドの実行。環境変数 `VELTRUNODE_TARGET_COLOR`, `VELTRUNODE_TARGET_STAGE`, `VELTRUNODE_TARGET_STACK`, `VELTRUNODE_OUTPUTS_JSON` が自動注入されます。
  - **`verify`**（エイリアス: `custom`, `check`）: 任意の Ruby ブロックにデプロイコンテキスト `ctx` を渡して検証を実行。
- **`traffic_switch`**（エイリアス: `switch`, `routing`）: 健全性確認通過後のトラフィック切り替え方式。
  - `strategy: :alias`（デフォルト）: Lambda エイリアス（`target_alias`, デフォルト `'live'`）を新環境バージョンへ更新。
  - `strategy: :route53`: Route53 レコード（`hosted_zone_id`, `record_name` 必須）を新環境エンドポイントへ切り替え。
  - `strategy: :api_gateway`: API Gateway ステージ（`api_gateway_stage`）を新環境へ切り替え。
  - `strategy: :custom`（またはブロック指定）: 任意のカスタム切り替えハンドラを実行。
- **`auto_prune`**（エイリアス: `prune`, `prune_old_environment`）: トラフィック切り替え完了後に旧環境スタックを自動削除するかどうか（デフォルト: `true`）。`retain_previous_stack true` または CLI の `--no-prune` / `--keep-old` で旧環境を保持できます。
- **`prune_delay_seconds`**（エイリアス: `prune_delay`）: トラフィック切り替え完了後、旧環境を削除するまでに待機する猶予秒数（デフォルト: `0`）。

## デプロイライフサイクルフック (Deploy Lifecycle Hooks)

デプロイ前のデータベースマイグレーション実行や、デプロイ後のキャッシュクリア・スモークテスト・異常時の通知処理を宣言的に組み込むため、Application レベルで `hooks` ブロックを定義できます。

```ruby
Veltrunode.application "billing-api" do
  aws region: "ap-northeast-1", account: "123456789012"
  stage :prod

  function :api do
    handler "api.handler"
    runtime "ruby3.3"
  end

  hooks do
    # 1. デプロイ前フック（Change Set 作成・承認後、実行前に起動）
    pre_deploy "bundle exec rails db:migrate",
               name: :db_migrate,
               timeout: 180,
               env: { "MIGRATE_LOCK_TIMEOUT" => "10s" }

    # 2. デプロイ後フック（スタック更新完了後に起動。失敗時は自動ロールバック）
    post_deploy "./scripts/clear_cache.sh", name: :clear_cache
    post_deploy ["./scripts/smoke_test.sh", "--strict"],
                name: :smoke_test,
                timeout: 60,
                rollback_on_failure: true

    # 3. Ruby ブロックによるフック定義
    post_deploy :verify_outputs do |ctx|
      !ctx[:outputs]["ApiEndpoint"].nil?
    end

    # 4. 失敗時フック（フック失敗・スタック更新失敗・ロールバック後に起動）
    on_failure "./scripts/notify_failure.sh", name: :notify_slack

    # post_deploy 失敗時の自動ロールバック制御（デフォルト: true）
    rollback_on_post_deploy_failure true
  end
end
```

### フックイベントと失敗時の挙動

- **`pre_deploy`**（エイリアス: `before_deploy`）: Change Set の作成・保護ステージ承認の直後、かつ Change Set 実行前に起動します。失敗した場合は Change Set を実行せずにデプロイを即時中断し、作成した未使用 Change Set をクリーンアップした上で `on_failure` フックを実行します（診断コード `VLT-CFN-HOOK-FAILED`）。
- **`post_deploy`**（エイリアス: `after_deploy`）: CloudFormation スタックの作成・更新完了と `Outputs` 取得後に起動します。失敗した場合は、`rollback_on_failure`（デフォルト: `true`）および `rollback_on_post_deploy_failure`（デフォルト: `true`）が有効な場合、デプロイ前のテンプレートスナップショット復元（更新時）または新規作成スタック削除（初回作成時）による自動ロールバックを実行し、その後 `on_failure` フックを実行します。
- **`on_failure`**（エイリアス: `after_failure`, `on_error`）: デプロイのいずれかのステップ（`pre_deploy`、Change Set 実行、スタック更新、`post_deploy` 等）が失敗した際に実行されます。

### フックオプション

- **`name`**: フックの表示名・識別名（省略時はコマンドから自動生成）。
- **`timeout`**: 実行タイムアウト秒数（デフォルト: `300` 秒）。超過時は子プロセスへ `SIGTERM` を送信して失敗扱いとします。
- **`working_dir`**（エイリアス: `chdir`, `cwd`）: コマンド実行時の作業ディレクトリ（デフォルト: プロジェクトルート）。
- **`env`**: フック固有の追加環境変数 Hash。
- **`continue_on_error`**: `true` の場合、フック失敗時にデプロイ中断やロールバックを行わず警告（`VLT-CFN-HOOK-WARN`）として続行します（デフォルト: `false`）。
- **`rollback_on_failure`**: `post_deploy` 失敗時にスタックロールバックを行うかどうか（`post_deploy` のデフォルト: `true`）。
- **`stages` / `only` / `except`**: 特定のステージのみ（または除外して）フックを実行するためのフィルタ配列。

### フックへ引き渡される環境変数

各フックの実行プロセス（および Ruby ブロックの `ctx[:env]`）には、以下の実行環境変数が自動的に引き渡されます。

- `VELTRUNODE_APP` / `VELTRUNODE_APPLICATION`: アプリケーション名
- `VELTRUNODE_STAGE`: ステージ名
- `VELTRUNODE_REGION`: AWS リージョン
- `VELTRUNODE_ACCOUNT`: AWS アカウント制約（設定時）
- `VELTRUNODE_STACK_NAME`: CloudFormation スタック名
- `VELTRUNODE_CHANGE_SET_NAME`: CloudFormation 変更セット名
- `VELTRUNODE_HOOK_EVENT`: 実行中のイベント名（`pre_deploy` / `post_deploy` / `on_failure`）
- `VELTRUNODE_HOOK_NAME`: 実行中のフック名
- `VELTRUNODE_SOURCE_DIR`: プロジェクトソースディレクトリ
- `VELTRUNODE_TEMPLATE_PATH` / `VELTRUNODE_MANIFEST_PATH`: ビルド済みテンプレート・マニフェストパス
- `VELTRUNODE_CHANGES_COUNT`: Change Set 内の変更リソース数
- `VELTRUNODE_STACK_OUTPUTS_JSON`: スタック `Outputs` の JSON 文字列（`post_deploy` 等）
- `VELTRUNODE_DEPLOY_STATUS`: デプロイステータス（`deploying` / `succeeded` / `failed`）
- `VELTRUNODE_FAILURE_REASON` / `VELTRUNODE_FAILED_STEP` / `VELTRUNODE_ROLLBACK_PERFORMED`: 失敗理由・失敗ステップ・ロールバック実施有無（`on_failure` 時）

## シークレットおよびパラメータの動的参照 (`secret` / `parameter`)

API キーやデータベースパスワード等の機密情報をソースコードや CloudFormation テンプレートへ直接埋め込まず、AWS Secrets Manager や SSM Parameter Store から安全に取得するための DSL ヘルパー `secret(...)` / `parameter(...)` / `secure_parameter(...)` を提供します。

```ruby
Veltrunode.application "secure-api" do
  aws region: "ap-northeast-1", account: "123456789012"
  stage :prod

  defaults do
    logs retention_days: 30
    env SHARED_ENDPOINT: parameter("/app/shared/endpoint")
  end

  # function の env: キーワード引数またはブロック内 env / environment で指定可能
  function :api, env: {
    DB_PASS: secret("/app/db/password"),
    DB_USER: secret("/app/db/credentials", key: "username", version_stage: "AWSCURRENT"),
    API_TOKEN: parameter("/app/api/token", secure: true, version: 1, kms_key: "alias/app-secrets")
  } do
    handler "functions/api.handler"
    runtime "ruby3.3"
    env FEATURE_FLAG: parameter("/app/feature/new_ui")
  end
end
```

### 動的参照ヘルパー仕様

| ヘルパー | 展開される CloudFormation 動的参照 | 自動付与される最小 IAM 権限 |
| :--- | :--- | :--- |
| `secret(id)` | `{{resolve:secretsmanager:<id>}}` | `secretsmanager:GetSecretValue`（対象シークレット ARN のみ） |
| `secret(id, key:, version_stage:, version_id:)` | `{{resolve:secretsmanager:<id>:SecretString:<key>:<stage>:<ver>}}` | `secretsmanager:GetSecretValue`（対象シークレット ARN のみ） |
| `parameter(name, version:)` | `{{resolve:ssm:<name>}}` / `{{resolve:ssm:<name>:<version>}}` | `ssm:GetParameter`（対象パラメータ ARN のみ） |
| `parameter(name, secure: true)` / `secure_parameter(name)` | `{{resolve:ssm-secure:<name>}}` | `ssm:GetParameter`（対象パラメータ ARN のみ） |
| `kms_key:` / `kms_key_id:` 指定時（任意） | 上記と同様 | 上記に加え `kms:Decrypt`（対象 KMS キー ARN のみ） |

> 従来のホスト環境変数読み取り `env("VAR_NAME", secret: true)`（`SecretValue`）は引き続き互換サポートされており、生の機密値がテンプレートへ埋め込まれるのを防ぎます。

## Language Server Protocol (LSP) によるエディタ支援

VS Code 以外の任意のエディタ（Neovim、IntelliJ IDEA / RubyMine (LSP4IJ)、Helix、Zed、Emacs 等）で `Veltrunodefile` を編集する際にリアルタイム診断・入力補完・ホバー解説・定義ジャンプを利用できるよう、標準 stdio JSON-RPC 2.0 対応の LSP 3.17 サーバー（`veltrunode lsp`）を内蔵しています。

### サポートする LSP 機能

| LSP メソッド | 機能概要 |
| :--- | :--- |
| **`textDocument/diagnostic`** / **`textDocument/publishDiagnostics`** | 編集中の `Veltrunodefile` に対し、Ruby 構文エラー（`VLT-DSL-SYNTAX`）・不明な DSL メソッド（`VLT-DSL-001`）・未解決リソース参照（`VLT-REF-*`）・循環依存（`VLT-GRAPH-*`）および `Veltrunode::Validation::Engine` の全診断をリアルタイム通知 |
| **`textDocument/completion`** | ブロックのスコープ（`application` / `function` / `layer` / `efs_mount` / `schedule` / `http_api` / `hooks` 等）に応じた DSL キーワード・スニペット補完、列挙値補完（`:arm64` / `:x86_64`, ランタイム等）、および定義済みリソース参照（`attach_layer :...`, `mount :...`, `target :...`, `to: :...`, `depends_on: :...`）の動的補完 |
| **`textDocument/hover`** | DSL キーワードのシグネチャ・説明・コード例、および参照シンボル（`:runtime_gems`, `:workspace`, `:convert` 等）の定義行・定義ブロック抜粋を Markdown 形式で表示 |
| **`textDocument/definition`** | `attach_layer`・`mount`・`target`・`to:`・`depends_on:` 等のシンボル参照から対応する定義行へ即座に定義ジャンプ |
| **`textDocument/documentSymbol`** | `application` / `function` / `layer` / `efs_mount` / `schedule` / `http_api` / `rest_api` / `stack` のアウトライン・パンくずリスト表示 |

### 主なエディタでの設定例

#### Neovim (`nvim-lspconfig` / Lua)
```lua
vim.api.nvim_create_autocmd({ 'BufRead', 'BufNewFile' }, {
  pattern = 'Veltrunodefile',
  callback = function()
    vim.lsp.start({
      name = 'veltrunode-lsp',
      cmd = { 'veltrunode', 'lsp', '--stdio' },
      root_dir = vim.fs.dirname(vim.fs.find({ 'Veltrunodefile', '.git' }, { upward = true })[1]),
    })
  end,
})
```

#### IntelliJ IDEA / RubyMine (`LSP4IJ` プラグイン)
- **Server Command**: `veltrunode lsp --stdio`
- **File Name Pattern**: `Veltrunodefile`

## エスケープハッチ (Escape Hatch)

初期フェーズ以降に、管理された `cloudformation_patch` 機能が導入される予定です（設計方針の詳細は [ADR-0003](adr/0003-cloudformation-patch-escape-hatch.md) を参照）。これは、既存の論理リソースをターゲットにし、スキーマ検証およびセキュリティポリシー検証を通過する必要があります。テンプレート全体の任意の置き換えはサポートされません。
