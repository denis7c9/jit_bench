# frozen_string_literal: true

require_relative "test_helper"

class RailtieTest < Minitest::Test
  def test_eligible_process_requires_opt_in_and_rejects_rake_and_console
    refute JitBench::RailsIntegration.eligible_process?(env: {}, program_name: "puma", argv: [])
    assert JitBench::RailsIntegration.eligible_process?(env: { "JIT_BENCH_ENABLED" => "1" }, program_name: "puma", argv: [])
    refute JitBench::RailsIntegration.eligible_process?(env: { "JIT_BENCH_ENABLED" => "1", "JIT_BENCH_ROLE" => "worker" }, program_name: "sidekiq", argv: [])
    refute JitBench::RailsIntegration.eligible_process?(env: { "JIT_BENCH_ENABLED" => "1" }, program_name: "rake", argv: ["db:migrate"])
    refute JitBench::RailsIntegration.eligible_process?(env: { "JIT_BENCH_ENABLED" => "1" }, program_name: "rails", argv: ["console"])
  end

  def test_load_valid_assignment_rejects_expired_corrupt_and_wrong_release
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      now = Time.utc(2026, 12, 31, 12, 0, 0)

      # Expired
      store.write_assignment(
        "run_id" => "r1",
        "expected_jit" => "yjit",
        "release_id" => "rel-1",
        "expires_at" => (now - 10).iso8601
      )
      assert_nil JitBench::RailsIntegration.load_valid_assignment(store: store, current_release_id: "rel-1", now: now)

      # Release mismatch
      store.write_assignment(
        "run_id" => "r1",
        "expected_jit" => "yjit",
        "release_id" => "rel-2",
        "expires_at" => (now + 600).iso8601
      )
      assert_nil JitBench::RailsIntegration.load_valid_assignment(store: store, current_release_id: "rel-1", now: now)

      # Valid
      store.write_assignment(
        "run_id" => "r1",
        "expected_jit" => "yjit",
        "release_id" => "rel-1",
        "expires_at" => (now + 600).iso8601
      )
      assert_equal "yjit", JitBench::RailsIntegration.load_valid_assignment(store: store, current_release_id: "rel-1", now: now)["expected_jit"]

      # Corrupt
      File.write(store.assignment_path, "not json")
      assert_nil JitBench::RailsIntegration.load_valid_assignment(store: store, current_release_id: "rel-1", now: now)
    end
  end

  def test_configure_rails_disables_auto_jit_only_with_valid_assignment
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_assignment(
        "run_id" => "r1",
        "expected_jit" => "yjit",
        "release_id" => "rel-1",
        "expires_at" => (Time.now.utc + 600).iso8601
      )

      fake_config = Struct.new(:yjit, :zjit).new(true, true)
      env = { "JIT_BENCH_ENABLED" => "1", "JIT_BENCH_STATE_DIR" => dir, "JIT_BENCH_RELEASE" => "rel-1" }
      assert JitBench::RailsIntegration.configure_rails!(fake_config, env: env)
      assert_equal false, fake_config.yjit
      assert_equal false, fake_config.zjit
    ensure
      JitBench::RailsIntegration.reset!
    end
  end
end
