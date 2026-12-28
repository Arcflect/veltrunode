# テスト戦略 (Testing Strategy)

## ユニットテスト (Unit Tests)

以下のコンポーネントに対するテストを実施します。
- DSLビルダー、ドメインモデルの不変条件（Invariants）、リソースグラフの解決ロジック
- バリデータ、論理ID（Logical ID）の生成ロジック
- IAMケーパビリティの展開、cron式のパース、パッケージングルール
- エラー診断のフォーマット出力

## ゴールデンテスト (Golden Tests)

定義済みのテスト用 `Veltrunodefile` を使用し、レビュー済みの CloudFormation テンプレート（`template.yml`）およびマニフェストファイル（`manifest.json`）へのコンパイルをテストします。

### フィクスチャの配置 (`spec/fixtures/golden/`)
各テストパターンのディレクトリ配下に `Veltrunodefile`、期待される `template.yml`、期待される `manifest.json` を配置します。

- `minimal/`: 最小構成（関数1つ、スケジュール1つ）
- `with_layer/`: Layer付き構成（カスタムレイヤー、アーキテクチャ指定）
- `with_efs/`: EFSマウント付き構成（AccessPoint ARN、VPC設定、マウントパス）
- `multiple_resources/`: 複数関数・複数スケジュール構成（ログ保持、タグ、同時実行数、リトライ/DLQ）
- `with_iam_capabilities/`: IAMケーパビリティ付き構成（S3読み書き、SSMパラメータ、SNS発行）

### テストの実行とフィクスチャの更新

通常実行（差分検出）:
```bash
bundle exec rspec spec/golden_spec.rb
```

フィクスチャ更新:
```bash
UPDATE_GOLDEN=1 bundle exec rspec spec/golden_spec.rb
```

### Git差分レビューの要求
仕様変更やコンパイラの改修により出力結果に変更が発生した場合は、`UPDATE_GOLDEN=1` によりフィクスチャを意図的に更新した上で、必ず `git diff spec/fixtures/golden/` を実行し、生成される CloudFormation テンプレートおよびマニフェストの差分に対するセマンティックなレビューを行ってください。

## プロパティテスト (Property Tests)

`rantly`（`rantly/rspec_extensions`）を用いたプロパティベーステストにより、ランダムかつ多様な入力組み合わせに対して、以下の不変条件（Properties）が常に維持されることを検証します。

### 検証対象の主要プロパティ (`spec/property_spec.rb`)

1. **CloudFormation出力の決定性（Compilation Determinism）**
   - 同一のアプリケーションモデル・関数・スケジュール・IAMケーパビリティ設定に対して、複数回コンパイル（`to_yaml` および `compile`）を行っても、完全一致する同一の CloudFormation テンプレート YAML およびハッシュが出力されることを検証します。
2. **マップキーの安定ソート順序（Map Key Stable Sorting）**
   - 任意の深さを持つネストされた辞書構造に対して、`TemplateCompiler#deep_sort_keys` を通すことですべてのキーが文字列化され、アルファベット順に安定ソートされることを検証します。
3. **ファイルパスの正規化（Path Normalization）**
   - 冗長なスラッシュ（`//`）、カレントディレクトリ表現（`./`）、末尾スラッシュの除去が安全かつ冪等に行われること（`normalize(normalize(p)) == normalize(p)`）、および相対パス・絶対パスの種別が保持されることを検証します（`Veltrunode::PathNormalizer`）。
4. **論理ID生成の一意性と妥当性（Logical ID Uniqueness and Validity）**
   - 任意の名前文字列から生成される CloudFormation 論理ID（`LogicalId.for`）が英字開始の英数字（`\A[A-Z][a-zA-Z0-9]*\z`）に正規化されること、同一タイプ内での異なるシンボリック名同士が重複しないこと、および同一名称であっても異なるリソースタイプ間で一意のIDが割り振られることを検証します。
5. **参照解決の冪等性（Reference Resolution Idempotency）**
   - 複数関数、Layer、EFSマウント、スケジュール等が複雑に相互参照するアプリケーションモデルにおいて、リソースグラフ（`Veltrunode::Graph::ResourceGraph`）のトポロジカルソート順序や依存関係解決が状態変化を伴わず常に冪等・安定して評価されることを検証します。

### テストの実行

プロパティテスト単体の実行:
```bash
bundle exec rspec spec/property_spec.rb
```

