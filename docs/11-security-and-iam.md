# セキュリティと IAM (Security and IAM)

## 設計原則 (Principles)

- デフォルトで最小特権（least privilege）を適用します。
- 具体的な ARN を生成できる箇所では、リソース指定へのワイルドカード（`*`）の使用を避けます。
- Lambda 実行ロールと Scheduler 呼び出しロールを明確に分離します。
- 付与されるすべての権限は、plan（計画）およびマニフェストファイルにて視認可能な状態にします。
- 本番ステージのポリシーでは、アクションに対するワイルドカードの指定、パブリックストレージの使用、ログ保持期間の設定漏れ、および DLQ の未設定に対して拒否（エラー）を設定できます。

## ステージポリシーと本番ポリシーパック (Stage Policies & Production Policy Pack)

ステージ（`production`, `staging` 等）に応じて厳格なセキュリティ要件を強制するための `StagePolicy` および組み込みの **本番ポリシーパック (Production Policy Pack)** を提供します。
`production`（または `prod`）ステージでは、デフォルトで本番ポリシーパックが自動適用され、セキュリティのベストプラクティスが強制されます。

バリデーションフェーズにおいてポリシー違反が検出された場合、エラー Diagnostic（`VLT-IAM-001`, `VLT-IAM-002`, `VLT-SCHED-002`, `VLT-LOG-001` 等）および明確な修正ガイド（`Suggested action`）が出力され、CLI は終了コード `8`（`EXIT_POLICY_VIOLATION`）で安全に停止します。

### 本番ポリシーパック (Production Policy Pack) のルール一覧

本番ポリシーパックでは、以下の4つのセキュリティルールがデフォルトで有効化（`true`）されます。

| ルール名 | 設定型 | デフォルト（production） | 説明 | 違反時コード | 修正ガイドの例 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `deny_wildcard_actions` | boolean | `true` | IAM アクションに対するワイルドカード（`*`, `:*`）の指定を拒否します | `VLT-IAM-001` | 明示的な IAM アクションを指定する |
| `require_dlq` | boolean | `true` | すべてのスケジュール定義に対して DLQ（デッドレターキュー）の指定を必須とします | `VLT-SCHED-002` | スケジュールに `dlq`（SQS キュー ARN）を設定する |
| `require_log_retention` | boolean | `true` | CloudWatch Logs のログ保持期間（`retention_days`）の設定を必須とします | `VLT-LOG-001` | defaults に `logs retention_days: 30` 等を指定する |
| `deny_public_storage` | boolean | `true` | S3 等のストレージ定義におけるパブリックアクセス設定を拒否します | `VLT-IAM-002` | ストレージのケーパビリティからパブリックアクセス設定を削除する |

### DSL での設定例

#### 1. 本番ステージでのデフォルト適用（追加設定不要）

`stage "production"` を指定するだけで、本番ポリシーパックが自動的に有効になります。

```ruby
Veltrunode.application "my-secure-app" do
  stage "production"
  account_constraint "123456789012"
  region "ap-northeast-1"

  # defaults でログ保持期間を設定（require_log_retention 準拠）
  defaults do
    logs retention_days: 30
  end
end
```

#### 2. ポリシーパックの明示的指定とカスタマイズ (`policy_pack`)

別のステージに本番ポリシーパックを適用したり、特定のルールのみをオーバーライド（例外許可）できます。

```ruby
Veltrunode.application "staging-secure-app" do
  stage "staging"

  # staging 環境に本番ポリシーパックを適用しつつ、パブリックストレージのみ例外許可
  policy_pack :production do
    deny_public_storage false
  end
end
```

#### 3. カスタムポリシーの定義 (`stage_policy` / `custom_policy`)

ステージごとに独自のポリシールールを定義することも可能です。

```ruby
Veltrunode.application "custom-app" do
  stage "qa"

  stage_policy :qa do
    deny_wildcard_actions true
    require_log_retention true
  end
end
```

## 組織 SCP ガードレールと CI 自動ゲート (Organization SCP Guardrails & CI Gate)

AWS Organizations のサービスコントロールポリシー（SCP）で禁止されているリージョンやリソース種別、または組織標準の必須タグをデプロイ前にローカルおよび CI パイプラインで自動検証できます。ガードレール違反は `policy_violation: true` のエラー診断として出力され、CLI は終了コード `8`（`EXIT_POLICY_VIOLATION`）で安全に停止します。

### 1. ガードレール定義ファイルの形式

Veltrunode 独自の YAML / JSON 形式に加え、AWS Organizations からエクスポートした **ネイティブ SCP JSON**（`Version` / `Statement`）もそのまま読み込めます。

#### YAML 形式（例: `.veltrunode/guardrails.yml`）

```yaml
version: "1.0"
name: "acme-org-scp-guardrails"
enforcement: error # error (デフォルト) | warning

# 許可リージョン / 禁止リージョン
allowed_regions:
  - ap-northeast-1
  - ap-northeast-3

# 必須タグ（キー必須・許可値リスト・正規表現パターン対応）
required_tags:
  - Owner
  - key: CostCenter
    pattern: "^CC-[0-9]{4}$"
  - key: Environment
    allowed_values: [dev, staging, prod, production]

# 禁止リソース種別（CloudFormation Type、ワイルドカード、短縮名 efs / function_url 等対応）
denied_resources:
  - AWS::Lambda::Url
  - AWS::EFS::*

# 禁止 IAM アクション・許可アカウント・許可ランタイム（任意）
denied_actions:
  - "iam:*"
  - "s3:DeleteBucket"
allowed_accounts:
  - "123456789012"
allowed_runtimes:
  - ruby3.3
  - python3.12
  - nodejs20.x
```

