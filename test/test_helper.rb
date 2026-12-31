# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "stringio"
require "jit_bench"

module TestHelpers
  def with_tmpdir
    Dir.mktmpdir("jit_bench_test") { |dir| yield dir }
  end

  def make_snapshot(run_id:, boot_id:, seq:, jit:, requests: 1000, errors: 1, duration_sec: 100.0,
                    p_ms: 20.0, rss_mib: 500.0, cpu_ms: 1000.0, actions: nil, release_id: "rel-1",
                    reason: "interval", command_id: nil, stopped: false, fingerprint: nil,
                    sample_rate: 1.0, sampled: nil, started_at: "2026-12-31T10:00:00.000Z",
                    ended_at: "2026-12-31T10:01:40.000Z", heartbeat_at: nil)
    hist = JitBench::Histogram.new
    hist_count = sampled.nil? ? requests : sampled
    hist_count.times do |i|
      val = p_ms.respond_to?(:call) ? p_ms.call(i) : p_ms
      hist.record(val)
    end
    {
      "schema_version" => JitBench::Store::SCHEMA_VERSION,
      "run_id" => run_id,
      "boot_id" => boot_id,
      "seq" => seq,
      "phase" => "measure",
      "expected_jit" => jit,
      "active_jit" => jit,
      "reason" => reason,
      "command_id" => command_id,
      "stopped" => stopped,
      "started_at" => started_at,
      "ended_at" => ended_at,
      "heartbeat_at" => heartbeat_at || ended_at,
      "duration_sec" => duration_sec,
      "sample_rate" => sample_rate,
      "requests" => requests,
      "errors" => errors,
      "http_5xx" => errors,
      "exceptions" => 0,
      "sampled" => hist_count,
      "histogram" => hist.to_h,
      "actions" => actions || { "GamesController#index" => requests },
      "rss_mib" => rss_mib,
      "cpu_ms" => cpu_ms,
      "release_id" => release_id,
      "ruby_version" => RUBY_VERSION,
      "fingerprint" => fingerprint || {
        "ruby_version" => RUBY_VERSION,
        "ruby_platform" => RUBY_PLATFORM,
        "release_id" => release_id,
        "puma_threads_min" => "5",
        "puma_threads_max" => "5",
        "web_concurrency" => "0",
        "cpu_count" => 4
      }
    }
  end
end

class Minitest::Test
  include TestHelpers
end
