# CLI 仕様 (CLI Specification)

## コマンド一覧

### `veltrunode init`
最小限の構成ファイル、Gemfile、Veltrunodefile、サンプルハンドラー、テスト、およびCIワークフローを含むスケルトンプロジェクトを作成します。

### `veltrunode validate`
構文、ドメインモデル、参照関係、パッケージング、ステージポリシー、および任意のAWS接続検証を実行します。AWSリソースを変更することはありません。

### `veltrunode build`
決定論的な関数およびLayerのZIPアーティファクトに加え、`build/template.yml` および `build/manifest.json` を生成します。

### `veltrunode plan`
必要に応じて一時的なアーティファクトをアップロードし、CloudFormationの変更セット（Change Set）を作成して、リソースの作成・更新・削除・置換の影響を表示します。この段階では変更セットは実行されません。

### `veltrunode diff [STACK_NAME]`
CloudFormation Change Set を作成せずに、現在 AWS にデプロイされているテンプレート（`GetTemplate` API で自動取得）と、ローカルの `Veltrunodefile` からコンパイルしたテンプレートを正規化（キーソート済み YAML 変換）した上で比較し、色付き unified diff を高速表示します。

- **引数**:
  - `STACK_NAME`（任意）: 対象スタック名（またはマルチスタック構成の論理スタック名）。省略時は `Veltrunodefile` から対象スタックを自動決定します（マルチスタック構成ではトポロジカル順に全スタックを比較）。
- **オプション**:
  - `--no-color` / `--color`: ANSI カラーハイライトの無効化／有効化（環境変数 `NO_COLOR` にも対応）
  - `--context <num>`: unified diff の前後コンテキスト行数（デフォルト: `3`）
  - `--stack <name>`: マルチスタック構成時の対象スタック論理名、または任意の CloudFormation スタック名
  - `--stage <stage>`: 対象ステージの上書き指定
  - `--region <region>`: AWS リージョン
  - `--format <text|json>`: 出力形式（デフォルト: `text`）
  - `--file <path>`: カスタム `Veltrunodefile` のパス
- **視覚的ハイライト表示**:
  - リソース変更サマリー（追加 `[+]` 緑、変更 `[~]` 黄、削除 `[-]` 赤）
  - unified diff 本体（追加行: 緑、削除行: 赤、変更行ペア内の差分箇所: 下線・太字インライン強調、ハンクヘッダー: シアン）
  - AWS 上にスタックが未存在の場合は新規スタック（`[NEW STACK]`）として全リソースを追加差分表示します。

### `veltrunode deploy`
検証（validate）、ビルド（build）、計画（plan）を実行し、設定されたステージポリシーに従って明示的な承認を取得した後に、変更セットを実行します。`Veltrunodefile` に `hooks` ブロック（`pre_deploy`, `post_deploy`, `on_failure`）が定義されている場合は、デプロイライフサイクルの各タイミングでフックを自動実行します。

- **主なオプション**:
  - `--yes`, `-y`: 保護対象ステージでの承認プロンプトをスキップ
  - `--skip-hooks`（エイリアス: `--no-hooks`）: `pre_deploy` / `post_deploy` / `on_failure` フックの実行をスキップ
  - `--no-rollback`: `post_deploy` フック失敗時の自動スタックロールバックを抑止
  - `--active-stage <blue|green>`: Blue/Green デプロイ時の現行アクティブ環境を明示指定
  - `--no-prune`（エイリアス: `--keep-old`）: Blue/Green トラフィック切り替え後の旧環境自動クリーンアップを抑止
  - `--format <text|json>`: 出力形式（JSON モードでは `data.hook_results`, `data.rollback_performed`, `data.blue_green` を構造化出力）
- **ライフサイクルフック実行とロールバック**:
  - `pre_deploy` フックは Change Set 作成・承認後に実行され、失敗時は Change Set を実行せずにデプロイを中断・未使用 Change Set を削除して `on_failure` を起動します。
  - `post_deploy` フックはスタック更新完了後に実行され、失敗時は直前のスタック状態への自動ロールバック（更新時は前テンプレート復元、新規作成時はスタック削除）を行った上で `on_failure` を起動します。
  - 各フックには `VELTRUNODE_STACK_NAME`, `VELTRUNODE_CHANGE_SET_NAME`, `VELTRUNODE_STAGE`, `VELTRUNODE_REGION`, `VELTRUNODE_STACK_OUTPUTS_JSON` 等の実行環境変数が自動的に引き渡されます（詳細は `docs/04-dsl-specification.md` を参照）。

### `veltrunode invoke local NAME`
ローカルPC上（コンテナ環境等）でLambda関数を疑似的に実行し、動作テストやデバッグを行います。

- **オプション**:
  - `--event <file|->`: モックイベントのJSONファイルパス、または `-` で標準入力（`veltrunode mock event` からのパイプ等）から読み込み（未指定時は空のオブジェクト `{}`）
  - `--format <text|json>`: 出力形式（デフォルト: `text`）
  - `--file <path>`: カスタム `Veltrunodefile` のパス
- **模擬されるランタイム環境変数**:
  - `AWS_LAMBDA_FUNCTION_NAME`: 関数論理名
  - `AWS_LAMBDA_FUNCTION_VERSION`: `$LATEST`
  - `AWS_LAMBDA_FUNCTION_MEMORY_SIZE`: 設定メモリサイズ（MB）
  - `AWS_REGION` / `AWS_DEFAULT_REGION`: 設定リージョン
  - `LAMBDA_TASK_ROOT`: プロジェクトソースディレクトリ
  - `_HANDLER`: ハンドラー文字列
  - `STAGE`: アプリケーションのステージ
  - `VELTRUNODE_APP`: アプリケーション名
  - および関数固有の `environment` 設定値（実行完了後に確実に元の環境変数へ復元）
- **模擬される Lambda Context オブジェクト**:
  - `aws_request_id` (UUID), `function_name`, `function_version`, `invoked_function_arn`, `memory_limit_in_mb`
  - `log_group_name`, `log_stream_name`, `deadline_ms`
  - `get_remaining_time_in_millis` / `remaining_time_in_millis`（残り実行時間ミリ秒）
- **タイムアウト制御**:
  - 関数の `timeout` 設定値（秒）に基づきローカル実行時間を監視し、超過時はタイムアウトエラーを通知します。
- **制限事項 (Limitations)**:
  - **EFSマウントのシミュレーション**: ローカル実行環境ではEFSマウントのシミュレーションはスキップされます（実行時に警告 `[WARN]` が出力されます）。

### `veltrunode dev`
ソースコード・`Veltrunodefile`・`.env*` のファイル変更をリアルタイム監視（watch）しながら、ローカル HTTP サーバー（デフォルト: `http://127.0.0.1:3000`）を起動し、エンドポイント経由で即座に最新コードを実行できる開発サーバーを提供します。