### 2. 読み込み優先順位と適用方法

1. **CLI オプション**: `veltrunode validate --guardrails path/to/guardrails.yml`（エイリアス `--scp`）
2. **環境変数**: `VELTRUNODE_GUARDRAILS_FILE`（または `VELTRUNODE_SCP_FILE`）
3. **Veltrunodefile DSL**:
   ```ruby
   Veltrunode.application 'orders-api' do
     aws region: 'ap-northeast-1', account: '123456789012'
     tags Owner: 'platform-team', CostCenter: 'CC-1001', Environment: 'prod'

     # 外部ファイル指定、またはインラインブロック指定が可能
     guardrails '.veltrunode/guardrails.yml'
   end
   ```
4. **プロジェクト既定ファイルの自動検出**: `.veltrunode/guardrails.yml`（`.yaml` / `.json`）または `veltrunode-guardrails.yml` が存在すれば `veltrunode validate` / `plan` / `build` / `deploy` で自動的に適用されます。

### 3. コンプライアンス違反エラーコード一覧

| エラーコード | 検証対象 | 終了コード | 修正ガイドの例 |
| :--- | :--- | :--- | :--- |
| `VLT-IAM-SCP-REGION` | 許可リージョン外 / 禁止リージョン指定 | `8` | `aws region:` を許可リージョンへ変更する |
| `VLT-IAM-SCP-TAG` | 必須タグ欠落 / 許可値・パターン不一致 | `8` | `tags` または `defaults { tags ... }` に必須タグを定義する |
| `VLT-IAM-SCP-RESOURCE` | 禁止された CloudFormation リソース種別の使用 | `8` | 該当リソース定義を削除または代替構成へ変更する |
| `VLT-IAM-SCP-ACTION` | SCP で禁止された IAM アクションの付与 | `8` | `permit` ブロックから禁止アクションを削除する |
| `VLT-IAM-SCP-ACCOUNT` | 許可アカウント外の `account_constraint` | `8` | 承認済みアカウント ID を `aws account:` に設定する |
| `VLT-IAM-SCP-RUNTIME` | 許可されていないランタイムの指定 | `8` | 承認済みランタイムへ更新する |
| `VLT-IAM-SCP-FILE` | ガードレール定義ファイルの未存在・構文エラー | `8` | ファイルパスや YAML/JSON 構文を修正する |

### 4. CLI コマンドと CI パイプライン自動ゲートチェック

```bash
# スターター用ガードレールファイルを生成
veltrunode guardrails init

# 組織ガードレール単体でのコンプライアンスチェック
veltrunode guardrails check --guardrails .veltrunode/guardrails.yml

# validate 時に組織ガードレールを含めて一括検証（違反時は終了コード 8 で停止）
veltrunode validate --guardrails org-scp.json --format json
```

GitHub Actions 等の CI パイプラインでは、`VELTRUNODE_GUARDRAILS_FILE` または `--guardrails` を指定して Pull Request 時に自動でゲートチェックを実行できます。

```yaml
jobs:
  compliance-gate:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with:
          ruby-version: '3.3'
          bundler-cache: true
      - name: Organization SCP Guardrail Gate
        env:
          VELTRUNODE_GUARDRAILS_FILE: .veltrunode/guardrails.yml
        run: bundle exec veltrunode validate --format json
```

## セキュリティコンプライアンス監査＆レポート (CIS AWS Foundations Benchmark / PCI-DSS)

金融・医療などの規制業界向けに、生成された CloudFormation テンプレート（または任意の YAML/JSON テンプレートファイル）が **CIS AWS Foundations Benchmark v3.0** および **PCI-DSS v4.0** の主要セキュリティ要件に適合しているかを自動検証し、監査証跡としてそのまま提出可能な **Markdown / PDF 監査レポート** を出力できます（`Veltrunode::Compliance::Auditor` / `MarkdownReporter` / `PdfReporter`）。

### 1. 検証対象コントロール一覧

| ドメイン | ルール ID | 対象基準 | 検証内容 |
| :--- | :--- | :--- | :--- |
| **暗号化 (Encryption)** | `COMP-ENC-001`〜`004` | CIS 2.1.1, 2.2.1, 2.4 / PCI-DSS 3.5.1 | EFS 静止時暗号化・CMK、S3 サーバーサイド暗号化（SSE）、SQS/SNS KMS 暗号化、Lambda 環境変数の平文シークレット検知・KMS 暗号化 |
| **ログ保存 (Logging & Retention)** | `COMP-LOG-001`〜`004` | CIS 3.1〜3.4 / PCI-DSS 10.2, 10.5.1 | CloudWatch LogGroup 保持期間設定（PCI-DSS 推奨 90 日以上）・KMS 暗号化、Lambda 対応 LogGroup の明示定義、API Gateway アクセスログ有効化 |
| **最小権限 (Least Privilege IAM)** | `COMP-IAM-001`〜`004` | CIS 1.16 / PCI-DSS 7.2.1, 7.2.2 | IAM ポリシーのワイルドカードアクション（`*`, `service:*`）禁止、管理者管理ポリシー（`AdministratorAccess` 等）禁止、Trust Policy 無制限 Principal 禁止、`iam:PassRole` / 書き込み系の `Resource: '*'` 制限 |
| **パブリックアクセス遮断 (Public Access)** | `COMP-PUB-001`〜`004` | CIS 2.1.5, 5.1, 5.2 / PCI-DSS 1.2.1, 1.3.1 | S3 `PublicAccessBlockConfiguration` 全 4 項目有効化・パブリック ACL 禁止、Security Group の `0.0.0.0/0` / `::/0` 管理ポート開放禁止、Lambda Function URL 無認証公開 (`AuthType: NONE`)・無制限 Permission 禁止、SQS/SNS パブリックポリシー禁止 |