テストスイート全体の一部としても実行されます:
```bash
bundle exec rspec
```

## ローカルモックイベントテスト (Local Mock Event Generation)

S3、SQS、API Gateway HTTP API (v2)、EventBridge Scheduler などの AWS イベントペイロードを手作業で記述せずにローカルテストを反復実行できるよう、`veltrunode mock event <service>` ユーティリティを提供しています。

```bash
# 1. モックイベントをテストフィクスチャとしてファイルへ保存して繰り返し利用
veltrunode mock event apigw:v2 \
  --method POST \
  --path '/v1/orders?env=test' \
  --header 'X-Api-Key: local-dev' \
  --body '{"sku":"ITEM-1","qty":2}' \
  --output events/create_order.json

veltrunode invoke local create_order --event events/create_order.json

# 2. 標準出力から invoke local へ直接パイプしてワンショット検証
veltrunode mock event s3:put --bucket uploads-dev --key incoming/sample.csv \
  | veltrunode invoke local ingest --event -
```

ユニットテスト（`spec/veltrunode/local/mock_event_generator_spec.rb`）では、全 4 サービス（`s3:put`, `sqs:receive`, `apigw:v2`, `scheduler:trigger`）の AWS 公式スキーマ準拠性、S3 キー URL エンコード・SQS `md5OfBody` / FIFO 属性・API Gateway クエリ／ヘッダー／Base64 変換・EventBridge Scheduler JSON `detail` パース、ファイル出力、および `veltrunode invoke local --event -` とのパイプ結合動作を自動検証します。

## ローカル EFS / NFS エミュレーションテスト (Local EFS & POSIX Permission Testing)

AWS へのデプロイを行わずに Lambda + EFS 連携コードのファイル I/O や POSIX パーミッション（UID/GID、セカンダリ GID、ルートディレクトリモード）を検証するため、Docker NFS サーバーコンテナを用いたローカルテストワークフローをサポートしています。

```bash
# 1. ローカル NFS コンテナおよび各マウントパス（例: /mnt/shared）用の Docker NFS ボリュームを起動
veltrunode local efs start

# 2. POSIX UID/GID とファイルパーミッションの整合性検証（任意でコンテナ内プローブ実行）
veltrunode local efs verify --container-probe

# 3. Lambda 関数を Docker Lambda コンテナ内で実行（/mnt/shared へ NFS を自動バインド）
veltrunode invoke local processor --event events/efs_test.json

# 4. テスト終了後にローカル NFS コンテナとボリュームを停止
veltrunode local efs stop
```

ユニットテスト（`spec/veltrunode/local/efs_nfs_server_spec.rb`）では、所有者一致 (`0755`)・同一グループ非所有者（`0755` での書き込み拒否 vs `0775` での許可）・`secondary_gids` (`0770`)・他ユーザー遮断 (`0700`)・root 特権といった POSIX 権限マトリクスおよび `invoke local` 時の自動マウントバインドを網羅的に検証します。

## マルチ AZ EFS 障害シミュレーション・フェイルオーバー耐性テスト (Multi-AZ EFS Failover Resilience Testing)

単一 AZ 障害発生時に別 AZ の EFS マウントターゲット経由で Lambda 処理が継続できることを継続的に保証するため、決定論的な障害注入シミュレーションテストと実 AWS マルチ AZ 統合テストの 2 層で検証を行います。

### 1. ユニット・障害注入シミュレーションテスト (`spec/veltrunode/aws/efs_multi_az_failover_spec.rb`)

AWS 認証情報なしでローカルおよび CI で高速実行できるテストスイートであり、以下を網羅検証します。