- **オプション**:
  - `--port <num>`, `-p <num>`: リッスンするポート番号（デフォルト: `3000`）
  - `--host <addr>`: バインドするホストアドレス（デフォルト: `127.0.0.1`）
  - `--efs-dir <path>`: EFS ローカルエミュレーションのベースディレクトリ（デフォルト: `.veltrunode/efs`）
  - `--env-file <path>`: 追加で読み込む `.env` ファイルパス（複数指定可）
  - `--no-watch`: ファイル監視・ホットリロードを無効化
  - `--file <path>`: カスタム `Veltrunodefile` のパス
- **自動ルーティング**:
  - `http_api`（API Gateway HTTP API v2）および `rest_api`（API Gateway REST API v1）の全ルート（パスパラメータ `{id}` / `{proxy+}` 含む）を自動的にローカルエンドポイントへマッピングします。
  - `function_url` を持つ関数は `/<function_name>`、全関数はダイレクト実行用の `/functions/<function_name>` で呼び出し可能です（API ルート未定義かつ単一関数の場合は `/` にも自動マウント）。
  - 組み込みの `GET /__veltrunode/status` から登録ルート一覧・リロード回数・EFS マッピング・読み込み済み環境変数ファイルを確認できます。
- **高速ホットリロード**:
  - ハンドラーおよび依存ソースファイル（Ruby / Python / Node.js）、`Veltrunodefile`、`.env*` の変更を検知するとサーバーを再起動せずに即座に反映し、レスポンスヘッダ `X-Veltrunode-Reload-Count` を更新します。
- **EFS ローカルディレクトリおよび環境変数の自動読み込み**:
  - プロジェクト直下の `.env`, `.env.local`, `.env.<stage>` を自動読み込みし、関数の `environment`（`secret(...)` / `parameter(...)` 動的参照のローカル上書き含む）へ注入します。
  - `efs_mount` 定義に対してローカルディレクトリ（デフォルト: `.veltrunode/efs/<mount_name>`）を自動生成・読み込みし、`VELTRUNODE_EFS_LOCAL_DIR`, `VELTRUNODE_EFS_DIR_<MOUNT_NAME>`, `VELTRUNODE_EFS_MOUNTS_JSON` として関数へ引き渡します。

### `veltrunode destroy`
スタックを削除する前に、削除計画を作成してプレビューを表示します。保護対象ステージでの実行時には、意図的な確認入力を要求します。

### `veltrunode efs verify NAME`
アクセスポイント、VPC、マウントターゲット、ルート設定、セキュリティグループ、NFS（ポート2049）、IAM権限、マウントパス、および期待されるPOSIX属性をチェックします。

### `veltrunode efs quota [NAME]`
EFS API（`DescribeFileSystems` / `DescribeAccessPoints`）を呼び出し、ファイルシステムのサイズ（Total / Standard / IA / Archive）と最大容量制限値、およびリージョン内の EFS アカウントクォータ（ファイルシステム数、マウントターゲット数）を表形式で出力します。`--format json` による構造化 JSON 出力にも対応しています。

- **引数**:
  - `NAME`（任意）: `Veltrunodefile` 内のマウント名（例: `shared_data`）またはファイルシステム ID（例: `fs-0123456789abcdef0`）。省略時はリージョン内の全 EFS ファイルシステムを一覧表示します。
- **オプション**:
  - `--format <text|json>`: 出力形式（デフォルト: `text`）
  - `--region <region>`: AWS リージョン
  - `--file <path>`: カスタム `Veltrunodefile` のパス

### `veltrunode efs bench <function_name>`
対象 Lambda 関数の VPC・EFS マウント構成を引き継ぐ一時的なベンチマーク関数を呼び出し、EFS 上での 4KB ランダム I/O および 1MB シーケンシャル I/O のレイテンシ・IOPS・スループットを測定して結果を表示します。測定に使用された一時テストファイルおよび一時関数は `ensure` により自動的にクリーンアップされます。

- **引数**:
  - `function_name`: EFS マウントが設定された対象 Lambda 関数名
- **オプション**:
  - `--format <text|json>`: 出力形式（デフォルト: `text`）
  - `--region <region>`: AWS リージョン
  - `--file <path>`: カスタム `Veltrunodefile` のパス

### `veltrunode layer inspect NAME`
ソースのハッシュ値、生成されたサイズ、互換性のあるランタイムおよびアーキテクチャ、発行履歴、および再利用の判定結果を表示します。

### `veltrunode cache prune`
ローカルビルドキャッシュ（`.veltrunode/cache`）に対して、経過日数（`prune_after_days`、デフォルト: 30日）および最大キャッシュサイズ（`max_size_mb`、デフォルト: 5000MB）に基づく LRU（Least Recently Used）クリーンアップを手動実行します。

- **オプション**:
  - `--max-size-mb <num>`: キャッシュ合計サイズの上限（MB）を上書き指定
  - `--prune-after-days <num>`: キャッシュ保持日数の上限を上書き指定
  - `--dry-run`: ファイルを削除せずに削除対象候補と解放予定サイズを表示
  - `--format <text|json>`: 出力形式（デフォルト: `text`）
  - `--file <path>`: カスタム `Veltrunodefile` のパス

### `veltrunode layer tree [NAME]`
各 Lambda 関数にアタッチされた Layer と、各 Layer から提供される Gem / ライブラリの依存関係ツリーをアスキーアート（`├──`, `└──`）形式でターミナルに描画します。

- **引数**:
  - `NAME`（任意）: 特定の関数名または Layer 名を指定すると、対象に関連するツリーのみをフィルタ表示します（省略時はアプリケーション全体の関数・Layer ツリーを表示）。
- **オプション**:
  - `--format <text|json>`: 出力形式（デフォルト: `text`）
  - `--file <path>`: カスタム `Veltrunodefile` のパス
- **表示項目**:
  - 各 Gem のバージョン、サイズ（`KB` / `MB`）、ライセンス（`MIT`, `BSD-2-Clause` 等）および依存階層
  - 複数 Layer 間で重複またはバージョン不一致となっている競合ライブラリのハイライト表示（`⚠️ [CONFLICT: duplicate / version mismatch]`）と診断警告（`VLT-LAYER-CONFLICT-001`）

### `veltrunode schedule preview NAME --count 10`
設定されたタイムゾーンにおける、将来の実行予定時刻の一覧を表示します。

### `veltrunode tail <function_name...>`
CloudWatch Logs を用いて、Lambda 関数のログをリアルタイムにターミナル上でストリーミング追跡・表示します。デバッグやステージング環境テスト時のログ確認に使用します。

- **引数**:
  - `function_name...`: ログを取得する対象関数名（1つ以上指定可能。複数指定時は各関数のログをタイムスタンプ順にマージして同時ストリーミング表示）
- **オプション**:
  - `--filter-pattern <pattern>`: CloudWatch Logs のフィルタパターン（例: `"ERROR"`, `"[timestamp, id, message]"` 等）
  - `--since <duration>`: ログの遡り取得開始時間（例: `5m`, `1h`, `30s`, `1d`。デフォルト: `5m`）
  - `--follow`: ログをリアルタイムに継続追跡（デフォルト: 有効）
  - `--no-follow`: 過去ログの最新イベントを取得・表示した後に終了
  - `--format <text|json>`: 出力形式（デフォルト: `text`）
  - `--region <region>`: AWS リージョン（Veltrunodefile または環境変数 `AWS_REGION` を上書き指定）
  - `--file <path>`: カスタム `Veltrunodefile` のパス
