# frozen_string_literal: true

require "securerandom"
require "time"

module JitBench
  # Runs the single-instance JitBench state machine outside the Rails process:
  # preflight -> boot_A -> warmup_A -> measure_A -> boot_B -> warmup_B -> measure_B -> restore -> done
  class Coordinator
    attr_reader :config, :store, :run_id, :state

    def initialize(config:, store: nil, restarter: nil, health_check: nil, doctor: nil,
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                   utc_clock: -> { Time.now.utc },
                   sleeper: ->(sec) { sleep(sec) },
                   output: $stdout)
      @config = config
      @store = store || Store.new(config.state_dir)
      @restarter = restarter || Restarter.build(config)
      @health_check = health_check || (config.health_url ? HealthCheck.new(url: config.health_url) : nil)
      @doctor = doctor || Doctor.new(config: config, restarter: @restarter, health_check: @health_check)
      @clock = clock
      @utc_clock = utc_clock
      @sleeper = sleeper
      @output = output
      @run_id = "#{@utc_clock.call.strftime("%Y%m%dT%H%M%SZ")}-#{SecureRandom.hex(3)}"
      @state = nil
      @invalid_reasons = []
      @aborted = false
      @phase_data = {}
      @base_release_id = nil
      @base_fingerprint = nil
      @assignment_changed = false
    end

    def plan_summary
      jit_a, jit_b = @config.order
      [
        "JitBench run plan (#{@run_id}):",
        "  order: #{jit_a.upcase} -> #{jit_b.upcase}",
        "  mode: #{@config.mode} (warmup=#{Config.format_duration(@config.warmup_sec)}, duration=#{Config.format_duration(@config.duration_sec)} per JIT)",
        "  total without restarts: #{Config.format_duration(@config.total_planned_sec)}",
        "  planned restarts: #{@config.planned_restarts} (boot A, boot B, restore)",
        "  restart adapter: #{@config.restart_adapter}#{@config.state_file ? " (#{@config.state_file})" : ""}",
        "  state dir: #{@store.dir}",
        "  sample rate: #{(@config.sample_rate * 100.0).round}%",
        "  stop conditions: #{stop_conditions_summary}"
      ].join("\n")
    end

    def run!
      return dry_run_result if @config.dry_run

      @store.with_lock do
        @store.clear_abort!
        execute_locked!
      end
    end

    private

    def dry_run_result
      log(plan_summary)
      log("[JitBench] dry-run complete; no state files modified and no restarts issued.")
      { "dry_run" => true, "run_id" => @run_id, "plan" => plan_summary }
    end

    def execute_locked!
      @state = initial_state
      persist_state!

      log(plan_summary)
      run_preflight!

      @base_release_id = @config.release_id || Runtime.release_id
      jit_a, jit_b = @config.order

      begin
        @phase_data[:a] = run_phase!("A", jit_a, prev_boot_id: nil)
        @phase_data[:b] = run_phase!("B", jit_b, prev_boot_id: @phase_data[:a]["boot_id"])
      rescue AbortedError => e
        @aborted = true
        log("[JitBench] Aborting run: #{e.message}")
      rescue StandardError => e
        @invalid_reasons << "#{e.class}: #{e.message}"
        log("[JitBench] Run invalidated: #{e.message}")
      end

      restore_info = perform_restore!
      report = build_report(restore_info)
      @store.write_report(report)
      emit_report(report)

      @state["phase"] = "done"
      @state["finished_at"] = now_iso
      @state["result_status"] = report.dig("evaluation", "status")
      @state["restore_status"] = restore_info["status"]
      persist_state!

      report
    end

    def run_preflight!
      transition!("preflight")
      check_res = @doctor.run
      unless check_res["ok"]
        failed = check_res["checks"].reject { |c| c["ok"] }.map { |c| "#{c["name"]}: #{c["error"]}" }
        raise PreflightError, "Preflight failed — #{failed.join("; ")}"
      end
      log("[JitBench] Preflight OK (#{check_res["checks"].size} checks passed).")
    end

    def run_phase!(label, jit_name, prev_boot_id:)
      boot_phase = "boot_#{label}"
      warmup_phase = "warmup_#{label}"
      measure_phase = "measure_#{label}"

      transition!(boot_phase, expected_jit: jit_name)
      assignment = build_assignment(phase: boot_phase, expected_jit: jit_name)
      @store.write_assignment(assignment)
      @assignment_changed = true

      boot_snap = restart_and_wait_for_boot!(
        assignment: assignment,
        expected_jit: jit_name,
        exclude_boot_id: prev_boot_id
      )
      boot_id = boot_snap.fetch("boot_id")
      check_drift!(boot_snap, label)

      @state["current_boot_id"] = boot_id
      persist_state!

      # Warmup window
      transition!(warmup_phase, expected_jit: jit_name, boot_id: boot_id)
      update_assignment_phase!(assignment, warmup_phase)
      warmup_snaps = collect_window!(
        duration_sec: @config.warmup_sec,
        boot_id: boot_id,
        expected_jit: jit_name,
        label: warmup_phase
      )

      # Measurement window
      transition!(measure_phase, expected_jit: jit_name, boot_id: boot_id)
      update_assignment_phase!(assignment, measure_phase)
      measured_snaps = collect_window!(
        duration_sec: @config.duration_sec,
        boot_id: boot_id,
        expected_jit: jit_name,
        label: measure_phase
      )

      first_third, last_third = split_thirds(measured_snaps)
      full_snaps = warmup_snaps + measured_snaps

      {
        "label" => label,
        "jit" => jit_name,
        "boot_id" => boot_id,
        "release_id" => boot_snap["release_id"],
        "warmup" => Reporter.aggregate_snapshots(warmup_snaps),
        "measured" => Reporter.aggregate_snapshots(measured_snaps),
        "measured_first_third" => first_third ? Reporter.aggregate_snapshots(first_third) : nil,
        "measured_last_third" => last_third ? Reporter.aggregate_snapshots(last_third) : nil,
        "full" => Reporter.aggregate_snapshots(full_snaps)
      }
    end

    def restart_and_wait_for_boot!(assignment:, expected_jit:, exclude_boot_id:)
      attempts = 0
      last_error = nil

      while attempts < @config.max_restart_attempts
        check_abort!
        attempts += 1
        @restarter.restart!(assignment: assignment, output: @output)
        deadline = @clock.call + @config.boot_timeout_sec

        while @clock.call <= deadline
          check_abort!
          snap = @store.read_latest_snapshot
          if matching_boot_snapshot?(snap, expected_jit: expected_jit, exclude_boot_id: exclude_boot_id)
            if health_ok?
              log("[JitBench] Verified boot_id=#{snap["boot_id"]} jit=#{snap["active_jit"].upcase} release=#{snap["release_id"]}")
              return snap
            end
          end
          @sleeper.call(@config.poll_interval_sec)
        end

        last_error = "Timed out waiting for boot with expected_jit=#{expected_jit} (attempt #{attempts}/#{@config.max_restart_attempts})"
        log("[JitBench] #{last_error}")
      end

      raise BootTimeoutError, last_error || "Boot timed out"
    end

    def matching_boot_snapshot?(snap, expected_jit:, exclude_boot_id:)
      return false unless snap
      return false unless snap["run_id"] == @run_id
      return false unless snap["active_jit"] == expected_jit
      return false if exclude_boot_id && snap["boot_id"] == exclude_boot_id
      return false unless snap["boot_id"]

      true
    end

    def collect_window!(duration_sec:, boot_id:, expected_jit:, label:)
      return [] if duration_sec <= 0

      seen_seqs = {}
      collected = []
      deadline = @clock.call + duration_sec

      # Request a clean boundary baseline snapshot if running.
      request_flush!(boot_id: boot_id, reason: "start:#{label}")

      while @clock.call < deadline
        check_abort!
        drain_new_snapshots!(boot_id: boot_id, expected_jit: expected_jit, seen_seqs: seen_seqs, collected: collected)
        check_guardrails!(collected, label)

        remaining = deadline - @clock.call
        break if remaining <= 0

        @sleeper.call([@config.poll_interval_sec, remaining].min)
      end

      # Ask the active VM for a final phase-boundary snapshot before changing assignment.
      request_flush!(boot_id: boot_id, reason: "end:#{label}")
      drain_new_snapshots!(boot_id: boot_id, expected_jit: expected_jit, seen_seqs: seen_seqs, collected: collected)
      collected
    end

    def drain_new_snapshots!(boot_id:, expected_jit:, seen_seqs:, collected:)
      snaps = @store.read_snapshots_for(run_id: @run_id, boot_id: boot_id)
      snaps.each do |snap|
        seq = snap["seq"].to_i
        next if seen_seqs[seq]
        # Ignore boot marker snapshot (0 requests, reason=boot) in metric windows.
        seen_seqs[seq] = true
        next if snap["reason"] == "boot"
        next if snap["reason"].to_s.start_with?("command:start:")

        if snap["boot_id"] != boot_id
          # Stale snapshot from a previous VM: ignore.
          next
        end
        if snap["active_jit"] != expected_jit
          raise RuntimeError, "Unexpected JIT switch mid-phase: expected #{expected_jit}, got #{snap["active_jit"]}"
        end
        if @base_release_id && @base_release_id != "unknown" && snap["release_id"] && snap["release_id"] != "unknown" && snap["release_id"] != @base_release_id
          raise RuntimeError, "Release changed mid-run (#{@base_release_id} -> #{snap["release_id"]}); releasing control to deploy"
        end

        collected << snap
      end

      # Check for unexpected VM restart (different boot_id appearing in latest snapshot).
      latest = @store.read_latest_snapshot
      if latest && latest["run_id"] == @run_id && latest["boot_id"] && latest["boot_id"] != boot_id
        raise RuntimeError, "Unexpected VM restart detected during phase (expected boot_id=#{boot_id}, saw #{latest["boot_id"]})"
      end
    end

    def request_flush!(boot_id:, reason:)
      cmd_id = "cmd-#{SecureRandom.hex(4)}"
      @store.write_command(
        "run_id" => @run_id,
        "boot_id" => boot_id,
        "command_id" => cmd_id,
        "action" => "flush",
        "reason" => reason,
        "issued_at" => now_iso
      )
    end

    def check_guardrails!(collected, label)
      return if collected.empty?

      latest = collected.last
      if @config.max_rss_mib && latest["rss_mib"] && latest["rss_mib"].to_f > @config.max_rss_mib
        raise RuntimeError, "RSS guardrail exceeded in #{label}: #{latest["rss_mib"]} MiB > #{@config.max_rss_mib} MiB"
      end

      if @config.max_error_pct && latest["requests"].to_i.positive?
        err_pct = (latest["errors"].to_f / latest["requests"].to_f) * 100.0
        if err_pct > @config.max_error_pct
          raise RuntimeError, format("Error rate guardrail exceeded in %s: %.2f%% > %.2f%%", label, err_pct, @config.max_error_pct)
        end
      end

      if @config.max_p95_ms && latest["histogram"]
        p95 = Histogram.from_h(latest["histogram"]).percentile(95)
        if p95 && p95 > @config.max_p95_ms
          raise RuntimeError, format("p95 guardrail exceeded in %s: %.1fms > %.1fms", label, p95, @config.max_p95_ms)
        end
      end

      unless health_ok?
        raise RuntimeError, "Health check failed during #{label}"
      end
    end

    def check_drift!(boot_snap, label)
      fp = boot_snap["fingerprint"]
      if @base_fingerprint.nil?
        @base_fingerprint = fp
        return
      end
      return unless fp.is_a?(Hash) && @base_fingerprint.is_a?(Hash)

      %w[ruby_version ruby_platform release_id puma_threads_min puma_threads_max web_concurrency cpu_count].each do |key|
        if @base_fingerprint[key] && fp[key] && @base_fingerprint[key] != fp[key]
          @invalid_reasons << "Config drift in #{label} for #{key}: #{@base_fingerprint[key]} -> #{fp[key]}"
        end
      end
    end

    def perform_restore!
      transition!("restore")
      unless @assignment_changed
        @store.clear_assignment!
        @store.clear_command!
        return { "status" => "skipped", "details" => "no assignment was written before failure" }
      end

      # Remove assignment so the next boot starts with the app's normal configuration.
      @store.clear_assignment!
      @store.clear_command!

      restore_assignment = {
        "run_id" => @run_id,
        "phase" => "restore",
        "expected_jit" => @config.original_jit || "original"
      }

      if @config.restart_adapter == "manual"
        @restarter.restart!(assignment: restore_assignment, output: @output)
        return { "status" => "manual_pending", "details" => "assignment cleared; manual restart requested" }
      end

      attempts = 0
      while attempts < @config.max_restart_attempts
        attempts += 1
        begin
          @restarter.restart!(assignment: restore_assignment, output: @output)
          deadline = @clock.call + @config.boot_timeout_sec
          while @clock.call <= deadline
            if health_ok?
              log("[JitBench] Restore confirmed healthy (attempt #{attempts}).")
              return { "status" => "ok", "attempts" => attempts }
            end
            @sleeper.call(@config.poll_interval_sec)
          end
        rescue StandardError => e
          log("[JitBench] Restore attempt #{attempts} failed: #{e.message}")
        end
      end

      log("[JitBench] ERROR: Failed to confirm application restore after #{@config.max_restart_attempts} attempts.")
      { "status" => "failed", "error" => "restore health check not confirmed" }
    end

    def build_report(restore_info)
      phase_a = @phase_data[:a]
      phase_b = @phase_data[:b]

      if phase_a && phase_b
        evaluation = Reporter.evaluate(
          phase_a: phase_a,
          phase_b: phase_b,
          thresholds: @config.thresholds,
          invalid_reasons: @invalid_reasons,
          aborted: @aborted
        )
      else
        status = @aborted ? "aborted" : "invalid_run"
        reasons = @invalid_reasons.empty? ? ["incomplete experiment phases"] : @invalid_reasons
        evaluation = {
          "status" => status,
          "winner" => nil,
          "reasons" => reasons,
          "p95_delta_pct" => nil,
          "rss_delta_pct" => nil,
          "error_delta_pp" => nil
        }
      end

      {
        "schema_version" => Store::SCHEMA_VERSION,
        "run_id" => @run_id,
        "started_at" => @state["started_at"],
        "finished_at" => now_iso,
        "config" => @config.to_h,
        "release_id" => @base_release_id,
        "fingerprint" => @base_fingerprint,
        "phase_a" => phase_a,
        "phase_b" => phase_b,
        "evaluation" => evaluation,
        "restore" => restore_info
      }
    end

    def emit_report(report)
      lines = Reporter.format_summary_lines(report)
      lines.each { |line| log(line) }
    end

    def check_abort!
      abort_data = @store.read_abort
      return unless abort_data

      reason = abort_data["reason"] || "abort command received"
      @store.clear_abort!
      raise AbortedError, reason
    end

    def health_ok?
      return true unless @health_check

      @health_check.check["ok"]
    end

    def split_thirds(snaps)
      return [nil, nil] if snaps.size < 3

      third = snaps.size / 3
      [snaps.first(third), snaps.last(third)]
    end

    def build_assignment(phase:, expected_jit:)
      now = @utc_clock.call
      {
        "schema_version" => Store::SCHEMA_VERSION,
        "run_id" => @run_id,
        "phase" => phase,
        "expected_jit" => expected_jit,
        "original_jit" => @config.original_jit,
        "release_id" => @base_release_id,
        "sample_rate" => @config.sample_rate,
        "flush_interval_sec" => @config.flush_interval_sec,
        "excluded_actions" => @config.excluded_actions,
        "excluded_paths" => @config.excluded_paths,
        "created_at" => now.iso8601(3),
        "expires_at" => (now + @config.computed_assignment_ttl_sec).iso8601(3)
      }
    end

    def update_assignment_phase!(assignment, phase)
      assignment["phase"] = phase
      @store.write_assignment(assignment)
    end

    def initial_state
      {
        "schema_version" => Store::SCHEMA_VERSION,
        "run_id" => @run_id,
        "phase" => "init",
        "order" => @config.order,
        "started_at" => now_iso,
        "updated_at" => now_iso,
        "pid" => Process.pid,
        "restart_adapter" => @config.restart_adapter
      }
    end

    def transition!(phase, expected_jit: nil, boot_id: nil)
      @state["phase"] = phase
      @state["expected_jit"] = expected_jit if expected_jit
      @state["current_boot_id"] = boot_id if boot_id
      @state["updated_at"] = now_iso
      persist_state!
      log("[JitBench] phase=#{phase}#{expected_jit ? " jit=#{expected_jit.upcase}" : ""}")
    end

    def persist_state!
      @store.write_state(@state)
    end

    def stop_conditions_summary
      parts = ["manual abort", "unexpected restart", "release change"]
      parts << "rss>#{@config.max_rss_mib}MiB" if @config.max_rss_mib
      parts << "errors>#{@config.max_error_pct}%" if @config.max_error_pct
      parts << "p95>#{@config.max_p95_ms}ms" if @config.max_p95_ms
      parts << "health check failure" if @health_check
      parts.join(", ")
    end

    def now_iso
      @utc_clock.call.iso8601(3)
    end

    def log(line)
      @output.puts(line)
      @output.flush if @output.respond_to?(:flush)
      if @config.log_file
        FileUtils.mkdir_p(File.dirname(@config.log_file))
        File.open(@config.log_file, "a") { |f| f.puts(line) }
      end
    end
  end
end