すべての指摘事項（`FAIL` / `WARN`）には、Veltrunodefile DSL や CloudFormation プロパティに対する **具体的な修正サジェスト（Remediation）** および `VLT-IAM-COMP-*` 診断コードが付与されます。また、合格項目（`PASS`）も監査証跡テーブルとしてレポートへ記録されます。

### 2. CLI コマンドと Markdown / PDF 監査レポート出力

```bash
# Veltrunodefile をコンパイルし CIS + PCI-DSS でコンプライアンスチェックを実行
veltrunode compliance check

# Markdown 形式の監査レポートをファイル出力
veltrunode compliance report --standard all --output build/compliance-report.md

# PDF 形式の監査レポートをファイル出力（外部ツール不要のネイティブ PDF 1.4 生成）
veltrunode compliance report --standard pci-dss --output build/pci-dss-audit.pdf

# 既存の CloudFormation テンプレートファイルを直接監査（警告も失敗扱いにする --strict）
veltrunode compliance check --template build/template.yml --strict --format json
```

違反が検出された場合は、指定された `--output` パスへ監査レポート（Markdown / PDF / JSON）を書き出した上で、CLI が終了コード `8`（`EXIT_POLICY_VIOLATION`）で終了します。

## ケーパビリティの展開 (Capability Expansion)

高水準の「ケーパビリティ」は、設定の利便性を高めるための宣言であり、背後で隠された独自の魔法ではありません。各ケーパビリティは、生成された出力ファイル内にドキュメント化されているバージョン管理されたマッピングルールに従って展開されます。必要に応じて、ユーザーは明示的な IAM アクションを直接指定することもできます。

## IAM 最小権限の自動推論 (Automatic IAM Least-Privilege Inference)

開発者が過剰な権限（`s3:*` 等）を誤って付与することや、逆に実行時 `AccessDeniedException` を引き起こす権限不足を防ぐため、Veltrunode は Lambda 関数のソースコード（Ruby / Python / JavaScript・TypeScript）を静的解析し、呼び出している AWS SDK メソッドから最小限の IAM Action を自動推論します。

### 1. 対応ランタイム・AWS SDK

| 言語 / ランタイム | 静的解析対象 | 検出例 |
|---|---|---|
| **Ruby** (`ruby3.x`) | `aws-sdk-*` (`Aws::S3::Client`, `Aws::S3::Resource`, `Aws::DynamoDB::Client`, `Aws::SQS::Client`, `Aws::SNS::Client`, `Aws::SSM::Client`, `Aws::SecretsManager::Client`, `Aws::KMS::Client` 等) および `require_relative` 依存ファイル | `s3.get_object(...)` → `s3:GetObject`<br>`s3.put_object(...)` → `s3:PutObject` |
| **Python** (`python3.x`) | `boto3.client(...)`, `boto3.resource(...)`, `boto3.Session`, `Table` / `Bucket` / `Object` および相対インポート | `s3.get_object(...)` → `s3:GetObject`<br>`table.put_item(...)` → `dynamodb:PutItem` |
| **JavaScript / TypeScript** (`nodejs*`) | AWS SDK v3 (`@aws-sdk/client-*`, `@aws-sdk/lib-dynamodb` の `*Command` クラス) および AWS SDK v2 (`AWS.S3`, `AWS.DynamoDB.DocumentClient`)、相対 `import` / `require` | `new GetObjectCommand(...)` → `s3:GetObject`<br>`new PutCommand(...)` → `dynamodb:PutItem` |

リテラル文字列で S3 バケット名や DynamoDB テーブル名等が明示されている場合、可能な範囲でリソース ARN（例: `arn:aws:s3:::my-bucket/*`、`arn:aws:s3:::my-bucket`）まで最小スコープに絞り込みます。動的変数（環境変数等）が含まれる場合は安全のため `*` にフォールバックします（アクションは常に具体名のみを生成）。

### 2. 最小権限 IAM Policy の自動生成（DSL）

`infer_permissions true`（エイリアス: `least_privilege true` / `auto_iam true` / `permit { auto_infer }`）を指定すると、ビルド・コンパイル時にソースコードから検出されたアクションのみを含む IAM Policy が `AWS::IAM::Role` へ自動生成されます。

