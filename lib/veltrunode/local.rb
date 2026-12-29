# frozen_string_literal: true

require_relative 'local/posix_permission_checker'
require_relative 'local/efs_nfs_server'
require_relative 'local/mock_event_generator'
require_relative 'local/console_session'
require_relative 'local/console_runner'

module Veltrunode
  # ローカル開発・エミュレーション（Docker NFS サーバーによるローカル EFS 等）ファサード。
  module Local
  end
end
