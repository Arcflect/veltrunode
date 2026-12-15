# frozen_string_literal: true

require_relative 'inspectors/connection_inspector'
require_relative 'inspectors/efs_inspector'
require_relative 'inspectors/efs_quota_inspector'
require_relative 'inspectors/layer_inspector'
require_relative 'inspectors/layer_tree_inspector'
require_relative 'inspectors/vpc_inspector'

module Veltrunode
  module AWS
    module Inspectors
    end
  end
end