```ruby
Veltrunode.application('billing-worker') do
  aws region: 'ap-northeast-1', account: '123456789012'
  stage :prod

  # アプリ全体のデフォルトとして有効化することも可能
  defaults do
    infer_permissions true
  end

  function :processor do
    handler 'functions/processor.handler'
    runtime 'ruby3.3'
    # replace（デフォルト）: 検出アクションのみで最小権限ポリシーを生成
    # merge: 明示的 permit に加えて検出アクションを補完
    # warn_only: ロールは変更せず過不足の警告診断のみ出力
    infer_permissions mode: :replace
  end
end
```

### 3. 不足・過剰権限の警告診断と CLI コマンド

`veltrunode validate` / `veltrunode build` / `veltrunode iam infer` 実行時に、ソースコードから推論された必要アクションと `permit` で付与された権限を照合し、過不足がある場合は警告診断を出力します。

- **`VLT-IAM-MISSING-ACTION` (warning)**: ソースコードが呼び出している AWS SDK 操作に必要な IAM Action が `permit` に含まれていない場合に警告（該当ファイル・行番号・推奨 IAM Policy JSON を `evidence` に含む）。
- **`VLT-IAM-EXCESSIVE-ACTION` (warning)**: `s3:*` や `*` のような過剰ワイルドカード権限、またはソースコード内で使用されていない未使用アクションが付与されている場合に警告し、最小権限アクション一覧への縮小を提案。

```bash
# 全関数を解析して最小権限ポリシーと過不足診断を表示
veltrunode iam infer

# 特定関数の生成された IAM Policy JSON のみ出力
veltrunode iam infer processor --policy-only

# CI ゲート用: 過不足権限があれば終了コード 8 (EXIT_POLICY_VIOLATION) で終了
veltrunode iam infer --strict --format json
```

## 分散トレーシングと IAM 権限 (Tracing and IAM Permissions)

Lambda 関数で X-Ray トレーシング（`tracing: :active` または `tracing: :pass_through`）が有効化された場合、Lambda 実行ロールに AWS 管理ポリシー `AWSXRayDaemonWriteAccess`（`arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess`）が自動的にアタッチされます。

- **最小特権の維持**:
  トレーシングが設定されていない関数には本ポリシーは付与されず、必要な関数にのみスコープが限定されます。
- **権限内容**:
  Lambda 内蔵の X-Ray デーモンがセグメントおよびテレメトリデータを AWS X-Ray サービスへ安全にストリーミングするための権限（`xray:PutTraceSegments`, `xray:PutTelemetryRecords`, `xray:GetSamplingRules`, `xray:GetSamplingTargets`）が付与されます。

## Lambda Insights と IAM 権限 (Lambda Insights and IAM Permissions)

Lambda 関数で Lambda Insights 拡張モニタリング（`insights: true` または `defaults` ブロックでの指定）が有効化された場合、Lambda 実行ロールに AWS 管理ポリシー `CloudWatchLambdaInsightsExecutionRolePolicy`（`arn:aws:iam::aws:policy/CloudWatchLambdaInsightsExecutionRolePolicy`）が自動的にアタッチされます。

- **最小特権の維持**:
  Lambda Insights が有効化されていない関数には本ポリシーは付与されず、必要な関数にのみスコープが限定されます。
- **権限内容**:
  Lambda Insights 拡張レイヤーが詳細なシステムメトリクス（CPU、メモリ使用率、ネットワークトラフィック等）を CloudWatch Logs（`/aws/lambda-insights` ロググループ）へ書き込むための権限（`logs:CreateLogGroup`, `logs:CreateLogStream`, `logs:PutLogEvents` 等）が付与されます。

## Lambda Function URL の認証とリソースベースポリシー (Lambda Function URL Authentication & Resource Policy)

Lambda Function URL（`function_url`）を構成する際、認証種別（`auth_type`）に応じてリソースベースポリシー（`AWS::Lambda::Permission`）の付与を厳密に制御します。

- **`AuthType: NONE`（`auth_type: :none`）**:
  - Webhook 等のパブリックエンドポイント向けに、`Action: 'lambda:InvokeFunctionUrl'`、`FunctionUrlAuthType: 'NONE'`、`Principal: '*'` を持つ `AWS::Lambda::Permission`（`#{FunctionLogicalId}UrlPermission`）を自動付与します。
- **`AuthType: AWS_IAM`（`auth_type: :aws_iam`）**:
  - IAM 認証を必須とする内部マイクロサービス向けに、`AWS::Lambda::Url` の `AuthType` を `'AWS_IAM'` に設定し、パブリックアクセスを許可する `AWS::Lambda::Permission` は一切生成しません。呼び出し元には SigV4 署名と適切な `lambda:InvokeFunctionUrl` IAM 権限が必要となります。

## Amazon MSK / Amazon MQ ブローカー連携の VPC・セキュリティグループおよび IAM 権限検証 (Broker VPC, Security Group & IAM Validation)

エンタープライズのメッセージブローカー（Amazon MSK / Kafka、Amazon MQ / ActiveMQ / RabbitMQ）をイベントソースとする場合、認証シークレット（Secrets Manager）および VPC 内ブローカー接続のセキュリティ要件をコンパイル時およびバリデーション時（`Veltrunode::Validation::Engine` / `Function#validate_invariants`）に検証します。