- **複数関数の同時ストリーミング**:
  - 複数関数を指定した場合（例: `veltrunode tail api worker`）、出力各行に関数名プレフィックス（`[api]`, `[worker]`）が付与され、複数サービス間の呼び出し連動ログをリアルタイムに追跡可能です。

### `veltrunode metrics [function]`
CloudWatch Metrics を用いて、Lambda 関数の主要メトリクス（Invocations, Errors, Error Rate, Throttles, Duration p50/p95/p99）を取得し、ターミナル上に表形式で表示します。デプロイ直後や運用の簡易ヘルスチェックを AWS コンソールを開かずに素早く実行可能です。

- **引数**:
  - `function`: メトリクスを確認する対象関数名（省略時は `Veltrunodefile` に定義された全関数のメトリクスを一覧表示）
- **オプション**:
  - `--period <1h|24h|7d>`: 集計期間（`1h`（直近1時間）、`24h`（直近24時間）、`7d`（直近7日間）等。デフォルト: `24h`）
  - `--format <text|json>`: 出力形式（デフォルト: `text`）
  - `--region <region>`: AWS リージョン（Veltrunodefile または環境変数 `AWS_REGION` を上書き指定）
  - `--file <path>`: カスタム `Veltrunodefile` のパス
- **主要メトリクス一覧**:
  - `Invocations`: 呼び出し回数合計（Sum）
  - `Errors`: エラー発生回数合計（Sum）
  - `Error Rate`: 呼び出しに対するエラー発生率（%）
  - `Throttles`: スロットル発生回数合計（Sum）
  - `Duration (p50, p95, p99)`: 実行所要時間の 50/95/99 パーセンタイル値（ミリ秒）

### `veltrunode drift detect [STACK_NAME]`
CloudFormation の `DetectStackDrift` API を呼び出してスタックのドリフト検出を開始し、完了までポーリング待機（`DescribeStackDriftDetectionStatus`）した上で、`DescribeStackResourceDrifts` により手動変更されたリソースおよびプロパティ単位の詳細差分をレポート表示します。

- **引数**:
  - `STACK_NAME`（任意）: 対象スタック名（またはマルチスタック構成の論理スタック名）。省略時は `Veltrunodefile` から対象スタックを自動決定します（マルチスタック構成では全スタックを検査）。
- **オプション**:
  - `--fail-on-drift`: ドリフトが検出された場合に終了コード `1` で終了（CI パイプラインでの定期ドリフト監視向け）
  - `--stack <name>`: マルチスタック構成時の対象スタック論理名、または任意の CloudFormation スタック名
  - `--stage <stage>`: 対象ステージの上書き指定
  - `--region <region>`: AWS リージョン（Veltrunodefile または環境変数 `AWS_REGION` を上書き指定）
  - `--format <text|json>`: 出力形式（デフォルト: `text`）
  - `--file <path>`: カスタム `Veltrunodefile` のパス
- **差分レポート内容**:
  - スタック全体のドリフト状態（`IN_SYNC` / `DRIFTED`）、検出 ID、乖離リソース件数
  - ドリフト発生リソースの論理 ID・物理 ID・リソース型・状態（`[MODIFIED]` / `[DELETED]`）
  - プロパティ単位の差分（`[~]` 変更 `NOT_EQUAL`、`[+]` 追加 `ADD`、`[-]` 削除 `REMOVE`）と Expected / Actual 値の並列表示

### `veltrunode oidc setup --provider <github|gitlab> --repo <owner/repo>`
CI/CD（GitHub Actions / GitLab CI）から永続的な AWS IAM アクセスキーを排除し、OIDC 一時クレデンシャルでデプロイするための `AWS::IAM::OIDCProvider` および最小権限 `AWS::IAM::Role` の CloudFormation テンプレートを生成します。`Veltrunodefile` が無いディレクトリでもスタンドアロン実行可能で、`Veltrunodefile` が存在する場合はアプリ名・アーティファクトバケット・リージョンを既定値として自動補完します。

- **必須オプション**:
  - `--provider <github|gitlab>`: 対象 CI OIDC プロバイダ（`github` / `gitlab`）
  - `--repo <owner/repo>`: 許可対象リポジトリ（GitHub: `owner/repo`、GitLab: `group/project` またはネストされたグループパス。ワイルドカード指定不可）
- **主なオプション**:
  - `--branch <name>`: 許可する Git ブランチ（複数回またはカンマ区切り指定可。デフォルト: `main`）
  - `--environment <name>`: 許可する CI Deployment Environment（複数回またはカンマ区切り指定可）
  - `--tag <pattern>`: 許可する Git タグ（複数回またはカンマ区切り指定可）
  - `--pull-request`: GitHub Actions の Pull Request イベント（`pull_request` クレーム）を許可
  - `--role-name <name>`: 作成する IAM Role 名（省略時は `<stack-prefix>-ci-deploy-role`）
  - `--stack-prefix <prefix>`: 最小権限ポリシーの ARN スコープに用いるスタック／リソース名プレフィックス
  - `--bucket <name>`: デプロイアーティファクト用 S3 バケット名（`ArtifactBucket` パラメータ既定値）
  - `--region <region>`: CI ワークフロースニペットに埋め込む AWS リージョン
  - `--output, -o <path>`: 生成した CloudFormation YAML をファイルに書き出し、要約と CI スニペットを表示（省略時は標準出力に純粋な CloudFormation YAML を出力）
  - `--no-create-provider`: `AWS::IAM::OIDCProvider` リソースを生成せず、アカウント内の既存プロバイダを参照
  - `--existing-provider-arn <arn>`: 既存 OIDC ID プロバイダの ARN を明示指定して参照
  - `--gitlab-host <host>`: セルフホスト GitLab のホスト名（デフォルト: `gitlab.com`）
  - `--audience <aud>`: OIDC Audience（`aud`）の上書き指定
  - `--thumbprint <sha1>`: OIDC ルート CA の 40 桁 SHA-1 サムプリント指定（複数回指定可）
  - `--max-session-duration <sec>`: 最大セッション時間（3600〜43200 秒、デフォルト: 3600）
  - `--read-only`: `plan` / `diff` / `drift` 等の読み取り専用検査ロールを生成
  - `--snippet`: GitHub Actions / GitLab CI 向けワークフロー設定スニペットのみを出力
  - `--format <text|json>`: 出力形式（`json` 指定時はテンプレート YAML・Trust Policy・Deployment Policy・CI スニペットを含む構造化 JSON を出力）

### `veltrunode compliance [check|report]`
生成された CloudFormation テンプレート（または `--template` で指定した YAML/JSON テンプレート）が **CIS AWS Foundations Benchmark v3.0** および **PCI-DSS v4.0** のセキュリティ基準（暗号化、ログ保存、最小権限、パブリックアクセス遮断）に適合しているかを監査し、具体的な修正サジェスト付きの **Markdown / PDF / JSON 監査レポート** を出力します。