| 検証カテゴリ | 主な検証シナリオ |
| :--- | :--- |
| **複数 AZ マウントターゲット展開検証** | 2 AZ / 3 AZ `managed_file_system` での `AWS::EFS::MountTarget` 展開、Lambda `VpcConfig.SubnetIds` / `DependsOn`（AccessPoint＋全 AZ マウントターゲット）自動配線、同一 AZ 重複サブネット時の `VLT-EFS-SINGLE-AZ` 警告検知 |
| **AWS トポロジ健全性診断** | `EfsFailoverSimulator.verify_aws_topology` および `EfsInspector` による 3 AZ 正常、1 AZ 劣化（`VLT-EFS-AZ-DEGRADED`）、全 AZ 停止（`VLT-EFS-AZ-OUTAGE`）、単一 AZ 構成（`VLT-EFS-SINGLE-AZ`）の正確な判定 |
| **AZ 障害時の接続リトライ・フェイルオーバー** | `Errno::ESTALE` / `ETIMEDOUT` / `EIO` / `EHOSTUNREACH` / `ECONNRESET` / `EFSMountConnectivityException` / `EFSMountTimeoutException` 発生時に、障害 AZ を自動回避し健全 AZ へフェイルオーバーして同一リージョナル EFS 上のデータ整合性を維持できること |
| **連鎖 AZ 障害・指数バックオフ・タイムアウト保護** | 3 AZ 中 2 AZ 連鎖障害での第 3 AZ 到達、`:none` / `:equal` / `:full` ジッターと `max_delay` 上限計算、`max_elapsed_time` による Lambda タイムアウト超過前中断 |
| **非リトライエラー即時失敗・枯渇処理** | `Errno::EACCES` / `EPERM` / `ENOENT` 等でリトライ 0 回即時失敗すること、全 AZ 障害時にリトライ枯渇と `VLT-EFS-AZ-OUTAGE` および DR 推奨策を出力すること |

```bash
# マルチ AZ 展開・障害シミュレーションテストの実行
bundle exec rspec spec/veltrunode/aws/efs_multi_az_failover_spec.rb
```

### 2. 実 AWS マルチ AZ 統合テスト (`spec/integration/efs_multi_az_failover_spec.rb`)

2 つ以上の異なる AZ に跨がるサブネット（`VELTRUNODE_TEST_SUBNET_IDS="subnet-1a,subnet-1c"`）を用いて実環境デプロイ・トポロジ確認・リトライ＋アトミック書き込み実装済み Lambda ハンドラ（`spec/fixtures/integration/with_multi_az_efs/`）の実呼び出しを検証します。

```bash
# マルチ AZ EFS 統合テストの実行（2 サブネット以上が必要）
VELTRUNODE_TEST_SUBNET_IDS="subnet-11112222,subnet-33334444" \
  bundle exec rspec spec/integration/efs_multi_az_failover_spec.rb --tag integration
```

## 統合テスト (Integration Tests)

分離された専用の AWS テストアカウントを用いて、ビルド、CloudFormation スタックのデプロイ・削除、Lambda 関数実行、EventBridge スケジュール連携、EFS マウント・ファイル読み書きなどのエンドツーエンド（E2E）動作を検証します。

### テスト用 AWS アカウントの設定と事前準備

統合テストは AWS 上で実際のリソースを作成・削除するため、本番・開発環境から完全に分離された専用の **Sandbox / テスト用 AWS アカウント** で実行します。

#### 1. 必要な IAM 権限 (最小権限ポリシー)

テスト実行用プリンシパル（CI の OIDC ロールまたはテスト用 IAM ユーザー）には、以下の AWS サービスに対する権限が必要です。

- **AWS CloudFormation**: スタックの作成、更新、削除、変更セットの管理 (`cloudformation:*`)
- **AWS Lambda**: 関数の作成、更新、呼び出し、削除、レイヤーの公開 (`lambda:*`)
- **AWS IAM**: Lambda 実行ロールの作成、ポリシーのアタッチ、削除、PassRole (`iam:CreateRole`, `iam:DeleteRole`, `iam:PassRole`, `iam:PutRolePolicy`, `iam:DeleteRolePolicy`, `iam:AttachRolePolicy`, `iam:DetachRolePolicy`)
- **Amazon S3**: デプロイパッケージ・レイヤー zip のアップロードおよび削除 (`s3:PutObject`, `s3:GetObject`, `s3:DeleteObject`, `s3:ListBucket`)
- **Amazon EventBridge Scheduler**: スケジュールグループおよびスケジュールの作成、削除 (`scheduler:CreateSchedule`, `scheduler:DeleteSchedule`, `scheduler:GetSchedule`)
- **Amazon CloudWatch Logs**: ロググループの作成、ログイベントの読み取り・削除 (`logs:*`)
- **Amazon EC2 / Amazon EFS** (EFS テスト用): VPC 設定確認、ENI 作成、Access Point 参照 (`ec2:DescribeSubnets`, `ec2:DescribeSecurityGroups`, `ec2:DescribeVpcs`, `elasticfilesystem:DescribeAccessPoints`, `elasticfilesystem:ClientMount`, `elasticfilesystem:ClientWrite`)

#### 2. 事前プロビジョニングが必要な共有リソース

