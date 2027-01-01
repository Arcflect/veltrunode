# エラーおよび診断カタログ (Error and Diagnostic Catalog)

本ツールで使用される永続的なエラーコードは、`VLT-<分類>-<識別番号>` の形式を採用します。

## エラーコードの例 (Examples)

- **VLT-DSL-001**: 不明な DSL メソッド (unknown DSL method)
- **VLT-DSL-SNAPSTART-RUNTIME**: SnapStart 非対応ランタイムまたはコンテナイメージ指定の警告 (SnapStart enabled on unsupported runtime or container image function)
- **VLT-DSL-SNAPSTART-INCOMPATIBLE**: SnapStart と非互換な機能（EFS マウント / 512 MB 超のエフェメラルストレージ）併用の警告 (SnapStart combined with incompatible Lambda feature)
- **VLT-REF-001**: 未解決のシンボリック参照 (unresolved symbolic reference)
- **VLT-GRAPH-001**: 循環依存関係の検出 (dependency cycle)
- **VLT-BUILD-001**: ネイティブビルドの失敗 (native build failed)
- **VLT-BUILD-SECRET-WARN**: 機密情報ファイルの検出警告 (possible secret file or high-entropy string detected)
- **VLT-BUILD-SBOM-VULN**: SBOM 脆弱性スキャン（`veltrunode scan`）での閾値以上（Critical / High 等）の CVE 検出エラー (blocking CVE vulnerability detected in SBOM above configured `--fail-on` threshold)
- **VLT-LAYER-001**: 互換性のないアーキテクチャ (incompatible architecture)
- **VLT-SCHED-001**: 無効なスケジュール式 (invalid schedule expression)
- **VLT-SCHED-002**: ステージポリシーによるDLQ未設定の拒否 (missing DLQ required by stage policy)
- **VLT-LOG-001**: ステージポリシーによるログ保持期間未設定の拒否 (missing log retention required by stage policy)
- **VLT-ALARM-001**: 無効なアラーム設定 (invalid alarm configuration: metric, threshold, period, etc.)
- **VLT-ALARM-002**: 未知のアラームプリセット指定 (unknown alarm preset)
- **VLT-EFS-001**: EFSアクセスポイントが見つからない (access point not found)
- **VLT-EFS-2049-INGRESS**: NFS インバウンド設定不足 (missing NFS ingress)
- **VLT-EFS-2049-EGRESS**: NFS アウトバウンド設定不足 (missing NFS egress)
- **VLT-EFS-SINGLE-AZ**: 単一 AZ のみの EFS マウントターゲット構成に対する冗長性警告 (EFS mount target deployed in a single Availability Zone)
- **VLT-EFS-AZ-DEGRADED**: 一部 AZ の EFS マウントターゲット障害検知・健全 AZ へのフェイルオーバー警告 (EFS mount target degraded in one or more AZs with surviving healthy AZs)
- **VLT-EFS-AZ-OUTAGE**: 全 AZ の EFS マウントターゲット利用不可またはリトライ枯渇エラー (all EFS mount targets unavailable across Lambda AZs or failover retries exhausted)
- **VLT-AWS-AUTH-001**: AWS認証またはSTS接続の失敗 (AWS authentication / STS connection failed)
- **VLT-AWS-ACCOUNT-001**: AWSアカウント情報の不整合 (account mismatch)
- **VLT-AWS-ACCOUNT-002**: 本番ステージまたはデプロイ時のAWSアカウント制約未設定の警告 (missing account constraint in production stage or deployment)
- **VLT-AWS-REGION-001**: AWSリージョン設定の不整合 (region mismatch)
- **VLT-AWS-GRAVITON-001**: x86_64 vs Graviton (arm64) ベンチマーク実行エラー (dual-architecture benchmark execution failed)
- **VLT-AWS-GRAVITON-002**: x86_64 または arm64 ベンチマークの全試行失敗 (all invocations failed on one or both architectures)
- **VLT-AWS-GRAVITON-LAYER**: Graviton (arm64) 移行時のネイティブ Layer 互換性注意警告 (attached layers may require arm64 rebuild)
- **VLT-AWS-GRAVITON-CLEANUP**: 一時ベンチマーク関数の削除失敗警告 (failed to delete temporary benchmark Lambda function)
- **VLT-AWS-COST-PRICING**: AWS Pricing API 呼び出し失敗またはクライアント未利用時の静的料金表フォールバック警告 (AWS Pricing API query failed or unavailable; fell back to built-in static regional pricing catalog)
- **VLT-AWS-COST-BASELINE**: `--base-ref` で指定した Git ベースライン `Veltrunodefile` の取得または解析失敗警告 (failed to load or parse baseline Veltrunodefile from git ref; cost diff skipped)
- **VLT-AWS-VPC-SUBNET**: Lambda 配置サブネットの未存在・非 available・VPC 不一致 (subnet unavailable or VPC mismatch)
- **VLT-AWS-VPC-SINGLE-AZ**: Lambda 配置サブネットが単一 AZ のみであることの警告 (subnets span only a single AZ)
- **VLT-AWS-VPC-ROUTE-BLACKHOLE**: サブネットのルートテーブルにブラックホールルートが存在 (blackhole route detected)
- **VLT-AWS-VPC-ROUTE-IGW**: Lambda サブネットが IGW (`0.0.0.0/0 -> igw-*`) へ直接ルーティングされている構成異常 (Lambda placed in public subnet with direct IGW route)
- **VLT-AWS-VPC-ROUTE-MISMATCH**: Lambda 配置サブネット間でルートテーブル構成が不整合 (inconsistent route tables across Lambda subnets)
- **VLT-AWS-VPC-PEERING**: VPC ピアリングの非 active 状態・DNS 解決無効・宛先 CIDR 経路欠落 (VPC peering status, DNS, or route issue)
- **VLT-AWS-VPC-TGW**: Transit Gateway アタッチメント非 available または宛先 CIDR 経路欠落 (Transit Gateway attachment or route issue)
- **VLT-AWS-VPC-ENDPOINT-MISSING**: 必要な VPC エンドポイント（S3 / ECR / CloudWatch Logs 等）の未存在または非 available (required VPC endpoint missing or unavailable)
- **VLT-AWS-VPC-ENDPOINT-ROUTE**: Gateway VPC エンドポイントへのルートテーブル紐付け漏れ (Gateway VPC endpoint missing route table association)
- **VLT-AWS-VPC-ENDPOINT-DNS**: Interface VPC エンドポイントの Private DNS 無効 (PrivateLink interface endpoint has private DNS disabled)
- **VLT-AWS-VPC-DNS-ATTRIBUTE**: VPC の `enableDnsSupport` または `enableDnsHostnames` 無効 (VPC DNS attribute disabled)
- **VLT-AWS-VPC-DNS-ZONE**: Route 53 Private Hosted Zone の VPC 未関連付け (Private Hosted Zone not associated with VPC)
- **VLT-AWS-VPC-DNS-RESOLVE**: プライベート DNS ホスト名の名前解決失敗 (private DNS hostname resolution failed)
- **VLT-IAM-001**: ステージポリシーによるワイルドカード指定の拒否 (wildcard denied by stage policy)
- **VLT-IAM-002**: ステージポリシーによるパブリックストレージ設定の拒否 (public storage denied by stage policy)
- **VLT-IAM-MISSING-ACTION**: ソースコード静的解析で検出された AWS SDK 呼び出しに対する IAM 権限不足の警告 (required IAM action detected in source code is missing from function policy)
- **VLT-IAM-EXCESSIVE-ACTION**: ソースコード静的解析に基づく過剰または未使用 IAM 権限（`s3:*` 等）の警告 (overly broad wildcard or unused IAM action granted to function)
- **VLT-IAM-SCP-REGION**: 組織 SCP ガードレールによる禁止リージョンまたは許可外リージョンの拒否 (region violates organization SCP guardrail)
- **VLT-IAM-SCP-TAG**: 組織 SCP ガードレールによる必須タグ欠落または不正値の拒否 (required tag missing or non-compliant under organization guardrail)
- **VLT-IAM-SCP-RESOURCE**: 組織 SCP ガードレールによる禁止リソース種別の拒否 (prohibited CloudFormation resource type detected by organization guardrail)
- **VLT-IAM-SCP-ACTION**: 組織 SCP ガードレールによる禁止 IAM アクションの拒否 (prohibited IAM action detected by organization guardrail)
- **VLT-IAM-SCP-ACCOUNT**: 組織 SCP ガードレールによる許可外 AWS アカウントの拒否 (account violates organization guardrail)
- **VLT-IAM-SCP-RUNTIME**: 組織 SCP ガードレールによる許可外ランタイムの拒否 (runtime violates organization guardrail)
- **VLT-IAM-SCP-FILE**: 組織 SCP ガードレール定義ファイルの読み込み・構文エラー (failed to load or parse organization guardrail policy file)
- **VLT-CFN-001**: 変更セット（Change Set）の作成失敗 (change set creation failed)
- **VLT-CFN-ROLLBACK**: スタック更新失敗・ロールバックの検出 (stack update failed / rollback triggered)
- **VLT-CFN-ROLLBACK-IAM**: IAM権限不足によるロールバック (rollback caused by IAM permission denied)
- **VLT-CFN-ROLLBACK-LIMIT**: リソース制限またはクォータ超過によるロールバック (rollback caused by resource limit or quota exceeded)
- **VLT-CFN-ROLLBACK-EXISTS**: リソース重複・競合によるロールバック (rollback caused by resource already exists / conflict)
- **VLT-CFN-ROLLBACK-CONFIG**: 無効な設定・パラメータによるロールバック (rollback caused by invalid resource configuration)
- **VLT-CFN-ROLLBACK-NOTIFY-FAILED**: ロールバック通知の配信失敗警告 (failed to deliver rollback notification via Webhook / SNS / command / callback)