- **サブコマンド**:
  - `veltrunode compliance check`: コンプライアンス検証を実行しサマリーと修正サジェストを表示
  - `veltrunode compliance report`: 監査レポートを生成（`--output report.md` / `--output report.pdf` / `--report-format markdown`）
- **オプション**:
  - `--standard <all|cis|pci-dss>`（エイリアス: `--framework`）: 評価基準の指定（デフォルト: `all`）
  - `--output, -o <path>`: 監査レポートの出力先パス（拡張子 `.md` / `.pdf` / `.json` から出力形式を自動判定）
  - `--report-format <text|markdown|pdf|json>`: 監査レポート形式の明示指定（`--output` 未指定で `markdown` を指定すると標準出力に Markdown レポートを出力）
  - `--template <path>`: 任意の CloudFormation テンプレート（YAML/JSON）を直接監査（`Veltrunodefile` 不要）
  - `--strict`: `WARN` 項目もコンプライアンス違反として終了コード `8` で終了
  - `--stage <stage>` / `--region <region>` / `--file <path>` / `--format <text|json>`: 共通オプション
- **終了コード**:
  - 適合時: `0`
  - 違反検出時（`FAIL` あり、または `--strict` で `WARN` あり）: `8`（`EXIT_POLICY_VIOLATION`、`--output` 指定時はレポートファイル書き出し後に終了）

### `veltrunode local efs <start|stop|status|verify>`
ローカル環境で Docker NFSv4 サーバーコンテナと NFS ボリュームを起動・管理し、`veltrunode invoke local` 実行時に指定マウントパス（`/mnt/shared` 等）および POSIX UID/GID を自動バインドして AWS デプロイなしで EFS 連携 Lambda 関数をテストします。

- **サブコマンド**:
  - `veltrunode local efs start`: `Veltrunodefile` の EFS マウント定義に基づき `/etc/exports`・Docker ネットワーク・NFS コンテナ・Docker NFS ボリュームを起動し、`.veltrunode/local-efs/state.json` へ状態を保存
  - `veltrunode local efs stop`: ローカル NFS コンテナ、Docker NFS ボリューム、ネットワークを停止・削除（ホスト上のエクスポートデータは保持）
  - `veltrunode local efs status`: ローカル NFS サーバーの稼働状態とマウント一覧（ボリューム名、マウントパス、POSIX UID/GID）を表示
  - `veltrunode local efs verify`: POSIX UID/GID・ルートディレクトリモード・実 I/O プローブによるパーミッション検証を実行（不一致時は終了コード `3`）
- **オプション**:
  - `--nfs-image <image>`: NFS サーバーコンテナの Docker イメージ（デフォルト: `erichough/nfs-server:latest`）
  - `--nfs-port <port>`: ホスト側公開 NFS ポート（デフォルト: `2049`）
  - `--efs-dir <path>`: ローカル NFS データ・状態保存ディレクトリの変更（デフォルト: `.veltrunode/local-efs`）
  - `--uid <num>` / `--gid <num>`: POSIX UID/GID の上書き指定
  - `--container-probe`: `local efs verify` 時に Docker コンテナ内から NFS マウントへ実アクセスして `id -u`/`id -g`/`stat` を検証
  - `--no-local-efs`: `veltrunode invoke local` 実行時に自動 NFS バインドを無効化してホスト直接実行へフォールバック
  - `--format <text|json>` / `--file <path>`: 共通オプション

### `veltrunode tune <function>`
AWS Lambda Power Tuning を CLI から実行し、複数のメモリ設定（128 MB〜10,240 MB）でベンチマークを並列実行して実行時間（平均・p95・最大消費メモリ）と AWS Lambda 料金（x86_64 / arm64 対応）を比較し、最適なトレードオフ点を自動算出・レポート表示します。`--apply` オプションにより推奨メモリ値を `Veltrunodefile` へワンクリック適用できます。

- **引数**:
  - `function`: チューニング対象の関数名（`Veltrunodefile` 内の `function` 定義名）
- **実行モード**:
  - **ネイティブ並列ベンチマークモード（デフォルト）**: Step Functions の事前構築なしで、指定された各メモリ値の一時バージョンを発行して並列スレッドで `lambda:Invoke`（`LogType: Tail`）を実行し、終了後に元のメモリ設定を自動復元・一時バージョンをクリーンアップします。
  - **AWS Step Functions 連携モード**: `--state-machine <arn>`（または環境変数 `VELTRUNODE_POWER_TUNING_SFN_ARN`）を指定すると、公式 AWS Lambda Power Tuning State Machine をトリガー・ポーリングして結果および可視化 URL を取得します。
- **オプション**:
  - `--power-values <list>`（エイリアス: `--memory-values`）: 計測するメモリ設定（MB）のカンマ区切りリスト（デフォルト: `128,256,512,1024,1536,2048,3008`）
  - `--strategy <balanced|cost|speed>`: 最適化戦略（デフォルト: `balanced`）
  - `--balanced-weight <0.0..1.0>`: `balanced` 戦略時のコスト重視度（`0.0` で速度最優先、`1.0` でコスト最優先、デフォルト: `0.5`）
  - `--num <count>`（エイリアス: `--iterations`）: メモリ構成あたりの実行回数（1〜100、デフォルト: `10`）
  - `--payload <json>` / `--event <path>`: ベンチマーク呼び出し時に渡すイベント JSON
  - `--state-machine <arn>`: 公式 AWS Lambda Power Tuning Step Functions State Machine ARN
  - `--apply`: 算出された最適メモリ値を `Veltrunodefile` の対象関数へ構文検証付きでワンクリック自動適用（`--dry-run` 併用で差分プレビューのみ表示）
  - `--no-parallel`: 並列実行を無効化して逐次ベンチマークを実行
  - `--region <region>` / `--stage <stage>` / `--file <path>` / `--format <text|json>`: 共通オプション

### `veltrunode efs cost [NAME]`
EFS の保存データ量とアクセス頻度に基づき、Standard / Infrequent Access (IA) / Archive ストレージクラスの月額費用と最適な `transition_to_ia` 日数（7日, 14日, 30日等）をシミュレーションし、試算レポートおよび推奨 `lifecycle_policies` DSL スニペットを表示します。

- **引数**:
  - `NAME`（任意）: 対象 EFS マウント名またはファイルシステム ID（`--size-gb` 指定時は表示名として使用）
- **オプション**:
  - `--size-gb <num>`: 総データ量（GB）を指定してオフライン試算（省略時は AWS EFS から実データ量を自動取得）
  - `--access-pattern <hot|balanced|cold>`: アクセス頻度プロファイル（デフォルト: `balanced`）
  - `--hot-ratio <0..100>`: アクティブに頻繁アクセスされるデータ割合（%）の上書き指定
  - `--monthly-read-gb <num>`: 月間データ読み取り量（GB）の明示指定
  - `--storage-class <standard|one-zone>`: EFS ストレージ冗長種別（デフォルト: `standard`）
  - `--archive-days <days>`: Archive 移行日数の指定（デフォルト: `90`）
  - `--region <region>` / `--file <path>` / `--format <text|json>`: 共通オプション

