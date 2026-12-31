# frozen_string_literal: true

require_relative "test_helper"

class RailtieTest < Minitest::Test
  def test_eligible_process_requires_real_web_process_and_rejects_workers
    env = { "JIT_BENCH_ENABLED" => "1", "JIT_BENCH_ROLE" => "web" }

    # Reject missing opt-in and wrong role
    refute JitBench::RailsIntegration.eligible_process?(env: {}, program_name: "puma", argv: [])
    refute JitBench::RailsIntegration.eligible_process?(env: { "JIT_BENCH_ENABLED" => "1", "JIT_BENCH_ROLE" => "worker" }, program_name: "puma", argv: [])

    # Accept real web processes
    assert JitBench::RailsIntegration.eligible_process?(env: env, program_name: "/usr/local/bin/puma", argv: ["-C", "config/puma.rb"])
    assert JitBench::RailsIntegration.eligible_process?(env: env, program_name: "rails", argv: ["server"])
    assert JitBench::RailsIntegration.eligible_process?(env: env, program_name: "rails", argv: ["s"])
    assert JitBench::RailsIntegration.eligible_process?(env: env, program_name: "ruby", argv: [], rails_server: true)

    # Reject Sidekiq, GoodJob, Solid Queue, Resque, pumactl, runner, rake, console even with ENABLED=1 & ROLE=web
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "sidekiq", argv: [])
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "ruby", argv: [], sidekiq_cli: true)
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "good_job", argv: ["start"])
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "solid_queue", argv: [])
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "jobs", argv: ["start"])
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "pumactl", argv: ["restart"])
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "rails", argv: ["runner", "puts 1"])
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "rake", argv: ["db:migrate"])
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "rails", argv: ["console"])
    refute JitBench::RailsIntegration.eligible_process?(env: env, program_name: "rails", argv: ["server"], rails_console: true)
  end

  def test_emit_normal_boot_beacon_runs_after_initialize_without_starting_collector
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_assignment(
        "run_id" => "old-run",
        "expected_jit" => "yjit",
        "release_id" => "rel-old",
        "expires_at" => (Time.now.utc + 600).iso8601
      )
      env = { "JIT_BENCH_ENABLED" => "1", "JIT_BENCH_ROLE" => "web", "JIT_BENCH_STATE_DIR" => dir, "JIT_BENCH_RELEASE" => "rel-new" }
      collector = JitBench::RailsIntegration.activate!(
        env: env,
        store: store,
        eligibility_opts: { program_name: "puma", argv: [] }
      )
      assert_nil collector
      # Normal-mode beacon is emitted in config.after_initialize (AFTER :enable_yjit / :enable_zjit)
      assert_nil store.read_boot_beacon

      beacon = JitBench::RailsIntegration.emit_normal_boot_beacon!(
        env: env,
        store: store,
        eligibility_opts: { program_name: "puma", argv: [] }
      )
      assert_equal "normal", beacon["mode"]
      assert_equal "rel-new", beacon["release_id"]
      assert_equal JitBench::Runtime.active_jit, beacon["active_jit"]
      assert_match(/release_mismatch:rel-old->rel-new/, beacon["rejected_reason"])
    ensure
      JitBench::RailsIntegration.reset!
    end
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
      assert JitBench::RailsIntegration.configure_rails!(fake_config, env: env, eligibility_opts: { program_name: "puma", argv: [] })
      assert_equal false, fake_config.yjit
      assert_equal false, fake_config.zjit
    ensure
      JitBench::RailsIntegration.reset!
    end
  end
end