## 診断情報の構造

出力される各診断情報には、エラーコード、重要度（Severity）、概要、エビデンス（検証データ）、影響を受ける定義ファイルのパス、推奨されるアクション、および任意の AWS リソース識別子（ARNなど）が含まれます。エラーメッセージのテキスト表現は本プロジェクト独自のものであり、他のいかなるフレームワークの表現や言い回しも模倣してはなりません。

## ロールバック自動診断と通知 (Rollback Diagnosis & Alerting)

デプロイ中に CloudFormation スタックのロールバックまたは `post_deploy` フック失敗による自動ロールバックが発生した場合、Veltrunode は失敗イベントから根本原因を自動抽出し、構造化された診断レポート（`Veltrunode::AWS::RollbackReport`）を生成して外部チャネルへ通知できます。

### 1. 根本原因の自動抽出

`Veltrunode::AWS::RollbackDiagnoser.analyze` は、CloudFormation の失敗イベント群からカスケード的なキャンセルメッセージ（`Resource creation cancelled` 等）を除外し、最初に失敗した根本原因リソース（`RollbackRootCause`）を抽出して以下のカテゴリへ自動分類します。

| エラーコード | カテゴリ | 主な原因例 |
|---|---|---|
| `VLT-CFN-ROLLBACK-IAM` | `iam_permission_denied` | `AccessDenied`, `is not authorized to perform` 等の IAM 権限不足 |
| `VLT-CFN-ROLLBACK-LIMIT` | `resource_limit_exceeded` | `LimitExceeded`, `QuotaExceeded`, `Rate exceeded` 等のサービスクォータ超過 |
| `VLT-CFN-ROLLBACK-EXISTS` | `resource_conflict` | `AlreadyExists`, 同名リソースの衝突 |
| `VLT-CFN-ROLLBACK-CONFIG` | `invalid_configuration` | 無効なパラメータ・プロパティ・メモリ/タイムアウト設定不備 |
| `VLT-CFN-ROLLBACK` | `general_failure` | 上記以外の一般的なロールバックおよび `post_deploy` フック失敗によるロールバック |