1. **Secrets Manager 認証シークレットの検証 (`VLT-IAM-003`)**:
   - Amazon MQ（`:mq`）ではブローカー認証が必須であるため、`secret`（または `SourceAccessConfigurations` 内の認証設定）が未指定の場合はエラー Diagnostic `VLT-IAM-003` を出力します。
   - `secret` にリテラル ARN が指定された場合、有効な Secrets Manager ARN（`arn:aws:secretsmanager:...`）であるかを検証し、不正な ARN の場合は `VLT-IAM-003` を出力します。
   - 付与される `secretsmanager:GetSecretValue` 権限は、指定されたシークレット ARN（またはパラメータ参照）のみに最小特権でスコープされます。
2. **VPC 内ブローカー接続用サブネット・セキュリティグループの整合性検証 (`VLT-DSL-VPC-001` / `VLT-REF-001`)**:
   - ブローカーイベントソースを持つ関数に `vpc_reference` が設定されている場合、またはイベントソース自体にネットワーク設定が指定されている場合、`subnet_ids` と `security_group_ids` の双方が揃っているかを検証します。片方のみの設定など不完全な VPC 構成はエラー Diagnostic `VLT-DSL-VPC-001` として検出されます。
   - シンボルで参照されたセキュリティグループヘルパーがアプリケーション内に定義されていない場合は、`VLT-REF-001` エラーを出力します。
3. **VPC ENI 管理権限とクラスタ/ブローカー読み取り権限の自動構成**:
   - Lambda が VPC 内の MSK クラスタまたは MQ ブローカーへポーリング接続するために必要な EC2 ネットワークインターフェース操作権限（`ec2:CreateNetworkInterface`, `ec2:DescribeNetworkInterfaces`, `ec2:DescribeVpcs`, `ec2:DeleteNetworkInterface`, `ec2:DescribeSubnets`, `ec2:DescribeSecurityGroups`）および最小限のブローカー読み取り権限（`kafka-cluster:ReadData` 等 / `mq:DescribeBroker`）を自動付与します。ワイルドカードアクション（`kafka:*` や `ec2:*`）は一切使用しないため、本番ポリシーパックの `deny_wildcard_actions` にも完全準拠します。

## EFS 自動バックアップ用 AWS Backup IAM サービスロール (AWS Backup Service Role for EFS)

EFS マウント定義（`efs_mount` / `managed_access_point`）で `backup: true` または `backup: { schedule: ..., retention_days: ... }` が指定された場合、Lambda 実行ロールとは完全に分離された **AWS Backup 専用サービスロール**（`AWS::IAM::Role`、論理ID: `#{MountName}BackupRole`）が自動生成されます。

- **信頼ポリシー (`AssumeRolePolicyDocument`)**:
  - Principal として `backup.amazonaws.com` サービスのみに `sts:AssumeRole` を許可します。
- **アタッチされる AWS 管理ポリシー (`ManagedPolicyArns`)**:
  - `arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForBackup`（バックアップ作成権限）
  - `arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForRestores`（リストア実行権限）
- **リソース選択 (`AWS::Backup::BackupSelection`) のスコープ**:
  - バックアップ対象リソース（`Resources`）はワイルドカードを使用せず、該当する EFS ファイルシステム ARN（`Fn::GetAtt: [#{MountName}FileSystem, Arn]` または `arn:aws:elasticfilesystem:${AWS::Region}:${AWS::AccountId}:file-system/fs-xxxx`）のみに厳密に限定されます。

## EFS KMS カスタマーマネージドキー暗号化と IAM 権限 (EFS Customer-Managed KMS Key & IAM Permissions)

EFS マウント定義（`efs_mount` / `managed_access_point`）で顧客管理の KMS キー（`kms_key_id: "arn:aws:kms:..."` 等）が指定された場合、当該 EFS をマウントする Lambda 関数の実行ロール（`AWS::IAM::Role`）に必要な KMS 操作権限が最小特権で自動付与されます。

- **自動付与される KMS アクション**:
  - `kms:Decrypt`
  - `kms:DescribeKey`
  - `kms:Encrypt`
  - `kms:GenerateDataKey`
  - `kms:GenerateDataKeyWithoutPlaintext`
  - `kms:ReEncryptFrom`
  - `kms:ReEncryptTo`
- **最小特権のリソーススコープ (`Resource`)**:
  - ワイルドカード（`*`）は一切使用せず、マウント定義で指定された KMS キー ARN（または CloudFormation パラメータ参照 `Ref`）のみにスコープが限定されます。
  - ワイルドカードアクション（`kms:*`）も使用しないため、本番ポリシーパックの `deny_wildcard_actions` にも完全準拠します。

## Secrets Manager / SSM Parameter Store 動的参照と最小 IAM 権限

関数の環境変数（`env: { ... }` / `environment` / `defaults { env ... }`）に `secret(...)` または `parameter(...)` ヘルパーを使用した場合、コンパイラは生シークレットを一切出力せず、安全な CloudFormation 動的参照（`{{resolve:secretsmanager:...}}` / `{{resolve:ssm:...}}` / `{{resolve:ssm-secure:...}}`）へ自動展開します。

同時に、`RoleCompiler` が Lambda 実行ロール（`AWS::IAM::Role`）へ対象シークレットまたはパラメータのみに厳密スコープされた最小限の読み取り権限を自動付与します。