### `veltrunode bench arch <function>`（エイリアス: `veltrunode graviton <function>` / `veltrunode compare arch <function>`）
同一の Lambda デプロイパッケージ（コード・ハンドラー・環境変数・VPC/EFS 設定）を使用して、`x86_64` と `arm64`（AWS Graviton）の両アーキテクチャで一時ベンチマーク関数を自動作成・実行し、所要時間（Avg / p50 / p95 / Cold Start）・最大消費メモリ・実行ミリ秒あたり料金・視覚的な比較グラフ・推定年間削減額をまとめた定量レポートを出力します。測定終了後、作成した一時関数は `ensure` により自動で削除されます。

```bash
# 対象関数を x86_64 と arm64 の両方で実ベンチマークし、月間 1,000 万回呼び出し想定の年間削減額を試算
veltrunode bench arch api --num 20 --monthly-invocations 10M

# エイリアスでの実行（JSON 形式で CI / レポート連携）
veltrunode graviton worker --memory 512 --payload '{"task":"resize"}' --format json
```

- **引数**:
  - `function`: 比較対象の関数名（`Veltrunodefile` 内の `function` 定義名、またはデプロイ済み AWS Lambda 関数名）
- **オプション**:
  - `--num <count>`（エイリアス: `--iterations`）: 各アーキテクチャあたりの計測呼び出し回数（1〜100、デフォルト: `10`）
  - `--warmup <count>`: 計測統計から除外するウォームアップ呼び出し回数（0〜10、デフォルト: `1`。初回 Init Duration をコールドスタート時間として別途記録）
  - `--memory <mb>`: 比較計測時のメモリ割り当て（MB、128〜10,240。省略時は対象関数の現在メモリ値）
  - `--monthly-invocations <num>`（エイリアス: `--monthly`）: 年間削減額試算に用いる月間呼び出し数（`1000000`, `10M`, `500K` 等の略記に対応。省略時は CloudWatch Metrics の直近 30 日間 Invocations 合計から自動取得し、取得不可時は `1,000,000` 回/月を既定値として使用）
  - `--payload <json>` / `--event <path>`: 両アーキテクチャへ同一に送信するテストイベント JSON
  - `--no-parallel`: 両アーキテクチャのベンチマークを並列ではなく逐次実行
  - `--region <region>` / `--stage <stage>` / `--file <path>` / `--format <text|json>`: 共通オプション
- **出力内容**:
  - **比較テーブル**: Avg / p50 / p95 / Cold Start 所要時間（ms）、課金時間（Billed Duration）、最大消費メモリ（Max Memory Used）、実行 1 ms あたりコンピュート単価（`$/ms`・`$/1M ms`）、実効合計コスト/ms、100 万回呼び出し料金、月額・年額コスト
  - **ASCII 比較グラフ**: 所要時間・ミリ秒あたりコンピュート料金・100 万回料金・消費メモリ・推定年間コストの横棒グラフ比較
  - **推定年間削減額と規模別プロジェクション**: 対象トラフィックおよび `1M / 10M / 100M invokes/month` における月額・年間削減見込み（USD）、移行判定（`MIGRATE TO ARM64 (Graviton)` / `KEEP X86_64` / `NEUTRAL`）、および `architecture :arm64` の `Veltrunodefile` スニペット

### `veltrunode cost estimate`（エイリアス: `veltrunode cost diff` / `veltrunode cost`）
デプロイ前にインフラ構成変更が月額・年額の AWS 費用へ与える影響を事前予測（FinOps）します。`Veltrunodefile` で定義された Lambda 関数（アーキテクチャ `x86_64` / `arm64`、メモリサイズ、512 MB 超のエフェメラルストレージ、エイリアスの Provisioned Concurrency）、EFS マウント（Standard / IA / Archive ライフサイクル比率および Provisioned Throughput）、CloudWatch Alarms、API Gateway（HTTP / REST）、EventBridge Scheduler、およびマルチスタック構成全体を集計し、ターミナル表・構造化 JSON・PR コメント向け Markdown コスト差分レポートを出力します。

```bash
# 基本的な月額・年額コスト見積もり（デフォルトは内蔵のリージョン別静的料金表を使用）
veltrunode cost estimate --monthly-invocations 5M --avg-duration-ms 150 --efs-gb 100

# AWS Pricing API から最新単価を取得して見積もり（権限不足やオフライン時は静的料金表へ安全にフォールバック）
veltrunode cost estimate --use-pricing-api --usage-file .veltrunode/usage.yml

# origin/main ブランチの Veltrunodefile と比較し、PR 連携用 Markdown コスト差分レポートを出力
veltrunode cost estimate --base-ref origin/main --monthly-invocations 10M --markdown > cost-diff.md

# 事前保存した JSON スナップショットまたは比較元 Veltrunodefile との差分をファイル出力
veltrunode cost estimate --baseline baseline-cost.json --output reports/pr-cost-diff.md
```

- **オプション**:
  - `--monthly-invocations <num>`（エイリアス: `--monthly`）: 関数あたりの既定月間呼び出し数（`1000000`, `10M`, `500K`, `1.5B` 等の略記に対応。デフォルト: `1,000,000`）
  - `--avg-duration-ms <ms>`（エイリアス: `--duration-ms`）: 関数あたりの既定平均実行時間（ms、デフォルト: `100`）
  - `--efs-gb <gb>`（エイリアス: `--efs-storage-gb`）: EFS マウントあたりの既定保存データ量（GB、デフォルト: `10`）
  - `--usage-file <path>`: 関数ごと・EFS マウントごと・API Gateway ごとの予想トラフィックやストレージ容量を上書きする YAML / JSON ファイル
  - `--baseline <path>`（エイリアス: `--compare`, `--diff-base`）: 比較ベースラインとする過去の見積もり JSON スナップショットまたは変更前 `Veltrunodefile` のパス
  - `--base-ref <git-ref>`: `git show <ref>:<Veltrunodefile>` でベースライン定義を取得してコスト差分を算出する Git 参照（例: `origin/main`）
  - `--pricing-source <static|api|auto>`: 料金単価ソースの指定（デフォルト: `static`）。`api` / `auto` 指定時は `aws-sdk-pricing`（`us-east-1` エンドポイント）から `AWSLambda` / `AmazonEFS` のオンデマンド単価を取得し、取得失敗時は `VLT-AWS-COST-PRICING` 警告付きで内蔵のリージョン別静的料金表へフォールバックします
  - `--use-pricing-api`: `--pricing-source api` のショートハンドフラグ
  - `--include-free-tier`（エイリアス: `--free-tier`）: AWS Lambda の Always-Free Tier（月間 100 万リクエスト + 400,000 GB-秒）を控除して試算
  - `--markdown`（エイリアス: `--pr-comment`）: GitHub / GitLab PR コメント貼り付け用の生 Markdown レポート（`<!-- veltrunode-cost-estimate -->` マーカー・影響サマリー・リソース別増減テーブル・サービス別構成比・FinOps 最適化ヒント・折りたたみ前提条件ブロック付き）を標準出力へ直接出力
  - `--report-format <markdown|json>`: `--output` 出力時のフォーマット明示指定（省略時は拡張子 `.json` なら JSON、それ以外は Markdown を出力）
  - `--output <path>` / `-o <path>`: レポート（Markdown またはベースライン用 JSON スナップショット）を指定パスへ保存
  - `--region <region>` / `--stage <stage>` / `--file <path>` / `--format <text|json|markdown>`: 共通オプション（`--format json` では `data.markdown` にも PR 用 Markdown 文字列を格納）