- **テスト用 S3 バケット**: Lambda アーティファクトのアップロード用バケット（例: `veltrunode-test-artifacts-<account-id>-<region>`）
- **テスト用 VPC および EFS** (EFS 統合テスト用):
  - プライベートサブネット（Lambda 関数配置用）
  - EFS ファイルシステムおよびマウントターゲット
  - POSIX UID 1000 / GID 1000 に設定された EFS Access Point（例: `arn:aws:elasticfilesystem:ap-northeast-1:123456789012:access-point/fsap-...`）
  - Lambda 関数および EFS に適用するセキュリティグループ

#### 3. 設定する環境変数

統合テスト実行環境（ローカルまたは CI ランナー）に以下の環境変数を設定します。

| 環境変数名 | 必須/任意 | 説明 |
| :--- | :--- | :--- |
| `AWS_REGION` | 必須 | テストを実行する AWS リージョン (例: `ap-northeast-1`) |
| `AWS_ACCOUNT_ID` | 必須 | テスト用 AWS アカウント ID (12桁数値) |
| `AWS_ACCESS_KEY_ID` | 必須* | AWS アクセスキー (*OIDC 使用時は不要) |
| `AWS_SECRET_ACCESS_KEY` | 必須* | AWS シークレットアクセスキー (*OIDC 使用時は不要) |
| `VELTRUNODE_TEST_ARTIFACT_BUCKET` | 必須 | アーティファクト保存用の S3 バケット名 |
| `VELTRUNODE_TEST_EFS_ACCESS_POINT` | 任意 | EFS Access Point ARN (未設定時は EFS テストをスキップ) |
| `VELTRUNODE_TEST_SUBNET_IDS` | 任意 | EFS 用 VPC サブネット ID (カンマ区切り) |
| `VELTRUNODE_TEST_SECURITY_GROUP_IDS`| 任意 | EFS 用 セキュリティグループ ID (カンマ区切り) |

#### 4. GitHub Actions (CI) での OIDC 連携設定

GitHub Actions からテスト用 AWS アカウントへ安全にアクセスするために、OIDC（OpenID Connect）連携を使用します。

1. AWS IAM で GitHub OIDC ID プロバイダ (`token.actions.githubusercontent.com`) を作成。
2. リポジトリ (`Arcflect/veltrunode`) からの AssumeRoleWithWebIdentity を許可する IAM ロールを作成。
3. リポジトリの Secrets に `AWS_ROLE_TO_ASSUME`、`AWS_ACCOUNT_ID`、`VELTRUNODE_TEST_ARTIFACT_BUCKET` などを設定。

### 統合テストの実行方法

統合テストは通常のユニットテストから分離されており、`--tag integration` を明示した場合にのみ実行されます。

```bash
# すべての統合テストを実行
bundle exec rspec --tag integration

# 特定の統合テストのみを実行
bundle exec rspec spec/integration/stack_deploy_destroy_spec.rb --tag integration
```

### 自動クリーンアップの保証

統合テストフレームワークは、テスト終了時（成功・失敗を問わず）に以下を自動的にクリーンアップします。
- テスト実行ごとに一意のスタック名（`veltrunode-integ-<test-name>-<random-id>`）を使用し、名前衝突を防止。
- RSpec の `after` / `around` フックにより `Veltrunode::Destroy::Pipeline` を自動実行してスタックを完全削除。
- S3 アップローダーがテスト用にアップロードしたアーティファクトオブジェクトの削除。

## 互換性マトリクス (Compatibility Matrix)

Veltrunode では、マルチプラットフォームおよび複数のランタイム環境での安定稼働を保証するため、CI（GitHub Actions）上で互換性マトリクス（Matrix Strategy）を用いた自動テストを実行しています。

### 検証対象マトリクス

| 検証軸 | サポート対象・検証バージョン | 説明・備考 |
| :--- | :--- | :--- |
| **ホスト OS** | `ubuntu-24.04`, `ubuntu-24.04-arm`, `macos-15` | Linux x86_64 / ARM64 を毎 PR 検証、macOS は `macos-ci.yml` で分離検証 |
| **ホスト CPU アーキテクチャ** | `x86_64`, `arm64` | `ubuntu-24.04`（x86_64）、`ubuntu-24.04-arm` / `macos-15`（arm64）で検証 |
| **Ruby バージョン** | `3.2`, `3.3`, `3.4` | サポート対象の安定版 Ruby 系列（ABI: `3.2.0`, `3.3.0`, `3.4.0`） |
| **Bundler バージョン** | 最新の `2.x` | `ruby/setup-ruby` の `bundler: 2` 設定により最新の Bundler 2.x を自動導入・キャッシュ |
| **AWS Lambda ランタイム** | `ruby3.2`, `ruby3.3`, `ruby3.4` | AWS Lambda が提供するマネージド Ruby ランタイム |