- **Secrets Manager (`secret(...)`)**:
  - アクション: `secretsmanager:GetSecretValue` のみ
  - リソース: 指定されたシークレット ARN、または `arn:${AWS::Partition}:secretsmanager:${AWS::Region}:${AWS::AccountId}:secret:<name>-??????`（`Fn::Sub`）
- **SSM Parameter Store (`parameter(...)` / `secure_parameter(...)`)**:
  - アクション: `ssm:GetParameter` のみ
  - リソース: 指定されたパラメータ ARN、または `arn:${AWS::Partition}:ssm:${AWS::Region}:${AWS::AccountId}:parameter/<path>`（`Fn::Sub`）
- **カスタマーマネージド KMS キー (`kms_key:` / `kms_key_id:` 指定時)**:
  - アクション: `kms:Decrypt` のみ（対象 KMS キー ARN / エイリアス ARN に限定）
- ワイルドカードアクションやグローバル `*` リソースは一切生成されないため、本番ポリシーパック（`deny_wildcard_actions`）および組織 SCP ガードレールに完全準拠します。

## VPC ネットワーク・PrivateLink・ピアリング・プライベート DNS 検証 (VPC Networking & PrivateLink Verification)

社内ネットワークや別 VPC の RDS / EFS へ接続する Lambda 関数のルーティング・VPC エンドポイント・DNS 設定の誤りをデプロイ前に検知するため、`vpc` ヘルパー DSL および読み取り専用検証コマンド `veltrunode vpc verify`（`Veltrunode::AWS::Inspectors::VpcInspector`）を提供します。

### 1. `vpc` ヘルパー DSL での宣言

```ruby
Veltrunode.application 'corp-rds-api' do
  aws region: 'ap-northeast-1', account: '123456789012'
  stage :prod

  vpc :corp_network do
    vpc_id 'vpc-0123456789abcdef0'
    subnets 'subnet-aaa111', 'subnet-bbb222'
    security_groups 'sg-0123456789abcdef0'

    # 必須 VPC エンドポイント（省略時は S3, ECR [ecr.api / ecr.dkr], CloudWatch Logs を自動検証）
    endpoints :s3, :ecr, :logs, :secretsmanager

    # VPC ピアリング（別 VPC への経路・DNS 解決オプション検証）
    peering 'pcx-0123456789abcdef0',
            destination_cidr: '10.20.0.0/16',
            dns_resolution: true

    # Transit Gateway（社内ネットワーク等へのアタッチメントおよび経路検証）
    transit_gateway 'tgw-0123456789abcdef0',
                    destination_cidrs: ['10.30.0.0/16']

    # プライベート DNS（VPC DNS 属性・Private Hosted Zone 関連付け・ホスト名解決検証）
    private_dns enable_dns_support: true,
                enable_dns_hostnames: true,
                hosted_zones: ['internal.corp.local'],
                hostnames: ['rds-primary.internal.corp.local']
  end

  function :api do
    handler 'functions/api.handler'
    runtime 'ruby3.3'
    vpc :corp_network
  end
end
```

### 2. `veltrunode vpc verify` による検証項目

```bash
# VPC ルートテーブル・PrivateLink・ピアリング・TGW・プライベート DNS を一括検証
veltrunode vpc verify corp_network

# JSON 出力で CI チェックへ統合
veltrunode vpc verify --format json
```

| 検証項目 | 検査内容 | 主な診断コード |
| :--- | :--- | :--- |
| **サブネット・VPC 整合性** | 全サブネットの `available` 状態、同一 VPC 所属、マルチ AZ 構成の確認 | `VLT-AWS-VPC-SUBNET`, `VLT-AWS-VPC-SINGLE-AZ` |
| **ルートテーブル整合性** | アクティブなローカルルート、ブラックホールルート不在、パブリック IGW 直結（`0.0.0.0/0 -> igw-*`）の防止、サブネット間ルーティング対称性 | `VLT-AWS-VPC-ROUTE-BLACKHOLE`, `VLT-AWS-VPC-ROUTE-IGW`, `VLT-AWS-VPC-ROUTE-MISMATCH` |
| **Peering / Transit Gateway** | ピアリング `active` 状態・リモート DNS 解決、TGW アタッチメント `available` 状態、全 Lambda サブネットの宛先 CIDR 経路 | `VLT-AWS-VPC-PEERING`, `VLT-AWS-VPC-TGW` |
| **VPC エンドポイント** | S3（Gateway）、ECR（`ecr.api` / `ecr.dkr`）、CloudWatch Logs（`logs`）等の `available` 状態、Gateway ルートテーブル紐付け、Interface Private DNS 有効化 | `VLT-AWS-VPC-ENDPOINT-MISSING`, `VLT-AWS-VPC-ENDPOINT-ROUTE`, `VLT-AWS-VPC-ENDPOINT-DNS` |
| **プライベート DNS** | VPC `enableDnsSupport` / `enableDnsHostnames`、Route 53 Private Hosted Zone の VPC 関連付け、対象ホスト名の A/AAAA/CNAME 解決可否 | `VLT-AWS-VPC-DNS-ATTRIBUTE`, `VLT-AWS-VPC-DNS-ZONE`, `VLT-AWS-VPC-DNS-RESOLVE` |

## 認証情報 (Credentials)