### 2. 通知用 JSON ペイロード

`RollbackReport#to_notification_payload(format:)` および `RollbackReport#to_notification_json(format:)` は、通知先に応じて 4 つのフォーマット（`:generic`, `:slack`, `:discord`, `:sns`）を生成します。

#### `:generic`（標準 Webhook JSON ペイロード）

```json
{
  "schema_version": "1.0",
  "event": "veltrunode.deploy.rollback",
  "severity": "error",
  "occurred_at": "2026-12-11T14:30:00Z",
  "application": "billing-api",
  "stage": "prod",
  "region": "ap-northeast-1",
  "stack_name": "billing-api-prod",
  "trigger": "UPDATE_ROLLBACK_COMPLETE",
  "summary": "Stack 'billing-api-prod' rolled back: Resource 'ApiFunction' (AWS::Lambda::Function) failed: User is not authorized to perform: iam:PassRole",
  "root_cause": {
    "logical_resource_id": "ApiFunction",
    "resource_type": "AWS::Lambda::Function",
    "resource_status": "UPDATE_FAILED",
    "error_message": "User is not authorized to perform: iam:PassRole",
    "code": "VLT-CFN-ROLLBACK-IAM",
    "category": "iam_permission_denied",
    "suggested_action": "..."
  },
  "root_causes": [ ... ],
  "diagnostics": [ ... ],
  "recent_events": [ ... ]
}
```

