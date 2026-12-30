# frozen_string_literal: true

module Veltrunode
  module LSP
    # Veltrunodefile DSL のキーワード・ブロック・属性・動的参照ヘルパーおよび列挙値の仕様カタログ。
    # LSP の textDocument/completion および textDocument/hover 双方の単一情報源として機能する。
    module DslCatalog
      # LSP CompletionItemKind constants (LSP 3.17)
      KIND_METHOD = 2
      KIND_FUNCTION = 3
      KIND_FIELD = 5
      KIND_VARIABLE = 6
      KIND_CLASS = 7
      KIND_MODULE = 9
      KIND_PROPERTY = 10
      KIND_VALUE = 12
      KIND_ENUM = 13
      KIND_KEYWORD = 14
      KIND_SNIPPET = 15
      KIND_REFERENCE = 18

      Entry = Struct.new(
        :name,
        :scopes,
        :signature,
        :detail,
        :documentation,
        :snippet,
        :kind,
        :example,
        keyword_init: true
      ) do
        def hover_markdown
          parts = ["```ruby\n#{signature}\n```", documentation]
          parts << "**Example:**\n```ruby\n#{example}\n```" if example && !example.empty?
          parts.join("\n\n")
        end

        def to_completion_item
          item = {
            'label' => name,
            'kind' => kind,
            'detail' => detail,
            'documentation' => {
              'kind' => 'markdown',
              'value' => hover_markdown
            }
          }
          if snippet && !snippet.empty?
            item['insertText'] = snippet
            item['insertTextFormat'] = 2 # Snippet
          end
          item
        end
      end

      ENTRIES = [
        # Root
        Entry.new(
          name: 'Veltrunode.application',
          scopes: %i[root],
          signature: 'Veltrunode.application(name) { ... }',
          detail: 'Define a Veltrunode application',
          documentation: 'Declares the root Veltrunode serverless application block in `Veltrunodefile`.',
          snippet: "Veltrunode.application '${1:my-app}' do\n  aws region: '${2:ap-northeast-1}'\n  $0\nend",
          kind: KIND_MODULE,
          example: "Veltrunode.application 'orders-api' do\n  aws region: 'ap-northeast-1'\nend"
        ),

        # Application-level DSL keywords
        Entry.new(
          name: 'aws',
          scopes: %i[application],
          signature: 'aws(region:, account: nil)',
          detail: 'Configure AWS region and account constraint',
          documentation: 'Sets the target AWS region (e.g. `ap-northeast-1`) and optional 12-digit account constraint.',
          snippet: "aws region: '${1:ap-northeast-1}'",
          kind: KIND_PROPERTY,
          example: "aws region: 'ap-northeast-1', account: '123456789012'"
        ),
        Entry.new(
          name: 'stage',
          scopes: %i[application],
          signature: 'stage(name)',
          detail: 'Set deployment stage (:dev, :staging, :prod)',
          documentation: 'Sets the default deployment stage name for the application stack.',
          snippet: 'stage :${1:dev}',
          kind: KIND_PROPERTY,
          example: 'stage :prod'
        ),
        Entry.new(
          name: 'runtime',
          scopes: %i[application function],
          signature: 'runtime(ruby: "3.3", architecture: :arm64) | runtime("ruby3.3")',
          detail: 'Configure Lambda runtime and CPU architecture',
          documentation: 'Configures the Lambda runtime (`ruby3.2`..`ruby3.4`, `python3.12`, `nodejs20.x`) ' \
                         'and optional CPU architecture (`:x86_64` or `:arm64`).',
          snippet: "runtime ruby: '${1:3.3}', architecture: :${2:arm64}",
          kind: KIND_PROPERTY,
          example: "runtime ruby: '3.3', architecture: :arm64"
        ),
        Entry.new(
          name: 'defaults',
          scopes: %i[application],
          signature: 'defaults { ... }',
          detail: 'Define application-wide function defaults',
          documentation: 'Defines shared defaults (logs retention, tags, alarms, insights, env, async_invoke) ' \
                         'inherited by all functions.',
          snippet: "defaults do\n  logs retention_days: ${1:14}\n  $0\nend",
          kind: KIND_KEYWORD,
          example: "defaults do\n  logs retention_days: 30\n  alarms :recommended\nend"
        ),
        Entry.new(
          name: 'function',
          scopes: %i[application stack],
          signature: 'function(logical_name, **options) { ... }',
          detail: 'Define an AWS Lambda function',
          documentation: 'Declares an `AWS::Lambda::Function` resource with handler, memory, timeout, layers, ' \
                         'EFS mounts, IAM permissions, alarms, and event triggers.',
          snippet: "function :${1:api} do\n  handler '${2:functions/api.handler}'\n  " \
                   "memory ${3:512}\n  timeout ${4:30}\n  $0\nend",
          kind: KIND_FUNCTION,
          example: "function :worker do\n  handler 'functions/worker.handler'\n  memory 512\n  timeout 30\nend"
        ),
        Entry.new(
          name: 'layer',
          scopes: %i[application stack],
          signature: 'layer(name) { ... }',
          detail: 'Define a Lambda Layer',
          documentation: 'Declares a reusable `AWS::Lambda::LayerVersion` built from Bundler (`Gemfile.lock`), ' \
                         'Python `uv`/`pyproject.toml`, or prebuilt directory.',
          snippet: "layer :${1:runtime_gems} do\n  " \
                   "bundle lockfile: '${2:Gemfile.lock}', without: %i[development test]\n  " \
                   "retain latest: ${3:5}\nend",
          kind: KIND_MODULE,
          example: "layer :runtime_gems do\n  bundle lockfile: 'Gemfile.lock', without: %i[development test]\n  " \
                   "retain latest: 5\nend"
        ),
        Entry.new(
          name: 'efs_mount',
          scopes: %i[application stack],
          signature: 'efs_mount(name, **options) { ... }',
          detail: 'Define an Amazon EFS mount configuration',
          documentation: 'Declares an Amazon EFS mount point (existing Access Point ARN or managed Access Point) ' \
                         'with POSIX expectations, lifecycle policies, and CloudWatch alarms.',
          snippet: "efs_mount :${1:shared} do\n  " \
                   "existing_access_point arn: env('${2:EFS_ACCESS_POINT_ARN}')\n  " \
                   "local_path '${3:/mnt/shared}'\nend",
          kind: KIND_MODULE,
          example: "efs_mount :workspace do\n  existing_access_point arn: env('EFS_ACCESS_POINT_ARN')\n  " \
                   "local_path '/mnt/workspace'\nend"
        ),
        Entry.new(
          name: 'managed_file_system',
          scopes: %i[application stack],
          signature: 'managed_file_system(name) { ... }',
          detail: 'Define a fully managed EFS FileSystem, MountTargets, and SecurityGroups',
          documentation: 'Provisions `AWS::EFS::FileSystem`, multi-AZ `AWS::EFS::MountTarget`, ' \
                         '`AWS::EFS::AccessPoint`, and NFS Security Groups with Retain deletion protection.',
          snippet: "managed_file_system :${1:shared_storage} do\n  vpc_id ref(:vpc_id)\n  " \
                   "subnet_ids ['${2:subnet-11111111}']\n  local_path '${3:/mnt/shared}'\nend",
          kind: KIND_MODULE,
          example: "managed_file_system :shared do\n  vpc_id ref(:vpc_id)\n  " \
                   "subnet_ids ['subnet-11111111', 'subnet-22222222']\n  local_path '/mnt/shared'\nend"
        ),
        Entry.new(
          name: 'schedule',
          scopes: %i[application stack],
          signature: 'schedule(name) { ... }',
          detail: 'Define an EventBridge Scheduler schedule',
          documentation: 'Declares an `AWS::Scheduler::Schedule` triggering a target Lambda function via cron ' \
                         'or rate expression with retry and DLQ options.',
          snippet: "schedule :${1:nightly} do\n  target :${2:worker}\n  cron '${3:0 3 * * ? *}'\nend",
          kind: KIND_KEYWORD,
          example: "schedule :nightly do\n  target :convert\n  cron '0 1 * * ? *', timezone: 'Asia/Tokyo'\nend"
        ),
        Entry.new(
          name: 'http_api',
          scopes: %i[application stack],
          signature: 'http_api(name = :default) { ... }',
          detail: 'Define an API Gateway HTTP API (v2)',
          documentation: 'Declares an `AWS::ApiGatewayV2::Api` with routes (`get`, `post`, `put`, `patch`, ' \
                         '`delete`, `any`), Lambda integrations, permissions, and CORS.',
          snippet: "http_api do\n  cors allow_origins: ['*'], allow_methods: %w[GET POST OPTIONS]\n  " \
                   "get '/${1:items}', to: :${2:api}\nend",
          kind: KIND_MODULE,
          example: "http_api do\n  get '/users', to: :list_users\n  post '/users', to: :create_user\nend"
        ),
        Entry.new(
          name: 'rest_api',
          scopes: %i[application stack],
          signature: 'rest_api(name = :default, **options) { ... }',
          detail: 'Define an API Gateway REST API (v1)',
          documentation: 'Declares an `AWS::ApiGateway::RestApi` (or attaches to an existing `rest_api_id` / ' \
                         'OpenAPI spec) with proxy methods, deployment, and stage.',
          snippet: "rest_api :${1:public_api} do\n  stage_name '${2:prod}'\n  " \
                   "get '/${3:health}', to: :${4:health}\nend",
          kind: KIND_MODULE,
          example: "rest_api :corporate, rest_api_id: ref(:api_id), stage_name: 'prod' do\n  " \
                   "get '/users', resource_id: ref(:users_res), to: :list_users\nend"
        ),
        Entry.new(
          name: 'stack',
          scopes: %i[application],
          signature: 'stack(name, depends_on: nil) { ... }',
          detail: 'Define a CloudFormation stack in a multi-stack application',
          documentation: 'Splits resources across multiple CloudFormation stacks with topological deploy ' \
                         'ordering, reverse destroy order, and `export` / `import_value`.',
          snippet: "stack :${1:app}, depends_on: :${2:network} do\n  $0\nend",
          kind: KIND_MODULE,
          example: "stack :app, depends_on: :network do\n  function :api do\n    handler 'api.handler'\n  end\nend"
        ),
        Entry.new(
          name: 'dashboard',
          scopes: %i[application stack],
          signature: 'dashboard(true | name) { ... }',
          detail: 'Generate a CloudWatch Metrics Dashboard',
          documentation: 'Creates an `AWS::CloudWatch::Dashboard` visualizing Invocations, Errors, Duration, ' \
                         'and ConcurrentExecutions across all functions.',
          snippet: 'dashboard true',
          kind: KIND_PROPERTY,
          example: "dashboard :operations do\n  title 'Operations Overview'\n  period 60\nend"
        ),
        Entry.new(
          name: 'blue_green',
          scopes: %i[application],
          signature: 'blue_green(true | **options) { ... }',
          detail: 'Configure Blue/Green deployment with health checks and auto-prune',
          documentation: 'Enables parallel Blue/Green stage deployment with pre-switch smoke tests ' \
                         '(`health_check`), traffic switching, and old-environment pruning.',
          snippet: "blue_green do\n  blue_stage '${1:prod-blue}'\n  " \
                   "green_stage '${2:prod-green}'\n  auto_prune true\nend",
          kind: KIND_KEYWORD,
          example: "blue_green do\n  blue_stage 'prod-blue'\n  green_stage 'prod-green'\n  " \
                   "traffic_switch strategy: :alias, target_alias: :live, function: :api\nend"
        ),
        Entry.new(
          name: 'hooks',
          scopes: %i[application stack],
          signature: 'hooks { pre_deploy ...; post_deploy ...; on_failure ... }',
          detail: 'Define deploy lifecycle hooks',
          documentation: 'Runs shell commands or Ruby blocks at `pre_deploy`, `post_deploy`, and `on_failure` ' \
                         'lifecycle stages with automatic rollback support.',
          snippet: "hooks do\n  pre_deploy '${1:bundle exec rspec}'\n  post_deploy '${2:./scripts/smoke.sh}'\nend",
          kind: KIND_KEYWORD,
          example: "hooks do\n  pre_deploy 'bundle exec rails db:migrate', name: :migrate\n  " \
                   "post_deploy './scripts/smoke_test.sh', rollback_on_failure: true\nend"
        ),
        Entry.new(
          name: 'on_rollback',
          scopes: %i[application],
          signature: 'on_rollback { slack ...; webhook ...; sns ... }',
          detail: 'Configure automatic rollback alert notifications',
          documentation: 'Sends structured rollback root-cause diagnosis alerts to Slack, Discord, Webhooks, ' \
                         'Amazon SNS, or custom callbacks.',
          snippet: "on_rollback do\n  slack env('${1:SLACK_WEBHOOK_URL}')\nend",
          kind: KIND_KEYWORD,
          example: "on_rollback do\n  slack env('SLACK_WEBHOOK_URL'), stages: [:prod]\nend"
        ),
        Entry.new(
          name: 'cache',
          scopes: %i[application],
          signature: 'cache(max_size_mb: 5000, prune_after_days: 30)',
          detail: 'Configure local build cache LRU pruning',
          documentation: 'Configures `.veltrunode/cache` size limits (`max_size_mb`) and expiration ' \
                         '(`prune_after_days`) for automatic LRU cleanup.',
          snippet: 'cache max_size_mb: ${1:5000}, prune_after_days: ${2:30}',
          kind: KIND_PROPERTY,
          example: 'cache max_size_mb: 5000, prune_after_days: 30'
        ),
        Entry.new(
          name: 'guardrails',
          scopes: %i[application],
          signature: 'guardrails(path_or_hash) { ... }',
          detail: 'Configure organization SCP guardrails policy',
          documentation: 'Enforces allowed regions, required tags, prohibited resource types, and IAM action ' \
                         'restrictions during `veltrunode validate`.',
          snippet: "guardrails '${1:.veltrunode/guardrails.yml}'",
          kind: KIND_PROPERTY,
          example: "guardrails '.veltrunode/guardrails.yml'"
        ),
        Entry.new(
          name: 'vpc',
          scopes: %i[application],
          signature: 'vpc(name) { ... }',
          detail: 'Define VPC networking / PrivateLink verification config',
          documentation: 'Declares VPC subnet, endpoint, peering/TGW, and private DNS expectations verified ' \
                         'by `veltrunode vpc verify`.',
          snippet: "vpc :${1:main} do\n  vpc_id '${2:vpc-0123456789abcdef0}'\nend",
          kind: KIND_MODULE,
          example: "vpc :main do\n  vpc_id 'vpc-0123456789abcdef0'\n  require_endpoints :s3, :ecr, :logs\nend"
        ),

        # Function-level DSL keywords
        Entry.new(
          name: 'handler',
          scopes: %i[function],
          signature: 'handler("path/to/file.method")',
          detail: 'Lambda handler entrypoint (required for ZIP functions)',
          documentation: 'Specifies the Lambda entrypoint in `file.method` format (e.g. `functions/api.handler`).',
          snippet: "handler '${1:functions/app.handler}'",
          kind: KIND_PROPERTY,
          example: "handler 'functions/orders.handler'"
        ),
        Entry.new(
          name: 'architecture',
          scopes: %i[function layer],
          signature: 'architecture(:arm64 | :x86_64)',
          detail: 'Target CPU architecture (:arm64 Graviton or :x86_64)',
          documentation: 'Selects Lambda CPU architecture. `:arm64` (AWS Graviton) typically provides ~20% ' \
                         'compute cost savings over `:x86_64`.',
          snippet: 'architecture :${1:arm64}',
          kind: KIND_PROPERTY,
          example: 'architecture :arm64'
        ),
        Entry.new(
          name: 'memory',
          scopes: %i[function defaults],
          signature: 'memory(megabytes)',
          detail: 'Lambda memory allocation in MB (128..10240)',
          documentation: 'Configures Lambda memory size in MB (`128` to `10240`). CPU scales with memory.',
          snippet: 'memory ${1:512}',
          kind: KIND_PROPERTY,
          example: 'memory 1024'
        ),
        Entry.new(
          name: 'timeout',
          scopes: %i[function defaults],
          signature: 'timeout(seconds)',
          detail: 'Lambda execution timeout in seconds (1..900)',
          documentation: 'Sets the maximum execution duration in seconds (`1` to `900`, default `3`).',
          snippet: 'timeout ${1:30}',
          kind: KIND_PROPERTY,
          example: 'timeout 60'
        ),
        Entry.new(
          name: 'ephemeral_storage',
          scopes: %i[function defaults],
          signature: 'ephemeral_storage(megabytes)',
          detail: '/tmp ephemeral storage size in MB (512..10240)',
          documentation: 'Configures `/tmp` ephemeral storage size in MB (`512` to `10240`, default `512`). ' \
                         'Values > 512 MB incur additional storage charges.',
          snippet: 'ephemeral_storage ${1:1024}',
          kind: KIND_PROPERTY,
          example: 'ephemeral_storage 2048'
        ),
        Entry.new(
          name: 'env',
          scopes: %i[function defaults application layer efs_mount schedule],
          signature: 'env(KEY: value, ...) | env("VAR_NAME", secret: false)',
          detail: 'Set function environment variables or read host ENV',
          documentation: 'Inside `function` / `defaults`, sets Lambda environment variables (supports ' \
                         '`secret(...)` and `parameter(...)`). With a single String, reads host ENV.',
          snippet: "env ${1:LOG_LEVEL}: '${2:info}'",
          kind: KIND_PROPERTY,
          example: "env DB_PASS: secret('/app/db/password'), LOG_LEVEL: 'info'"
        ),
        Entry.new(
          name: 'attach_layer',
          scopes: %i[function],
          signature: 'attach_layer(:layer_name | "arn:aws:lambda:...")',
          detail: 'Attach a defined Lambda Layer or external Layer ARN',
          documentation: 'Attaches a layer declared with `layer :name` or an external Layer Version ARN ' \
                         'to the function (up to 5 layers).',
          snippet: 'attach_layer :${1:runtime_gems}',
          kind: KIND_REFERENCE,
          example: 'attach_layer :runtime_gems'
        ),
        Entry.new(
          name: 'mount',
          scopes: %i[function],
          signature: 'mount(:efs_mount_name)',
          detail: 'Mount a defined EFS Access Point to the function',
          documentation: 'Attaches a symbolic EFS mount declared with `efs_mount` or `managed_file_system` ' \
                         'and auto-wires IAM permissions and `FileSystemConfigs`.',
          snippet: 'mount :${1:workspace}',
          kind: KIND_REFERENCE,
          example: 'mount :workspace'
        ),
        Entry.new(
          name: 'vpc_reference',
          scopes: %i[function],
          signature: 'vpc_reference(subnet_ids: [...], security_group_ids: [...])',
          detail: 'Attach Lambda function to VPC subnets and security groups',
          documentation: 'Configures `VpcConfig` (`SubnetIds` and `SecurityGroupIds`) for functions accessing ' \
                         'private VPC resources (RDS, EFS, MSK).',
          snippet: "vpc_reference subnet_ids: ['${1:subnet-12345678}'], security_group_ids: ['${2:sg-12345678}']",
          kind: KIND_PROPERTY,
          example: "vpc_reference subnet_ids: %w[subnet-1111 subnet-2222], security_group_ids: ['sg-12345678']"
        ),
        Entry.new(
          name: 'permit',
          scopes: %i[function],
          signature: 'permit { read_from_s3 ...; write_to_s3 ... }',
          detail: 'Declare least-privilege IAM capabilities for the function',
          documentation: 'Grants scoped IAM permissions using capability helpers (`read_from_s3`, ' \
                         '`write_to_s3`, `publish_to_sns`, `read_ssm`, etc.).',
          snippet: "permit do\n  read_from_s3 bucket: '${1:my-bucket}'\nend",
          kind: KIND_KEYWORD,
          example: "permit do\n  read_from_s3 bucket: ref(:input_bucket)\nend"
        ),
        Entry.new(
          name: 'alarms',
          scopes: %i[function defaults efs_mount],
          signature: 'alarms(:recommended | true | false | **opts) { ... }',
          detail: 'Configure CloudWatch Alarms for Lambda or EFS',
          documentation: 'Generates `AWS::CloudWatch::Alarm` resources (`errors`, `error_rate`, `duration`, ' \
                         '`throttles`). Use `:recommended` for best-practice preset.',
          snippet: 'alarms :recommended',
          kind: KIND_KEYWORD,
          example: "alarms :recommended do\n  error_rate 5\nend"
        ),
        Entry.new(
          name: 'event_source',
          scopes: %i[function defaults],
          signature: 'event_source(sqs: | sns: | s3: | dynamodb_stream: | kinesis_stream: | msk: | mq:)',
          detail: 'Attach an AWS event source trigger to the function',
          documentation: 'Configures `AWS::Lambda::EventSourceMapping`, `AWS::SNS::Subscription`, or S3 ' \
                         'notification triggers with automatic IAM permissions.',
          snippet: "event_source sqs: '${1:my-queue}', batch_size: ${2:10}, report_batch_item_failures: true",
          kind: KIND_KEYWORD,
          example: 'event_source sqs: :orders, batch_size: 10, report_batch_item_failures: true'
        ),
        Entry.new(
          name: 'function_url',
          scopes: %i[function defaults],
          signature: 'function_url(auth_type: :none | :aws_iam, cors: ...) { ... }',
          detail: 'Expose a Lambda Function URL endpoint',
          documentation: 'Creates `AWS::Lambda::Url` with optional CORS, IAM/public auth, and ' \
                         '`RESPONSE_STREAM` invoke mode.',
          snippet: 'function_url auth_type: :${1:none}, cors: true',
          kind: KIND_KEYWORD,
          example: 'function_url auth_type: :none, cors: { allow_origins: ["https://example.com"] }'
        ),
        Entry.new(
          name: 'deployment_preference',
          scopes: %i[function defaults],
          signature: 'deployment_preference(type: "Canary10Percent5Minutes", alarms: [...])',
          detail: 'Configure CodeDeploy canary/linear deployment & rollback',
          documentation: 'Generates `AWS::CodeDeploy::Application` and `DeploymentGroup` for gradual traffic ' \
                         'shifting with automatic CloudWatch Alarm rollback.',
          snippet: "deployment_preference type: '${1:Canary10Percent5Minutes}'",
          kind: KIND_KEYWORD,
          example: "deployment_preference type: 'Canary10Percent5Minutes', alarms: [:errors]"
        ),
        Entry.new(
          name: 'function_alias',
          scopes: %i[function],
          signature: 'function_alias(name, canary_weight: nil, provisioned_concurrency: nil)',
          detail: 'Publish Lambda Version and manage Alias routing weights',
          documentation: 'Creates `AWS::Lambda::Version` (code-hash based) and `AWS::Lambda::Alias` with ' \
                         'optional canary `RoutingConfig` and Provisioned Concurrency.',
          snippet: 'function_alias :${1:live}',
          kind: KIND_KEYWORD,
          example: 'function_alias :live, canary_weight: 0.1, provisioned_concurrency: 2'
        ),
        Entry.new(
          name: 'snap_start',
          scopes: %i[function defaults],
          signature: 'snap_start(true | false)',
          detail: 'Enable AWS Lambda SnapStart (PublishedVersions)',
          documentation: 'Emits `SnapStart: { ApplyOn: "PublishedVersions" }` and enforces version ' \
                         'publication on supported runtimes (`python3.12+`, `java11+`, `dotnet8`).',
          snippet: 'snap_start true',
          kind: KIND_PROPERTY,
          example: 'snap_start true'
        ),
        Entry.new(
          name: 'insights',
          scopes: %i[function defaults],
          signature: 'insights(true | false | version: 53)',
          detail: 'Enable CloudWatch Lambda Insights extension',
          documentation: 'Attaches the CloudWatch Lambda Insights extension layer for the function ' \
                         'architecture and grants required CloudWatch permissions.',
          snippet: 'insights true',
          kind: KIND_PROPERTY,
          example: 'insights true'
        ),
        Entry.new(
          name: 'async_invoke',
          scopes: %i[function defaults],
          signature: 'async_invoke(max_retries: 2, max_age_seconds: 3600, on_failure: ...)',
          detail: 'Configure Lambda EventInvokeConfig (retries & destinations)',
          documentation: 'Controls asynchronous invocation retry attempts (0..2), max event age ' \
                         '(60..21600s), and OnSuccess/OnFailure destinations.',
          snippet: 'async_invoke max_retries: ${1:2}, max_age_seconds: ${2:3600}',
          kind: KIND_PROPERTY,
          example: 'async_invoke max_retries: 1, on_failure: ref(:dlq_topic)'
        ),
        Entry.new(
          name: 'rule',
          scopes: %i[function],
          signature: 'rule(bus: "default", pattern: { source: [...] }, state: :enabled)',
          detail: 'Attach an EventBridge custom event bus rule trigger',
          documentation: 'Creates an `AWS::Events::Rule` matching the specified event pattern and grants ' \
                         'EventBridge invoke permission.',
          snippet: "rule bus: '${1:default}', pattern: { source: ['${2:myapp.events}'] }",
          kind: KIND_KEYWORD,
          example: "rule bus: 'custom-bus', pattern: { source: ['myapp.orders'], 'detail-type': ['OrderCreated'] }"
        ),
        Entry.new(
          name: 'infer_permissions',
          scopes: %i[function defaults],
          signature: 'infer_permissions(true | :strict)',
          detail: 'Statically infer least-privilege IAM permissions from code',
          documentation: 'Analyzes Ruby/Python/JS source code for AWS SDK calls and emits missing/excessive ' \
                         'IAM permission diagnostics.',
          snippet: 'infer_permissions true',
          kind: KIND_PROPERTY,
          example: 'infer_permissions true'
        ),

        # Layer-level keywords
        Entry.new(
          name: 'bundle',
          scopes: %i[layer],
          signature: 'bundle(lockfile: "Gemfile.lock", without: %i[development test])',
          detail: 'Build Ruby Lambda Layer from Bundler lockfile',
          documentation: 'Specifies Bundler lockfile and excluded groups for Ruby Lambda Layer packaging.',
          snippet: "bundle lockfile: '${1:Gemfile.lock}', without: %i[development test]",
          kind: KIND_PROPERTY,
          example: "bundle lockfile: 'Gemfile.lock', without: %i[development test]"
        ),
        Entry.new(
          name: 'retain',
          scopes: %i[layer],
          signature: 'retain(latest: 5)',
          detail: 'Layer version retention policy',
          documentation: 'Controls how many recent published Layer versions are kept during `layer prune`.',
          snippet: 'retain latest: ${1:5}',
          kind: KIND_PROPERTY,
          example: 'retain latest: 5'
        ),

        # EFS mount keywords
        Entry.new(
          name: 'existing_access_point',
          scopes: %i[efs_mount],
          signature: 'existing_access_point(arn: "arn:aws:elasticfilesystem:...")',
          detail: 'Reference an existing EFS Access Point ARN',
          documentation: 'Binds the mount to an existing Amazon EFS Access Point without provisioning a new FS.',
          snippet: "existing_access_point arn: env('${1:EFS_ACCESS_POINT_ARN}')",
          kind: KIND_PROPERTY,
          example: "existing_access_point arn: env('EFS_ACCESS_POINT_ARN')"
        ),
        Entry.new(
          name: 'local_path',
          scopes: %i[efs_mount managed_file_system],
          signature: 'local_path("/mnt/path")',
          detail: 'Lambda local mount path (must start with /mnt/)',
          documentation: 'Specifies the mount path inside the Lambda environment (must start with `/mnt/`).',
          snippet: "local_path '/mnt/${1:shared}'",
          kind: KIND_PROPERTY,
          example: "local_path '/mnt/workspace'"
        ),
        Entry.new(
          name: 'expect_posix',
          scopes: %i[efs_mount],
          signature: 'expect_posix(uid: 1000, gid: 1000)',
          detail: 'Expected POSIX UID/GID verified by efs verify & local efs',
          documentation: 'Declares expected POSIX UID/GID checked against Access Point and local NFS server.',
          snippet: 'expect_posix uid: ${1:1000}, gid: ${2:1000}',
          kind: KIND_PROPERTY,
          example: 'expect_posix uid: 1000, gid: 1000'
        ),
        Entry.new(
          name: 'lifecycle_policies',
          scopes: %i[efs_mount managed_file_system],
          signature: 'lifecycle_policies(transition_to_ia: "AFTER_30_DAYS", transition_to_archive: "AFTER_90_DAYS")',
          detail: 'Configure EFS IA / Archive lifecycle transitions',
          documentation: 'Automatically transitions infrequently accessed EFS files to IA and Archive ' \
                         'storage classes to reduce monthly cost.',
          snippet: "lifecycle_policies transition_to_ia: '${1:AFTER_30_DAYS}'",
          kind: KIND_PROPERTY,
          example: "lifecycle_policies transition_to_ia: 'AFTER_30_DAYS', transition_to_archive: 'AFTER_90_DAYS'"
        ),
        Entry.new(
          name: 'throughput_mode',
          scopes: %i[efs_mount managed_file_system],
          signature: 'throughput_mode(:bursting | :elastic | :provisioned)',
          detail: 'Amazon EFS throughput mode',
          documentation: 'Configures EFS throughput mode (`:bursting`, `:elastic`, or `:provisioned` ' \
                         'with `provisioned_throughput_in_mibps`).',
          snippet: 'throughput_mode :${1:elastic}',
          kind: KIND_PROPERTY,
          example: 'throughput_mode :elastic'
        ),

        # Schedule keywords
        Entry.new(
          name: 'target',
          scopes: %i[schedule],
          signature: 'target(:function_name)',
          detail: 'Target Lambda function for the schedule',
          documentation: 'References a defined `function :name` to invoke when the EventBridge schedule fires.',
          snippet: 'target :${1:worker}',
          kind: KIND_REFERENCE,
          example: 'target :nightly_worker'
        ),
        Entry.new(
          name: 'cron',
          scopes: %i[schedule],
          signature: 'cron("0 3 * * ? *", timezone: "Asia/Tokyo")',
          detail: 'AWS EventBridge 6-field cron expression',
          documentation: 'Sets a 6-field EventBridge Scheduler cron expression (`min hr dom mon dow yr`) ' \
                         'with optional IANA timezone.',
          snippet: "cron '${1:0 3 * * ? *}', timezone: '${2:Asia/Tokyo}'",
          kind: KIND_PROPERTY,
          example: "cron '0 1 * * ? *', timezone: 'Asia/Tokyo'"
        ),
        Entry.new(
          name: 'rate',
          scopes: %i[schedule],
          signature: 'rate("5 minutes")',
          detail: 'EventBridge rate schedule expression',
          documentation: 'Sets a periodic rate expression (e.g. `"5 minutes"`, `"1 hour"`, `"1 day"`).',
          snippet: "rate '${1:5 minutes}'",
          kind: KIND_PROPERTY,
          example: "rate '15 minutes'"
        ),
        Entry.new(
          name: 'dlq',
          scopes: %i[schedule],
          signature: 'dlq(:name, alarm: true, topic: ref(:alert_topic))',
          detail: 'Configure Dead Letter Queue for failed schedule deliveries',
          documentation: 'Attaches a managed or existing SQS Dead Letter Queue with optional CloudWatch Alarm.',
          snippet: 'dlq :${1:schedule_dlq}, alarm: true',
          kind: KIND_PROPERTY,
          example: 'dlq :nightly_dlq, alarm: true, topic: ref(:alert_topic)'
        ),

        # HTTP API / REST API keywords
        Entry.new(
          name: 'cors',
          scopes: %i[http_api],
          signature: 'cors(allow_origins: [...], allow_methods: [...], allow_headers: [...])',
          detail: 'Configure HTTP API CORS policy',
          documentation: 'Sets `CorsConfiguration` on `AWS::ApiGatewayV2::Api`. Accepts `true`, Hash, or block.',
          snippet: "cors allow_origins: ['${1:*}'], allow_methods: %w[GET POST OPTIONS]",
          kind: KIND_PROPERTY,
          example: "cors allow_origins: ['https://example.com'], allow_methods: %w[GET POST]"
        ),
        Entry.new(
          name: 'get',
          scopes: %i[http_api rest_api],
          signature: 'get("/path", to: :function_name)',
          detail: 'Define an HTTP GET route',
          documentation: 'Maps an HTTP `GET` path to a target Lambda function via AWS_PROXY integration.',
          snippet: "get '/${1:items}', to: :${2:api}",
          kind: KIND_METHOD,
          example: "get '/users/{id}', to: :get_user"
        ),
        Entry.new(
          name: 'post',
          scopes: %i[http_api rest_api],
          signature: 'post("/path", to: :function_name)',
          detail: 'Define an HTTP POST route',
          documentation: 'Maps an HTTP `POST` path to a target Lambda function via AWS_PROXY integration.',
          snippet: "post '/${1:items}', to: :${2:api}",
          kind: KIND_METHOD,
          example: "post '/users', to: :create_user"
        ),
        Entry.new(
          name: 'put',
          scopes: %i[http_api rest_api],
          signature: 'put("/path", to: :function_name)',
          detail: 'Define an HTTP PUT route',
          documentation: 'Maps an HTTP `PUT` path to a target Lambda function via AWS_PROXY integration.',
          snippet: "put '/${1:items}/{id}', to: :${2:api}",
          kind: KIND_METHOD,
          example: "put '/users/{id}', to: :update_user"
        ),
        Entry.new(
          name: 'delete',
          scopes: %i[http_api rest_api],
          signature: 'delete("/path", to: :function_name)',
          detail: 'Define an HTTP DELETE route',
          documentation: 'Maps an HTTP `DELETE` path to a target Lambda function via AWS_PROXY integration.',
          snippet: "delete '/${1:items}/{id}', to: :${2:api}",
          kind: KIND_METHOD,
          example: "delete '/users/{id}', to: :delete_user"
        ),

        # Defaults & Logs / Tags
        Entry.new(
          name: 'logs',
          scopes: %i[defaults function],
          signature: 'logs(retention_days: 14)',
          detail: 'Configure CloudWatch Logs retention period',
          documentation: 'Sets the `RetentionInDays` for the automatically generated `AWS::Logs::LogGroup`.',
          snippet: 'logs retention_days: ${1:14}',
          kind: KIND_PROPERTY,
          example: 'logs retention_days: 30'
        ),
        Entry.new(
          name: 'tags',
          scopes: %i[defaults application stack],
          signature: 'tags(key: "value", ...)',
          detail: 'Apply AWS resource tags',
          documentation: 'Attaches key-value tags across CloudFormation resources in the stack.',
          snippet: "tags service: '${1:app}', managed_by: 'veltrunode'",
          kind: KIND_PROPERTY,
          example: "tags system: 'billing', managed_by: 'veltrunode'"
        ),

        # Hooks keywords
        Entry.new(
          name: 'pre_deploy',
          scopes: %i[hooks],
          signature: 'pre_deploy("command", name: nil, timeout: 300)',
          detail: 'Run script before CloudFormation Change Set execution',
          documentation: 'Executes after Change Set creation and before execution. Aborts deploy on failure.',
          snippet: "pre_deploy '${1:bundle exec rspec}', name: :${2:verify}",
          kind: KIND_METHOD,
          example: "pre_deploy 'bundle exec rails db:migrate', name: :db_migrate"
        ),
        Entry.new(
          name: 'post_deploy',
          scopes: %i[hooks],
          signature: 'post_deploy("command", rollback_on_failure: true)',
          detail: 'Run script after CloudFormation deploy (rolls back on failure)',
          documentation: 'Executes after stack update succeeds. Automatically triggers rollback when ' \
                         '`rollback_on_failure: true`.',
          snippet: "post_deploy '${1:./scripts/smoke_test.sh}', name: :${2:smoke}",
          kind: KIND_METHOD,
          example: "post_deploy './scripts/smoke_test.sh', rollback_on_failure: true"
        ),
        Entry.new(
          name: 'on_failure',
          scopes: %i[hooks],
          signature: 'on_failure("command", name: nil)',
          detail: 'Run script when deploy or hook fails',
          documentation: 'Executes whenever deployment, pre_deploy, or post_deploy fails.',
          snippet: "on_failure '${1:./scripts/notify_failure.sh}'",
          kind: KIND_METHOD,
          example: "on_failure './scripts/notify_slack.sh', name: :notify"
        ),

        # Dynamic reference & shared DSL helpers
        Entry.new(
          name: 'secret',
          scopes: %i[application function defaults stack],
          signature: 'secret(secret_id, key: nil, version_stage: nil, kms_key: nil)',
          detail: 'AWS Secrets Manager dynamic reference + least-privilege IAM',
          documentation: 'Expands to `{{resolve:secretsmanager:...}}` in CloudFormation and grants scoped ' \
                         '`secretsmanager:GetSecretValue` IAM permission.',
          snippet: "secret('${1:/app/db/password}')",
          kind: KIND_FUNCTION,
          example: "env DB_PASS: secret('/app/db/password', key: 'password')"
        ),
        Entry.new(
          name: 'parameter',
          scopes: %i[application function defaults stack],
          signature: 'parameter(name, version: nil, secure: false, kms_key: nil)',
          detail: 'AWS SSM Parameter Store dynamic reference + least-privilege IAM',
          documentation: 'Expands to `{{resolve:ssm:...}}` (or `ssm-secure` when `secure: true`) and grants ' \
                         'scoped `ssm:GetParameter` IAM permission.',
          snippet: "parameter('${1:/app/config/endpoint}')",
          kind: KIND_FUNCTION,
          example: "env API_TOKEN: parameter('/app/api/token', secure: true)"
        ),
        Entry.new(
          name: 'secure_parameter',
          scopes: %i[application function defaults stack],
          signature: 'secure_parameter(name, version: nil, kms_key: nil)',
          detail: 'AWS SSM SecureString dynamic reference',
          documentation: 'Shorthand for `parameter(name, secure: true)` expanding to `{{resolve:ssm-secure:...}}`.',
          snippet: "secure_parameter('${1:/app/api/token}')",
          kind: KIND_FUNCTION,
          example: "env API_TOKEN: secure_parameter('/app/api/token')"
        ),
        Entry.new(
          name: 'ref',
          scopes: %i[application function defaults layer efs_mount schedule http_api rest_api stack],
          signature: 'ref(:parameter_or_resource)',
          detail: 'CloudFormation Ref / parameter reference',
          documentation: 'Creates a symbolic reference resolved to a CloudFormation `Ref` parameter or resource.',
          snippet: 'ref(:${1:param_name})',
          kind: KIND_FUNCTION,
          example: 'topic ref(:alert_topic)'
        ),
        Entry.new(
          name: 'import_value',
          scopes: %i[application function stack efs_mount],
          signature: 'import_value(:stack_name, :output_key)',
          detail: 'Cross-stack CloudFormation Fn::ImportValue reference',
          documentation: 'Imports an exported output value from another `stack` in the same `Veltrunodefile`.',
          snippet: 'import_value(:${1:network}, :${2:vpc_id})',
          kind: KIND_FUNCTION,
          example: 'vpc_id import_value(:network, :vpc_id)'
        )
      ].freeze

      ENUM_VALUES = {
        architecture: [
          { label: ':arm64', detail: 'AWS Graviton (arm64) — ~20% lower compute cost' },
          { label: ':x86_64', detail: 'Standard x86_64 Lambda architecture' }
        ],
        stage: [
          { label: ':dev', detail: 'Development stage' },
          { label: ':staging', detail: 'Staging / pre-production stage' },
          { label: ':prod', detail: 'Production stage (protected)' }
        ],
        runtime: [
          { label: "'ruby3.4'", detail: 'AWS Lambda Ruby 3.4 runtime' },
          { label: "'ruby3.3'", detail: 'AWS Lambda Ruby 3.3 runtime' },
          { label: "'ruby3.2'", detail: 'AWS Lambda Ruby 3.2 runtime' },
          { label: "'python3.12'", detail: 'AWS Lambda Python 3.12 runtime (SnapStart supported)' },
          { label: "'nodejs20.x'", detail: 'AWS Lambda Node.js 20.x runtime' }
        ],
        throughput_mode: [
          { label: ':elastic', detail: 'Elastic throughput (auto-scales with workload)' },
          { label: ':bursting', detail: 'Bursting throughput (default)' },
          { label: ':provisioned', detail: 'Provisioned throughput (MiB/s)' }
        ],
        transition_to_ia: [
          { label: "'AFTER_7_DAYS'", detail: 'Transition to EFS IA after 7 days' },
          { label: "'AFTER_14_DAYS'", detail: 'Transition to EFS IA after 14 days' },
          { label: "'AFTER_30_DAYS'", detail: 'Transition to EFS IA after 30 days' },
          { label: "'AFTER_60_DAYS'", detail: 'Transition to EFS IA after 60 days' },
          { label: "'AFTER_90_DAYS'", detail: 'Transition to EFS IA after 90 days' }
        ],
        starting_position: [
          { label: ':latest', detail: 'Read new records added after mapping creation' },
          { label: ':trim_horizon', detail: 'Read from the oldest available record in the shard' }
        ],
        deployment_type: [
          { label: "'Canary10Percent5Minutes'", detail: '10% traffic for 5 min, then 100%' },
          { label: "'Canary10Percent15Minutes'", detail: '10% traffic for 15 min, then 100%' },
          { label: "'Linear10PercentEvery1Minute'", detail: 'Shift 10% every 1 minute' },
          { label: "'AllAtOnce'", detail: 'Shift all traffic immediately' }
        ]
      }.freeze

      ENTRIES_BY_NAME = ENTRIES.to_h { |e| [e.name, e] }.freeze

      class << self
        def find(keyword)
          key = keyword.to_s.strip
          return ENTRIES_BY_NAME[key] if ENTRIES_BY_NAME.key?(key)

          ENTRIES_BY_NAME["Veltrunode.#{key}"] if key == 'application'
        end

        def entries_for_scope(scope)
          sym = scope.to_sym
          matched = ENTRIES.select { |e| e.scopes.include?(sym) }
          matched.empty? ? ENTRIES.select { |e| e.scopes.include?(:application) } : matched
        end

        def enum_values_for(kind)
          ENUM_VALUES.fetch(kind.to_sym, [])
        end
      end
    end
  end
end