### CI（GitHub Actions）でのマトリクス実行仕様

`.github/workflows/ci.yml` では、CI キューの滞留を防ぎつつマルチプラットフォーム・マルチバージョンの品質を担保するため、以下の戦略でマトリクスを構成しています。

- **最適化されたマトリクス構成（通常 4 ジョブ、すべて高速 Linux ランナー）**:
  - `ubuntu-24.04`（`x86_64`）で Ruby `3.2` / `3.3` / `3.4`（各対応 Lambda ランタイム `ruby3.2` / `ruby3.3` / `ruby3.4` と 1:1 対応）を実行し、`ubuntu-24.04-arm`（`arm64`）で代表バージョン Ruby `3.4` を実行します。
  - すべての `lambda-runtime × architecture`（6 通り）のコンパイル互換性は、`spec/compatibility_spec.rb` が 1 回の RSpec 実行内で全組み合わせを網羅検証します。
- **macOS 検証の分離・手動実行化 (`.github/workflows/macos-ci.yml`)**:
  - macOS ホスト型ランナーのキュー滞留を避けるため、macOS 互換テストは独立ワークフロー `macos-ci.yml` に分離し、手動実行（`workflow_dispatch`）のみとしています（必要に応じて Actions 画面または `gh workflow run macos-ci.yml` から任意の Ruby バージョン／macOS イメージで実行可能）。
- **変更内容に応じた実行制御 (`changes` ジョブ)**:
  - `docs/**` や `*.md` のみのドキュメント変更では RSpec / RuboCop / Gem Build をスキップし、`matrix-summary` を即時成功させます。
  - 自動生成される `bump-version/*` PR およびタグリリース時の `release.yml` (`fast_verify: true`) では、`ubuntu-24.04` / Ruby `3.4` の軽量検証（1 ジョブ）を実行します。
- **滞留防止 (`concurrency`)**:
  - 同一 PR への連続 push 時は `cancel-in-progress: true` により古い実行を自動キャンセルし、`main` push やリリース時は完了まで保護します。
- **フェイルファスト無効化 (`fail-fast: false`)**: いずれかのプラットフォームやランタイムでテストが失敗した場合でも、他のマトリクスジョブの実行を継続して全体の互換性状態を把握可能にします。

### テスト結果サマリーの出力

テスト結果を素早く確認できるよう、以下の2階層でサマリーを提供します。

1. **個別ジョブサマリー (`$GITHUB_STEP_SUMMARY`)**:
   - 各マトリクスジョブ完了時、実行された OS・アーキテクチャ・Ruby・Bundler・Lambda ランタイムと、テスト総数、成功数、失敗数、保留数、所要時間を Markdown テーブル形式で出力。
   - 失敗が発生した場合は、対象のテストケース名・ファイルパス・エラーメッセージを自動抽出してリスト表示。
2. **全体集約サマリージョブ (`matrix-summary`)**:
   - 全マトリクスの実行完了後に動作し、全体の成否ステータスおよび対象マトリクス一覧をサマリーとして可視化。

### ローカル環境でのマトリクス検証

ローカル開発環境でも、環境変数を指定することで特定のマトリクス条件をエミュレートしてテストを実行できます。

```bash
# Ruby 3.4 / arm64 向けの互換性テストを実行
VELTRUNODE_TEST_LAMBDA_RUNTIME=ruby3.4 VELTRUNODE_TEST_ARCH=arm64 bundle exec rspec spec/compatibility_spec.rb

# Ruby 3.2 / x86_64 向けの互換性テストを実行
VELTRUNODE_TEST_LAMBDA_RUNTIME=ruby3.2 VELTRUNODE_TEST_ARCH=x86_64 bundle exec rspec spec/compatibility_spec.rb
```

## リリース基準 (Release Gates)

すべてのテスト、RuboCop、型チェック（導入している場合）、ドキュメントのコード例の実行、Gemのビルド、脆弱性スキャン、およびスモークデプロイテストがパスすることをリリース基準とします。
