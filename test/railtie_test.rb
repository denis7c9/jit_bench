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
      # Normal-mode beacon is emitted in initializer after :enable_yjit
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

  def test_railtie_normal_boot_beacon_runs_after_enable_yjit_in_real_rails
    skip "Rails not available in this environment" unless system(RbConfig.ruby, "-e", "require 'rails/all'", out: File::NULL, err: File::NULL)

    with_tmpdir do |dir|
      script = <<~'RUBY'
        require "json"
        require "rails"
        require "jit_bench"
        state_dir = ARGV[0]
        ENV["JIT_BENCH_ENABLED"] = "1"
        ENV["JIT_BENCH_ROLE"] = "web"
        ENV["JIT_BENCH_STATE_DIR"] = state_dir
        ENV["JIT_BENCH_RELEASE"] = "rel-rails-test"
        $0 = "puma"
        ARGV.replace([])
        class MiniApp < Rails::Application
          config.eager_load = false
          config.secret_key_base = "x" * 64
          config.logger = Logger.new(IO::NULL)
          config.yjit = true
        end
        MiniApp.initialize!
        beacon = JitBench::Store.new(state_dir).read_boot_beacon
        puts JSON.generate({
          beacon_jit: beacon&.dig("active_jit"),
          beacon_mode: beacon&.dig("mode"),
          actual_jit: JitBench::Runtime.active_jit
        })
      RUBY

      stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{File.expand_path("../lib", __dir__)}", "-e", script, dir)
      assert status.success?, "child rails boot failed: #{stderr}"
      data = JSON.parse(stdout.lines.last)
      assert_equal "normal", data["beacon_mode"]
      assert_equal data["actual_jit"], data["beacon_jit"], "boot.json active_jit must match post-enable_yjit VM state"
      assert_equal "yjit", data["beacon_jit"] if JitBench::Runtime.yjit_defined?
    end
  end

  def test_railtie_preserves_active_storage_before_eager_load
    skip "Rails full stack not available in this environment" unless system(RbConfig.ruby, "-e", "require 'rails/all'", out: File::NULL, err: File::NULL)

    script = <<~'RUBY'
      require "rails"
      require "active_storage/engine"
      require "jit_bench"
      class OrderApp < Rails::Application
        config.eager_load = false
        config.secret_key_base = "x" * 64
        config.logger = Logger.new(IO::NULL)
      end
      names = OrderApp.instance.initializers.tsort.map(&:name)
      as_idx = names.index("active_storage.attached")
      eager_idx = names.index(:eager_load!)
      yjit_idx = names.index(:enable_yjit)
      beacon_idx = names.index("jit_bench.normal_boot_beacon")
      raise "missing active_storage.attached" unless as_idx
      raise "missing eager_load!" unless eager_idx
      raise "missing enable_yjit" unless yjit_idx
      raise "missing jit_bench.normal_boot_beacon" unless beacon_idx
      raise "active_storage.attached (#{as_idx}) ran after eager_load! (#{eager_idx})" unless as_idx < eager_idx
      raise "beacon (#{beacon_idx}) ran before enable_yjit (#{yjit_idx})" unless beacon_idx > yjit_idx
      puts "ORDER_OK as=#{as_idx} eager=#{eager_idx} yjit=#{yjit_idx} beacon=#{beacon_idx}"
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{File.expand_path("../lib", __dir__)}", "-e", script)
    assert status.success?, "initializer order check failed: #{stderr}\n#{stdout}"
    assert_match(/ORDER_OK/, stdout)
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

      # Unknown current release must be rejected when assignment expects a known release
      assert_nil JitBench::RailsIntegration.load_valid_assignment(store: store, current_release_id: "unknown", now: now)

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
