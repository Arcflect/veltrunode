# frozen_string_literal: true

module Veltrunode
  class CLI
    # bash / zsh / fish 各シェル向けのタブ補完スクリプトを生成するジェネレータ。
    # サブコマンド・オプション・オプション値に加え、`veltrunode __complete` を介して
    # Veltrunodefile から解析した関数名・ステージ名・Layer・EFS マウント・スタック名を動的補完する。
    class CompletionGenerator
      SUPPORTED_SHELLS = %w[bash zsh fish].freeze

      TOP_LEVEL_COMMANDS = {
        'init' => 'Initialize a new Veltrunode project',
        'validate' => 'Validate Veltrunodefile schema and settings',
        'build' => 'Build functions and layers',
        'plan' => 'Generate CloudFormation execution plan',
        'diff' => 'Show colored unified diff between deployed and local template',
        'deploy' => 'Deploy application stack',
        'invoke' => 'Invoke Lambda function locally',
        'dev' => 'Start local HTTP dev server with hot reload',
        'destroy' => 'Destroy application stack',
        'efs' => 'EFS verification, quota, benchmark, and cost simulation',
        'vpc' => 'Verify VPC routing, endpoints, peering, and private DNS',
        'layer' => 'Inspect, visualize, and prune Lambda Layers',
        'cache' => 'Manage local build cache',
        'schedule' => 'Preview EventBridge schedule run times',
        'tail' => 'Stream CloudWatch Logs for Lambda functions',
        'metrics' => 'Display CloudWatch metrics for Lambda functions',
        'drift' => 'Detect CloudFormation stack drift',
        'iam' => 'Infer least-privilege IAM policies from source code',
        'guardrails' => 'Check or initialize organization SCP guardrails',
        'oidc' => 'Generate CI OIDC IAM Role CloudFormation template',
        'compliance' => 'Audit template against CIS / PCI-DSS benchmarks',
        'local' => 'Manage local Docker EFS NFS emulation server',
        'tune' => 'Run AWS Lambda Power Tuning for optimal memory',
        'bench' => 'Benchmark function across x86_64 and arm64 (Graviton)',
        'graviton' => 'Compare x86_64 vs Graviton (arm64) cost and performance',
        'compare' => 'Compare x86_64 vs Graviton (arm64) architecture',
        'cost' => 'Estimate monthly AWS cost and generate FinOps PR diff reports',
        'mock' => 'Generate mock AWS Lambda event JSON for local testing',
        'console' => 'Start interactive Ruby shell (IRB/Pry) with ENV and Event/Context',
        'scaffold' => 'Interactively generate use-case project scaffold (api, worker, efs-heavy)',
        'lsp' => 'Start Language Server Protocol (LSP) server over stdio for Veltrunodefile',
        'scan' => 'Scan SBOM (CycloneDX/SPDX) for CVE vulnerabilities via Trivy, Grype, or OSV',
        'completion' => 'Generate shell completion script (bash, zsh, fish)'
      }.freeze

      SUBCOMMANDS = {
        'invoke' => { 'local' => 'Execute Lambda function locally' },
        'efs' => {
          'verify' => 'Verify EFS access point, VPC, security groups, and mount targets',
          'quota' => 'Display EFS storage breakdown and regional quotas',
          'bench' => 'Run EFS 4KB random and 1MB sequential I/O benchmark',
          'cost' => 'Simulate EFS Standard/IA/Archive monthly cost and transition_to_ia days'
        },
        'vpc' => { 'verify' => 'Verify VPC route tables, endpoints, peering, and private DNS' },
        'layer' => {
          'inspect' => 'Inspect Lambda Layer version and reuse status',
          'tree' => 'Display ASCII dependency tree of functions, layers, and gems',
          'prune' => 'Prune old Lambda Layer versions'
        },
        'cache' => { 'prune' => 'Prune local build cache (.veltrunode/cache) by LRU and age' },
        'schedule' => { 'preview' => 'Preview future run times for a schedule' },
        'drift' => { 'detect' => 'Detect CloudFormation stack drift and display property diffs' },
        'iam' => {
          'infer' => 'Statically infer least-privilege IAM policies from source code',
          'audit' => 'Audit function IAM permissions against source code'
        },
        'guardrails' => {
          'check' => 'Check application compliance against organization SCP guardrails',
          'init' => 'Generate a starter organization guardrails policy file'
        },
        'oidc' => { 'setup' => 'Generate CloudFormation template for CI OIDC IAM Role' },
        'compliance' => {
          'check' => 'Audit CloudFormation template against CIS / PCI-DSS',
          'report' => 'Generate Markdown / PDF / JSON compliance audit report',
          'audit' => 'Audit CloudFormation template against CIS / PCI-DSS'
        },
        'local' => { 'efs' => 'Manage local Docker NFS server for EFS emulation' },
        'local efs' => {
          'start' => 'Start local Docker NFS server container',
          'stop' => 'Stop local Docker NFS server container and remove volumes',
          'status' => 'Show local EFS NFS server status and mount mappings',
          'verify' => 'Verify POSIX UID/GID and file permissions on local EFS mounts'
        },
        'bench' => { 'arch' => 'Benchmark identical function on x86_64 vs Graviton (arm64)' },
        'compare' => { 'arch' => 'Compare x86_64 vs Graviton (arm64) cost and performance' },
        'cost' => {
          'estimate' => 'Estimate monthly AWS cost and output PR Markdown cost diff report',
          'diff' => 'Compare monthly AWS cost against a baseline or Git ref'
        },
        'mock' => {
          'event' => 'Generate standard AWS event JSON (s3:put, sqs:receive, apigw:v2, scheduler:trigger)'
        },
        'mock event' => {
          's3:put' => 'Amazon S3 ObjectCreated:Put event notification',
          'sqs:receive' => 'Amazon SQS Lambda event source mapping batch payload',
          'apigw:v2' => 'Amazon API Gateway HTTP API (Payload Format 2.0) request event',
          'scheduler:trigger' => 'Amazon EventBridge Scheduler / Scheduled Event trigger payload',
          'list' => 'List all supported mock event services and parameters'
        },
        'completion' => {
          'bash' => 'Output Bash completion script',
          'zsh' => 'Output Zsh completion script',
          'fish' => 'Output Fish completion script'
        }
      }.freeze

      GLOBAL_OPTIONS = %w[--format --file --region --stage --help -h --version -v].freeze

      COMMAND_OPTIONS = {
        'init' => %w[--runtime],
        'validate' => %w[--aws --guardrails --strict],
        'build' => %w[--no-cache --no-docker --bucket --skip-validation --check-aws --check-manifest],
        'plan' => %w[--bucket --stack --no-cache --no-docker],
        'diff' => %w[--no-color --color --context --stack],
        'deploy' => %w[--yes -y --bucket --stack --skip-hooks --no-rollback --active-stage --no-prune
                       --rollback-webhook --rollback-sns --no-cache --no-docker],
        'invoke local' => %w[--event --no-local-efs --no-docker],
        'dev' => %w[--port -p --host --efs-dir --env-file --no-watch],
        'destroy' => %w[--yes -y --stack],
        'efs verify' => %w[],
        'efs quota' => %w[],
        'efs bench' => %w[],
        'efs cost' => %w[--size-gb --access-pattern --hot-ratio --monthly-read-gb --storage-class --archive-days],
        'vpc verify' => %w[],
        'layer inspect' => %w[],
        'layer tree' => %w[],
        'layer prune' => %w[--keep --dry-run --yes -y],
        'cache prune' => %w[--max-size-mb --prune-after-days --dry-run],
        'schedule preview' => %w[--count],
        'tail' => %w[--filter-pattern --since --follow --no-follow],
        'metrics' => %w[--period],
        'drift detect' => %w[--fail-on-drift --stack],
        'iam infer' => %w[--policy-only --strict],
        'iam audit' => %w[--policy-only --strict],
        'guardrails check' => %w[--guardrails --strict],
        'guardrails init' => %w[--output -o],
        'oidc setup' => %w[--provider --repo --branch --environment --tag --pull-request --role-name
                           --stack-prefix --bucket --output -o --no-create-provider
                           --existing-provider-arn --gitlab-host --audience --thumbprint
                           --max-session-duration --read-only --snippet],
        'compliance check' => %w[--standard --report-format --template --output -o --strict],
        'compliance report' => %w[--standard --report-format --template --output -o --strict],
        'compliance audit' => %w[--standard --report-format --template --output -o --strict],
        'local efs start' => %w[--nfs-image --nfs-port --efs-dir --uid --gid],
        'local efs stop' => %w[--efs-dir],
        'local efs status' => %w[--efs-dir],
        'local efs verify' => %w[--efs-dir --uid --gid --container-probe],
        'tune' => %w[--power-values --memory-values --strategy --balanced-weight --num --iterations
                     --payload --event --state-machine --apply --dry-run --no-parallel],
        'bench arch' => %w[--memory --warmup --num --iterations --monthly-invocations --monthly
                           --payload --event --no-parallel],
        'graviton' => %w[--memory --warmup --num --iterations --monthly-invocations --monthly
                         --payload --event --no-parallel],
        'compare arch' => %w[--memory --warmup --num --iterations --monthly-invocations --monthly
                             --payload --event --no-parallel],
        'cost estimate' => %w[--monthly-invocations --monthly --avg-duration-ms --duration-ms
                              --efs-gb --efs-storage-gb --usage-file --baseline --compare
                              --base-ref --pricing-source --use-pricing-api --include-free-tier
                              --markdown --report-format --output -o],
        'cost diff' => %w[--monthly-invocations --monthly --avg-duration-ms --duration-ms
                          --efs-gb --efs-storage-gb --usage-file --baseline --compare
                          --base-ref --pricing-source --use-pricing-api --include-free-tier
                          --markdown --report-format --output -o],
        'mock event' => %w[--bucket --key --size --etag --event-name --queue --queue-name --body
                           --message --message-id --message-group-id --deduplication-id --attr
                           --method --http-method --path --route-key --query --path-param --header
                           --base64 --api-id --host --schedule-name --schedule --schedule-group
                           --source --detail-type --detail --payload --account-id --time --records
                           --count --param --compact --minify --list --output -o],
        'console' => %w[--shell --irb --pry --eval -e --event --mock-event --env-file --efs-dir
                        --require -r --no-bundler --no-load],
        'scaffold' => %w[--template -t --name --app-name --arch --architecture --ruby-version
                         --dir --interactive --no-interactive --force --overwrite --list-templates],
        'lsp' => %w[--stdio --log-file],
        'scan' => %w[--sbom --scanner --fail-on --severity --ignore-unfixed --offline --osv-api
                     --markdown --report-format --output -o],
        'completion' => %w[]
      }.freeze

      # コマンドごとの動的引数補完種別 (CompletionResolver の kind に対応)
      DYNAMIC_ARG_KINDS = {
        'invoke local' => 'functions',
        'efs verify' => 'efs_targets',
        'efs quota' => 'mounts',
        'efs bench' => 'functions',
        'efs cost' => 'mounts',
        'vpc verify' => 'vpcs',
        'layer inspect' => 'layers',
        'layer tree' => 'layer_targets',
        'layer prune' => 'layers',
        'schedule preview' => 'schedules',
        'tail' => 'functions',
        'metrics' => 'functions',
        'diff' => 'stacks',
        'drift detect' => 'stacks',
        'iam infer' => 'functions',
        'iam audit' => 'functions',
        'tune' => 'functions',
        'bench arch' => 'functions',
        'graviton' => 'functions',
        'compare arch' => 'functions',
        'console' => 'functions'
      }.freeze

      # 値を取るオプション一覧（位置引数カウント時に値トークンをスキップするため）
      VALUE_OPTIONS = %w[
        --format --file --region --stage --runtime --guardrails --bucket --stack --context
        --active-stage --rollback-webhook --rollback-sns --event --port -p --host --efs-dir
        --env-file --size-gb --access-pattern --hot-ratio --monthly-read-gb --storage-class
        --archive-days --keep --max-size-mb --prune-after-days --count --filter-pattern
        --since --period --output -o --provider --repo --branch --environment --tag
        --role-name --stack-prefix --existing-provider-arn --gitlab-host --audience
        --thumbprint --max-session-duration --standard --report-format --template
        --nfs-image --nfs-port --uid --gid --power-values --memory-values --strategy
        --balanced-weight --num --iterations --payload --state-machine --memory --warmup
        --monthly-invocations --monthly --avg-duration-ms --duration-ms --efs-gb
        --efs-storage-gb --usage-file --baseline --compare --diff-base --base-ref
        --pricing-source --key --size --etag --event-name --queue --queue-name --body
        --message --message-id --message-group-id --deduplication-id --attr --method
        --http-method --path --route-key --query --path-param --header --api-id
        --schedule-name --schedule --schedule-group --source --detail-type --detail
        --account-id --time --records --param --shell --eval -e --mock-event --require -r
        -t --name --app-name --arch --architecture --ruby-version --dir --log-file
        --sbom --scanner --fail-on --severity
      ].freeze

      OPTION_VALUES = {
        '--format' => %w[text json],
        '--runtime' => %w[ruby python nodejs go rust],
        '--active-stage' => %w[blue green],
        '--provider' => %w[github gitlab],
        '--standard' => %w[all cis pci-dss],
        '--report-format' => %w[text markdown pdf json],
        '--strategy' => %w[balanced cost speed],
        '--access-pattern' => %w[hot balanced cold],
        '--storage-class' => %w[standard one-zone],
        '--period' => %w[1h 24h 7d],
        '--pricing-source' => %w[static api auto],
        '--method' => %w[GET POST PUT PATCH DELETE HEAD OPTIONS],
        '--http-method' => %w[GET POST PUT PATCH DELETE HEAD OPTIONS],
        '--shell' => %w[irb pry auto],
        '--mock-event' => %w[s3:put sqs:receive apigw:v2 scheduler:trigger],
        '-t' => %w[api worker efs-heavy],
        '--arch' => %w[arm64 x86_64],
        '--architecture' => %w[arm64 x86_64],
        '--ruby-version' => %w[3.2 3.3 3.4],
        '--scanner' => %w[auto trivy grype osv],
        '--fail-on' => %w[critical high medium low none],
        '--severity' => %w[critical high medium low none]
      }.freeze

      FILE_OPTIONS = %w[--file --event --guardrails --template --output -o --env-file
                        --usage-file --baseline --require -r --log-file --sbom].freeze
      DIR_OPTIONS = %w[--efs-dir --dir].freeze

      INSTALL_INSTRUCTIONS = {
        'bash' => 'eval "$(veltrunode completion bash)" # Add to ~/.bashrc',
        'zsh' => 'eval "$(veltrunode completion zsh)" # Add to ~/.zshrc (after compinit)',
        'fish' => 'veltrunode completion fish | source # Or save to ~/.config/fish/completions/veltrunode.fish'
      }.freeze

      class << self
        def normalize_shell(shell)
          val = shell.to_s.strip.downcase
          return val if SUPPORTED_SHELLS.include?(val)

          raise ArgumentError,
                "Unsupported shell '#{shell}'. Supported shells: #{SUPPORTED_SHELLS.join(', ')}."
        end

        def generate(shell)
          new(shell).generate
        end

        def install_instructions(shell)
          INSTALL_INSTRUCTIONS.fetch(normalize_shell(shell))
        end
      end

      attr_reader :shell

      def initialize(shell)
        @shell = self.class.normalize_shell(shell)
      end

      def generate
        case @shell
        when 'bash' then generate_bash
        when 'zsh' then generate_zsh
        when 'fish' then generate_fish
        end
      end

      private

      def generate_bash
        <<~BASH
          # Veltrunode Bash completion script
          # Installation:
          #   eval "$(veltrunode completion bash)"
          # Or persist to ~/.bashrc:
          #   echo 'eval "$(veltrunode completion bash)"' >> ~/.bashrc

          _veltrunode_extract_file() {
            local i=1
            while [[ $i -lt ${#COMP_WORDS[@]} ]]; do
              case "${COMP_WORDS[$i]}" in
                --file)
                  if [[ $((i + 1)) -lt ${#COMP_WORDS[@]} ]]; then
                    printf '%s' "${COMP_WORDS[$((i + 1))]}"
                    return 0
                  fi
                  ;;
                --file=*)
                  printf '%s' "${COMP_WORDS[$i]#--file=}"
                  return 0
                  ;;
              esac
              ((i++))
            done
          }

          _veltrunode_dynamic() {
            local kind="$1"
            local vlt_file
            vlt_file="$(_veltrunode_extract_file)"
            if [[ -n "$vlt_file" ]]; then
              veltrunode __complete "$kind" --file "$vlt_file" 2>/dev/null
            else
              veltrunode __complete "$kind" 2>/dev/null
            fi
          }

          _veltrunode_is_value_opt() {
            case "$1" in
              #{VALUE_OPTIONS.join('|')}) return 0 ;;
              *) return 1 ;;
            esac
          }

          _veltrunode_completions() {
            local cur prev words cword
            cur="${COMP_WORDS[COMP_CWORD]}"
            prev=""
            if [[ $COMP_CWORD -gt 0 ]]; then
              prev="${COMP_WORDS[COMP_CWORD-1]}"
            fi

            # Handle --option=value completions
            if [[ "$cur" == --*=* ]]; then
              local opt_name="${cur%%=*}"
              local opt_val="${cur#*=}"
              local candidates=""
              case "$opt_name" in
                --stage) candidates="$(_veltrunode_dynamic stages)" ;;
                --stack) candidates="$(_veltrunode_dynamic stacks)" ;;
                #{bash_option_value_cases(indent: 8)}
              esac
              if [[ -n "$candidates" ]]; then
                local matches
                matches="$(compgen -W "$candidates" -- "$opt_val")"
                COMPREPLY=()
                local m
                for m in $matches; do
                  COMPREPLY+=("${opt_name}=${m}")
                done
                return 0
              fi
            fi

            # Handle previous option value completions
            case "$prev" in
              --stage)
                COMPREPLY=( $(compgen -W "$(_veltrunode_dynamic stages)" -- "$cur") )
                return 0
                ;;
              --stack)
                COMPREPLY=( $(compgen -W "$(_veltrunode_dynamic stacks)" -- "$cur") )
                return 0
                ;;
              #{FILE_OPTIONS.join('|')})
                COMPREPLY=( $(compgen -f -- "$cur") )
                return 0
                ;;
              #{DIR_OPTIONS.join('|')})
                COMPREPLY=( $(compgen -d -- "$cur") )
                return 0
                ;;
              #{bash_prev_option_cases(indent: 6)}
            esac

            # Collect positional command tokens (skipping options and their values)
            local cmd_words=()
            local i=1
            while [[ $i -lt $COMP_CWORD ]]; do
              local word="${COMP_WORDS[$i]}"
              if [[ "$word" == -* ]]; then
                if [[ "$word" != *=* ]] && _veltrunode_is_value_opt "$word"; then
                  ((i += 2))
                  continue
                fi
                ((i++))
                continue
              fi
              cmd_words+=("$word")
              ((i++))
            done

            local cmd_path="${cmd_words[*]}"
            local top_cmds="#{TOP_LEVEL_COMMANDS.keys.join(' ')}"
            local global_opts="#{GLOBAL_OPTIONS.join(' ')}"

            # 1. Top-level command completion
            if [[ ${#cmd_words[@]} -eq 0 ]]; then
              if [[ "$cur" == -* ]]; then
                COMPREPLY=( $(compgen -W "$global_opts" -- "$cur") )
              else
                COMPREPLY=( $(compgen -W "$top_cmds" -- "$cur") )
              fi
              return 0
            fi

            # 2. Subcommand / option / dynamic candidate completion
            local subcmds=""
            local cmd_opts=""
            local dyn_kind=""

            case "$cmd_path" in
              #{bash_subcommand_cases(indent: 6)}
            esac

            if [[ -z "$subcmds" ]]; then
              # Resolve command key (3-word, 2-word, then 1-word)
              local cmd_key="${cmd_words[0]}"
              if [[ ${#cmd_words[@]} -ge 3 ]]; then
                local three="${cmd_words[0]} ${cmd_words[1]} ${cmd_words[2]}"
                if [[ "$three" == "local efs start" || "$three" == "local efs stop" || "$three" == "local efs status" || "$three" == "local efs verify" ]]; then
                  cmd_key="$three"
                fi
              fi
              if [[ "$cmd_key" == "${cmd_words[0]}" && ${#cmd_words[@]} -ge 2 ]]; then
                local two="${cmd_words[0]} ${cmd_words[1]}"
                case "$two" in
                  #{bash_two_word_keys}) cmd_key="$two" ;;
                esac
              fi

              case "$cmd_key" in
                #{bash_command_option_cases(indent: 8)}
              esac

              case "$cmd_key" in
                #{bash_dynamic_kind_cases(indent: 8)}
              esac
            fi

            if [[ "$cur" == -* ]]; then
              COMPREPLY=( $(compgen -W "$cmd_opts $global_opts" -- "$cur") )
              return 0
            fi

            if [[ -n "$subcmds" ]]; then
              COMPREPLY=( $(compgen -W "$subcmds" -- "$cur") )
              return 0
            fi

            if [[ -n "$dyn_kind" ]]; then
              local dyn_words
              dyn_words="$(_veltrunode_dynamic "$dyn_kind")"
              COMPREPLY=( $(compgen -W "$dyn_words" -- "$cur") )
              return 0
            fi

            COMPREPLY=( $(compgen -W "$cmd_opts $global_opts" -- "$cur") )
          }

          complete -F _veltrunode_completions veltrunode
        BASH
      end

      def generate_zsh
        <<~ZSH
          #compdef veltrunode
          # Veltrunode Zsh completion script
          # Installation:
          #   eval "$(veltrunode completion zsh)"
          # Or save into a directory in $fpath as _veltrunode:
          #   veltrunode completion zsh > "${fpath[1]}/_veltrunode"

          _veltrunode_extract_file() {
            local i=2
            while (( i <= $#words )); do
              case "${words[$i]}" in
                --file)
                  if (( i + 1 <= $#words )); then
                    print -r -- "${words[$((i + 1))]}"
                    return 0
                  fi
                  ;;
                --file=*)
                  print -r -- "${words[$i]#--file=}"
                  return 0
                  ;;
              esac
              (( i++ ))
            done
          }

          _veltrunode_dynamic() {
            local kind="$1"
            local vlt_file
            vlt_file="$(_veltrunode_extract_file)"
            local -a items
            if [[ -n "$vlt_file" ]]; then
              items=(${(f)"$(veltrunode __complete "$kind" --file "$vlt_file" 2>/dev/null)"})
            else
              items=(${(f)"$(veltrunode __complete "$kind" 2>/dev/null)"})
            fi
            (( ${#items} > 0 )) && compadd -a items
          }

          _veltrunode_is_value_opt() {
            case "$1" in
              #{VALUE_OPTIONS.join('|')}) return 0 ;;
              *) return 1 ;;
            esac
          }

          _veltrunode() {
            local cur="${words[CURRENT]}"
            local prev=""
            (( CURRENT > 1 )) && prev="${words[CURRENT-1]}"

            # Option value completions
            case "$prev" in
              --stage)
                _veltrunode_dynamic stages
                return 0
                ;;
              --stack)
                _veltrunode_dynamic stacks
                return 0
                ;;
              #{FILE_OPTIONS.join('|')})
                _files
                return 0
                ;;
              #{DIR_OPTIONS.join('|')})
                _files -/
                return 0
                ;;
              #{zsh_prev_option_cases(indent: 6)}
            esac

            # Collect positional command words
            local -a cmd_words
            cmd_words=()
            local i=2
            while (( i < CURRENT )); do
              local w="${words[$i]}"
              if [[ "$w" == -* ]]; then
                if [[ "$w" != *=* ]] && _veltrunode_is_value_opt "$w"; then
                  (( i += 2 ))
                  continue
                fi
                (( i++ ))
                continue
              fi
              cmd_words+=("$w")
              (( i++ ))
            done

            local -a global_opts
            global_opts=(
              '--format:Output format (text|json)'
              '--file:Path to Veltrunodefile'
              '--region:AWS region'
              '--stage:Deployment stage name'
              '--help:Show help message'
              '-h:Show help message'
              '--version:Show Veltrunode version'
              '-v:Show Veltrunode version'
            )

            # 1. Top-level commands
            if (( ${#cmd_words} == 0 )); then
              if [[ "$cur" == -* ]]; then
                _describe -t options 'global options' global_opts
              else
                local -a commands
                commands=(
                  #{zsh_command_entries(TOP_LEVEL_COMMANDS, indent: 10)}
                )
                _describe -t commands 'veltrunode command' commands
              fi
              return 0
            fi

            local cmd_path="${(j: :)cmd_words}"
            local -a subcmds
            subcmds=()

            case "$cmd_path" in
              #{zsh_subcommand_cases(indent: 6)}
            esac

            if (( ${#subcmds} > 0 )) && [[ "$cur" != -* ]]; then
              _describe -t subcommands 'subcommand' subcmds
              return 0
            fi

            local cmd_key="${cmd_words[1]}"
            if (( ${#cmd_words} >= 3 )); then
              local three="${cmd_words[1]} ${cmd_words[2]} ${cmd_words[3]}"
              if [[ "$three" == "local efs start" || "$three" == "local efs stop" || "$three" == "local efs status" || "$three" == "local efs verify" ]]; then
                cmd_key="$three"
              fi
            fi
            if [[ "$cmd_key" == "${cmd_words[1]}" ]] && (( ${#cmd_words} >= 2 )); then
              local two="${cmd_words[1]} ${cmd_words[2]}"
              case "$two" in
                #{bash_two_word_keys}) cmd_key="$two" ;;
              esac
            fi

            local -a cmd_opts
            cmd_opts=()
            case "$cmd_key" in
              #{zsh_command_option_cases(indent: 6)}
            esac

            if [[ "$cur" == -* ]]; then
              local -a all_opts
              all_opts=($cmd_opts $global_opts)
              _describe -t options 'options' all_opts
              return 0
            fi

            local dyn_kind=""
            case "$cmd_key" in
              #{bash_dynamic_kind_cases(indent: 6)}
            esac

            if [[ -n "$dyn_kind" ]]; then
              _veltrunode_dynamic "$dyn_kind"
              return 0
            fi
          }

          if (( $+functions[compdef] )); then
            compdef _veltrunode veltrunode
          fi
        ZSH
      end

      def generate_fish
        lines = []
        lines << '# Veltrunode Fish completion script'
        lines << '# Installation:'
        lines << '#   veltrunode completion fish | source'
        lines << '# Or persist:'
        lines << '#   veltrunode completion fish > ~/.config/fish/completions/veltrunode.fish'
        lines << ''
        lines << 'function __veltrunode_extract_file'
        lines << '  set -l tokens (commandline -opc)'
        lines << '  set -l count (count $tokens)'
        lines << '  for i in (seq 2 $count)'
        lines << '    if test "$tokens[$i]" = "--file"'
        lines << '      set -l next (math $i + 1)'
        lines << '      if test $next -le $count'
        lines << '        echo $tokens[$next]'
        lines << '        return 0'
        lines << '      end'
        lines << '    else if string match -q -- "--file=*" "$tokens[$i]"'
        lines << '      string replace -- "--file=" "" "$tokens[$i]"'
        lines << '      return 0'
        lines << '    end'
        lines << '  end'
        lines << 'end'
        lines << ''
        lines << 'function __veltrunode_dynamic'
        lines << '  set -l kind $argv[1]'
        lines << '  set -l vlt_file (__veltrunode_extract_file)'
        lines << '  if test -n "$vlt_file"'
        lines << '    veltrunode __complete $kind --file $vlt_file 2>/dev/null'
        lines << '  else'
        lines << '    veltrunode __complete $kind 2>/dev/null'
        lines << '  end'
        lines << 'end'
        lines << ''
        lines << 'function __veltrunode_cmd_tokens'
        lines << '  set -l tokens (commandline -opc)'
        lines << '  set -l count (count $tokens)'
        lines << '  set -l skip_next 0'
        lines << '  for i in (seq 2 $count)'
        lines << '    if test $skip_next -eq 1'
        lines << '      set skip_next 0'
        lines << '      continue'
        lines << '    end'
        lines << '    set -l tok $tokens[$i]'
        lines << '    if string match -q -- "-*" $tok'
        lines << "      if not string match -q -- \"*=*\" $tok; and contains -- $tok #{VALUE_OPTIONS.join(' ')}"
        lines << '        set skip_next 1'
        lines << '      end'
        lines << '      continue'
        lines << '    end'
        lines << '    echo $tok'
        lines << '  end'
        lines << 'end'
        lines << ''
        lines << 'function __veltrunode_needs_command'
        lines << '  test (count (__veltrunode_cmd_tokens)) -eq 0'
        lines << 'end'
        lines << ''
        lines << 'function __veltrunode_using_path'
        lines << '  set -l path (string join " " (__veltrunode_cmd_tokens))'
        lines << '  test "$path" = "$argv[1]"'
        lines << 'end'
        lines << ''
        lines << 'function __veltrunode_under_path'
        lines << '  set -l path (string join " " (__veltrunode_cmd_tokens))'
        lines << '  test "$path" = "$argv[1]"; or string match -q -- "$argv[1] *" "$path"'
        lines << 'end'
        lines << ''
        lines << '# Disable default file completion globally; enable selectively on file flags'
        lines << 'complete -c veltrunode -f'
        lines << ''
        lines << '# Global options'
        lines << 'complete -c veltrunode -l format -r -a "text json" -d "Output format"'
        lines << 'complete -c veltrunode -l file -r -F -d "Path to Veltrunodefile"'
        lines << 'complete -c veltrunode -l region -r -d "AWS region"'
        lines << 'complete -c veltrunode -l stage -r -a "(__veltrunode_dynamic stages)" -d "Target stage"'
        lines << 'complete -c veltrunode -l stack -r -a "(__veltrunode_dynamic stacks)" -d "Target stack"'
        lines << 'complete -c veltrunode -s h -l help -d "Show help message"'
        lines << 'complete -c veltrunode -s v -l version -d "Show Veltrunode version"'
        lines << ''
        lines << '# Top-level commands'
        TOP_LEVEL_COMMANDS.each do |cmd, desc|
          lines << "complete -c veltrunode -n '__veltrunode_needs_command' -a '#{cmd}' -d '#{escape_fish(desc)}'"
        end
        lines << ''
        lines << '# Nested subcommands'
        SUBCOMMANDS.each do |parent, children|
          children.each do |sub, desc|
            lines << "complete -c veltrunode -n \"__veltrunode_using_path '#{parent}'\" " \
                     "-a '#{sub}' -d '#{escape_fish(desc)}'"
          end
        end
        lines << ''
        lines << '# Dynamic resource name completions (parsed from Veltrunodefile)'
        DYNAMIC_ARG_KINDS.each do |cmd_path, kind|
          lines << "complete -c veltrunode -n \"__veltrunode_under_path '#{cmd_path}'\" " \
                   "-a '(__veltrunode_dynamic #{kind})'"
        end
        lines << ''
        lines << '# Command-specific options'
        COMMAND_OPTIONS.each do |cmd_path, opts|
          opts.each do |opt|
            lines << fish_option_line(cmd_path, opt)
          end
        end

        "#{lines.join("\n")}\n"
      end

      def bash_option_value_cases(indent:)
        pad = ' ' * indent
        OPTION_VALUES.map do |opt, vals|
          "#{opt}) candidates=\"#{vals.join(' ')}\" ;;"
        end.join("\n#{pad}")
      end

      def bash_prev_option_cases(indent:)
        pad = ' ' * indent
        OPTION_VALUES.map do |opt, vals|
          "#{opt})\n#{pad}  COMPREPLY=( $(compgen -W \"#{vals.join(' ')}\" -- \"$cur\") )\n#{pad}  return 0\n#{pad}  ;;"
        end.join("\n#{pad}")
      end

      def bash_subcommand_cases(indent:)
        pad = ' ' * indent
        SUBCOMMANDS.map do |parent, children|
          "\"#{parent}\") subcmds=\"#{children.keys.join(' ')}\" ;;"
        end.join("\n#{pad}")
      end

      def bash_two_word_keys
        keys = (COMMAND_OPTIONS.keys + DYNAMIC_ARG_KINDS.keys).uniq.select { |k| k.split.size == 2 }
        keys.map { |k| "\"#{k}\"" }.join('|')
      end

      def bash_command_option_cases(indent:)
        pad = ' ' * indent
        COMMAND_OPTIONS.reject { |_k, v| v.empty? }.map do |cmd, opts|
          "\"#{cmd}\") cmd_opts=\"#{opts.join(' ')}\" ;;"
        end.join("\n#{pad}")
      end

      def bash_dynamic_kind_cases(indent:)
        pad = ' ' * indent
        DYNAMIC_ARG_KINDS.map do |cmd, kind|
          "\"#{cmd}\") dyn_kind=\"#{kind}\" ;;"
        end.join("\n#{pad}")
      end

      def zsh_prev_option_cases(indent:)
        pad = ' ' * indent
        OPTION_VALUES.map do |opt, vals|
          "#{opt})\n#{pad}  compadd -- #{vals.join(' ')}\n#{pad}  return 0\n#{pad}  ;;"
        end.join("\n#{pad}")
      end

      def zsh_command_entries(map, indent:)
        pad = ' ' * indent
        map.map do |name, desc|
          "'#{name}:#{escape_zsh(desc)}'"
        end.join("\n#{pad}")
      end

      def zsh_subcommand_cases(indent:)
        pad = ' ' * indent
        SUBCOMMANDS.map do |parent, children|
          entries = children.map { |name, desc| "'#{name.gsub(':', '\\:')}:#{escape_zsh(desc)}'" }.join(' ')
          "\"#{parent}\") subcmds=(#{entries}) ;;"
        end.join("\n#{pad}")
      end

      def zsh_command_option_cases(indent:)
        pad = ' ' * indent
        COMMAND_OPTIONS.reject { |_k, v| v.empty? }.map do |cmd, opts|
          entries = opts.map { |o| "'#{o}'" }.join(' ')
          "\"#{cmd}\") cmd_opts=(#{entries}) ;;"
        end.join("\n#{pad}")
      end

      def fish_option_line(cmd_path, opt)
        flag_spec = if opt.start_with?('--')
                      "-l #{opt.delete_prefix('--')}"
                    else
                      "-s #{opt.delete_prefix('-')}"
                    end
        extra = if OPTION_VALUES.key?(opt)
                  " -r -a '#{OPTION_VALUES[opt].join(' ')}'"
                elsif FILE_OPTIONS.include?(opt) || DIR_OPTIONS.include?(opt)
                  ' -r -F'
                elsif VALUE_OPTIONS.include?(opt)
                  ' -r'
                else
                  ''
                end
        "complete -c veltrunode -n \"__veltrunode_under_path '#{cmd_path}'\" #{flag_spec}#{extra}"
      end

      def escape_zsh(str)
        str.to_s.gsub("'", "'\\\\''").gsub(':', '\\:')
      end

      def escape_fish(str)
        str.to_s.gsub("'", "\\\\'")
      end
    end
  end
end
