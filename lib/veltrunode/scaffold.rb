# frozen_string_literal: true

require_relative 'scaffold/base_template'
require_relative 'scaffold/api_template'
require_relative 'scaffold/worker_template'
require_relative 'scaffold/efs_heavy_template'
require_relative 'scaffold/prompter'
require_relative 'scaffold/generator'

module Veltrunode
  # ユースケース別プロジェクト雛形（api / worker / efs-heavy）生成ファサード。
  module Scaffold
    class << self
      def run(target_dir = '.', **)
        Generator.run(target_dir, **)
      end

      def supported_templates
        Generator.supported_templates
      end

      def template_catalog
        Generator.template_catalog
      end
    end
  end
end
