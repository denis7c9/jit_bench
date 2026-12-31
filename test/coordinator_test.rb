# frozen_string_literal: true

require_relative "test_helper"

class CoordinatorTest < Minitest::Test
  class FakeClock
    attr_accessor :now
    def initialize(start = 0.0)
      @now = start
    end
    def call = @now
    def advance(sec) = @now += sec
  end

  class FakeDoctor
    def initialize(ok: true) = @ok = ok
    def run
      {
        "ok" => @ok,
        "checks" => [
          { "name" => "jit_probe_yjit", "ok" => @ok, "error" => (@ok ? nil : "missing") }
        ]
      }
    end
  end

  class FakeRestarter < JitBench::Restarter::Base
    attr_reader :calls
    def initialize(on_restart: nil)
      @calls = []
      @on_restart = on_restart
    end
    def name = "fake"
    def preflight! = { "ok" => true, "details" => "fake" }
    def restart!(assignment:, output: $stdout)
      @calls << assignment.dup
      @on_restart&.call(assignment, @calls.size)
      true
    end
  end

  def test_full_automated_cycle_and_restore
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "10s",
        duration_sec: "30s",
        order: "yjit,zjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        poll_interval_sec: 5.0,
        boot_timeout_sec: "30s",
        thresholds: { min_events: 100 }
      )
      # Stub Puma adapter name inside fake restarter
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _count|
        next if assignment["phase"] == "restore"

        jit = assignment["expected_jit"]
        boot_id = "boot-#{jit}-1"
        p_ms = jit == "yjit" ? 64.0 : 58.0
        store.write_snapshot(make_snapshot(
          run_id: assignment["run_id"], boot_id: boot_id, seq: 1, jit: jit,
          reason: "boot", requests: 0, errors: 0, duration_sec: 0.0, p_ms: p_ms
        ))
        # Seed steady-state snapshots across warmup & measure
        (2..6).each do |seq|
          store.write_snapshot(make_snapshot(
            run_id: assignment["run_id"], boot_id: boot_id, seq: seq, jit: jit,
            requests: 100, errors: 0, duration_sec: 10.0, p_ms: p_ms, rss_mib: 500.0
          ))
        end
      })

      io = StringIO.new
      coordinator = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        doctor: FakeDoctor.new(ok: true),
        clock: clock,
        sleeper: ->(sec) { clock.advance(sec) },
        output: io
      )

      report = coordinator.run!
      assert_equal 3, restarter.calls.size
      assert_equal "boot_A", restarter.calls[0]["phase"]
      assert_equal "boot_B", restarter.calls[1]["phase"]
      assert_equal "restore", restarter.calls[2]["phase"]
      assert_equal "lower_p95_observed", report.dig("evaluation", "status")
      assert_equal "zjit", report.dig("evaluation", "winner")
      assert_equal "ok", report.dig("restore", "status")
      assert_nil store.read_assignment
      assert_equal "done", store.read_state["phase"]
      assert store.read_report(report["run_id"])
    end
  end

  def test_manual_abort_triggers_restore_and_keeps_partial_data
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "10s",
        duration_sec: "30s",
        order: "yjit,zjit",
        restart_adapter: "manual",
        release_id: "rel-1",
        poll_interval_sec: 5.0
      )
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        return unless assignment["phase"] == "boot_A"

        store.write_abort("run_id" => assignment["run_id"], "reason" => "operator stop")
      })

      coordinator = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        doctor: FakeDoctor.new(ok: true),
        clock: clock,
        sleeper: ->(sec) { clock.advance(sec) },
        output: StringIO.new
      )

      report = coordinator.run!
      assert_equal "aborted", report.dig("evaluation", "status")
      assert_equal "manual_pending", report.dig("restore", "status")
      assert_nil store.read_assignment
    end
  end

  def test_dry_run_does_not_touch_state_dir
    with_tmpdir do |dir|
      state_dir = File.join(dir, "dry_state")
      cfg = JitBench::Config.new(state_dir: state_dir, mode: "quick", dry_run: true)
      io = StringIO.new
      res = JitBench::Coordinator.new(config: cfg, output: io).run!

      assert res["dry_run"]
      refute Dir.exist?(state_dir)
      assert_match(/planned restarts: 3/, io.string)
    end
  end

  def test_failed_preflight_stops_before_writing_assignment
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(state_dir: dir, order: "yjit,zjit")
      restarter = FakeRestarter.new
      coordinator = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        doctor: FakeDoctor.new(ok: false),
        output: StringIO.new
      )

      assert_raises(JitBench::PreflightError) { coordinator.run! }
      assert_empty restarter.calls
      assert_nil store.read_assignment
    end
  end
end