- **`--usage-file`（YAML）の記述例**:
```yaml
functions:
  api:
    monthly_invocations: 20M
    avg_duration_ms: 180
  worker:
    monthly_invocations: 500K
    avg_duration_ms: 1200
efs:
  shared_data:
    storage_gb: 250
    ia_ratio: 0.7
    archive_ratio: 0.1
api_gateway:
  monthly_requests: 20M
```

- **GitHub Actions での PR コスト差分コメント連携例**:
```yaml
- name: Estimate AWS Cost Diff
  run: |
    veltrunode cost estimate \
      --base-ref origin/${{ github.base_ref }} \
      --usage-file .veltrunode/usage.yml \
      --output cost-report.md
- name: Comment PR with Cost Diff
  uses: marocchino/sticky-pull-request-comment@v2
  with:
    header: veltrunode-cost-estimate
    path: cost-report.md
```

### `veltrunode mock event <service>`
`veltrunode invoke local` やローカルユニットテストで利用できる、AWS 標準形式のモックイベント JSON を生成・カスタマイズして標準出力または指定ファイルへ出力します。`Veltrunodefile` が存在しないディレクトリでも単体で実行可能です。

```bash
# Amazon S3 ObjectCreated:Put イベントを標準出力へ生成し、そのまま invoke local へパイプ実行
veltrunode mock event s3:put --bucket my-uploads --key 2026/report.csv --size 4096 \
  | veltrunode invoke local processor --event -

# Amazon SQS バッチ受信イベント（FIFO キュー対応）をファイルへ保存
veltrunode mock event sqs:receive --queue orders.fifo --body '{"orderId":101}' \
  --attr traceId=abc-123 --output events/sqs-order.json

# Amazon API Gateway HTTP API (Payload Format Version 2.0) リクエストイベントを生成
veltrunode mock event apigw:v2 --method POST --path '/v1/orders?env=prod' \
  --header 'X-Api-Key: secret' --body '{"sku":"A-01"}'

# Amazon EventBridge Scheduler トリガーイベントを生成
veltrunode mock event scheduler:trigger --schedule-name nightly-billing \
  --detail '{"dryRun":false}' --output events/nightly.json

# 対応サービスとカスタマイズ可能パラメータの一覧を表示
veltrunode mock event --list
```

- **対応サービス (`<service>`)**:
  - `s3:put`（エイリアス: `s3`, `s3:object-created`, `s3:putobject`）: Amazon S3 `ObjectCreated:Put` イベント通知（`eventVersion: "2.1"`、`s3.object.key` は AWS 仕様通りに URL エンコード）
  - `sqs:receive`（エイリアス: `sqs`, `sqs:message`）: Amazon SQS Lambda イベントソースマッピングペイロード（`md5OfBody` 自動計算、`.fifo` キューでの FIFO 属性自動付与）
  - `apigw:v2`（エイリアス: `apigw`, `apigw:http`, `http-api`）: Amazon API Gateway HTTP API Payload Format 2.0 リクエストイベント（パス内クエリ自動分離、ヘッダー小文字正規化、Base64 ボディエンコード対応）
  - `scheduler:trigger`（エイリアス: `scheduler`, `eventbridge`, `eventbridge:schedule`）: Amazon EventBridge Scheduler / Scheduled Event ペイロード（`source: "aws.events"` 指定時は EventBridge Rule ARN 形式を自動出力）
- **主なカスタマイズオプション**:
  - **S3 (`s3:put`)**: `--bucket <name>`, `--key <key>`, `--size <bytes>`, `--etag <hex>`, `--event-name <name>`, `--records <num>`
  - **SQS (`sqs:receive`)**: `--queue <name>`（エイリアス: `--queue-name`）, `--body <str>`（エイリアス: `--message`）, `--message-id <id>`, `--message-group-id <id>`, `--deduplication-id <id>`, `--attr <k=v>`（複数指定可）, `--records <num>`
  - **API Gateway (`apigw:v2`)**: `--method <verb>`（エイリアス: `--http-method`）, `--path <path>`, `--route-key <key>`, `--query <k=v>`（複数指定可）, `--path-param <k=v>`（複数指定可）, `--header <k:v>`（複数指定可）, `--body <str>`, `--base64`, `--stage <stage>`, `--api-id <id>`, `--host <domain>`
  - **EventBridge Scheduler (`scheduler:trigger`)**: `--schedule-name <name>`（エイリアス: `--schedule`）, `--schedule-group <group>`, `--source <src>`, `--detail-type <type>`, `--detail <json>`（エイリアス: `--payload`）
  - **共通・出力オプション**:
    - `--param <k=v>`（複数指定可）: サービス横断の汎用パラメータ上書き
    - `--region <region>` / `--account-id <12digits>` / `--time <iso8601>`: リージョン・アカウント ID・タイムスタンプの上書き
    - `--output <path>` / `-o <path>`: 生成したイベント JSON をファイルへ保存（親ディレクトリを自動作成）
    - `--compact`（エイリアス: `--minify`）: 1 行のコンパクト JSON として出力
    - `--list`: 対応サービス・エイリアス・パラメータ一覧を表示
    - `--format <text|json>`: デフォルト（`text`）は純粋な AWS イベント JSON を標準出力。`json` 指定時は共通 JSON エンベロープ（`data.service`, `data.event`, `data.metadata`, `data.output_path`）で出力

### `veltrunode console [function]`（エイリアス: `veltrunode repl [function]`）
`Veltrunodefile` で定義された Lambda 関数の環境変数（`.env` / `.env.<stage>` / EFS ローカルマッピング含む）、プロジェクトの Gem・Bundler レイヤー（`vendor/bundle`・ビルド済み Ruby Layer）、および関数コード・モデルクラス（`lib/`・`app/models/`・`models/`）をロードした対話型 Ruby シェル（IRB / Pry）を起動します。セッション内ではモックイベントオブジェクト（`event` / `Event`）およびモックコンテキストオブジェクト（`context` / `Context`）が自動提供され、ハンドラーやモデルを対話的に即座にデバッグできます。

```bash
# 単一関数アプリまたはアプリ全体モードで IRB セッションを起動
veltrunode console

# 特定関数の環境変数とハンドラーをロードして IRB を起動
veltrunode console orders --stage staging

# 初期モックイベント（s3:put / sqs:receive / apigw:v2 / scheduler:trigger）を自動注入して起動
veltrunode console orders --mock-event s3:put

# Pry で起動（Pry 未導入環境では自動で IRB へフォールバック）
veltrunode console orders --pry

# ワンライナー評価モード（CI や非対話デバッグで関数呼び出しや ENV 確認を実行）
veltrunode console orders --mock-event apigw:v2 -e 'invoke'
```

- **引数**:
  - `function`（任意）: ロード対象の関数論理名。省略時は単一関数アプリならその関数を自動選択し、複数関数アプリではアプリ全体モード（共通環境変数・全レイヤー・全関数ロード）で起動します。
