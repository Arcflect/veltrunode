# frozen_string_literal: true

# TCA: Internal Model レイヤー
#
# Transparent Compiler Architecture における "Internal Model" フェーズを担います。
# DSL や CLI の入力を、Validation・Dependency Resolution・Compilation が
# 処理しやすい型付きオブジェクトへ変換する責務を持ちます。
#
# 設計上の制約:
# - Pure Ruby PORO として設計します。AWS SDK には一切依存しません。
# - 不変（freeze）を原則とし、フェーズ間でのミューテートを禁じます。
# - CloudFormation のハッシュ構造に直接依存してはなりません。
#
# 詳細: docs/20-transparent-compiler-architecture.md

require_relative 'model/application'
require_relative 'model/function'
require_relative 'model/layer'
require_relative 'model/schedule'
require_relative 'model/efs_mount'
require_relative 'model/capability'
require_relative 'model/capability_expander'
require_relative 'model/stage_policy'
require_relative 'model/policy_pack'
require_relative 'model/managed_access_point'
require_relative 'model/managed_file_system'
require_relative 'model/security_group_helper'
require_relative 'model/vpc_helper'
require_relative 'model/dashboard'
require_relative 'model/event_source'
require_relative 'model/http_api'
require_relative 'model/rest_api'
require_relative 'model/function_url'
require_relative 'model/deployment_preference'
require_relative 'model/function_alias'
require_relative 'model/blue_green'
require_relative 'model/deploy_hooks'
require_relative 'model/cross_stack_ref'
require_relative 'model/dynamic_reference'
require_relative 'model/stack'
require_relative 'model/rollback_notification'

module Veltrunode
  module Model
  end

  Application = Model::Application
  Function = Model::Function
  Layer = Model::Layer
  Schedule = Model::Schedule
  EfsMount = Model::EfsMount
  Capability = Model::Capability
  CapabilityExpander = Model::CapabilityExpander
  StagePolicy = Model::StagePolicy
  PolicyPack = Model::PolicyPack
  ManagedAccessPoint = Model::ManagedAccessPoint
  ManagedFileSystem = Model::ManagedFileSystem
  SecurityGroupHelper = Model::SecurityGroupHelper
  Dashboard = Model::Dashboard
  EventSource = Model::EventSource
  HttpApi = Model::HttpApi
  HttpRoute = Model::HttpRoute
  HttpCors = Model::HttpCors
  RestApi = Model::RestApi
  RestMethod = Model::RestMethod
  FunctionUrl = Model::FunctionUrl
  DeploymentPreference = Model::DeploymentPreference
  FunctionAlias = Model::FunctionAlias
  BlueGreen = Model::BlueGreen
  DeployHook = Model::DeployHook
  DeployHooks = Model::DeployHooks
  CrossStackRef = Model::CrossStackRef
  StackExport = Model::StackExport
  Stack = Model::Stack
  RollbackNotification = Model::RollbackNotification
end
