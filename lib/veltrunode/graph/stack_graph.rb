# frozen_string_literal: true

require_relative '../diagnostics/diagnostic'

module Veltrunode
  module Graph
    # マルチスタック構成におけるスタック間依存グラフとトポロジカルソート解決器
    class StackGraph
      attr_reader :application, :stacks, :dependencies, :dependents

      def self.build(application, validate: true)
        new(application, validate: validate)
      end

      def initialize(application, validate: true)
        @application = application
        @ordered_names = []
        @stacks = {}
        @duplicate_names = []
        @dependencies = Hash.new { |h, k| h[k] = [] }
        @dependents = Hash.new { |h, k| h[k] = [] }

        build_graph
        validate! if validate
      end

      def validate!
        diags = diagnostics
        return if diags.empty?

        raise ValidationError.new(
          "Stack dependency graph validation failed: #{diags.first.summary}",
          diagnostics: diags
        )
      end

      def diagnostics
        diags = []
        diags.concat(validate_duplicates)
        diags.concat(validate_references)
        diags.concat(validate_cycles)
        diags
      end

      def dependencies_for(stack_name)
        @dependencies[stack_name.to_s].map { |dep| @stacks[dep] }.compact
      end

      def dependents_for(stack_name)
        @dependents[stack_name.to_s].map { |dep| @stacks[dep] }.compact
      end

      # 依存先（基盤）スタックから依存元（アプリ）スタックへのトポロジカルソート順
      def deploy_order
        in_degree = {}
        @ordered_names.each do |name|
          valid_deps = @dependencies[name].select { |dep| @stacks.key?(dep) }
          in_degree[name] = valid_deps.size
        end

        queue = @ordered_names.select { |name| in_degree[name].zero? }
        order = []

        until queue.empty?
          curr = queue.shift
          order << @stacks[curr]

          @dependents[curr].each do |dependent_name|
            next unless in_degree.key?(dependent_name)

            in_degree[dependent_name] -= 1
            queue << dependent_name if in_degree[dependent_name].zero?
          end
        end

        if order.size < @ordered_names.size
          unresolved = @ordered_names - order.map(&:name)
          diag = Diagnostics::Diagnostic.new(
            code: 'VLT-GRAPH-STACK-CYCLE',
            severity: :error,
            summary: "Circular stack dependency detected involving stacks: #{unresolved.join(', ')}",
            suggested_action: 'Break the circular depends_on or import_value references between stacks.',
            evidence: { 'unresolved_stacks' => unresolved }
          )
          raise ValidationError.new(diag.summary, diagnostics: [diag])
        end

        order
      end
      alias topological_sort deploy_order

      # 破棄時は依存元スタックから先に削除し、最後に基盤スタックを削除する逆順
      def destroy_order
        deploy_order.reverse
      end

      # 指定スタックとその推移的依存先のみをトポロジカル順で取得
      def deploy_order_for(target_stack_name, include_dependencies: true)
        target = target_stack_name.to_s
        unless @stacks.key?(target)
          raise ValidationError, "Stack '#{target}' is not defined in application '#{@application.name}'."
        end

        return [@stacks[target]] unless include_dependencies

        required = collect_transitive_dependencies(target)
        deploy_order.select { |st| required.include?(st.name) }
      end

      # 指定スタックとその推移的依存元（利用者）を逆順で取得
      def destroy_order_for(target_stack_name, include_dependents: false)
        target = target_stack_name.to_s
        unless @stacks.key?(target)
          raise ValidationError, "Stack '#{target}' is not defined in application '#{@application.name}'."
        end

        return [@stacks[target]] unless include_dependents

        affected = collect_transitive_dependents(target)
        destroy_order.select { |st| affected.include?(st.name) }
      end

      private

      def build_graph
        raw_stacks = @application.respond_to?(:stacks) ? Array(@application.stacks) : []
        raw_stacks.each do |stack|
          name = stack.name.to_s
          if @stacks.key?(name)
            @duplicate_names << name
            next
          end

          @ordered_names << name
          @stacks[name] = stack
        end

        @ordered_names.each do |name|
          stack = @stacks[name]
          stack.all_dependencies.each do |dep_name|
            dep = dep_name.to_s
            @dependencies[name] << dep unless @dependencies[name].include?(dep)
            @dependents[dep] << name unless @dependents[dep].include?(name)
          end
        end
      end

      def validate_duplicates
        @duplicate_names.uniq.map do |dup_name|
          Diagnostics::Diagnostic.new(
            code: 'VLT-DSL-STACK-DUPLICATE',
            severity: :error,
            summary: "Duplicate stack definition '#{dup_name}' in application '#{@application.name}'.",
            suggested_action: "Ensure each stack block has a unique name instead of duplicating '#{dup_name}'.",
            evidence: { 'stack' => dup_name }
          )
        end
      end

      def validate_references
        diags = []
        @ordered_names.each do |name|
          @dependencies[name].each do |dep_name|
            next if @stacks.key?(dep_name)

            diags << Diagnostics::Diagnostic.new(
              code: 'VLT-REF-STACK-001',
              severity: :error,
              summary: "Stack '#{name}' depends on or imports from non-existent stack '#{dep_name}'.",
              suggested_action: "Define `stack :#{dep_name}` or fix the depends_on / import_value reference.",
              evidence: { 'stack' => name, 'referenced_stack' => dep_name }
            )
          end
        end
        diags
      end

      def validate_cycles
        diags = []
        visited = {}
        rec_stack = {}

        @ordered_names.each do |name|
          next if visited[name]

          cycle = find_cycle_dfs(name, visited, rec_stack, [])
          next unless cycle

          diags << Diagnostics::Diagnostic.new(
            code: 'VLT-GRAPH-STACK-CYCLE',
            severity: :error,
            summary: "Circular stack dependency detected: #{cycle.join(' -> ')}.",
            suggested_action: 'Remove circular depends_on or cross-stack import_value references.',
            evidence: { 'cycle' => cycle }
          )
          break
        end

        diags
      end

      def find_cycle_dfs(name, visited, rec_stack, path)
        visited[name] = true
        rec_stack[name] = true
        path.push(name)

        @dependencies[name].each do |dep|
          next unless @stacks.key?(dep)

          if !visited[dep]
            cycle = find_cycle_dfs(dep, visited, rec_stack, path)
            return cycle if cycle
          elsif rec_stack[dep]
            start_idx = path.index(dep)
            return path[start_idx..] + [dep]
          end
        end

        rec_stack[name] = false
        path.pop
        nil
      end

      def collect_transitive_dependencies(name, visited = {})
        return visited.keys if visited[name]

        visited[name] = true
        @dependencies[name].each { |dep| collect_transitive_dependencies(dep, visited) if @stacks.key?(dep) }
        visited.keys
      end

      def collect_transitive_dependents(name, visited = {})
        return visited.keys if visited[name]

        visited[name] = true
        @dependents[name].each { |dep| collect_transitive_dependents(dep, visited) if @stacks.key?(dep) }
        visited.keys
      end
    end
  end
end