- **オプション**:
  - `--shell <irb|pry|auto>`: 使用する対話型シェル（デフォルト: `irb`）。`pry` 指定時に `pry` gem が未導入の場合は警告を表示して IRB へフォールバックします
  - `--irb` / `--pry`: シェル選択ショートハンド
  - `--eval <code>` / `-e <code>`: 対話シェルを起動せず、同一コンソールコンテキスト（`ENV`・ロード済みコード・`Event`・`Context`）上で Ruby 式を評価して結果を出力・終了
  - `--event <file>`: 初期 `event` / `Event` オブジェクトへ読み込むイベント JSON ファイルパス
  - `--mock-event <service>`: `veltrunode mock event` と連携し、指定サービス（`s3:put`, `sqs:receive`, `apigw:v2`, `scheduler:trigger`）の標準モックイベントを初期 `Event` に自動生成
  - `--env-file <path>`: 追加で読み込む `.env` ファイル（複数指定可）
  - `--efs-dir <path>`: EFS ローカルマッピングのベースディレクトリ上書き（デフォルト: `.veltrunode/efs`）
  - `--require <path>` / `-r <path>`: コンソール起動時に追加でロードする Ruby ファイル（複数指定可）
  - `--no-bundler`: プロジェクト `Gemfile` に対する Bundler セットアップをスキップ
  - `--no-load`: プロジェクトおよび関数ハンドラーの Ruby ファイル自動ロードをスキップ
  - `--region <region>` / `--stage <stage>` / `--file <path>` / `--format <text|json>`: 共通オプション
- **コンソール内で利用できるオブジェクト・ヘルパー**:
  - `event` / `Event`: 現在のモック Lambda イベント（Hash 互換。`event.mock!('apigw:v2', method: 'POST', path: '/orders')` で差し替え可能）
  - `context` / `Context`: 現在のモック `LambdaContext`（`function_name`, `memory_limit_in_mb`, `aws_request_id`, `get_remaining_time_in_millis` 等）
  - `invoke(ev = event, ctx = context)`（エイリアス: `call`）: ロード済みの対象関数ハンドラーを直接呼び出して結果を返却
  - `mock_event(service, **opts)` / `mock_event!(service, **opts)`: 標準 AWS モックイベントを生成（`!` 付きは現在の `event` を上書き）
  - `env(reveal: false)`: コンソールへ展開された環境変数一覧を表示（デフォルトでシークレット値は `[FILTERED]` にマスク）
  - `reload!`: `.env` ファイルとプロジェクト／関数 Ruby ソースコードを再読み込み
  - `select_function(:name)`: 複数関数アプリでアクティブな対象関数・`ENV`・`Context` を動的切替
  - `reset_context!`: `aws_request_id` と残り実行時間をリフレッシュ
  - `help`: コンソール内ヘルパー一覧を表示

### `veltrunode scaffold [DIR]`
ユースケース別のベストプラクティスに基づいたディレクトリ構成・サンプルハンドラー・`Veltrunodefile`・`Gemfile`・サンプルイベント JSON・動作確認用 RSpec テストスイート・GitHub Actions CI ワークフローを対話的またはワンライナーで一括生成します。

```bash
# 対話モードでテンプレート・アプリ名・リージョン・アーキテクチャを選択して生成
veltrunode scaffold

# HTTP API (API Gateway v2) プロジェクト雛形を生成
veltrunode scaffold my-api --template=api --name my-api --arch arm64

# SQS 部分バッチ失敗 + EventBridge Scheduler ワーカー雛形を生成
veltrunode scaffold my-worker --template=worker --region ap-northeast-1

# EFS 機械学習推論・大容量データ処理ワークロード雛形を生成
veltrunode scaffold my-ml-app --template=efs-heavy

# 利用可能なテンプレート一覧を表示
veltrunode scaffold --list-templates
```

- **引数**:
  - `DIR`（任意）: プロジェクト雛形の出力先ディレクトリ（省略時は対話モードで入力、非対話モード時はカレントディレクトリ `.`）
- **対応テンプレート (`--template` / `-t`)**:
  - `api`（エイリアス: `http`, `http-api`, `apigw`）: API Gateway HTTP API (v2) 構成（CORS、`GET /health`, `GET /items`, `POST /items`, `GET /items/{id}`、レスポンスビルダー、サンプルイベント、`spec/functions/*_spec.rb`、`spec/scaffold_smoke_spec.rb`）
  - `worker`（エイリアス: `sqs`, `eventbridge`, `async`, `queue`）: SQS 部分バッチ失敗（`ReportBatchItemFailures`）ワーカー + EventBridge Scheduler 定期ジョブ構成（アラーム、ジョブプロセッサ、サンプルイベント、部分失敗検証 RSpec 同梱）
  - `efs-heavy`（エイリアス: `efs`, `ml`, `data`）: EFS マウント（ライフサイクル IA 移行・アラーム・POSIX UID/GID 検証・3,008 MB メモリ・2,048 MB エフェメラルストレージ）を用いた機械学習推論・大容量データ同期構成（アトミック書き込みストレージヘルパー、推論＆同期ハンドラー、RSpec 同梱）
- **オプション**:
  - `--template <name>` / `-t <name>`: 生成するテンプレート名（`api` | `worker` | `efs-heavy`）
  - `--name <app_name>`（エイリアス: `--app-name`）: `Veltrunode.application` に設定するアプリケーション名
  - `--arch <arm64|x86_64>`（エイリアス: `--architecture`）: ターゲット CPU アーキテクチャ（デフォルト: `arm64`）
  - `--ruby-version <3.2|3.3|3.4>`: Ruby ランタイムバージョン（デフォルト: `3.3`）
  - `--dir <path>`: 出力先ディレクトリの明示指定
  - `--interactive` / `--no-interactive`: 対話プロンプトの強制有効化／無効化（`--template` 未指定かつ TTY 時は自動で対話起動、`--yes` / `--format json` 時は自動スキップ）
  - `--force`（エイリアス: `--overwrite`）: 既存ファイルが存在する場合に上書き許可（デフォルトは既存ファイルをスキップ保護）
  - `--list-templates`（または `veltrunode scaffold list`）: 利用可能なテンプレートとエイリアス一覧を表示
  - `--region <region>` / `--format <text|json>` / `--yes`: 共通オプション

### `veltrunode lsp`（エイリアス: `veltrunode language-server`）
`Veltrunodefile` 向けの Language Server Protocol (LSP 3.17) サーバーを標準入出力（stdio JSON-RPC 2.0）で起動します。Neovim、IntelliJ（LSP4IJ）、Helix、Zed、VS Code 等のエディタから接続し、リアルタイム構文・バリデーション診断（`textDocument/diagnostic` / `publishDiagnostics`）、コンテキスト別 DSL キーワード＆参照名補完（`textDocument/completion`）、Markdown ホバー解説（`textDocument/hover`）、定義ジャンプ（`textDocument/definition`）、アウトライン表示（`textDocument/documentSymbol`）を提供します。

