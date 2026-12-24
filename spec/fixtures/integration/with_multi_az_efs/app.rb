# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'securerandom'
require 'time'

RETRYABLE_EFS_ERRORS = [
  Errno::ESTALE,
  Errno::ETIMEDOUT,
  Errno::EIO,
  Errno::EHOSTUNREACH,
  Errno::ENETUNREACH,
  Errno::ECONNRESET,
  Errno::ECONNREFUSED,
  Errno::ENOTCONN,
  Errno::EAGAIN
].freeze

def with_efs_retry(max_attempts: 4, base_delay: 0.2, max_delay: 2.0)
  attempt = 0
  begin
    attempt += 1
    result = yield(attempt)
    { value: result, attempts: attempt }
  rescue *RETRYABLE_EFS_ERRORS => e
    raise e if attempt >= max_attempts

    exp_delay = [base_delay * (2**(attempt - 1)), max_delay].min
    sleep(rand * exp_delay)
    retry
  end
end

def handler(event:, context:)
  probe_id = event.fetch('probe_id', SecureRandom.hex(6))
  content = event.fetch('content', "Multi-AZ failover probe #{probe_id} at #{Time.now.utc.iso8601}")
  target_path = "/mnt/shared/multi_az_probe_#{probe_id}.txt"
  tmp_path = "/mnt/shared/.multi_az_probe_#{probe_id}.#{Process.pid}.tmp"

  io_result = with_efs_retry(max_attempts: event.fetch('max_attempts', 4).to_i) do |_attempt|
    # べき等性を保つため一時ファイルへ書き込み後に原子的にリネーム
    File.write(tmp_path, content)
    File.rename(tmp_path, target_path)
    read_back = File.read(target_path)
    FileUtils.rm_f(target_path)
    read_back
  end

  {
    statusCode: 200,
    body: JSON.generate(
      {
        probe_id: probe_id,
        written: content,
        read: io_result[:value],
        matched: io_result[:value] == content,
        attempts: io_result[:attempts],
        request_id: context.respond_to?(:aws_request_id) ? context.aws_request_id : nil
      }
    )
  }
end
