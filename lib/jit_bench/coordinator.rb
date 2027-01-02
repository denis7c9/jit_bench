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
                   output: $stdout,
                   install_signals: true)
      @config = config
      @store = store || Store.new(config.state_dir)
      @restarter = restarter || Restarter.build(config)
      @health_check = health_check || (config.health_url ? HealthCheck.new(url: config.health_url) : nil)
      @doctor = doctor || Doctor.new(config: config, restarter: @restarter, health_check: @health_check)
      @clock = clock
      @utc_clock = utc_clock
      @sleeper = sleeper
      @output = output
      @install_signals = install_signals
      @run_id = "#{@utc_clock.call.strftime("%Y%m%dT%H%M%SZ")}-#{SecureRandom.hex(3)}"
      @state = nil
      @invalid_reasons = []
      @aborted = false
      @abort_reason = nil
      @abort_signal = nil
      @phase_data = {}
      @base_release_id = nil
      @base_fingerprint = nil
      @assignment_changed = false
      @pre_run_boot_id = nil
      @last_experiment_boot_id = nil
      @expected_original_jit = config.original_jit
      @restore_done = false
      @release_changed_to = nil
      @release_unverified = false
      @cursor_seq = 0
      @pending_command = nil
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
        (@config.yjit_mem_size ? "  yjit_mem_size: #{@config.yjit_mem_size} MiB" : nil),
        "  stop conditions: #{stop_conditions_summary}"
      ].compact.join("\n")
    end

    def run!
      return dry_run_result if @config.dry_run

      @store.with_lock do
        with_signal_traps do
          @store.clear_abort!
          execute_locked!
        end
      end
    end

    # Attempts crash recovery for any unfinished previous run under lock.
    def recover!(confirm_manual: false, confirm_run_id: nil)
      @store.with_lock do
        with_signal_traps do
          recover_previous_run_if_needed!(
            standalone: true,
            confirm_manual: confirm_manual,
            confirm_run_id: confirm_run_id
          )
        end
      end
    end

    private

    def dry_run_result
      log(plan_summary)
      log("[JitBench] dry-run complete; no state files modified and no restarts issued.")
      { "dry_run" => true, "run_id" => @run_id, "plan" => plan_summary }
    end

    def with_signal_traps
      return yield unless @install_signals

      prev_int = Signal.trap("INT") { @abort_signal = "signal:INT" }
      prev_term = Signal.trap("TERM") { @abort_signal = "signal:TERM" }
      yield
    ensure
      if @install_signals
        Signal.trap("INT", prev_int) if prev_int
        Signal.trap("TERM", prev_term) if prev_term
      end
    end

    def execute_locked!
      # Recover any interrupted previous run BEFORE overwriting state.json.
      recovery = recover_previous_run_if_needed!
      if recovery && %w[failed manual_pending handed_off_to_deploy].include?(recovery["status"])
        msg = case recovery["status"]
              when "manual_pending"
                hint = manual_confirm_hint(recovery["run_id"], recovery["health_url"])
                "Previous run (#{recovery["run_id"]}) awaits manual restore confirmation; restart the web instance and run: #{hint}"
              when "handed_off_to_deploy"
                "Previous run (#{recovery["run_id"]}) was handed off to deploy; refusing to start a new run automatically"
              else
                "Previous run (#{recovery["run_id"]}) failed to restore: #{recovery["error"]}"
              end
        raise RestoreError, msg
      end

      # Fail closed BEFORE overwriting state.json if live boot.json is still in
      # experiment mode (e.g. after --confirm-manual with the gem disabled).
      pre_beacon = @store.read_boot_beacon
      if pre_beacon && pre_beacon["mode"] && pre_beacon["mode"] != "normal"
        raise PreflightError, "Live boot.json mode is #{pre_beacon["mode"].inspect} (not normal); restart in normal mode (without assignment) before starting a new run"
      end

      @state = initial_state
      safe_persist_state!

      log(plan_summary)
      begin
        run_preflight!
        @base_release_id = @config.release_id || Runtime.release_id
        pre_beacon = @store.read_boot_beacon
        @pre_run_boot_id = pre_beacon&.dig("boot_id")

        # Fail closed BEFORE any assignment write or restart if the live beacon
        # has a missing, unknown, or different release than expected, or is still
        # running in experiment mode.
        if pre_beacon && release_mismatch_or_unverified?(@base_release_id, pre_beacon["release_id"])
          raise PreflightError, "Live boot.json release (#{pre_beacon["release_id"].inspect}) does not match expected release (#{@base_release_id}); refusing to start"
        end
        if pre_beacon && pre_beacon["mode"] && pre_beacon["mode"] != "normal"
          raise PreflightError, "Live boot.json mode is #{pre_beacon["mode"].inspect} (not normal); refusing to start a new run over an unconfirmed experiment VM"
        end

        capture_initial_original_jit!(pre_beacon)
        @state["pre_run_boot_id"] = @pre_run_boot_id if @pre_run_boot_id
        @state["exclude_boot_ids"] = [@pre_run_boot_id].compact.uniq
        @state["health_url"] = @config.health_url if @config.health_url
        safe_persist_state!

        # In automated mode, require a known original JIT BEFORE mutating state
        # or restarting so restore can actually be verified later.
        if @config.restart_adapter == "puma" && (@expected_original_jit.nil? || @expected_original_jit.to_s.empty?)
          raise PreflightError, "original_jit is unknown (no --original-jit and no normal-mode pre-run boot.json); refusing to start automated run"
        end
      rescue StandardError => e
        # No assignment was written and no restart was issued — mark done so
        # subsequent runs do not trigger recovery restarts.
        @state["phase"] = "done"
        @state["finished_at"] = now_iso
        @state["result_status"] = "preflight_failed"
        @state["restore_status"] = "skipped"
        @state["error"] = e.message
        safe_persist_state!
        raise
      end

      jit_a, jit_b = @config.order
      restore_info = nil

      begin
        @phase_data[:a] = run_phase!("A", jit_a, prev_boot_id: nil)
        @phase_data[:b] = run_phase!("B", jit_b, prev_boot_id: @phase_data[:a]["boot_id"])
      rescue AbortedError => e
        @aborted = true
        @abort_reason = e.message
        log("[JitBench] Aborting run: #{e.message}")
      rescue ReleaseChangedError => e
        @invalid_reasons << e.message
        log("[JitBench] Handing off to deploy: #{e.message}")
      rescue StandardError => e
        @invalid_reasons << "#{e.class}: #{e.message}"
        log("[JitBench] Run invalidated: #{e.message}")
      ensure
        restore_info = perform_restore! unless @restore_done
      end

      report = build_report(restore_info)
      safe_write_report(report)
      emit_report(report)

      @state["phase"] = case restore_info["status"]
                        when "failed" then "restore_failed"
                        when "manual_pending" then "restore_pending"
                        else "done"
                        end
      @state["exclude_boot_ids"] = restore_info["exclude_boot_ids"] if restore_info["exclude_boot_ids"]
      @state["finished_at"] = now_iso
      @state["result_status"] = report.dig("evaluation", "status")
      @state["restore_status"] = restore_info["status"]
      begin
        @store.write_state(@state)
      rescue StandardError => e
        hint = manual_confirm_hint(@run_id, @config.health_url)
        log("[JitBench] ERROR: failed to persist final state (#{e.message}). Verify original runtime manually and run: #{hint}")
        raise RestoreError, "Failed to persist final run state (#{@state["phase"]}): #{e.message}"
      end

      report
    end

    def recover_previous_run_if_needed!(standalone: false, confirm_manual: false, confirm_run_id: nil)
      if confirm_manual && @config.restart_adapter != "manual"
        raise ConfigError, "--confirm-manual is only valid with --restart manual"
      end
      if confirm_manual && (confirm_run_id.nil? || confirm_run_id.to_s.strip.empty?)
        raise ConfigError, "--confirm-manual requires --run-id <RUN_ID>"
      end

      prev_state = @store.read_state
      prev_assignment = @store.read_assignment(ignore_corrupt: true)

      if prev_state && prev_assignment &&
         prev_state["run_id"] && prev_assignment["run_id"] &&
         prev_state["run_id"] != prev_assignment["run_id"]
        raise RestoreError, "Conflicting run_id between state.json (#{prev_state["run_id"]}) and assignment.json (#{prev_assignment["run_id"]}); refusing to clear foreign assignment"
      end

      # Never trigger recovery restarts for untouched runs that failed before writing assignment.json.
      if prev_assignment.nil? && prev_state && !prev_state["assignment_written"] && %w[init preflight boot_A].include?(prev_state["phase"])
        raise ConfigError, "No pending manual restore found for run_id=#{confirm_run_id}" if confirm_manual
        return nil
      end

      needs_recovery = (prev_state && (prev_state["phase"] != "done" || prev_state["restore_status"] == "manual_pending")) || !prev_assignment.nil?
      unless needs_recovery
        raise ConfigError, "No pending manual restore found for run_id=#{confirm_run_id}" if confirm_manual
        return nil
      end

      prev_run_id = prev_state&.dig("run_id") || prev_assignment&.dig("run_id") || "unknown"
      prev_release = prev_state&.dig("release_id") || prev_assignment&.dig("release_id")
      prev_boot_id = prev_state&.dig("current_boot_id")
      prev_orig_jit = prev_state&.dig("original_jit") || prev_assignment&.dig("original_jit") || @config.original_jit
      saved_health_url = prev_state&.dig("health_url")
      if saved_health_url && !saved_health_url.to_s.strip.empty? &&
         @config.health_url && !@config.health_url.to_s.strip.empty? &&
         @config.health_url.to_s.strip != saved_health_url.to_s.strip
        raise ConfigError, "--health-url (#{@config.health_url}) does not match saved run health_url (#{saved_health_url}); refusing to override saved health check"
      end
      prev_health_url = (saved_health_url && !saved_health_url.to_s.strip.empty?) ? saved_health_url : @config.health_url
      attempts_used = prev_state&.dig("restore_attempts").to_i
      current_release = @config.release_id || Runtime.release_id
      saved_excludes = (Array(prev_state&.dig("exclude_boot_ids")) + [prev_state&.dig("pre_run_boot_id"), prev_boot_id]).compact.uniq

      if confirm_manual
        if prev_state.nil? || prev_state["run_id"] != confirm_run_id
          raise ConfigError, "--confirm-manual requires matching pending --run-id #{prev_run_id}"
        end
        unless prev_state["phase"] == "restore_pending" && prev_state["restore_status"] == "manual_pending"
          raise ConfigError, "--confirm-manual requires an existing restore_pending state (got phase=#{prev_state["phase"].inspect}, restore_status=#{prev_state["restore_status"].inspect})"
        end
        unless prev_assignment.nil?
          raise ConfigError, "Active assignment.json still exists for run=#{prev_run_id}; run plain recover first before --confirm-manual"
        end
      end

      # Persist a minimal pending state BEFORE deleting an orphan assignment.json so
      # a subsequent run cannot overwrite or bypass recovery.
      if prev_state.nil? && prev_assignment
        prev_state = {
          "schema_version" => Store::SCHEMA_VERSION,
          "run_id" => prev_run_id,
          "phase" => "restore_pending",
          "restore_status" => "manual_pending",
          "release_id" => prev_release,
          "original_jit" => prev_orig_jit,
          "health_url" => prev_health_url,
          "assignment_written" => true,
          "exclude_boot_ids" => saved_excludes,
          "started_at" => prev_assignment["created_at"] || now_iso,
          "updated_at" => now_iso,
          "restore_attempts" => 0
        }
        @store.write_state(prev_state)
      end

      log("[JitBench] Recovering unfinished previous run=#{prev_run_id} (phase=#{prev_state&.dig("phase") || "unknown"}, attempts_used=#{attempts_used})")

      # Always clear ONLY the previous run's assignment/command first.
      @store.clear_assignment!(run_id: prev_run_id == "unknown" ? nil : prev_run_id)
      @store.clear_command!(run_id: prev_run_id == "unknown" ? nil : prev_run_id)

      # Release check before ANY recovery restart:
      # Distinguish absent beacon from a present beacon with missing/unknown release_id.
      beacon = @store.read_boot_beacon
      observed_release = beacon ? beacon["release_id"] : current_release
      if (block = restore_release_blocker(run_id: prev_run_id, expected_release: prev_release, beacon: beacon, observed_release: observed_release, attempts: attempts_used, context: "recovery"))
        block["run_id"] = prev_run_id
        finalize_recovered_state(prev_state, block, attempts_used)
        return block
      end

      if @config.restart_adapter == "manual"
        if confirm_manual
          unless effective_health_ok?(prev_health_url)
            hint = manual_confirm_hint(prev_run_id, prev_health_url)
            info = {
              "run_id" => prev_run_id,
              "status" => "manual_pending",
              "health_url" => prev_health_url,
              "exclude_boot_ids" => saved_excludes,
              "details" => "health check failed; manual restore remains pending (#{hint})"
            }
            finalize_recovered_state(prev_state, info, attempts_used)
            return info
          end
          info = {
            "run_id" => prev_run_id,
            "status" => "ok",
            "manual_confirmed_at" => now_iso,
            "details" => "manual restore confirmed by operator"
          }
          finalize_recovered_state(prev_state, info, attempts_used)
          return info
        end

        if prev_orig_jit && !prev_orig_jit.to_s.empty? &&
           fresh_restore_beacon?(beacon, prev_state["started_at"]) &&
           valid_restore_beacon?(beacon, exclude_boot_ids: saved_excludes, expected_jit: prev_orig_jit, expected_release: prev_release) &&
           effective_health_ok?(prev_health_url)
          log("[JitBench] Manual restore confirmed via boot.json: boot_id=#{beacon["boot_id"]} jit=#{beacon["active_jit"].to_s.upcase}.")
          info = {
            "run_id" => prev_run_id,
            "status" => "ok",
            "boot_id" => beacon["boot_id"],
            "active_jit" => beacon["active_jit"],
            "details" => "manual restore confirmed via boot.json"
          }
          finalize_recovered_state(prev_state, info, attempts_used)
          return info
        end

        next_excludes = saved_excludes.dup
        next_excludes << beacon["boot_id"] if beacon && beacon["boot_id"] && beacon["mode"] != "normal"
        next_excludes.uniq!
        hint = manual_confirm_hint(prev_run_id, prev_health_url)
        restore_assignment = { "run_id" => prev_run_id, "phase" => "restore", "expected_jit" => prev_orig_jit || "original" }
        info = {
          "run_id" => prev_run_id,
          "status" => "manual_pending",
          "health_url" => prev_health_url,
          "exclude_boot_ids" => next_excludes,
          "details" => "cleared stale assignment; manual restart requested (confirm with: #{hint})"
        }
        finalize_recovered_state(prev_state, info, attempts_used)
        @restarter.restart!(assignment: restore_assignment, output: @output)
        return info
      end

      remaining = @config.max_restart_attempts - attempts_used
      if remaining <= 0
        info = {
          "run_id" => prev_run_id,
          "status" => "failed",
          "error" => "recovery restart attempt limit reached (#{attempts_used}/#{@config.max_restart_attempts})"
        }
        finalize_recovered_state(prev_state, info, attempts_used)
        return info
      end

      info = execute_verified_restore(
        run_id: prev_run_id,
        expected_release: prev_release,
        expected_jit: prev_orig_jit,
        exclude_boot_ids: [prev_boot_id, beacon&.dig("boot_id")].compact.uniq,
        max_attempts: remaining,
        attempts_offset: attempts_used,
        health_url: prev_health_url,
        on_attempt: ->(total) {
          if prev_state
            prev_state["phase"] = "restore"
            prev_state["restore_attempts"] = total
            prev_state["updated_at"] = now_iso
            @store.write_state(prev_state)
          end
        }
      )
      info["run_id"] = prev_run_id
      finalize_recovered_state(prev_state, info, info["attempts"] || attempts_used)
      info
    end

    def finalize_recovered_state(prev_state, info, attempts)
      return unless prev_state

      prev_state["phase"] = case info["status"]
                            when "failed" then "restore_failed"
                            when "manual_pending" then "restore_pending"
                            else "done"
                            end
      prev_state["restore_status"] = info["status"]
      prev_state["restore_attempts"] = attempts
      prev_state["health_url"] = info["health_url"] if info["health_url"]
      prev_state["exclude_boot_ids"] = info["exclude_boot_ids"] if info["exclude_boot_ids"]
      prev_state["manual_confirmed_at"] = info["manual_confirmed_at"] if info["manual_confirmed_at"]
      prev_state["recovered_at"] = now_iso
      prev_state["updated_at"] = now_iso
      @store.write_state(prev_state)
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

    def capture_initial_original_jit!(beacon = nil)
      return if @expected_original_jit

      beacon ||= @store.read_boot_beacon
      if beacon && beacon["mode"] == "normal" && beacon["active_jit"]
        @expected_original_jit = beacon["active_jit"]
        @state["original_jit"] = @expected_original_jit
        safe_persist_state!
      end
    end

    def run_phase!(label, jit_name, prev_boot_id:)
      boot_phase = "boot_#{label}"
      warmup_phase = "warmup_#{label}"
      measure_phase = "measure_#{label}"

      @cursor_seq = 0
      @pending_command = nil

      transition!(boot_phase, expected_jit: jit_name)
      assignment = build_assignment(phase: boot_phase, expected_jit: jit_name)
      @store.write_assignment(assignment)
      @assignment_changed = true
      @state["assignment_written"] = true
      @state["release_id"] = @base_release_id
      @state["original_jit"] = @expected_original_jit
      safe_persist_state!

      boot_snap = restart_and_wait_for_boot!(
        assignment: assignment,
        expected_jit: jit_name,
        exclude_boot_id: prev_boot_id
      )
      boot_id = boot_snap.fetch("boot_id")
      @last_experiment_boot_id = boot_id
      @cursor_seq = boot_snap["seq"].to_i
      check_drift!(boot_snap, label)

      @state["current_boot_id"] = boot_id
      @state["release_id"] = @base_release_id
      @state["original_jit"] = @expected_original_jit
      safe_persist_state!

      # Warmup window (ends with an acknowledged boundary flush included in warmup_snaps)
      warmup_snaps = []
      if @config.warmup_sec.positive?
        transition!(warmup_phase, expected_jit: jit_name, boot_id: boot_id)
        update_assignment_phase!(assignment, warmup_phase)
        warmup_snaps = collect_window!(
          duration_sec: @config.warmup_sec,
          boot_id: boot_id,
          expected_jit: jit_name,
          label: warmup_phase,
          require_coverage: false
        )
      else
        # Zero warmup: flush boot-time events into a discarded boundary before measure starts.
        issue_and_wait_flush!(
          boot_id: boot_id,
          expected_jit: jit_name,
          reason: "start:#{measure_phase}",
          collect_into: nil,
          label: measure_phase
        )
      end

      # Measurement window (starts strictly AFTER warmup's acked boundary seq)
      transition!(measure_phase, expected_jit: jit_name, boot_id: boot_id)
      update_assignment_phase!(assignment, measure_phase)
      measured_snaps = collect_window!(
        duration_sec: @config.duration_sec,
        boot_id: boot_id,
        expected_jit: jit_name,
        label: measure_phase,
        require_coverage: true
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
        check_boot_sources_for_release_change!
        attempts += 1
        @restarter.restart!(assignment: assignment, output: @output)
        deadline = @clock.call + @config.boot_timeout_sec

        while @clock.call <= deadline
          check_abort!
          # Validate and consume the exact same latest.json snapshot (single read per iteration).
          snap = check_boot_sources_for_release_change!
          if snap && snap["run_id"] == @run_id
            if matching_boot_snapshot?(snap, expected_jit: expected_jit, exclude_boot_id: exclude_boot_id)
              if health_ok?
                log("[JitBench] Verified boot_id=#{snap["boot_id"]} jit=#{snap["active_jit"].upcase} release=#{snap["release_id"]}")
                return snap
              end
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

    def collect_window!(duration_sec:, boot_id:, expected_jit:, label:, require_coverage:)
      return [] if duration_sec <= 0

      collected = []
      deadline = @clock.call + duration_sec
      last_heartbeat_mono = @clock.call

      while @clock.call < deadline
        check_abort!
        check_boot_beacon_for_release_change!
        unless health_ok?
          raise RuntimeError, "Health check failed during #{label}"
        end

        new_snaps = drain_new_snapshots!(boot_id: boot_id, expected_jit: expected_jit, label: label)
        unless new_snaps.empty?
          new_snaps.each { |snap| check_snapshot_guardrails!(snap, label) }
          collected.concat(new_snaps)
          last_heartbeat_mono = @clock.call
        end

        check_heartbeat_freshness!(last_heartbeat_mono, collected.last, label)

        remaining = deadline - @clock.call
        break if remaining <= 0

        @sleeper.call([@config.poll_interval_sec, remaining].min)
      end

      # Issue final phase-boundary flush and wait for explicit command_id ack.
      issue_and_wait_flush!(
        boot_id: boot_id,
        expected_jit: expected_jit,
        reason: "end:#{label}",
        collect_into: collected,
        label: label
      )

      if require_coverage
        covered_sec = collected.sum { |s| s["duration_sec"].to_f }
        min_required = duration_sec * @config.min_coverage_ratio
        if covered_sec < min_required
          raise RuntimeError, format("Incomplete measurement window %s: covered %.1fs < %.1fs required (%.0f%%)", label, covered_sec, min_required, @config.min_coverage_ratio * 100.0)
        end
      end

      collected
    end

    # Writes a flush command (never overwriting an unacknowledged command) and
    # waits until a snapshot with matching run_id, boot_id, and command_id arrives
    # or command_timeout_sec expires.
    def issue_and_wait_flush!(boot_id:, expected_jit:, reason:, collect_into:, label:)
      if @pending_command
        raise BoundaryTimeoutError, "Cannot issue flush '#{reason}' while command #{@pending_command} is still unacknowledged"
      end

      cmd_id = "cmd-#{SecureRandom.hex(6)}"
      @pending_command = cmd_id
      @store.write_command(
        "run_id" => @run_id,
        "boot_id" => boot_id,
        "command_id" => cmd_id,
        "action" => "flush",
        "reason" => reason,
        "issued_at" => now_iso
      )

      deadline = @clock.call + @config.command_timeout_sec
      acked = false

      while @clock.call <= deadline
        check_abort!
        check_boot_beacon_for_release_change!

        # Stop advancing @cursor_seq right at the acked command_id so any
        # subsequent interval snapshots stay intact for the next window!
        new_snaps = drain_new_snapshots!(boot_id: boot_id, expected_jit: expected_jit, label: label, stop_at_command_id: cmd_id)
        new_snaps.each do |snap|
          check_snapshot_guardrails!(snap, label) if collect_into
          collect_into << snap if collect_into
          if snap["command_id"] == cmd_id
            acked = true
            break
          end
        end
        break if acked

        @sleeper.call([@config.poll_interval_sec, 0.5].min)
      end

      unless acked
        raise BoundaryTimeoutError, "Timed out waiting for flush ack command_id=#{cmd_id} (#{reason}) after #{@config.command_timeout_sec}s"
      end

      @store.clear_command!(run_id: @run_id, command_id: cmd_id)
      @pending_command = nil
    end

    # Reads only snapshots with seq > @cursor_seq (O(1) JSON probes per poll),
    # enforces contiguous sequence numbers, active JIT, release match, and
    # rejects unexpected stop/expiry or VM restarts.
    # When stop_at_command_id is provided, stops advancing @cursor_seq right at
    # that snapshot so later snapshots remain unread for the next window.
    def drain_new_snapshots!(boot_id:, expected_jit:, label:, stop_at_command_id: nil)
      new_snaps = @store.read_snapshots_after(run_id: @run_id, boot_id: boot_id, after_seq: @cursor_seq)
      accepted = []

      new_snaps.each do |snap|
        seq = snap["seq"].to_i
        expected_seq = @cursor_seq + 1
        if seq > expected_seq
          raise RuntimeError, "Snapshot sequence gap in #{label}: expected seq=#{expected_seq}, got seq=#{seq}"
        end

        @cursor_seq = seq
        next if snap["reason"] == "boot"

        if snap["boot_id"] != boot_id
          raise RuntimeError, "Snapshot boot_id mismatch in #{label}: expected #{boot_id}, got #{snap["boot_id"]}"
        end
        if snap["active_jit"] != expected_jit
          raise RuntimeError, "Unexpected JIT switch in #{label}: expected #{expected_jit}, got #{snap["active_jit"]}"
        end
        if release_mismatch_or_unverified?(@base_release_id, snap["release_id"])
          record_release_violation!(snap["release_id"])
        end
        if snap["stopped"] == true || snap["reason"] == "expired"
          raise RuntimeError, "Collector stopped/expired during #{label} (reason=#{snap["reason"]})"
        end

        accepted << snap
        break if stop_at_command_id && snap["command_id"] == stop_at_command_id
      end

      # Detect unexpected VM restart (different boot_id appearing in latest snapshot).
      latest = @store.read_latest_snapshot
      if latest && latest["run_id"] == @run_id && latest["boot_id"] && latest["boot_id"] != boot_id
        if release_mismatch_or_unverified?(@base_release_id, latest["release_id"])
          record_release_violation!(latest["release_id"])
        end
        raise RuntimeError, "Unexpected VM restart detected during #{label} (expected boot_id=#{boot_id}, saw #{latest["boot_id"]})"
      end

      accepted
    end

    def check_heartbeat_freshness!(last_heartbeat_mono, latest_snap, label)
      if (@clock.call - last_heartbeat_mono) > @config.heartbeat_timeout_sec
        raise RuntimeError, "Stale heartbeat during #{label} (no new snapshots for > #{@config.heartbeat_timeout_sec}s)"
      end

      if latest_snap && latest_snap["heartbeat_at"]
        hb = Time.iso8601(latest_snap["heartbeat_at"].to_s)
        if (@utc_clock.call - hb) > @config.heartbeat_timeout_sec
          raise RuntimeError, "Stale heartbeat timestamp during #{label}: #{latest_snap["heartbeat_at"]}"
        end
      end
    rescue ArgumentError
      nil
    end

    def check_boot_sources_for_release_change!
      check_boot_beacon_for_release_change!
      check_latest_snapshot_for_release_change!
    end

    def check_latest_snapshot_for_release_change!
      snap = @store.read_latest_snapshot
      if snap && snap["run_id"] == @run_id && release_mismatch_or_unverified?(@base_release_id, snap["release_id"])
        record_release_violation!(snap["release_id"])
      end
      snap
    end

    def check_boot_beacon_for_release_change!
      beacon = @store.read_boot_beacon
      return unless beacon
      return unless release_mismatch_or_unverified?(@base_release_id, beacon["release_id"])

      record_release_violation!(beacon["release_id"])
    end

    def record_release_violation!(actual_release)
      if release_unverified?(@base_release_id, actual_release)
        @release_changed_to = actual_release.to_s.strip.empty? ? "unknown" : actual_release
        @release_unverified = true
        raise ReleaseChangedError, "release unverified (#{@base_release_id} -> #{actual_release.inspect}); stopping without restart"
      else
        @release_changed_to = actual_release
        @release_unverified = false
        raise ReleaseChangedError, "release changed (#{@base_release_id} -> #{actual_release}); handing off to deploy"
      end
    end

    def check_guardrails!(collected, label)
      collected.each { |snap| check_snapshot_guardrails!(snap, label) }
    end

    def check_snapshot_guardrails!(snap, label)
      return unless snap

      if @config.max_rss_mib && snap["rss_mib"] && snap["rss_mib"].to_f > @config.max_rss_mib
        raise RuntimeError, "RSS guardrail exceeded in #{label}: #{snap["rss_mib"]} MiB > #{@config.max_rss_mib} MiB"
      end

      if @config.max_error_pct && snap["requests"].to_i.positive?
        err_pct = (snap["errors"].to_f / snap["requests"].to_f) * 100.0
        if err_pct > @config.max_error_pct
          raise RuntimeError, format("Error rate guardrail exceeded in %s: %.2f%% > %.2f%%", label, err_pct, @config.max_error_pct)
        end
      end

      if @config.max_p95_ms && snap["histogram"]
        p95 = Histogram.from_h(snap["histogram"]).percentile_result(95)
        if p95 == :overflow
          raise RuntimeError, format("p95 guardrail exceeded in %s: overflow (> %.0fms) > %.1fms", label, Histogram::MAX_VALUE, @config.max_p95_ms)
        elsif p95.is_a?(Numeric) && p95 > @config.max_p95_ms
          raise RuntimeError, format("p95 guardrail exceeded in %s: %.1fms > %.1fms", label, p95, @config.max_p95_ms)
        end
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
      @restore_done = true
      transition!("restore")

      # Always clear ONLY this run's assignment/command files.
      @store.clear_assignment!(run_id: @run_id)
      @store.clear_command!(run_id: @run_id)

      unless @assignment_changed
        return { "status" => "skipped", "details" => "no assignment was written before failure" }
      end

      # Never restart a new or unverified release that appeared mid-run.
      if @release_changed_to
        if @release_unverified
          return {
            "status" => "failed",
            "attempts" => 0,
            "error" => "release unverified (#{@base_release_id} -> #{@release_changed_to}); did not restart unverified VM"
          }
        end
        return {
          "status" => "handed_off_to_deploy",
          "details" => "release changed #{@base_release_id} -> #{@release_changed_to}; did not restart new release"
        }
      end

      beacon = @store.read_boot_beacon
      if (block = restore_release_blocker(run_id: @run_id, expected_release: @base_release_id, beacon: beacon, attempts: 0, context: "before restore"))
        return block
      end

      if @config.restart_adapter == "manual"
        pre_restore_boot_id = beacon&.dig("boot_id")
        exclude_boot_ids = [@pre_run_boot_id, @last_experiment_boot_id, pre_restore_boot_id].compact.uniq
        restore_assignment = { "run_id" => @run_id, "phase" => "restore", "expected_jit" => @expected_original_jit || "original" }
        hint = manual_confirm_hint(@run_id, @config.health_url)

        # Persist critical pending restore state BEFORE asking for manual restart.
        @state["phase"] = "restore_pending"
        @state["restore_status"] = "manual_pending"
        @state["exclude_boot_ids"] = exclude_boot_ids
        @state["health_url"] = @config.health_url if @config.health_url
        @state["updated_at"] = now_iso
        state_err = nil
        begin
          @store.write_state(@state)
        rescue StandardError => e
          state_err = e
          log("[JitBench] ERROR: failed to persist restore_pending state BEFORE manual restart prompt: #{e.message}")
        end

        @restarter.restart!(assignment: restore_assignment, output: @output)
        if state_err
          log("[JitBench] EMERGENCY RESTORE REQUIRED: restore original runtime manually (RUBYOPT/config) and verify health. State error: #{state_err.message}")
          return {
            "status" => "failed",
            "health_url" => @config.health_url,
            "exclude_boot_ids" => exclude_boot_ids,
            "error" => "failed to persist manual_pending state: #{state_err.message}"
          }
        end

        return {
          "status" => "manual_pending",
          "health_url" => @config.health_url,
          "exclude_boot_ids" => exclude_boot_ids,
          "details" => "assignment cleared; manual restart requested (confirm with: #{hint})"
        }
      end

      pre_restore_boot_id = @store.read_boot_beacon&.dig("boot_id")
      execute_verified_restore(
        run_id: @run_id,
        expected_release: @base_release_id,
        expected_jit: @expected_original_jit,
        exclude_boot_ids: [@pre_run_boot_id, @last_experiment_boot_id, pre_restore_boot_id].compact.uniq,
        max_attempts: @config.max_restart_attempts,
        attempts_offset: 0,
        on_attempt: ->(total) {
          @state["restore_attempts"] = total
          safe_persist_state!
        }
      )
    end

    # Verifies restore strictly:
    #   1. Expected original JIT must be known (explicit --original-jit or pre-run normal beacon).
    #   2. A NEW boot_id must appear in boot.json (not pre-run, experiment, or pre-restore VM).
    #   3. mode must be "normal" (assignment no longer active).
    #   4. active_jit must match expected_jit.
    #   5. release_id must match expected_release (else hand off to deploy WITHOUT restarting!).
    #   6. health_check must pass (when configured).
    def execute_verified_restore(run_id:, expected_release:, expected_jit:, exclude_boot_ids:,
                                 max_attempts:, attempts_offset: 0, on_attempt: nil, health_url: @config.health_url)
      if expected_jit.nil? || expected_jit.to_s.empty?
        log("[JitBench] ERROR: Cannot verify restore because original_jit is unknown (pass --original-jit or emit pre-run boot.json).")
        return {
          "status" => "failed",
          "attempts" => attempts_offset,
          "error" => "original_jit is unknown; cannot verify restored JIT"
        }
      end

      restore_assignment = { "run_id" => run_id, "phase" => "restore", "expected_jit" => expected_jit }
      attempts = 0

      while attempts < max_attempts
        # Recheck boot beacon AND same-run latest snapshot BEFORE every restart
        # (including after RestartError timeouts) so a new or unverified VM is never restarted.
        pre_beacon = @store.read_boot_beacon
        if (block = restore_release_blocker(run_id: run_id, expected_release: expected_release, beacon: pre_beacon, attempts: attempts_offset + attempts, context: "before restore retry"))
          return block
        end

        attempts += 1
        on_attempt&.call(attempts_offset + attempts)

        begin
          @restarter.restart!(assignment: restore_assignment, output: @output)
          deadline = @clock.call + @config.boot_timeout_sec

          while @clock.call <= deadline
            beacon = @store.read_boot_beacon
            if (block = restore_release_blocker(run_id: run_id, expected_release: expected_release, beacon: beacon, attempts: attempts_offset + attempts, context: "during restore"))
              return block
            end

            if valid_restore_beacon?(beacon, exclude_boot_ids: exclude_boot_ids, expected_jit: expected_jit, expected_release: expected_release) && effective_health_ok?(health_url)
              log("[JitBench] Restore confirmed: boot_id=#{beacon["boot_id"]} jit=#{beacon["active_jit"].to_s.upcase} (attempt #{attempts}).")
              return {
                "status" => "ok",
                "attempts" => attempts_offset + attempts,
                "boot_id" => beacon["boot_id"],
                "active_jit" => beacon["active_jit"]
              }
            end

            @sleeper.call(@config.poll_interval_sec)
          end
        rescue StandardError => e
          log("[JitBench] Restore attempt #{attempts_offset + attempts} failed: #{e.message}")
        end
      end

      log("[JitBench] ERROR: Failed to confirm restored VM/JIT after #{attempts_offset + attempts} attempts.")
      {
        "status" => "failed",
        "attempts" => attempts_offset + attempts,
        "error" => "did not observe new normal-mode boot beacon matching expected JIT and health check"
      }
    end

    def valid_restore_beacon?(beacon, exclude_boot_ids:, expected_jit:, expected_release:)
      return false unless beacon.is_a?(Hash)
      return false unless beacon["boot_id"]
      return false if exclude_boot_ids && exclude_boot_ids.include?(beacon["boot_id"])
      return false unless beacon["mode"] == "normal"
      return false if expected_jit && beacon["active_jit"] != expected_jit
      if expected_release && expected_release != "unknown"
        return false unless beacon["release_id"] == expected_release
      end

      true
    end

    # Returns a terminal blocker hash if a present boot.json or same-run latest.json
    # shows a different or unverified (missing/unknown) release_id when expected_release is known.
    def restore_release_blocker(run_id:, expected_release:, beacon:, attempts:, context:, observed_release: :from_beacon)
      actual = observed_release == :from_beacon ? beacon&.dig("release_id") : observed_release

      # Also inspect same-run latest.json in case boot.json lagged behind a new VM.
      latest = @store.read_latest_snapshot
      if latest && latest["run_id"] == run_id && release_mismatch_or_unverified?(expected_release, latest["release_id"])
        if release_unverified?(expected_release, latest["release_id"])
          log("[JitBench] ERROR: Snapshot reported unknown/missing release_id (expected #{expected_release}) #{context}; refusing restart.")
          return {
            "status" => "failed",
            "attempts" => attempts,
            "error" => "snapshot reported unknown/missing release_id (expected #{expected_release}) #{context}; refused restart"
          }
        end
        return {
          "status" => "handed_off_to_deploy",
          "details" => "release changed #{expected_release} -> #{latest["release_id"]} #{context}; did not restart new release"
        }
      end

      if beacon
        if release_unverified?(expected_release, actual)
          log("[JitBench] ERROR: boot.json reported unknown/missing release_id (expected #{expected_release}) #{context}; refusing restart.")
          return {
            "status" => "failed",
            "attempts" => attempts,
            "error" => "boot.json reported unknown/missing release_id (expected #{expected_release}) #{context}; refused restart"
          }
        end
        if release_differs?(expected_release, actual)
          return {
            "status" => "handed_off_to_deploy",
            "details" => "release changed #{expected_release} -> #{actual} #{context}; did not restart new release"
          }
        end
      elsif release_differs?(expected_release, actual)
        return {
          "status" => "handed_off_to_deploy",
          "details" => "release changed #{expected_release} -> #{actual} #{context}; did not restart new release"
        }
      end

      nil
    end

    def release_differs?(expected, actual)
      exp = expected.to_s.strip
      act = actual.to_s.strip
      return false if exp.empty? || act.empty?
      return false if exp == "unknown" || act == "unknown"

      exp != act
    end

    def release_unverified?(expected, actual)
      exp = expected.to_s.strip
      return false if exp.empty? || exp == "unknown"

      act = actual.to_s.strip
      act.empty? || act == "unknown"
    end

    def release_mismatch_or_unverified?(expected, actual)
      release_differs?(expected, actual) || release_unverified?(expected, actual)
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
        evaluation["reasons"] = [@abort_reason] if @aborted && @abort_reason
      else
        status = @aborted ? "aborted" : "invalid_run"
        reasons =
          if @aborted && @abort_reason
            [@abort_reason]
          elsif @invalid_reasons.empty?
            ["incomplete experiment phases"]
          else
            @invalid_reasons
          end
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
        "started_at" => @state&.dig("started_at"),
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
      Reporter.format_summary_lines(report).each { |line| log(line) }
    end

    def check_abort!
      if @abort_signal
        reason = @abort_signal
        @abort_signal = nil
        raise AbortedError, reason
      end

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

    def effective_health_ok?(health_url)
      if health_url && !health_url.to_s.strip.empty?
        if @health_check && @config.health_url && @config.health_url.to_s.strip == health_url.to_s.strip
          return @health_check.check["ok"]
        end
        return HealthCheck.new(url: health_url).check["ok"]
      end
      return @health_check.check["ok"] if @health_check

      true
    end

    def fresh_restore_beacon?(beacon, started_at)
      return false unless beacon.is_a?(Hash) && beacon["booted_at"] && started_at

      Time.iso8601(beacon["booted_at"].to_s) > Time.iso8601(started_at.to_s)
    rescue ArgumentError
      false
    end

    def manual_confirm_hint(run_id, health_url = @config.health_url)
      parts = ["jit_bench recover --state-dir #{@store.dir} --restart manual"]
      parts << "--health-url #{health_url}" if health_url && !health_url.to_s.strip.empty?
      parts << "--confirm-manual --run-id #{run_id}"
      parts.join(" ")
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
        "original_jit" => @expected_original_jit,
        "release_id" => @base_release_id,
        "sample_rate" => @config.sample_rate,
        "flush_interval_sec" => @config.flush_interval_sec,
        "excluded_actions" => @config.excluded_actions,
        "excluded_paths" => @config.excluded_paths,
        "created_at" => now.iso8601(3),
        "expires_at" => (now + @config.computed_assignment_ttl_sec).iso8601(3)
      }.tap do |h|
        h["yjit_mem_size"] = @config.yjit_mem_size if @config.yjit_mem_size
      end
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
        "restart_adapter" => @config.restart_adapter,
        "assignment_written" => false,
        "restore_attempts" => 0
      }
    end

    def transition!(phase, expected_jit: nil, boot_id: nil)
      @state["phase"] = phase
      @state["expected_jit"] = expected_jit if expected_jit
      @state["current_boot_id"] = boot_id if boot_id
      @state["updated_at"] = now_iso
      safe_persist_state!
      log("[JitBench] phase=#{phase}#{expected_jit ? " jit=#{expected_jit.upcase}" : ""}")
    end

    def safe_persist_state!
      @store.write_state(@state)
    rescue StandardError => e
      log("[JitBench] WARN: failed to persist state: #{e.message}")
    end

    def safe_write_report(report)
      @store.write_report(report)
    rescue StandardError => e
      log("[JitBench] WARN: failed to persist report: #{e.message}")
    end

    def stop_conditions_summary
      parts = ["manual abort", "INT/TERM", "unexpected restart", "release change"]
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
      begin
        @output.puts(line)
        @output.flush if @output.respond_to?(:flush)
      rescue SystemCallError, IOError
        nil
      end

      if @config.log_file
        begin
          FileUtils.mkdir_p(File.dirname(@config.log_file))
          File.open(@config.log_file, "a") { |f| f.puts(line) }
        rescue SystemCallError, IOError
          nil
        end
      end
    end
  end
end