```bash
# エディタ LSP クライアントから stdio で起動
veltrunode lsp --stdio

# デバッグ用に JSON-RPC トレースログをファイルへ記録しながら起動
veltrunode lsp --stdio --log-file /tmp/veltrunode-lsp.log
```

- **オプション**:
  - `--stdio`: 標準入出力トランスポートを使用（デフォルト。エディタクライアントとの互換用フラグ）
  - `--log-file <path>`: JSON-RPC 送受信トレースログの出力先ファイルパス（標準出力はプロトコル通信専用のため、デバッグログはファイルへ分離出力されます）

### `veltrunode scan [SBOM_PATH]`
`veltrunode build` で生成された SBOM（`build/sbom.cdx.json` 等の CycloneDX 1.5 または SPDX 2.3 JSON）を **Trivy**、**Grype**、または **OSV**（`osv-scanner` CLI / ネイティブ OSV.dev API）でスキャンし、脆弱性のある Gem（CVE ID、深刻度、CVSS スコア、インストール済みバージョン、修正バージョン）を一覧表示します。閾値以上（デフォルト: `HIGH` 以上 = Critical / High）の脆弱性が検出された場合は診断コード `VLT-BUILD-SBOM-VULN` とともに終了コード `8`（`EXIT_POLICY_VIOLATION`）で終了し、CI パイプラインでのデプロイを自動抑止します。

```bash
# デフォルトの build/sbom.cdx.json を利用可能なスキャナーで自動スキャン
veltrunode scan

# Trivy を指定し、Critical 検出時のみ CI 失敗にする
veltrunode scan --sbom build/sbom.cdx.json --scanner trivy --fail-on critical

# Grype で未修正の脆弱性を除外して JSON 出力
veltrunode scan build/sbom.cdx.json --scanner grype --ignore-unfixed --format json

# 外部バイナリなしで OSV.dev API へ照会し、Markdown レポートをファイル出力
veltrunode scan --scanner osv --osv-api --output build/security-scan.md
```

- **引数**:
  - `SBOM_PATH`（任意）: スキャン対象の SBOM JSON ファイルパス（省略時は `--sbom` → `build/sbom.cdx.json` → `build/sbom.spdx.json` の順に自動探索）
- **オプション**:
  - `--sbom <path>`: スキャン対象の SBOM ファイルパス（CycloneDX / SPDX JSON）
  - `--scanner <auto|trivy|grype|osv>`: 使用する脆弱性スキャナー（デフォルト: `auto` = `trivy` → `grype` → `osv` の順で自動選択）
  - `--fail-on <critical|high|medium|low|none>`: 終了コード `8`（`EXIT_POLICY_VIOLATION`）を返す最小深刻度閾値（デフォルト: `high` = Critical / High で失敗、`none` で常に終了コード `0`）
  - `--severity <critical|high|medium|low|none>`: レポートに表示する最小深刻度フィルタ（デフォルト: `low`）
  - `--ignore-unfixed`: 修正バージョンが公開されていない脆弱性を除外
  - `--offline`: ネットワーク・DB 更新なしのオフラインモードで実行
  - `--osv-api`: `osv-scanner` CLI を使わず OSV.dev REST API を直接照会
  - `--markdown` / `--report-format <text|markdown|json>` / `--output <path>` / `-o <path>`: レポート形式およびファイル保存先指定
  - `--format <text|json>`: 共通 JSON スキーマ出力

### `veltrunode completion <bash|zsh|fish>`
各シェル（Bash / Zsh / Fish）向けのタブ補完スクリプトを標準出力へ生成します。サブコマンド（`build`, `deploy`, `plan`, `efs`, `layer`, `local efs`, `tune`, `bench arch` 等）やコマンド固有オプションの補完に加え、`veltrunode __complete`（エイリアス: `veltrunode completion candidates`）を通じて現在の `Veltrunodefile` から解析した関数名・ステージ名・Layer 名・EFS マウント名・スケジュール名・スタック名をリアルタイムに動的補完します。

```bash
# Bash（~/.bashrc へ追記して永続化）
eval "$(veltrunode completion bash)"

# Zsh（~/.zshrc の compinit 以降に追記、または fpath 配下へ _veltrunode として保存）
eval "$(veltrunode completion zsh)"
# または
veltrunode completion zsh > "${fpath[1]}/_veltrunode"

# Fish（即時適用、または completions ディレクトリへ保存）
veltrunode completion fish | source
# または
veltrunode completion fish > ~/.config/fish/completions/veltrunode.fish
```

- **引数**:
  - `shell`: 補完スクリプトを生成する対象シェル（`bash`, `zsh`, `fish`）
- **オプション**:
  - `--format <text|json>`: `text`（デフォルト）はシェルへそのまま `eval` / `source` 可能な純粋なスクリプトを出力。`json` は `data.shell`, `data.script`, `data.install` を含む構造化 JSON を出力
- **動的補完の仕組み**:
  - 補完時にコマンドライン上の `--file <path>`（省略時はカレントディレクトリの `Veltrunodefile`）を自動検出し、`veltrunode __complete <functions|stages|layers|mounts|schedules|stacks|vpcs>` を呼び出して定義済みリソース名を候補表示します。
  - 編集途中で構文エラーや未設定の環境変数が含まれている `Veltrunodefile` でも、静的解析フォールバックにより補完エラーを出さず安全に関数名・ステージ名候補を返却します。

## 終了コード (Exit Codes)

- 0: 成功
- 1: ドリフト検出（`veltrunode drift detect --fail-on-drift` 指定時）
- 2: 無効な入力（不正な引数、イベントファイル不在・不正JSON、タイムアウト、ハンドラー実行エラー等）
- 3: バリデーション失敗
- 4: AWS認証失敗 / アカウント情報の不整合
- 5: ビルド失敗
- 6: プラン（計画）失敗
- 7: デプロイ失敗
- 8: ポリシー違反による拒否

## 出力形式

通常は人間に読みやすいテキスト形式（標準出力）で出力されます。`--format json` オプションを指定すると、CI/CDツールとの連携に適した構造化JSON形式で出力されます。

### JSON出力の共通スキーマ

全コマンドの JSON 出力は以下の共通スキーマに基づき、`jq` などのツールで直接パース可能です。

```json
{
  "command": "deploy",
  "status": "success|error",
  "diagnostics": [...],
  "data": { ... }
}
```

- **`command`**: 実行された CLI コマンド名（例: `"deploy"`, `"build"`, `"validate"` 等）
- **`status`**: コマンドの実行結果（`"success"` または `"error"`）
- **`diagnostics`**: 診断情報オブジェクト（`Diagnostic`）の配列。エラーや警告が含まれます（存在しない場合は空配列 `[]`）
- **`data`**: コマンド固有の構造化データ（成功時のアーティファクト情報や実行結果、失敗時のエラーコードおよびメッセージ等）

### 機密情報の自動マスク

`Veltrunodefile` の `env(..., secret: true)` で secret マークされた値や機密情報は、JSON 出力時（`data`、`diagnostics`、メッセージ文字列等）に自動的に `[FILTERED]` としてマスクされ、CI/CD のログや標準出力にシークレットが平文で露出することを防止します。

