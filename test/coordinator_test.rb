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

  class FakeUtcClock
    attr_accessor :now
    def initialize(start = Time.utc(2026, 12, 31, 12, 0, 0))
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

  class FakeHealthCheck
    attr_accessor :ok
    attr_reader :checks
    def initialize(ok: true)
      @ok = ok
      @checks = 0
    end
    def check
      @checks += 1
      @ok ? { "ok" => true, "status" => 200 } : { "ok" => false, "status" => 503, "error" => "unhealthy" }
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

  # Helper simulator that answers command.json flushes with strictly increasing seq.
  class SimVM
    include TestHelpers
    attr_reader :seq, :boot_id, :jit

    def initialize(store:, run_id:, boot_id:, jit:, utc_clock:, release_id: "rel-1")
      @store = store
      @run_id = run_id
      @boot_id = boot_id
      @jit = jit
      @utc_clock = utc_clock
      @release_id = release_id
      @seq = 0
      @acked_cmds = {}
    end

    def emit_boot!(p_ms: 20.0)
      @seq += 1
      @store.write_boot_beacon(
        "boot_id" => @boot_id,
        "mode" => "experiment",
        "run_id" => @run_id,
        "active_jit" => @jit,
        "release_id" => @release_id,
        "ruby_version" => RUBY_VERSION,
        "booted_at" => @utc_clock.call.iso8601(3)
      )
      snap = make_snapshot(
        run_id: @run_id, boot_id: @boot_id, seq: @seq, jit: @jit,
        reason: "boot", requests: 0, errors: 0, duration_sec: 0.0,
        p_ms: p_ms, release_id: @release_id,
        started_at: @utc_clock.call.iso8601(3),
        ended_at: @utc_clock.call.iso8601(3)
      )
      @store.write_snapshot(snap)
      snap
    end

    def emit_interval!(requests: 100, errors: 0, duration_sec: 10.0, p_ms: 20.0, rss_mib: 500.0,
                       reason: "interval", command_id: nil, stopped: false, sampled: nil, heartbeat_at: nil)
      @seq += 1
      ts = @utc_clock.call.iso8601(3)
      snap = make_snapshot(
        run_id: @run_id, boot_id: @boot_id, seq: @seq, jit: @jit,
        requests: requests, errors: errors, duration_sec: duration_sec,
        p_ms: p_ms, rss_mib: rss_mib, release_id: @release_id,
        reason: reason, command_id: command_id, stopped: stopped, sampled: sampled,
        started_at: ts, ended_at: ts, heartbeat_at: heartbeat_at || ts
      )
      @store.write_snapshot(snap)
      snap
    end

    def ack_pending_command!(requests: 10, duration_sec: 5.0, p_ms: 20.0, rss_mib: 500.0)
      cmd = @store.read_command
      return false unless cmd && cmd["run_id"] == @run_id && cmd["boot_id"] == @boot_id
      return false if @acked_cmds[cmd["command_id"]]

      @acked_cmds[cmd["command_id"]] = true
      emit_interval!(
        requests: requests, duration_sec: duration_sec, p_ms: p_ms, rss_mib: rss_mib,
        reason: "command:#{cmd["reason"]}", command_id: cmd["command_id"]
      )
      true
    end
  end

  def test_window_separation_distinct_latencies_no_duplicates_and_verified_restore
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "20s",
        duration_sec: "30s",
        order: "yjit,zjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        boot_timeout_sec: "30s",
        command_timeout_sec: "15s",
        thresholds: { min_events: 100 }
      )

      active_vm = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _count|
        if assignment["phase"] == "restore"
          store.write_boot_beacon(
            "boot_id" => "boot-restored-1",
            "mode" => "normal",
            "active_jit" => "yjit",
            "release_id" => "rel-1",
            "booted_at" => utc.call.iso8601(3)
          )
        else
          jit = assignment["expected_jit"]
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "boot-#{jit}", jit: jit, utc_clock: utc)
          active_vm.emit_boot!
        end
      })

      ticks = {}
      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        next unless active_vm

        state = store.read_state
        phase = state&.dig("phase").to_s
        if phase.start_with?("warmup_")
          ticks[phase] = ticks[phase].to_i + 1
          # Warmup latency = 120ms (distinct from steady state!)
          active_vm.emit_interval!(requests: 50, duration_sec: 5.0, p_ms: 120.0) if !active_vm.ack_pending_command!(requests: 50, duration_sec: 5.0, p_ms: 120.0)
        elsif phase.start_with?("measure_")
          # Steady state latencies: YJIT=64ms, ZJIT=56ms
          steady_p = active_vm.jit == "yjit" ? 64.0 : 56.0
          active_vm.emit_interval!(requests: 40, duration_sec: 5.0, p_ms: steady_p) unless active_vm.ack_pending_command!(requests: 20, duration_sec: 5.0, p_ms: steady_p)
        end
      end

      health = FakeHealthCheck.new(ok: true)
      report = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        health_check: health,
        doctor: FakeDoctor.new(ok: true),
        clock: clock,
        utc_clock: utc,
        sleeper: sleeper,
        output: StringIO.new,
        install_signals: false
      ).run!

      assert_equal 3, restarter.calls.size
      assert_equal %w[boot_A boot_B restore], restarter.calls.map { |c| c["phase"] }
      assert_equal "lower_p95_observed", report.dig("evaluation", "status")
      assert_equal "zjit", report.dig("evaluation", "winner")
      assert_equal "ok", report.dig("restore", "status")
      assert_equal "boot-restored-1", report.dig("restore", "boot_id")

      # Warmup + measured MUST equal full with ZERO duplicate events!
      %w[phase_a phase_b].each do |key|
        p = report[key]
        assert_equal p["full"]["requests"], p["warmup"]["requests"] + p["measured"]["requests"]
        assert_in_delta p["full"]["duration_sec"], p["warmup"]["duration_sec"] + p["measured"]["duration_sec"], 0.01
        assert_operator p["warmup"]["p95_ms"], :>, 100.0, "warmup should only contain 120ms samples"
        assert_operator p["measured"]["p95_ms"], :<, 80.0, "measured must not include warmup 120ms samples"
      end
      assert_nil store.read_assignment
      assert_equal "done", store.read_state["phase"]
    end
  end

  def test_zero_warmup_and_delayed_partial_final_boundary_ack
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "20s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        command_timeout_sec: "10s",
        thresholds: { min_events: 50 }
      )

      active_vm = nil
      delayed_polls = 0
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-#{assignment["phase"]}", jit: "yjit", utc_clock: utc)
          active_vm.emit_boot!
          # Boot-time junk event (must be discarded by start flush when warmup=0)
          active_vm.emit_interval!(requests: 999, duration_sec: 1.0, p_ms: 500.0)
        end
      })

      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        next unless active_vm

        cmd = store.read_command
        if cmd && cmd["reason"].to_s.start_with?("end:") && delayed_polls < 2
          delayed_polls += 1
          # Delayed ack — emit nothing yet
        elsif cmd
          # Partial final minute: 3.0s window with 10 requests
          req = cmd["reason"].to_s.start_with?("start:") ? 0 : 10
          active_vm.ack_pending_command!(requests: req, duration_sec: 3.0, p_ms: 25.0)
        else
          active_vm.emit_interval!(requests: 30, duration_sec: 5.0, p_ms: 25.0)
        end
      end

      report = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        doctor: FakeDoctor.new(ok: true),
        clock: clock,
        utc_clock: utc,
        sleeper: sleeper,
        output: StringIO.new,
        install_signals: false
      ).run!

      assert_equal "no_clear_difference", report.dig("evaluation", "status")
      assert_equal 0, report.dig("phase_a", "warmup", "requests")
      # Boot-time 999 requests (500ms) must NOT leak into measured!
      assert_operator report.dig("phase_a", "measured", "p95_ms"), :<, 40.0
      assert_operator report.dig("phase_a", "measured", "requests"), :<, 500
    end
  end

  def test_lost_boundary_ack_times_out_and_invalidates_run
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 2.0,
        command_timeout_sec: "3s"
      )

      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc)
          vm.emit_boot!
        end
      })

      report = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        doctor: FakeDoctor.new(ok: true),
        clock: clock,
        utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new,
        install_signals: false
      ).run!

      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_match(/BoundaryTimeoutError|Timed out waiting for flush ack/, report.dig("evaluation", "reasons").join("; "))
      assert_equal "ok", report.dig("restore", "status")
    end
  end

  def test_restore_fails_when_adapter_succeeds_without_new_vm_even_if_http_200
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        boot_timeout_sec: "5s",
        max_restart_attempts: 2
      )

      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        # Simulate buggy adapter: returns true on restore WITHOUT writing a new boot beacon!
        next if assignment["phase"] == "restore"

        vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-exp", jit: "yjit", utc_clock: utc)
        vm.emit_boot!
      })

      # HTTP 200 from the OLD VM must NOT trick restore verification!
      health = FakeHealthCheck.new(ok: true)
      report = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        health_check: health,
        doctor: FakeDoctor.new(ok: true),
        clock: clock,
        utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new,
        install_signals: false
      ).run!

      assert_equal "failed", report.dig("restore", "status")
    end
  end

  def test_release_change_via_boot_beacon_hands_off_without_restarting_new_release
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "10s",
        duration_sec: "20s",
        order: "yjit,zjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-old",
        original_jit: "yjit",
        poll_interval_sec: 2.0,
        boot_timeout_sec: "10s",
        max_restart_attempts: 3
      )

      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        # New release boots, rejects assignment (no snapshots emitted!), writes boot.json
        store.write_boot_beacon(
          "boot_id" => "boot-new-rel",
          "mode" => "normal",
          "active_jit" => "yjit",
          "release_id" => "rel-new",
          "rejected_reason" => "release_mismatch:rel-old->rel-new"
        )
      })

      report = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        doctor: FakeDoctor.new(ok: true),
        clock: clock,
        utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new,
        install_signals: false
      ).run!

      # Must NOT retry boot_A or call restore on the new release!
      assert_equal ["boot_A"], restarter.calls.map { |c| c["phase"] }
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_equal "handed_off_to_deploy", report.dig("restore", "status")
      assert_nil store.read_assignment
      assert_nil store.read_command
    end
  end

  def test_crash_recovery_runs_under_lock_and_respects_attempt_limit
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "crashed-1",
        "phase" => "boot_A",
        "release_id" => "rel-1",
        "original_jit" => "yjit",
        "current_boot_id" => "boot-crashed",
        "restore_attempts" => 2
      )
      store.write_assignment("run_id" => "crashed-1", "expected_jit" => "yjit", "release_id" => "rel-1")

      cfg = JitBench::Config.new(
        state_dir: dir,
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        max_restart_attempts: 2,
        boot_timeout_sec: "5s"
      )
      restarter = FakeRestarter.new
      coord = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec) }, output: StringIO.new, install_signals: false
      )

      info = coord.recover!
      assert_equal "failed", info["status"]
      assert_empty restarter.calls, "must not loop restarts once attempt limit is reached"
      assert_nil store.read_assignment
      assert_equal "restore_failed", store.read_state["phase"]
    end
  end

  def test_broken_log_file_does_not_skip_restore
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      bad_log = File.join(dir, "log_is_a_dir")
      FileUtils.mkdir_p(bad_log)

      cfg = JitBench::Config.new(
        state_dir: dir,
        log_file: bad_log,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        boot_timeout_sec: "2s",
        command_timeout_sec: "2s",
        poll_interval_sec: 2.0,
        max_restart_attempts: 1
      )
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc)
          vm.emit_boot!
        end
      })

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).run!

      assert_equal "ok", report.dig("restore", "status")
    end
  end

  def test_guardrail_triggers_on_p95_overflow_and_on_final_snapshot
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        command_timeout_sec: "10s",
        max_p95_ms: 1000.0
      )

      active_vm = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc)
          active_vm.emit_boot!
        end
      })

      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        next unless active_vm

        cmd = store.read_command
        if cmd && cmd["reason"].to_s.start_with?("end:")
          # Overflow spike arrives ONLY on the final boundary snapshot!
          active_vm.ack_pending_command!(requests: 100, duration_sec: 5.0, p_ms: 90_000.0)
        elsif cmd
          active_vm.ack_pending_command!(requests: 0, duration_sec: 1.0, p_ms: 10.0)
        else
          active_vm.emit_interval!(requests: 50, duration_sec: 5.0, p_ms: 15.0)
        end
      end

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: sleeper, output: StringIO.new, install_signals: false
      ).run!

      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_match(/p95 guardrail exceeded.*overflow/i, report.dig("evaluation", "reasons").join("; "))
      assert_equal "ok", report.dig("restore", "status")
    end
  end

  def test_health_check_runs_before_first_snapshot_and_coverage_enforced
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "100s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        command_timeout_sec: "10s",
        min_coverage_ratio: 0.90
      )

      active_vm = nil
      health = FakeHealthCheck.new(ok: true)
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          health.ok = true
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc)
          active_vm.emit_boot!
        end
      })

      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        next unless active_vm

        cmd = store.read_command
        if cmd && cmd["reason"].to_s.start_with?("start:")
          active_vm.ack_pending_command!(requests: 0, duration_sec: 1.0, p_ms: 10.0)
          health.ok = false # Fails BEFORE any measure snapshot arrives!
        end
      end

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        health_check: health, doctor: FakeDoctor.new(ok: true),
        clock: clock, utc_clock: utc, sleeper: sleeper,
        output: StringIO.new, install_signals: false
      ).run!

      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_match(/Health check failed/, report.dig("evaluation", "reasons").join("; "))
    end
  end

  def test_insufficient_window_coverage_and_seq_gap_invalidate_run
    with_tmpdir do |dir|
      # 1. Single 60s snapshot covering a 2h window -> invalid_run
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "2h",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 600.0,
        heartbeat_timeout_sec: "3h",
        command_timeout_sec: "30s"
      )

      active_vm = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc)
          active_vm.emit_boot!
        end
      })
      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        active_vm&.ack_pending_command!(requests: 1000, duration_sec: 60.0, p_ms: 20.0)
      end

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: sleeper, output: StringIO.new, install_signals: false
      ).run!
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_match(/Incomplete measurement window/, report.dig("evaluation", "reasons").join("; "))
    end

    with_tmpdir do |dir|
      # 2. Sequence gap -> invalid_run
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "20s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        command_timeout_sec: "10s"
      )
      active_vm = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc)
          active_vm.emit_boot!
        end
      })
      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        next unless active_vm

        unless active_vm.ack_pending_command!(requests: 10, duration_sec: 5.0, p_ms: 20.0)
          # Force a seq gap!
          store.write_snapshot(make_snapshot(run_id: active_vm.instance_variable_get(:@run_id), boot_id: active_vm.boot_id, seq: active_vm.seq + 5, jit: "yjit", duration_sec: 5.0, started_at: utc.call.iso8601(3), ended_at: utc.call.iso8601(3)))
        end
      end

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: sleeper, output: StringIO.new, install_signals: false
      ).run!
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_match(/sequence gap/i, report.dig("evaluation", "reasons").join("; "))
    end
  end

  def test_signal_int_triggers_abort_and_restore
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 1.0,
        command_timeout_sec: "5s"
      )
      coord = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          # Simulate receiving SIGINT mid-run
          coord.instance_variable_set(:@abort_signal, "signal:INT")
        end
      })
      coord = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: true
      )

      report = coord.run!
      assert_equal "aborted", report.dig("evaluation", "status")
      assert_match(/signal:INT/, report.dig("evaluation", "reasons").join("; "))
      assert_equal "ok", report.dig("restore", "status")
    end
  end

  def test_stopped_snapshot_and_stale_heartbeat_invalidate_run
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "20s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        command_timeout_sec: "10s",
        heartbeat_timeout_sec: "10s"
      )
      active_vm = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc)
          active_vm.emit_boot!
        end
      })
      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        next unless active_vm

        unless active_vm.ack_pending_command!(requests: 0, duration_sec: 1.0, p_ms: 15.0)
          active_vm.emit_interval!(requests: 10, duration_sec: 5.0, p_ms: 15.0, stopped: true, reason: "expired")
        end
      end

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: sleeper, output: StringIO.new, install_signals: false
      ).run!
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_match(/stopped\/expired/i, report.dig("evaluation", "reasons").join("; "))
    end

    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "30s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        command_timeout_sec: "10s",
        heartbeat_timeout_sec: "10s"
      )
      active_vm = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc)
          active_vm.emit_boot!
        end
      })
      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        active_vm&.ack_pending_command!(requests: 0, duration_sec: 1.0, p_ms: 15.0)
      end

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: sleeper, output: StringIO.new, install_signals: false
      ).run!
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_match(/Stale heartbeat/i, report.dig("evaluation", "reasons").join("; "))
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
        output: StringIO.new,
        install_signals: false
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
      res = JitBench::Coordinator.new(config: cfg, output: io, install_signals: false).run!

      assert res["dry_run"]
      refute Dir.exist?(state_dir)
      assert_match(/planned restarts: 3/, io.string)
    end
  end

  def test_pre_run_boot_beacon_not_accepted_as_restore_and_failed_restore_persists_phase
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      # Pre-run normal beacon already exists before the experiment starts.
      store.write_boot_beacon("boot_id" => "pre-run-boot", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")

      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        poll_interval_sec: 5.0,
        boot_timeout_sec: "5s",
        max_restart_attempts: 1
      )
      restarter = FakeRestarter.new # never boots a new VM!

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).run!

      assert_equal "failed", report.dig("restore", "status")
      assert_equal "restore_failed", store.read_state["phase"]

      # recover! must see restore_failed (NOT return nil!)
      rec = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).recover!
      refute_nil rec
      assert_equal "failed", rec["status"]
    end
  end

  def test_two_failing_preflights_never_trigger_restore_restart
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(state_dir: dir, restart_adapter: "puma", state_file: File.join(dir, "puma.state"), order: "yjit,zjit")
      restarter = FakeRestarter.new

      2.times do
        assert_raises(JitBench::PreflightError) do
          JitBench::Coordinator.new(
            config: cfg, store: store, restarter: restarter,
            doctor: FakeDoctor.new(ok: false), output: StringIO.new, install_signals: false
          ).run!
        end
      end

      assert_empty restarter.calls
      assert_equal "done", store.read_state["phase"]
      assert_equal "skipped", store.read_state["restore_status"]
    end
  end

  def test_stale_latest_snapshot_ignored_and_restore_retry_rechecks_release_beacon
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      # Stale latest.json from a PREVIOUS run with a different release_id
      store.write_snapshot(make_snapshot(run_id: "old-run", boot_id: "old-boot", seq: 1, jit: "yjit", release_id: "rel-ancient"))

      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 2.0,
        boot_timeout_sec: "2s",
        command_timeout_sec: "2s",
        max_restart_attempts: 2
      )
      restore_calls = 0
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          restore_calls += 1
          # First restore attempt does NOT boot in time; new release appears just after timeout!
          if restore_calls == 1
            store.write_boot_beacon("boot_id" => "boot-new-rel", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-2")
          end
        else
          vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc, release_id: "rel-1")
          vm.emit_boot!
        end
      })

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).run!

      # Must NOT have triggered false deploy handoff on stale old-run snapshot
      assert_equal "boot_A", restarter.calls[0]["phase"]
      # Must NOT call restore a SECOND time after rel-2 beacon appeared!
      assert_equal 1, restore_calls
      assert_equal "handed_off_to_deploy", report.dig("restore", "status")
    end
  end

  def test_warmup_ack_plus_measure_tail_in_same_batch_preserves_all_requests
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "10s",
        duration_sec: "20s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        command_timeout_sec: "10s",
        thresholds: { min_events: 100 }
      )
      active_vm = nil
      emitted_tail = false
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-#{assignment["phase"]}", jit: "yjit", utc_clock: utc)
          active_vm.emit_boot!
        end
      })
      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        next unless active_vm

        cmd = store.read_command
        if cmd && cmd["reason"] == "end:warmup_A" && !emitted_tail
          emitted_tail = true
          # Emit warmup ack (seq 2, 11 req) AND next interval (seq 3, 100 req) in ONE poll turn!
          active_vm.ack_pending_command!(requests: 11, duration_sec: 10.0, p_ms: 120.0)
          active_vm.emit_interval!(requests: 100, duration_sec: 10.0, p_ms: 20.0)
        elsif cmd
          active_vm.ack_pending_command!(requests: 10, duration_sec: 10.0, p_ms: 20.0)
        end
      end

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: sleeper, output: StringIO.new, install_signals: false
      ).run!

      pa = report["phase_a"]
      assert_equal 11, pa["warmup"]["requests"]
      assert_equal 110, pa["measured"]["requests"], "seq 3 tail (100 req) + final ack (10 req) must ALL be preserved"
      assert_equal 121, pa["full"]["requests"]
    end
  end

  def test_overflow_batch_followed_by_normal_final_ack_still_triggers_guardrail
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,zjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        command_timeout_sec: "10s",
        max_p95_ms: 1000.0
      )
      active_vm = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
        else
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc)
          active_vm.emit_boot!
        end
      })
      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        next unless active_vm

        cmd = store.read_command
        if cmd && cmd["reason"] == "end:measure_A"
          # Emit 90s overflow batch FIRST, followed by a NORMAL final ack in the same poll!
          active_vm.emit_interval!(requests: 100, duration_sec: 5.0, p_ms: 90_000.0)
          active_vm.ack_pending_command!(requests: 10, duration_sec: 5.0, p_ms: 15.0)
        elsif cmd
          active_vm.ack_pending_command!(requests: 0, duration_sec: 1.0, p_ms: 15.0)
        end
      end

      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: sleeper, output: StringIO.new, install_signals: false
      ).run!

      assert_equal %w[boot_A restore], restarter.calls.map { |c| c["phase"] }, "must NOT start phase B after overflow batch"
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_match(/p95 guardrail exceeded.*overflow/i, report.dig("evaluation", "reasons").join("; "))
    end
  end

  def test_unknown_original_jit_fails_preflight_in_automated_mode_before_restart
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        order: "yjit,yjit"
      )
      restarter = FakeRestarter.new
      err = assert_raises(JitBench::PreflightError) do
        JitBench::Coordinator.new(
          config: cfg, store: store, restarter: restarter,
          doctor: FakeDoctor.new(ok: true), output: StringIO.new, install_signals: false
        ).run!
      end
      assert_match(/original_jit is unknown/, err.message)
      assert_empty restarter.calls
      assert_nil store.read_assignment
      assert_equal "done", store.read_state["phase"]
      assert_equal "skipped", store.read_state["restore_status"]
    end
  end

  def test_pre_run_release_mismatch_fails_closed_before_boot_a_and_unknown_restore_release_rejected
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_boot_beacon("boot_id" => "live-new-rel", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-new")
      cfg = JitBench::Config.new(
        state_dir: dir,
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-old",
        original_jit: "yjit",
        order: "yjit,yjit"
      )
      restarter = FakeRestarter.new
      err = assert_raises(JitBench::PreflightError) do
        JitBench::Coordinator.new(
          config: cfg, store: store, restarter: restarter,
          doctor: FakeDoctor.new(ok: true), output: StringIO.new, install_signals: false
        ).run!
      end
      assert_match(/does not match expected release/, err.message)
      assert_empty restarter.calls
      assert_nil store.read_assignment
    end

    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit",
        poll_interval_sec: 5.0,
        boot_timeout_sec: "5s",
        command_timeout_sec: "2s",
        max_restart_attempts: 1
      )
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          # Unknown release must NOT be accepted as verified restore for known rel-1!
          store.write_boot_beacon("boot_id" => "boot-restored-unknown", "mode" => "normal", "active_jit" => "yjit", "release_id" => "unknown")
        else
          vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc, release_id: "rel-1")
          vm.emit_boot!
        end
      })
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).run!
      assert_equal "failed", report.dig("restore", "status")
    end
  end

  def test_enospc_on_first_write_assignment_skips_restore_restart
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      store.define_singleton_method(:write_assignment) { |*| raise Errno::ENOSPC, "No space left on device" }
      cfg = JitBench::Config.new(
        state_dir: dir,
        warmup_sec: "0s",
        duration_sec: "10s",
        order: "yjit,yjit",
        restart_adapter: "puma",
        state_file: File.join(dir, "puma.state"),
        release_id: "rel-1",
        original_jit: "yjit"
      )
      restarter = FakeRestarter.new
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).run!

      assert_empty restarter.calls
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_equal "skipped", report.dig("restore", "status")
      assert_equal false, store.read_state["assignment_written"]

      # Also confirm recover! skips interrupted boot_A without assignment_written
      store.write_state("run_id" => "crash-enospc", "phase" => "boot_A", "assignment_written" => false, "release_id" => "rel-1")
      rec = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        output: StringIO.new, install_signals: false
      ).recover!
      assert_nil rec
      assert_empty restarter.calls
    end
  end

  def test_unknown_release_fails_closed_before_boot_a_during_snapshots_and_stops_restore_retries
    # 1. Pre-run beacon with release_id="unknown" rejected before boot_A when expected release is known
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_boot_beacon("boot_id" => "pre-unknown", "mode" => "normal", "active_jit" => "yjit", "release_id" => "unknown")
      cfg = JitBench::Config.new(
        state_dir: dir, restart_adapter: "puma", state_file: File.join(dir, "puma.state"),
        release_id: "rel-1", original_jit: "yjit", order: "yjit,yjit"
      )
      restarter = FakeRestarter.new
      err = assert_raises(JitBench::PreflightError) do
        JitBench::Coordinator.new(
          config: cfg, store: store, restarter: restarter,
          doctor: FakeDoctor.new(ok: true), output: StringIO.new, install_signals: false
        ).run!
      end
      assert_match(/does not match expected release/, err.message)
      assert_empty restarter.calls
      assert_nil store.read_assignment
    end

    # 2. Experiment snapshot with release_id="unknown" stops immediately; restore stops after 1 unverified VM (no retry loop)
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir, warmup_sec: "0s", duration_sec: "10s", order: "yjit,zjit",
        restart_adapter: "puma", state_file: File.join(dir, "puma.state"),
        release_id: "rel-1", original_jit: "yjit",
        poll_interval_sec: 2.0, boot_timeout_sec: "5s", command_timeout_sec: "2s", max_restart_attempts: 3
      )
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored-unknown", "mode" => "normal", "active_jit" => "yjit", "release_id" => "unknown")
        else
          vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-unknown", jit: "yjit", utc_clock: utc, release_id: "unknown")
          vm.emit_boot!
        end
      })
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).run!

      assert_equal ["boot_A"], restarter.calls.map { |c| c["phase"] }, "must NOT run boot_B or restart unverified unknown release"
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_equal "failed", report.dig("restore", "status")
      assert_equal "restore_failed", store.read_state["phase"]
    end

    # 3. Restore VM reporting release_id="unknown" stops after 1 attempt (never loops max_restart_attempts)
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir, warmup_sec: "0s", duration_sec: "10s", order: "yjit,yjit",
        restart_adapter: "puma", state_file: File.join(dir, "puma.state"),
        release_id: "rel-1", original_jit: "yjit",
        poll_interval_sec: 2.0, boot_timeout_sec: "5s", command_timeout_sec: "2s", max_restart_attempts: 3
      )
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          store.write_boot_beacon("boot_id" => "boot-restored-unknown", "mode" => "normal", "active_jit" => "yjit", "release_id" => "unknown")
        else
          vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc, release_id: "rel-1")
          vm.emit_boot!
          store.write_abort("run_id" => assignment["run_id"], "reason" => "stop")
        end
      })
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).run!

      assert_equal %w[boot_A restore], restarter.calls.map { |c| c["phase"] }
      assert_equal "failed", report.dig("restore", "status")
      assert_equal 1, report.dig("restore", "attempts")
    end
  end

  def test_restore_timeout_with_unknown_beacon_repeated_recover_and_concurrent_abort
    # 1. First restore writes unknown/missing boot.json then raises RestartError (timeout) -> must NOT retry!
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir, warmup_sec: "0s", duration_sec: "10s", order: "yjit,yjit",
        restart_adapter: "puma", state_file: File.join(dir, "puma.state"),
        release_id: "rel-1", original_jit: "yjit",
        poll_interval_sec: 2.0, boot_timeout_sec: "5s", command_timeout_sec: "2s", max_restart_attempts: 3
      )
      restore_calls = 0
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "restore"
          restore_calls += 1
          # Beacon written WITHOUT release_id, then restart times out!
          store.write_boot_beacon("boot_id" => "boot-timeout-unknown", "mode" => "normal", "active_jit" => "yjit")
          raise JitBench::RestartError, "pumactl restart timed out"
        else
          vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc, release_id: "rel-1")
          vm.emit_boot!
          store.write_abort("run_id" => assignment["run_id"], "reason" => "stop")
        end
      })
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).run!
      assert_equal 1, restore_calls, "must NOT retry restore after RestartError if unknown/missing beacon appeared"
      assert_equal "failed", report.dig("restore", "status")
      assert_equal 1, report.dig("restore", "attempts")

      # 2. Repeated recover! on that same unverified VM must issue ZERO restarts and preserve failed status & attempts!
      rec = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).recover!
      assert_equal 1, restore_calls, "repeated recover! must NOT restart unverified VM with missing release_id"
      assert_equal "failed", rec["status"]
      assert_equal "restore_failed", store.read_state["phase"]
      assert_equal 1, store.read_state["restore_attempts"]
    end

    # 3. Concurrent abort + unknown beacon must NOT trigger a second restore restart
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir, warmup_sec: "0s", duration_sec: "10s", order: "yjit,yjit",
        restart_adapter: "puma", state_file: File.join(dir, "puma.state"),
        release_id: "rel-1", original_jit: "yjit",
        poll_interval_sec: 2.0, boot_timeout_sec: "5s", command_timeout_sec: "2s", max_restart_attempts: 3
      )
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "boot_A"
          store.write_boot_beacon("boot_id" => "b-abort-unknown", "mode" => "normal", "active_jit" => "yjit", "release_id" => "unknown")
          store.write_abort("run_id" => assignment["run_id"], "reason" => "concurrent abort")
        end
      })
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: StringIO.new, install_signals: false
      ).run!
      assert_equal ["boot_A"], restarter.calls.map { |c| c["phase"] }, "concurrent abort + unknown beacon must NOT call restore"
      assert_equal "aborted", report.dig("evaluation", "status")
      assert_equal "failed", report.dig("restore", "status")
    end

    # 4. Same-run latest.json with different boot_id and unknown release while boot.json lags must NOT call restore
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      cfg = JitBench::Config.new(
        state_dir: dir, warmup_sec: "0s", duration_sec: "10s", order: "yjit,yjit",
        restart_adapter: "puma", state_file: File.join(dir, "puma.state"),
        release_id: "rel-1", original_jit: "yjit",
        poll_interval_sec: 2.0, boot_timeout_sec: "5s", command_timeout_sec: "2s", max_restart_attempts: 3
      )
      active_vm = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        if assignment["phase"] == "boot_A"
          active_vm = SimVM.new(store: store, run_id: assignment["run_id"], boot_id: "b-1", jit: "yjit", utc_clock: utc, release_id: "rel-1")
          active_vm.emit_boot!
        end
      })
      sleeper = lambda do |sec|
        clock.advance(sec)
        utc.advance(sec)
        next unless active_vm

        # Different boot_id + unknown release appears in latest.json while boot.json still says rel-1!
        store.write_snapshot(make_snapshot(
          run_id: active_vm.instance_variable_get(:@run_id),
          boot_id: "b-2-lagging", seq: 1, jit: "yjit", release_id: "unknown",
          started_at: utc.call.iso8601(3), ended_at: utc.call.iso8601(3)
        ))
      end
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: sleeper, output: StringIO.new, install_signals: false
      ).run!
      assert_equal ["boot_A"], restarter.calls.map { |c| c["phase"] }, "same-run unknown latest.json must NOT trigger restore"
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_equal "failed", report.dig("restore", "status")
      assert_equal "restore_failed", store.read_state["phase"]
    end

    # 5. Late same-run latest.json (unknown release) arriving after last poll before boot_A retry 2 -> single boot_A, no retry/restore
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      store.write_boot_beacon("boot_id" => "pre-rel1", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
      cfg = JitBench::Config.new(
        state_dir: dir, warmup_sec: "0s", duration_sec: "10s", order: "yjit,yjit",
        restart_adapter: "puma", state_file: File.join(dir, "puma.state"),
        release_id: "rel-1", original_jit: "yjit",
        poll_interval_sec: 0.5, boot_timeout_sec: "1s", max_restart_attempts: 2
      )
      sleeps = 0
      current_run_id = nil
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        current_run_id = assignment["run_id"]
      })
      sleeper = lambda do |sec|
        sleeps += 1
        clock.advance(sec)
        utc.advance(sec)
        # On third sleep (just after the last poll before attempt 2), write late same-run unknown latest.json
        if sleeps == 3 && current_run_id
          store.write_snapshot(make_snapshot(
            run_id: current_run_id, boot_id: "late-unknown", seq: 1, jit: "yjit",
            release_id: "unknown", started_at: utc.call.iso8601(3), ended_at: utc.call.iso8601(3)
          ))
        end
      end
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: sleeper, output: StringIO.new, install_signals: false
      ).run!

      assert_equal ["boot_A"], restarter.calls.map { |c| c["phase"] }, "late same-run unknown latest.json must prevent boot_A retry and restore"
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_equal "failed", report.dig("restore", "status")
      assert_equal "restore_failed", store.read_state["phase"]
    end

    # 6. Blank release_id "" classified as unverified (failed/restore_failed)
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      store.write_boot_beacon("boot_id" => "pre-rel1", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
      cfg = JitBench::Config.new(
        state_dir: dir, warmup_sec: "0s", duration_sec: "10s", order: "yjit,yjit",
        restart_adapter: "puma", state_file: File.join(dir, "puma.state"),
        release_id: "rel-1", original_jit: "yjit",
        poll_interval_sec: 0.5, boot_timeout_sec: "1s", max_restart_attempts: 2
      )
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        store.write_snapshot(make_snapshot(
          run_id: assignment["run_id"], boot_id: "blank-rel", seq: 1, jit: "yjit",
          release_id: "", started_at: utc.call.iso8601(3), ended_at: utc.call.iso8601(3)
        ))
      })
      io = StringIO.new
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: ->(sec) { clock.advance(sec); utc.advance(sec) },
        output: io, install_signals: false
      ).run!

      assert_equal ["boot_A"], restarter.calls.map { |c| c["phase"] }
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_equal "failed", report.dig("restore", "status")
      assert_equal "restore_failed", store.read_state["phase"]
      refute_match(/Verified boot_id=/, io.string)
    end

    # 7. Separate single-read test: valid snap on read 1 vs unknown on read 2 must happen on distinct sleeper ticks [0, 1]
    with_tmpdir do |dir|
      clock = FakeClock.new(1000.0)
      utc = FakeUtcClock.new
      store = JitBench::Store.new(dir)
      store.write_boot_beacon("boot_id" => "pre-rel1", "mode" => "normal", "active_jit" => "yjit", "release_id" => "rel-1")
      cfg = JitBench::Config.new(
        state_dir: dir, warmup_sec: "0s", duration_sec: "10s", order: "yjit,yjit",
        restart_adapter: "puma", state_file: File.join(dir, "puma.state"),
        release_id: "rel-1", original_jit: "yjit",
        poll_interval_sec: 0.5, boot_timeout_sec: "2s", max_restart_attempts: 2
      )
      ticks = 0
      read_ticks = []
      current_run_id = nil
      post_restart_reads = 0
      test_self = self
      store.define_singleton_method(:read_latest_snapshot) do
        return nil unless current_run_id

        post_restart_reads += 1
        read_ticks << ticks
        # First post-restart poll returns nil; second returns unknown snapshot
        return nil if post_restart_reads == 1

        test_self.make_snapshot(
          run_id: current_run_id, boot_id: "late-swap", seq: 1, jit: "yjit",
          release_id: "unknown", started_at: utc.call.iso8601(3), ended_at: utc.call.iso8601(3)
        )
      end
      restarter = FakeRestarter.new(on_restart: lambda { |assignment, _|
        current_run_id = assignment["run_id"]
      })
      io = StringIO.new
      report = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: restarter,
        doctor: FakeDoctor.new(ok: true), clock: clock, utc_clock: utc,
        sleeper: lambda { |sec|
          ticks += 1
          clock.advance(sec)
          utc.advance(sec)
        },
        output: io, install_signals: false
      ).run!

      # Call 1 is pre-restart check (tick 0); calls 2 & 3 are first & second poll ticks (0 and 1).
      assert_equal [0, 1], read_ticks.last(2), "wait loop must read latest.json once per poll tick"
      assert_equal ["boot_A"], restarter.calls.map { |c| c["phase"] }
      assert_equal "invalid_run", report.dig("evaluation", "status")
      assert_equal "failed", report.dig("restore", "status")
      refute_match(/Verified boot_id=/, io.string)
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
        output: StringIO.new,
        install_signals: false
      )

      assert_raises(JitBench::PreflightError) { coordinator.run! }
      assert_empty restarter.calls
      assert_nil store.read_assignment
    end
  end

  def test_manual_pending_blocks_new_run_and_preserves_state
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "prev-manual",
        "phase" => "measure_B",
        "release_id" => "rel-1",
        "original_jit" => "yjit",
        "current_boot_id" => "boot-exp-b",
        "assignment_written" => true
      )
      store.write_assignment("run_id" => "prev-manual", "expected_jit" => "zjit", "release_id" => "rel-1")
      store.write_boot_beacon(
        "boot_id" => "boot-exp-b",
        "run_id" => "prev-manual",
        "mode" => "experiment",
        "active_jit" => "zjit",
        "release_id" => "rel-1"
      )

      cfg = JitBench::Config.new(state_dir: dir, order: "yjit,yjit", restart_adapter: "manual", release_id: "rel-1")
      restarter = FakeRestarter.new
      err = assert_raises(JitBench::RestoreError) do
        JitBench::Coordinator.new(
          config: cfg,
          store: store,
          restarter: restarter,
          doctor: FakeDoctor.new(ok: true),
          output: StringIO.new,
          install_signals: false
        ).run!
      end

      assert_match(/prev-manual/, err.message)
      assert_match(/--confirm-manual --run-id prev-manual/, err.message)
      assert_nil store.read_assignment
      assert_equal "prev-manual", store.read_state["run_id"]
      assert_equal "restore_pending", store.read_state["phase"]
      assert_equal "manual_pending", store.read_state["restore_status"]
      assert_includes store.read_state["exclude_boot_ids"], "boot-exp-b"

      # Legacy saved state (phase=done + restore_status=manual_pending) must also block new runs.
      legacy = store.read_state
      legacy["phase"] = "done"
      store.write_state(legacy)
      assert_raises(JitBench::RestoreError) do
        JitBench::Coordinator.new(
          config: cfg,
          store: store,
          restarter: FakeRestarter.new,
          doctor: FakeDoctor.new(ok: true),
          output: StringIO.new,
          install_signals: false
        ).run!
      end
      assert_nil store.read_assignment
      assert_equal "prev-manual", store.read_state["run_id"]
      assert_equal "restore_pending", store.read_state["phase"]
    end
  end

  def test_manual_pending_confirms_via_new_normal_beacon_including_expired_assignment_reason
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "prev-exp",
        "phase" => "restore_pending",
        "restore_status" => "manual_pending",
        "release_id" => "rel-1",
        "original_jit" => "yjit",
        "started_at" => "2027-01-02T10:00:00.000Z",
        "exclude_boot_ids" => ["boot-exp"],
        "assignment_written" => true
      )
      cfg = JitBench::Config.new(state_dir: dir, restart_adapter: "manual", release_id: "rel-1", original_jit: "yjit")

      # Stale pre-run normal beacon older than started_at must NOT confirm restore.
      store.write_boot_beacon(
        "boot_id" => "boot-old-normal",
        "mode" => "normal",
        "active_jit" => "yjit",
        "release_id" => "rel-1",
        "booted_at" => "2027-01-02T09:00:00.000Z"
      )
      stale = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: FakeRestarter.new,
        health_check: FakeHealthCheck.new(ok: true), output: StringIO.new, install_signals: false
      ).recover!
      assert_equal "manual_pending", stale["status"]

      # Fresh normal beacon with old run_id + rejected_reason=expired_or_invalid_assignment
      # MUST remain pending when health fails, and NOT be added to exclude_boot_ids.
      store.write_boot_beacon(
        "boot_id" => "boot-restored",
        "run_id" => "prev-exp",
        "mode" => "normal",
        "active_jit" => "yjit",
        "release_id" => "rel-1",
        "booted_at" => "2027-01-02T10:05:00.000Z",
        "rejected_reason" => "expired_or_invalid_assignment"
      )
      unhealthy = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: FakeRestarter.new,
        health_check: FakeHealthCheck.new(ok: false), output: StringIO.new, install_signals: false
      ).recover!
      assert_equal "manual_pending", unhealthy["status"]
      refute_includes store.read_state["exclude_boot_ids"], "boot-restored"

      # Unknown original_jit must NOT auto-confirm normal/zjit.
      no_orig = store.read_state
      no_orig["original_jit"] = nil
      store.write_state(no_orig)
      cfg_no_orig = JitBench::Config.new(state_dir: dir, restart_adapter: "manual", release_id: "rel-1")
      pending_no_orig = JitBench::Coordinator.new(
        config: cfg_no_orig, store: store, restarter: FakeRestarter.new,
        health_check: FakeHealthCheck.new(ok: true), output: StringIO.new, install_signals: false
      ).recover!
      assert_equal "manual_pending", pending_no_orig["status"]

      # Restore original_jit + healthy check -> confirms the fresh normal beacon!
      with_orig = store.read_state
      with_orig["original_jit"] = "yjit"
      store.write_state(with_orig)
      confirmed = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: FakeRestarter.new,
        health_check: FakeHealthCheck.new(ok: true), output: StringIO.new, install_signals: false
      ).recover!
      assert_equal "ok", confirmed["status"]
      assert_equal "done", store.read_state["phase"]
      assert_equal "ok", store.read_state["restore_status"]
    end
  end

  def test_orphan_assignment_persists_pending_and_foreign_run_id_refuses_clear
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_assignment(
        "run_id" => "orphan-1",
        "expected_jit" => "zjit",
        "release_id" => "rel-1",
        "original_jit" => "yjit"
      )
      cfg = JitBench::Config.new(state_dir: dir, order: "yjit,yjit", restart_adapter: "manual", release_id: "rel-1")
      assert_raises(JitBench::RestoreError) do
        JitBench::Coordinator.new(
          config: cfg, store: store, restarter: FakeRestarter.new,
          doctor: FakeDoctor.new(ok: true), output: StringIO.new, install_signals: false
        ).run!
      end
      assert_nil store.read_assignment
      assert_equal "orphan-1", store.read_state["run_id"]
      assert_equal "restore_pending", store.read_state["phase"]

      # Second run must STILL block instead of writing boot_A!
      assert_raises(JitBench::RestoreError) do
        JitBench::Coordinator.new(
          config: cfg, store: store, restarter: FakeRestarter.new,
          doctor: FakeDoctor.new(ok: true), output: StringIO.new, install_signals: false
        ).run!
      end
      assert_nil store.read_assignment

      # Conflicting run_id between state.json and assignment.json must stop BEFORE clearing assignment.
      store.write_state("run_id" => "state-run", "phase" => "measure_A", "release_id" => "rel-1", "assignment_written" => true)
      store.write_assignment("run_id" => "foreign-run", "expected_jit" => "zjit", "release_id" => "rel-1")
      assert_raises(JitBench::RestoreError) do
        JitBench::Coordinator.new(
          config: cfg, store: store, restarter: FakeRestarter.new,
          output: StringIO.new, install_signals: false
        ).recover!
      end
      assert_equal "foreign-run", store.read_assignment["run_id"]
    end
  end

  def test_confirm_manual_rejects_puma_active_assignment_and_surfaces_write_errors
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "run-off",
        "phase" => "measure_B",
        "restore_status" => "manual_pending",
        "release_id" => "rel-1",
        "original_jit" => "yjit",
        "assignment_written" => true
      )
      store.write_assignment("run_id" => "run-off", "expected_jit" => "zjit", "release_id" => "rel-1")

      puma_cfg = JitBench::Config.new(state_dir: dir, restart_adapter: "puma", state_file: File.join(dir, "puma.state"), release_id: "rel-1")
      puma_restarter = FakeRestarter.new
      assert_raises(JitBench::ConfigError) do
        JitBench::Coordinator.new(
          config: puma_cfg, store: store, restarter: puma_restarter,
          output: StringIO.new, install_signals: false
        ).recover!(confirm_manual: true, confirm_run_id: "run-off")
      end
      assert_empty puma_restarter.calls
      assert_equal "run-off", store.read_assignment["run_id"]

      manual_cfg = JitBench::Config.new(state_dir: dir, restart_adapter: "manual", release_id: "rel-1", original_jit: "yjit")
      assert_raises(JitBench::ConfigError) do
        JitBench::Coordinator.new(
          config: manual_cfg, store: store, restarter: FakeRestarter.new,
          output: StringIO.new, install_signals: false
        ).recover!(confirm_manual: true, confirm_run_id: "run-off")
      end
      assert_equal "run-off", store.read_assignment["run_id"]

      # ENOSPC during finalize_recovered_state must propagate instead of returning ok.
      store.clear_assignment!(run_id: "run-off")
      st = store.read_state
      st["phase"] = "restore_pending"
      store.write_state(st)
      store.define_singleton_method(:write_state) { |_| raise Errno::ENOSPC, "disk full" }
      assert_raises(Errno::ENOSPC) do
        JitBench::Coordinator.new(
          config: manual_cfg, store: store, restarter: FakeRestarter.new,
          health_check: FakeHealthCheck.new(ok: true), output: StringIO.new, install_signals: false
        ).recover!(confirm_manual: true, confirm_run_id: "run-off")
      end
    end
  end

  def test_manual_confirm_requires_matching_run_id_and_health_check
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "run-off",
        "phase" => "restore_pending",
        "restore_status" => "manual_pending",
        "release_id" => "rel-1",
        "original_jit" => "yjit",
        "exclude_boot_ids" => ["boot-exp"],
        "assignment_written" => true
      )
      # Stale experiment beacon left on disk when JIT_BENCH_ENABLED was removed.
      store.write_boot_beacon(
        "boot_id" => "boot-exp",
        "run_id" => "run-off",
        "mode" => "experiment",
        "active_jit" => "zjit",
        "release_id" => "rel-1"
      )
      cfg = JitBench::Config.new(state_dir: dir, restart_adapter: "manual", release_id: "rel-1", original_jit: "yjit")

      # Wrong run-id must fail.
      assert_raises(JitBench::ConfigError) do
        JitBench::Coordinator.new(
          config: cfg, store: store, restarter: FakeRestarter.new,
          output: StringIO.new, install_signals: false
        ).recover!(confirm_manual: true, confirm_run_id: "wrong-id")
      end
      assert_equal "manual_pending", store.read_state["restore_status"]

      # Failing health check keeps manual_pending.
      pending = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: FakeRestarter.new,
        health_check: FakeHealthCheck.new(ok: false),
        output: StringIO.new, install_signals: false
      ).recover!(confirm_manual: true, confirm_run_id: "run-off")
      assert_equal "manual_pending", pending["status"]
      assert_equal "restore_pending", store.read_state["phase"]

      # Matching run-id + healthy check confirms restore.
      ok = JitBench::Coordinator.new(
        config: cfg, store: store, restarter: FakeRestarter.new,
        health_check: FakeHealthCheck.new(ok: true),
        output: StringIO.new, install_signals: false
      ).recover!(confirm_manual: true, confirm_run_id: "run-off")
      assert_equal "ok", ok["status"]
      assert_equal "done", store.read_state["phase"]
      assert_equal "ok", store.read_state["restore_status"]
    end
  end

  def test_handed_off_to_deploy_recovery_blocks_new_run
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "old-rel",
        "phase" => "measure_A",
        "release_id" => "rel-1",
        "original_jit" => "yjit",
        "assignment_written" => true
      )
      store.write_assignment("run_id" => "old-rel", "expected_jit" => "zjit", "release_id" => "rel-1")
      store.write_boot_beacon(
        "boot_id" => "boot-new-rel",
        "mode" => "normal",
        "active_jit" => "yjit",
        "release_id" => "rel-2"
      )

      cfg = JitBench::Config.new(state_dir: dir, order: "yjit,yjit", restart_adapter: "manual", release_id: "rel-2")
      restarter = FakeRestarter.new
      err = assert_raises(JitBench::RestoreError) do
        JitBench::Coordinator.new(
          config: cfg, store: store, restarter: restarter,
          doctor: FakeDoctor.new(ok: true),
          output: StringIO.new, install_signals: false
        ).run!
      end
      assert_match(/handed off to deploy/, err.message)
      assert_empty restarter.calls
      assert_nil store.read_assignment
      assert_equal "handed_off_to_deploy", store.read_state["restore_status"]

      # Second run against a new release whose beacon is still mode=experiment must also block.
      store.write_boot_beacon(
        "boot_id" => "boot-new-exp",
        "mode" => "experiment",
        "active_jit" => "zjit",
        "release_id" => "rel-2"
      )
      assert_raises(JitBench::PreflightError) do
        JitBench::Coordinator.new(
          config: cfg, store: store, restarter: restarter,
          doctor: FakeDoctor.new(ok: true),
          output: StringIO.new, install_signals: false
        ).run!
      end
      assert_empty restarter.calls
      assert_nil store.read_assignment
    end
  end

  def test_recover_rejects_mismatched_health_url
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "r-health",
        "phase" => "restore_pending",
        "restore_status" => "manual_pending",
        "release_id" => "rel-1",
        "original_jit" => "yjit",
        "health_url" => "http://127.0.0.1:9999/up",
        "assignment_written" => true
      )

      cfg = JitBench::Config.new(
        state_dir: dir,
        restart_adapter: "manual",
        release_id: "rel-1",
        health_url: "http://127.0.0.1:9999/other"
      )
      err = assert_raises(JitBench::ConfigError) do
        JitBench::Coordinator.new(
          config: cfg,
          store: store,
          restarter: FakeRestarter.new,
          health_check: FakeHealthCheck.new(ok: true),
          output: StringIO.new,
          install_signals: false
        ).recover!(confirm_manual: true, confirm_run_id: "r-health")
      end

      assert_match(/does not match saved run health_url/, err.message)
      assert_equal "restore_pending", store.read_state["phase"]
      assert_equal "manual_pending", store.read_state["restore_status"]
    end
  end

  def test_run_refuses_stale_experiment_beacon_without_overwriting_state
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "r-confirmed",
        "phase" => "done",
        "restore_status" => "ok",
        "release_id" => "rel-1",
        "original_jit" => "yjit"
      )
      store.write_boot_beacon(
        "boot_id" => "boot-stale-exp",
        "mode" => "experiment",
        "active_jit" => "zjit",
        "release_id" => "rel-1"
      )

      cfg = JitBench::Config.new(state_dir: dir, order: "yjit,yjit", restart_adapter: "manual", release_id: "rel-1")
      restarter = FakeRestarter.new
      err = assert_raises(JitBench::PreflightError) do
        JitBench::Coordinator.new(
          config: cfg,
          store: store,
          restarter: restarter,
          doctor: FakeDoctor.new(ok: true),
          output: StringIO.new,
          install_signals: false
        ).run!
      end

      assert_match(/not normal/, err.message)
      assert_empty restarter.calls
      assert_equal "r-confirmed", store.read_state["run_id"]
      assert_equal "done", store.read_state["phase"]
      assert_equal "ok", store.read_state["restore_status"]
    end
  end

  def test_manual_restore_persists_pending_before_restart_and_surfaces_write_error
    with_tmpdir do |dir|
      order = []
      store = JitBench::Store.new(dir)
      def store.set_recorder(order, fail_on_restore: false)
        @order = order
        @fail_on_restore = fail_on_restore
      end
      def store.write_state(data)
        if data["phase"] == "restore_pending"
          @order << :write_restore_pending
          raise Errno::ENOSPC, "No space left on device" if @fail_on_restore
        end
        super
      end
      store.set_recorder(order, fail_on_restore: false)

      restarter = FakeRestarter.new
      def restarter.set_recorder(order)
        @order = order
      end
      def restarter.restart!(assignment:, output: $stdout)
        @order << :"restart_#{assignment["phase"]}"
        super
      end
      restarter.set_recorder(order)

      cfg = JitBench::Config.new(
        state_dir: dir,
        order: "yjit,yjit",
        warmup_sec: 0,
        duration_sec: 1,
        restart_adapter: "manual",
        release_id: "rel-1",
        original_jit: "yjit"
      )
      out = StringIO.new
      coord = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        doctor: FakeDoctor.new(ok: true),
        output: out,
        install_signals: false
      )
      coord.instance_variable_set(:@state, { "run_id" => coord.run_id, "phase" => "measure_A", "assignment_written" => true })
      coord.instance_variable_set(:@assignment_changed, true)
      coord.instance_variable_set(:@base_release_id, "rel-1")
      coord.instance_variable_set(:@expected_original_jit, "yjit")

      info = coord.send(:perform_restore!)
      assert_equal "manual_pending", info["status"]
      assert_equal %i[write_restore_pending restart_restore], order

      # When persisting restore_pending fails, must NOT return ok/manual_pending silently!
      order.clear
      store.set_recorder(order, fail_on_restore: true)
      err_out = StringIO.new
      coord2 = JitBench::Coordinator.new(
        config: cfg,
        store: store,
        restarter: restarter,
        doctor: FakeDoctor.new(ok: true),
        output: err_out,
        install_signals: false
      )
      coord2.instance_variable_set(:@state, { "run_id" => coord2.run_id, "phase" => "measure_A", "assignment_written" => true })
      coord2.instance_variable_set(:@assignment_changed, true)
      coord2.instance_variable_set(:@base_release_id, "rel-1")
      coord2.instance_variable_set(:@expected_original_jit, "yjit")

      failed_info = coord2.send(:perform_restore!)
      assert_equal "failed", failed_info["status"]
      assert_match(/failed to persist manual_pending state/, failed_info["error"])
      assert_match(/EMERGENCY RESTORE REQUIRED/, err_out.string)
      assert_equal %i[write_restore_pending restart_restore], order
    end
  end

  def test_puma_recover_checks_saved_health_url_even_when_flag_omitted
    with_tmpdir do |dir|
      saved_url = "http://127.0.0.1:4567/up"
      checked_urls = []
      health_ok = false

      original_new = JitBench::HealthCheck.method(:new)
      JitBench::HealthCheck.singleton_class.define_method(:new) do |url:, **kwargs|
        checked_urls << url
        obj = Object.new
        obj.define_singleton_method(:check) { { "ok" => health_ok, "status" => health_ok ? 200 : 503 } }
        obj
      end

      begin
        # 1. Unhealthy saved URL must yield failed even with a fresh normal beacon.
        store = JitBench::Store.new(dir)
        store.write_state(
          "run_id" => "puma-dead-health",
          "phase" => "measure_A",
          "release_id" => "rel-1",
          "original_jit" => "yjit",
          "current_boot_id" => "boot-old",
          "health_url" => saved_url,
          "assignment_written" => true,
          "restore_attempts" => 0
        )
        cfg = JitBench::Config.new(
          state_dir: dir,
          restart_adapter: "puma",
          state_file: File.join(dir, "puma.state"),
          release_id: "rel-1",
          max_restart_attempts: 1,
          boot_timeout_sec: 1,
          poll_interval_sec: 0.2
        )
        clock = FakeClock.new
        restarter = FakeRestarter.new
        restarter.define_singleton_method(:restart!) do |assignment:, output: $stdout|
          calls << assignment
          store.write_boot_beacon(
            "boot_id" => "boot-restored-1",
            "mode" => "normal",
            "active_jit" => "yjit",
            "release_id" => "rel-1"
          )
        end

        info = JitBench::Coordinator.new(
          config: cfg,
          store: store,
          restarter: restarter,
          clock: clock,
          sleeper: ->(s) { clock.advance(s) },
          output: StringIO.new,
          install_signals: false
        ).recover!

        assert_equal "failed", info["status"]
        assert_includes checked_urls, saved_url

        # 2. Healthy saved URL with a fresh normal beacon must confirm ok.
        checked_urls.clear
        health_ok = true
        store.write_state(
          "run_id" => "puma-ok-health",
          "phase" => "measure_A",
          "release_id" => "rel-1",
          "original_jit" => "yjit",
          "current_boot_id" => "boot-restored-1",
          "health_url" => saved_url,
          "assignment_written" => true,
          "restore_attempts" => 0
        )
        restarter2 = FakeRestarter.new
        restarter2.define_singleton_method(:restart!) do |assignment:, output: $stdout|
          calls << assignment
          store.write_boot_beacon(
            "boot_id" => "boot-restored-2",
            "mode" => "normal",
            "active_jit" => "yjit",
            "release_id" => "rel-1"
          )
        end

        info_ok = JitBench::Coordinator.new(
          config: cfg,
          store: store,
          restarter: restarter2,
          clock: FakeClock.new,
          sleeper: ->(_) {},
          output: StringIO.new,
          install_signals: false
        ).recover!

        assert_equal "ok", info_ok["status"]
        assert_equal [saved_url], checked_urls.uniq
      ensure
        JitBench::HealthCheck.singleton_class.define_method(:new, original_new)
      end
    end
  end
end