- `:slack`: Slack Incoming Webhook（`text` + `attachments` フィールド構造）形式を自動生成します。URL に `hooks.slack.com` が含まれる場合は自動的に選択されます。
- `:discord`: Discord Webhook（`content` + `embeds`）形式を自動生成します。URL に `discord.com/api/webhooks` 等が含まれる場合は自動的に選択されます。
- `:sns`: Amazon SNS `publish` API 互換の `subject`（最大 100 文字）・`message`（`:generic` JSON 文字列）・`message_attributes`（`event`, `stack_name`, `trigger`, `stage`, `error_code`, `category`）を生成します。

### 3. `on_rollback` コールバックと通知チャネル設定

#### Veltrunodefile DSL での定義

```ruby
Veltrunode.application('billing-api') do
  aws region: 'ap-northeast-1'
  stage :prod

  on_rollback do
    slack 'https://hooks.slack.com/services/T000/B000/XXX', stages: [:prod]
    webhook 'https://ops.example.com/webhooks/veltrunode',
            headers: { 'X-Alert-Token' => env('ALERT_TOKEN') }
    sns 'arn:aws:sns:ap-northeast-1:123456789012:deploy-alerts',
        subject: '[PROD] Veltrunode Rollback Alert'
    command './scripts/notify_incident.sh'
    notify do |report, _payload|
      warn "Rollback detected on #{report.stack_name}: #{report.primary_cause&.error_message}"
    end
  end
end
```

#### CLI オプションでの一時指定

```bash
veltrunode deploy \
  --stage prod \
  --rollback-webhook https://hooks.slack.com/services/T000/B000/XXX \
  --rollback-sns arn:aws:sns:ap-northeast-1:123456789012:deploy-alerts
```

`--format json` 指定時には、エラーレスポンスの `data.rollback_report` および `data.rollback_notifications` に診断レポートと配信結果が含まれます。

#### Ruby API からの `on_rollback` コールバック指定

```ruby
Veltrunode::Deploy::Pipeline.execute(
  application,
  on_rollback: ->(report, payload) { MyIncidentTracker.report(report, payload) }
)
```

### 4. 通知配信失敗時の挙動

Webhook のタイムアウトや SNS の権限エラー等により通知配信が失敗しても、元のロールバックエラーや診断情報は隠蔽されません。失敗したターゲットごとに警告診断 `VLT-CFN-ROLLBACK-NOTIFY-FAILED` を追加し、残りの通知ターゲットの配信を継続します。