Veltrunode は、標準の AWS SDK 資格情報チェーン（Credential Chain）を使用します。ツール自体が認証情報を収集したり、プロキシしたりすることはありません。リソースの変更操作（`deploy` 等）を行う前に、呼び出し元の AWS アカウントおよびリージョンが正しいかを事前検証（`AccountRegionGuard`）します。

### CI/CD OIDC 一時クレデンシャル認証とロール生成 (`veltrunode oidc setup`)

永続的な IAM アクセスキー（`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`）を CI シークレットに登録するリスクを排除するため、`veltrunode oidc setup` コマンド（`Veltrunode::IAM::OidcSetup`）により **GitHub Actions** および **GitLab CI** から `sts:AssumeRoleWithWebIdentity` で引き受け可能な IAM Role と OIDC ID プロバイダの CloudFormation テンプレートを生成できます。

#### 1. 基本コマンド例

```bash
# GitHub Actions 向け OIDC プロバイダ + 最小権限デプロイロールのテンプレートを出力
veltrunode oidc setup --provider github --repo owner/repo

# ブランチ・Deployment Environment・出力ファイル・アーティファクトバケットを指定
veltrunode oidc setup \
  --provider github \
  --repo owner/repo \
  --branch main \
  --environment production \
  --bucket my-veltrunode-artifacts \
  --output infra/github-oidc-role.yml

# セルフホスト GitLab CI 向け OIDC ロール生成
veltrunode oidc setup \
  --provider gitlab \
  --repo group/subgroup/project \
  --gitlab-host gitlab.example.com \
  --branch main \
  --output infra/gitlab-oidc-role.yml

# 既存 OIDC ID プロバイダを再利用（AWS::IAM::OIDCProvider を生成しない）
veltrunode oidc setup \
  --provider github \
  --repo owner/repo \
  --existing-provider-arn arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com

# Pull Request 等の計画確認（plan / diff / drift）専用の読み取り専用ロールを生成
veltrunode oidc setup --provider github --repo owner/repo --pull-request --read-only
```

#### 2. 生成される CloudFormation リソースと Trust Policy

- **`OidcIdentityProvider` (`AWS::IAM::OIDCProvider`)**:
  - GitHub Actions (`https://token.actions.githubusercontent.com`, `ClientIdList: [sts.amazonaws.com]`) または GitLab CI (`https://<gitlab_host>`) の ID プロバイダを定義します。
  - パラメータ `CreateOidcProvider`（`true` / `false`）および `ExistingOidcProviderArn` により、同一 AWS アカウント内に既存プロバイダがある場合もテンプレートを変更せず再利用可能です（`--no-create-provider` / `--existing-provider-arn` 指定時はリソース定義自体を省略します）。
- **`CiDeployRole` (`AWS::IAM::Role`) の信頼ポリシー (`AssumeRolePolicyDocument`)**:
  - `Action: sts:AssumeRoleWithWebIdentity` のみを許可し、`<host>:aud`（Audience）を常に `StringEquals` で厳格検証します。
  - `<host>:sub`（Subject）は指定されたリポジトリ・ブランチ（デフォルト: `main` のみ）・環境・タグに厳密スコープします（ワイルドカード未含有時は `StringEquals`、パターン含有時は `StringLike`）。セキュリティ保護のため、`*/*` や `owner/*` のようなワイルドカードリポジトリ指定は拒否されます。
  - GitHub 例: `repo:owner/repo:ref:refs/heads/main`、`repo:owner/repo:environment:production`
  - GitLab 例: `project_path:group/project:ref_type:branch:ref:main`（`--environment` 指定時は `<host>:environment` 条件も追加）

#### 3. 最小権限デプロイポリシーの構成

生成される IAM Role には、ワイルドカードアクション（`*` や `iam:*`, `s3:*` 等）を一切含まない最小権限ポリシー（`VeltrunodeLeastPrivilegeDeployPolicy`）が付与されます。

| ステートメント | 対象サービス・主なアクション | リソーススコープ |
| :--- | :--- | :--- |
| `StsCallerIdentityGuard` | `sts:GetCallerIdentity`（`AccountRegionGuard` によるデプロイ前検証） | `*` |
| `ArtifactBucketAccess` | `s3:GetObject`, `PutObject`, `DeleteObject`, `ListBucket`, `GetBucketLocation` | `${ArtifactBucket}` および `${ArtifactBucket}/*` |
| `CloudFormationStackDeployment` | ChangeSet 作成/実行・スタック更新/削除・ドリフト検出・テンプレート取得 | `stack/${StackNamePrefix}*/*` |
| `CloudFormationTemplateValidation` | `cloudformation:ValidateTemplate` | `*` |
| `LambdaFunctionAndLayerManagement` | Lambda 関数・Layer・Version・Alias・Function URL・タグ管理 | `function:${StackNamePrefix}*`, `layer:${StackNamePrefix}*` |
| `IamExecutionRoleManagement` | Lambda/Scheduler 実行ロールの作成・インライン/管理ポリシー管理 | `role/${StackNamePrefix}*` |
| `IamPassRoleScopedToServices` | `iam:PassRole`（`iam:PassedToService` 条件で `lambda`, `scheduler`, `codedeploy`, `backup` のみに限定） | `role/${StackNamePrefix}*` |
| `ObservabilityAndSchedulingResources` | CloudWatch Logs/Alarms、EventBridge Scheduler、SQS DLQ 管理 | `/aws/lambda/${StackNamePrefix}*`, `schedule/default/${StackNamePrefix}*` 等 |

