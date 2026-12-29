# frozen_string_literal: true

require 'json'
require_relative '../dev/environment_loader'
require_relative '../dev/efs_local_mapper'
require_relative 'console_session'
require_relative 'mock_event_generator'

module Veltrunode
  module Local
    # `veltrunode console [function]` の実行エンジン。
    # 関数の環境変数・.env・EFS マッピングを ENV へ展開し、プロジェクトの Gem / Bundler レイヤーおよび
    # 関数・モデルコードをロードしたうえで、モック Event / Context 付き IRB / Pry セッションを起動する。
    class ConsoleRunner
      SUPPORTED_SHELLS = %w[auto irb pry].freeze
      EXCLUDED_DIRS = %w[.git .veltrunode build node_modules spec test tmp vendor].freeze

      Result = Struct.new(
        :application_name,
        :stage,
        :function_name,
        :shell,
        :eval_result,
        :env_keys,
        :loaded_env_files,
        :gem_paths,
        :loaded_files,
        :efs_mappings,
        :warnings,
        keyword_init: true
      ) do
        def to_h
          {
            'application_name' => application_name,
            'stage' => stage,
            'function_name' => function_name,
            'shell' => shell.to_s,
            'eval_result' => eval_result,
            'env_keys' => env_keys,
            'loaded_env_files' => loaded_env_files,
            'gem_paths' => gem_paths,
            'loaded_files' => loaded_files,
            'efs_mappings' => efs_mappings,
            'warnings' => warnings
          }
        end
      end

      class << self
        def start(application, **)
          new(application, **).start
        end
      end

      attr_reader :application, :source_dir, :function, :shell

      def initialize(
        application,
        function_name: nil,
        source_dir: nil,
        stage: nil,
        region: nil,
        shell: 'irb',
        env_files: [],
        efs_dir: nil,
        event_file: nil,
        mock_event: nil,
        require_paths: [],
        load_bundler: true,
        load_code: true,
        eval_code: nil,
        quiet: false,
        output: $stdout,
        shell_launcher: nil
      )
        @application = application
        @source_dir = File.expand_path((source_dir || Dir.pwd).to_s)
        @stage = normalize_optional_str(stage) || app_stage
        @region = normalize_optional_str(region) || app_region
        @shell = normalize_shell(shell)
        @env_files = Array(env_files).compact.map(&:to_s).reject(&:empty?)
        @efs_dir = efs_dir
        @event_file = event_file
        @mock_event = mock_event
        @require_paths = Array(require_paths).compact.map(&:to_s).reject(&:empty?)
        @load_bundler = load_bundler ? true : false
        @load_code = load_code ? true : false
        @eval_code = eval_code
        @quiet = quiet ? true : false
        @output = output
        @shell_launcher = shell_launcher

        @function = resolve_target_function(function_name)
        @env_loader = Veltrunode::Dev::EnvironmentLoader.new(
          source_dir: @source_dir,
          stage: @stage,
          extra_env_files: @env_files
        )
        @efs_mapper = Veltrunode::Dev::EfsLocalMapper.new(source_dir: @source_dir, base_dir: @efs_dir)
        @warnings = []
      end

      def start
        @warnings = []
        env_vars, secret_keys, efs_mappings = prepare_environment(@function)
        added_load_paths, gem_roots = collect_load_and_gem_paths(@function)

        env_vars['GEM_PATH'] = merge_gem_path(gem_roots, ENV.fetch('GEM_PATH', nil)) unless gem_roots.empty?
        gemfile = detect_project_gemfile(@function)
        env_vars['BUNDLE_GEMFILE'] = gemfile if @load_bundler && gemfile && !env_vars.key?('BUNDLE_GEMFILE')

        eval_result = nil
        loaded_files = []
        used_shell = @eval_code ? :eval : @shell.to_sym

        with_environment(env_vars) do
          with_load_paths(added_load_paths) do
            setup_bundler_if_needed(gemfile) if @load_bundler
            loaded_files = load_project_files(@function) if @load_code
            initial_event = build_initial_event

            session = build_session(
              function: @function,
              event: initial_event,
              env_vars: env_vars,
              secret_keys: secret_keys,
              loaded_files: loaded_files,
              gem_paths: added_load_paths,
              efs_mappings: efs_mappings
            )

            with_mock_constants(session) do
              if @eval_code
                eval_result = session.session_binding.eval(@eval_code.to_s, '(veltrunode-console)', 1)
              else
                print_banner(session, env_vars) unless @quiet
                used_shell = launch_interactive_shell(session)
              end
            end
          end
        end

        Result.new(
          application_name: @application.name,
          stage: @stage,
          function_name: @function&.logical_name,
          shell: used_shell,
          eval_result: eval_result,
          env_keys: env_vars.keys.sort,
          loaded_env_files: @env_loader.relative_loaded_files,
          gem_paths: added_load_paths,
          loaded_files: loaded_files,
          efs_mappings: efs_mappings.map(&:to_h),
          warnings: @warnings.dup
        )
      end

      private

      def normalize_shell(raw)
        val = raw.to_s.strip.downcase
        val = 'irb' if val.empty? || val == 'auto'
        return val if SUPPORTED_SHELLS.include?(val)

        raise ArgumentError, "Unsupported --shell '#{raw}'. Supported values: irb, pry, auto."
      end

      def normalize_optional_str(val)
        s = val.to_s.strip
        s.empty? ? nil : s
      end

      def app_stage
        @application.respond_to?(:stage) && @application.stage ? @application.stage.to_s : 'dev'
      end

      def app_region
        @application.respond_to?(:region) && @application.region ? @application.region.to_s : 'ap-northeast-1'
      end

      def all_functions
        fns = @application.respond_to?(:functions) ? extract_collection(@application.functions) : []
        if @application.respond_to?(:stacks) && !Array(@application.stacks).empty?
          Array(@application.stacks).each do |st|
            fns.concat(extract_collection(st.functions)) if st.respond_to?(:functions)
          end
        end
        fns.uniq { |f| f.logical_name.to_s }
      end

      def all_layers
        layers = @application.respond_to?(:layers) ? Array(@application.layers).dup : []
        if @application.respond_to?(:stacks) && !Array(@application.stacks).empty?
          Array(@application.stacks).each do |st|
            layers.concat(Array(st.layers)) if st.respond_to?(:layers)
          end
        end
        layers.uniq { |l| l.respond_to?(:name) ? l.name.to_s : l.to_s }
      end

      def extract_collection(col)
        col.is_a?(Hash) ? col.values : Array(col).dup
      end

      def resolve_target_function(function_name)
        fns = all_functions
        target = normalize_optional_str(function_name)
        return fns.first if target.nil? && fns.size == 1
        return nil if target.nil?

        matched = fns.find { |f| f.logical_name.to_s == target }
        return matched if matched

        available = fns.map(&:logical_name).join(', ')
        hint = available.empty? ? 'No functions defined.' : "Available functions: #{available}."
        raise Veltrunode::Error, "Function '#{target}' not found in application '#{@application.name}'. #{hint}"
      end

      def prepare_environment(target_fn)
        env = {
          'AWS_LAMBDA_FUNCTION_NAME' => (target_fn ? target_fn.logical_name.to_s : @application.name.to_s),
          'AWS_LAMBDA_FUNCTION_VERSION' => '$LATEST',
          'AWS_LAMBDA_FUNCTION_MEMORY_SIZE' => (target_fn&.memory || 128).to_s,
          'AWS_REGION' => @region,
          'AWS_DEFAULT_REGION' => @region,
          'LAMBDA_TASK_ROOT' => @source_dir,
          'LAMBDA_RUNTIME_DIR' => '/var/runtime',
          '_HANDLER' => (target_fn&.handler || '').to_s,
          'STAGE' => @stage,
          'VELTRUNODE_APP' => @application.name.to_s
        }

        secret_keys = []
        if target_fn
          fn_env = @env_loader.environment_for(target_fn)
          env.merge!(fn_env)
          secret_keys.concat(collect_secret_keys(target_fn))
        else
          # アプリ全体モード: 全関数共通の環境変数と .env を展開
          all_functions.each do |fn|
            env.merge!(@env_loader.environment_for(fn))
            secret_keys.concat(collect_secret_keys(fn))
          end
          env.merge!(@env_loader.dotenv_vars)
        end

        efs_mappings = if target_fn
                         @efs_mapper.mappings_for_function(target_fn, application: @application)
                       else
                         @efs_mapper.prepare_application(@application)
                       end
        if target_fn && !efs_mappings.empty?
          env.merge!(@efs_mapper.env_vars_for_function(target_fn, application: @application))
        end

        [env, secret_keys.uniq, efs_mappings]
      end

      def collect_secret_keys(fn)
        return [] unless fn.respond_to?(:environment) && fn.environment.is_a?(Hash)

        fn.environment.each_with_object([]) do |(k, v), memo|
          is_secret = (v.respond_to?(:secret?) && v.secret?) ||
                      (v.respond_to?(:dynamic_reference?) && v.dynamic_reference?)
          memo << k.to_s if is_secret
        end
      end

      def collect_load_and_gem_paths(target_fn)
        load_paths = []
        gem_roots = []

        # 1. プロジェクト標準コードディレクトリ
        [@source_dir, File.join(@source_dir, 'lib'), File.join(@source_dir, 'app'),
         File.join(@source_dir, 'src')].each do |dir|
          load_paths << dir if File.directory?(dir)
        end

        # 2. プロジェクトの vendor/bundle 配下の Gem lib パス
        collect_gem_tree(File.join(@source_dir, 'vendor', 'bundle'), load_paths, gem_roots)

        # 3. 関数にアタッチされた Layer（または全 Layer）のローカルビルド成果物・prebuilt_path
        target_layers = resolve_layers_for(target_fn)
        target_layers.each do |layer|
          collect_layer_paths(layer, load_paths, gem_roots)
        end

        # 4. .veltrunode/build および build/artifacts 配下の展開済み Ruby レイヤー
        %w[.veltrunode/build build/artifacts/layers].each do |rel|
          base = File.join(@source_dir, rel)
          collect_gem_tree(base, load_paths, gem_roots) if File.directory?(base)
        end

        [load_paths.uniq, gem_roots.uniq]
      end

      def resolve_layers_for(target_fn)
        layers = all_layers
        return layers unless target_fn.respond_to?(:layers) && !Array(target_fn.layers).empty?

        attached_names = Array(target_fn.layers).map(&:to_s)
        matched = layers.select { |l| attached_names.include?(l.name.to_s) }
        matched.empty? ? layers : matched
      end

      def collect_layer_paths(layer, load_paths, gem_roots)
        candidates = []
        if layer.respond_to?(:prebuilt_path) && !layer.prebuilt_path.to_s.strip.empty?
          candidates << File.expand_path(layer.prebuilt_path.to_s, @source_dir)
        end
        if layer.respond_to?(:source_spec) && layer.source_spec.is_a?(String) && !layer.source_spec.strip.empty?
          spec_abs = File.expand_path(layer.source_spec, @source_dir)
          candidates << (File.file?(spec_abs) ? File.dirname(spec_abs) : spec_abs)
        end

        candidates.uniq.each do |dir|
          next unless File.directory?(dir)

          ruby_lib = File.join(dir, 'ruby', 'lib')
          load_paths << ruby_lib if File.directory?(ruby_lib)
          load_paths << File.join(dir, 'lib') if File.directory?(File.join(dir, 'lib'))
          collect_gem_tree(dir, load_paths, gem_roots)
        end
      end

      def collect_gem_tree(base_dir, load_paths, gem_roots)
        return unless File.directory?(base_dir)

        # .../ruby/<abi>/gems/<gem-ver>/lib 構造を検出
        Dir.glob(File.join(base_dir, '**', 'ruby', '*', 'gems', '*', 'lib')).each do |lib_dir|
          next unless File.directory?(lib_dir)

          load_paths << lib_dir
          gem_root = File.expand_path(File.join(lib_dir, '..', '..', '..'))
          gem_roots << gem_root if File.directory?(gem_root)
        end

        # .../ruby/gems/<abi>/gems/<gem-ver>/lib（Lambda Layer 標準構造）を検出
        Dir.glob(File.join(base_dir, '**', 'ruby', 'gems', '*', 'gems', '*', 'lib')).each do |lib_dir|
          next unless File.directory?(lib_dir)

          load_paths << lib_dir
          gem_root = File.expand_path(File.join(lib_dir, '..', '..', '..'))
          gem_roots << gem_root if File.directory?(gem_root)
        end
      end

      def merge_gem_path(gem_roots, existing)
        parts = gem_roots.dup
        parts.concat(existing.split(File::PATH_SEPARATOR)) if existing && !existing.empty?
        parts.uniq.join(File::PATH_SEPARATOR)
      end

      def detect_project_gemfile(target_fn)
        resolve_layers_for(target_fn).each do |layer|
          spec = layer.respond_to?(:source_spec) ? layer.source_spec : nil
          next unless spec.is_a?(String) && !spec.strip.empty?

          abs = File.expand_path(spec, @source_dir)
          return abs if File.file?(abs) && File.basename(abs) == 'Gemfile'

          nested = File.join(abs, 'Gemfile')
          return nested if File.file?(nested)
        end

        root_gemfile = File.join(@source_dir, 'Gemfile')
        File.file?(root_gemfile) ? root_gemfile : nil
      end

      def setup_bundler_if_needed(gemfile)
        return unless gemfile && File.file?(gemfile)
        return if defined?(Bundler) && Bundler.respond_to?(:default_gemfile) && same_gemfile?(gemfile)

        # すでに別 Gemfile で Bundler が初期化されている場合は vendor/bundle / Layer パスで安全に補完する
        return if defined?(Bundler) && Bundler.instance_variable_defined?(:@definition) &&
                  Bundler.instance_variable_get(:@definition)

        require 'bundler'
        Bundler.setup(:default)
      rescue LoadError, StandardError => e
        @warnings << "Bundler setup skipped for #{gemfile} (#{e.message}); using discovered local gem/layer paths."
      end

      def same_gemfile?(gemfile)
        File.expand_path(Bundler.default_gemfile.to_s) == File.expand_path(gemfile)
      rescue StandardError
        false
      end

      def load_project_files(target_fn)
        files = []

        # 1. プロジェクトモデル / ライブラリファイル
        %w[lib app/models models].each do |subdir|
          dir = File.join(@source_dir, subdir)
          next unless File.directory?(dir)

          Dir.glob(File.join(dir, '**', '*.rb')).each do |rb|
            files << rb unless excluded_source_file?(rb)
          end
        end

        # 2. 関数ハンドラーファイル
        target_fns = target_fn ? [target_fn] : all_functions
        target_fns.each do |fn|
          rb_path = resolve_ruby_handler_file(fn)
          files << rb_path if rb_path
        end

        # 3. --require で明示指定されたファイル
        @require_paths.each do |req|
          abs = File.expand_path(req, @source_dir)
          abs = "#{abs}.rb" if !File.file?(abs) && File.file?("#{abs}.rb")
          if File.file?(abs)
            files << abs
          else
            @warnings << "Required file not found: #{req}"
          end
        end

        loaded = []
        files.uniq.each do |path|
          load path
          loaded << relative_path(path)
        rescue ScriptError, StandardError => e
          @warnings << "Failed to load #{relative_path(path)}: #{e.message}"
        end
        loaded
      end

      def resolve_ruby_handler_file(fn)
        runtime = (fn.respond_to?(:runtime) && fn.runtime ? fn.runtime : app_default_runtime).to_s.downcase
        unless runtime.empty? || runtime.start_with?('ruby')
          @warnings << "Function '#{fn.logical_name}' uses runtime '#{runtime}'; skipping Ruby handler code load."
          return nil
        end

        handler = fn.handler.to_s.strip
        return nil if handler.empty?

        file_part, sep, _method = handler.rpartition('.')
        return nil if sep.empty? || file_part.strip.empty?

        rb_path = File.expand_path("#{file_part}.rb", @source_dir)
        unless File.file?(rb_path)
          @warnings << "Handler file not found for '#{fn.logical_name}': #{relative_path(rb_path)}"
          return nil
        end

        rb_path
      end

      def app_default_runtime
        return '' unless @application.respond_to?(:runtime_defaults) && @application.runtime_defaults.is_a?(Hash)

        @application.runtime_defaults[:ruby] || @application.runtime_defaults['ruby'] ? 'ruby' : ''
      end

      def excluded_source_file?(abs_path)
        rel = relative_path(abs_path)
        parts = rel.split(File::SEPARATOR)
        parts.intersect?(EXCLUDED_DIRS)
      end

      def relative_path(abs_path)
        prefix = @source_dir.end_with?(File::SEPARATOR) ? @source_dir : "#{@source_dir}#{File::SEPARATOR}"
        abs_path.start_with?(prefix) ? abs_path.delete_prefix(prefix) : abs_path
      end

      def build_initial_event
        if @event_file && !@event_file.to_s.strip.empty?
          resolved = File.expand_path(@event_file.to_s, @source_dir)
          raise Veltrunode::Error, "Event file not found: #{@event_file}" unless File.file?(resolved)

          parsed = JSON.parse(File.read(resolved))
          return ConsoleEvent.from(parsed)
        end

        if @mock_event && !@mock_event.to_s.strip.empty?
          return ConsoleEvent.mock(@mock_event.to_s.strip, region: @region)
        end

        ConsoleEvent.new
      rescue JSON::ParserError => e
        raise Veltrunode::Error, "Invalid JSON in event file '#{@event_file}': #{e.message}"
      end

      def build_session(function:, event:, env_vars:, secret_keys:, loaded_files:, gem_paths:, efs_mappings:)
        ConsoleSession.new(
          application: @application,
          function: function,
          event: event,
          env_vars: env_vars,
          secret_keys: secret_keys,
          loaded_files: loaded_files,
          loaded_env_files: @env_loader.relative_loaded_files,
          gem_paths: gem_paths,
          efs_mappings: efs_mappings,
          warnings: @warnings,
          invoker: method(:invoke_loaded_function),
          reloader: -> { reload_session_state! },
          function_selector: ->(name) { switch_session_function!(name) },
          output: @output
        )
      end

      def invoke_loaded_function(fn, event, context)
        handler = fn.handler.to_s.strip
        file_part, sep, method_name = handler.rpartition('.')
        if sep.empty? || file_part.empty? || method_name.empty?
          raise Veltrunode::Error, "Invalid handler format '#{handler}'. Expected 'file.method'."
        end

        rb_path = File.expand_path("#{file_part}.rb", @source_dir)
        load rb_path if File.file?(rb_path) && !Object.private_method_defined?(method_name.to_sym) &&
                        !Object.method_defined?(method_name.to_sym)

        unless Object.private_method_defined?(method_name.to_sym) || Object.method_defined?(method_name.to_sym)
          raise Veltrunode::Error, "Handler method '#{method_name}' is not defined."
        end

        m = Object.instance_method(method_name.to_sym).bind(TOPLEVEL_BINDING.receiver)
        call_handler_method(m, event, context)
      end

      def call_handler_method(method_obj, event, context)
        params = method_obj.parameters
        if params.any? { |type, _| %i[key keyreq keyrest].include?(type) }
          has_keyrest = params.any? { |param| param[0] == :keyrest }
          key_names = params.filter_map { |type, name| name if %i[key keyreq].include?(type) }
          kwargs = {}
          kwargs[:event] = event if has_keyrest || key_names.include?(:event)
          kwargs[:context] = context if has_keyrest || key_names.include?(:context)
          pos = build_positional_args(params, event, context)
          kwargs.empty? ? method_obj.call(*pos) : method_obj.call(*pos, **kwargs)
        else
          method_obj.call(*build_positional_args(params, event, context))
        end
      end

      def build_positional_args(params, event, context)
        pos_count = params.count { |param| %i[req opt].include?(param[0]) }
        has_rest = params.any? { |param| param[0] == :rest }
        if has_rest || pos_count >= 2
          [event, context]
        elsif pos_count == 1
          [event]
        else
          []
        end
      end

      def reload_session_state!
        @env_loader.reload!
        @warnings = []
        env_vars, = prepare_environment(@function)
        env_vars.each { |k, v| ENV[k] = v }
        loaded_files = @load_code ? load_project_files(@function) : []
        {
          env_vars: env_vars,
          loaded_files: loaded_files,
          loaded_env_files: @env_loader.relative_loaded_files,
          warnings: @warnings.dup
        }
      end

      def switch_session_function!(name)
        new_fn = resolve_target_function(name)
        @function = new_fn
        env_vars, = prepare_environment(new_fn)
        env_vars.each { |k, v| ENV[k] = v }
        loaded_files = @load_code ? load_project_files(new_fn) : []
        arn = "arn:aws:lambda:#{@region}:123456789012:function:#{@application.name}-#{@stage}-#{new_fn.logical_name}"
        new_ctx = Veltrunode::Runner::LambdaContext.new(
          function_name: new_fn.logical_name,
          memory_limit_in_mb: new_fn.memory || 128,
          timeout: new_fn.timeout || 30,
          invoked_function_arn: arn
        )
        bind_mock_constant(:Context, new_ctx)
        { function: new_fn, env_vars: env_vars, context: new_ctx, loaded_files: loaded_files }
      end

      def launch_interactive_shell(session)
        prompt_label = build_prompt_label(session)
        if @shell_launcher
          @shell_launcher.call(session, @shell.to_sym, prompt_label)
          return @shell.to_sym
        end

        return launch_pry(session, prompt_label) if @shell == 'pry'

        launch_irb(session, prompt_label)
      end

      def launch_pry(session, prompt_label)
        require 'pry'
        Pry.start(session, prompt: Pry::Prompt.new(
          'veltrunode',
          'Veltrunode Console Prompt',
          [proc { "#{prompt_label}> " }, proc { "#{prompt_label}* " }]
        ))
        :pry
      rescue LoadError
        @warnings << 'Pry gem is not installed; falling back to IRB.'
        @output.puts '[WARN] Pry gem is not installed; falling back to IRB.' unless @quiet
        launch_irb(session, prompt_label)
      end

      def launch_irb(session, prompt_label)
        require 'irb'
        IRB.setup(nil, argv: [])
        IRB.conf[:PROMPT][:VELTRUNODE] = {
          PROMPT_I: "#{prompt_label}> ",
          PROMPT_N: "#{prompt_label}> ",
          PROMPT_S: "#{prompt_label}%l ",
          PROMPT_C: "#{prompt_label}* ",
          RETURN: "=> %s\n"
        }
        IRB.conf[:PROMPT_MODE] = :VELTRUNODE
        workspace = IRB::WorkSpace.new(session.session_binding)
        irb = IRB::Irb.new(workspace)
        IRB.conf[:MAIN_CONTEXT] = irb.context
        catch(:IRB_EXIT) { irb.eval_input }
        :irb
      end

      def build_prompt_label(session)
        fn_part = session.function ? ":#{session.function.logical_name}" : ''
        "veltrunode(#{@application.name}:#{@stage}#{fn_part})"
      end

      def print_banner(session, env_vars)
        target_label = if session.function
                         "#{session.function.logical_name} (#{session.function.handler})"
                       else
                         'application'
                       end
        @output.puts "Veltrunode Console (#{@application.name} / #{@stage}) — #{target_label}"
        @output.puts "  Shell: #{@shell.upcase} | ENV: #{env_vars.size} vars | " \
                     "Code: #{session.loaded_files.size} file(s) | Gem/Layer paths: #{session.gem_paths.size}"
        unless @env_loader.relative_loaded_files.empty?
          @output.puts "  Loaded .env: #{@env_loader.relative_loaded_files.join(', ')}"
        end
        @output.puts '  Objects: event (Event), context (Context) | Helpers: invoke, mock_event, reload!, env, help'
        @warnings.each { |w| @output.puts "  [WARN] #{w}" }
      end

      def with_environment(env)
        old_env = {}
        env.each do |k, v|
          old_env[k] = ENV.fetch(k, nil)
          ENV[k] = v
        end
        yield
      ensure
        old_env.each do |k, v|
          if v.nil?
            ENV.delete(k)
          else
            ENV[k] = v
          end
        end
      end

      def with_load_paths(paths)
        added = []
        paths.reverse_each do |dir|
          next if $LOAD_PATH.include?(dir)

          $LOAD_PATH.unshift(dir)
          added << dir
        end
        yield
      ensure
        added.each { |dir| $LOAD_PATH.delete(dir) }
      end

      def with_mock_constants(session)
        prev_event = capture_constant(:Event)
        prev_context = capture_constant(:Context)
        bind_mock_constant(:Event, session.event)
        bind_mock_constant(:Context, session.context)
        yield
      ensure
        restore_constant(:Event, prev_event)
        restore_constant(:Context, prev_context)
      end

      def capture_constant(const_name)
        if Object.const_defined?(const_name, false)
          [true, Object.const_get(const_name, false)]
        else
          [false, nil]
        end
      end

      def bind_mock_constant(const_name, value)
        Object.send(:remove_const, const_name) if Object.const_defined?(const_name, false)
        Object.const_set(const_name, value)
      end

      def restore_constant(const_name, previous)
        Object.send(:remove_const, const_name) if Object.const_defined?(const_name, false)
        Object.const_set(const_name, previous[1]) if previous[0]
      end
    end
  end
end