`--read-only` を指定した場合は、変更系アクションや `iam:PassRole` を一切含まない検査専用ポリシー（`VeltrunodeReadOnlyInspectPolicy`）が生成されます。また、`--snippet` または `--output` 指定時には、そのままコピーして利用できる GitHub Actions（`aws-actions/configure-aws-credentials@v4` + `id-token: write`）または GitLab CI（`id_tokens: GITLAB_OIDC_TOKEN`）のワークフロースニペットが出力されます。

### デプロイ前ガード（AWS アカウントおよびリージョン整合性チェック）

誤ったAWS環境への意図しないデプロイを防ぐため、`veltrunode deploy` 実行直前に以下の検証を実施します。

1. **AWS 認証と呼び出し元アカウントの確認**:
   - `STS:GetCallerIdentity` を実行し、現在有効な AWS アカウント ID を取得します。
   - 認証失敗またはクライアント初期化不可の場合はエラー Diagnostic（`VLT-AWS-AUTH-001`）を出力し、デプロイを中止します。
2. **アカウント制約（`account` / `account_constraint`）との照合**:
   - `Veltrunodefile` にアカウント制約が明示されている場合、取得したアカウント ID と厳密に一致するかを照合します。不一致の場合はエラー Diagnostic（`VLT-AWS-ACCOUNT-001`）を出力し、デプロイを中止します。
   - アカウント制約が未設定の場合は、警告 Diagnostic（`VLT-AWS-ACCOUNT-002`）を出力して注意を促した上でデプロイを継続します。
3. **リージョン設定（`region`）との照合**:
   - 明示的に設定された AWS SDK / 環境変数（`AWS_REGION`, `AWS_DEFAULT_REGION`, `Aws.config[:region]`）と、`Veltrunodefile` に定義された `application.region` を照合します。
   - 不一致が検出された場合はエラー Diagnostic（`VLT-AWS-REGION-001`）を出力し、デプロイを中止します。
4. **終了コード**:
   - アカウント不一致、リージョン不一致、認証失敗等のエラーが検出された場合、CLI は終了コード `4`（`EXIT_AWS_AUTH_FAILED`）で安全に停止します。

## サプライチェーン (Supply Chain)

- 署名付きのリリースは、ロードマップ項目として定義されています。
- 依存する Gem 等のパッケージはロックされ、レビュー済みの自動化プロセスを通じてアップデートされます。
- リリースビルドは CI環境 で実行されます。
- **SBOM（ソフトウェア部品構成表）の自動生成**:
  - `veltrunode build` 実行時に、パッケージングされる Gem のソフトウェア部品構成表（SBOM）を自動生成し、ビルド成果物（デフォルト: `build/sbom.cdx.json`）として出力します。
  - 出力フォーマットは標準的な **CycloneDX 1.5**（または **SPDX 2.3**）JSON 形式をサポートします。
  - 構成表には、すべての Gem の完全な依存関係ツリー（Dependency Tree）、解決済みバージョン、パッケージURL（PURL: `pkg:gem/<name>@<version>`）、および解決されたライセンス情報が含まれます。
  - 生成された SBOM ファイルのパスは、ビルドマニフェスト（`manifest.json` の `sbom` / `sbom_path`）に記録され、監査やセキュリティスキャナー（Trivy, Grype, Snyk 等）との連携が可能です。
- **SBOM 脆弱性スキャンと CI ゲート (`veltrunode scan`)**:
  - ビルド時に生成された `build/sbom.cdx.json`（CycloneDX 1.5）または `sbom.spdx.json`（SPDX 2.3）を対象に、`veltrunode scan` コマンドで **Trivy**、**Grype**、または **OSV**（`osv-scanner` CLI または外部バイナリ不要のネイティブ OSV.dev REST API）へ渡して既知の CVE 脆弱性を検出・一覧表示します。
  - 出力には **CVE ID**、**深刻度（CRITICAL / HIGH / MEDIUM / LOW）**、**CVSS スコア**、**対象 Gem / インストール済みバージョン**、**修正バージョン（Fixed Version）** が含まれ、Markdown / JSON レポートファイルへの出力（`--output`）にも対応します。
  - デフォルトで `--fail-on high` が有効になっており、**Critical または High** の脆弱性が検出された場合は診断コード `VLT-BUILD-SBOM-VULN` を発行し、CLI が終了コード `8`（`EXIT_POLICY_VIOLATION`）で終了して CI パイプラインのデプロイを自動ブロックします。
  ```bash
  # build/sbom.cdx.json を自動検出して利用可能なスキャナー (Trivy -> Grype -> OSV) でスキャン
  veltrunode scan

  # Trivy を明示指定し、Critical / High 検出時に終了コード 8 で停止
  veltrunode scan --sbom build/sbom.cdx.json --scanner trivy --fail-on high

  # 外部バイナリ不要の OSV.dev API でスキャンし、Markdown レポートを保存
  veltrunode scan --scanner osv --osv-api --ignore-unfixed --output build/vuln-report.md
  ```
- セキュリティ報告に関しては、[SECURITY.md](../SECURITY.md) に規定されている手順に従います。
- 依存関係と GitHub Actions の更新は、[.github/dependabot.yml](../.github/dependabot.yml) を用いて自動化します。
