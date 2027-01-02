# frozen_string_literal: true

require "json"
require "optparse"
require "time"

module JitBench
  class CLI
    COMMANDS = %w[doctor run status abort report recover version help].freeze

    def initialize(argv = ARGV, stdout: $stdout, stderr: $stderr)
      @argv = argv.dup
      @stdout = stdout
      @stderr = stderr
    end

    def start
      cmd = @argv.shift || "help"
      case cmd
      when "doctor" then cmd_doctor
      when "run" then cmd_run
      when "status" then cmd_status
      when "abort" then cmd_abort
      when "report" then cmd_report
      when "recover" then cmd_recover
      when "version", "-v", "--version"
        @stdout.puts "jit_bench #{JitBench::VERSION}"
        0
      when "help", "-h", "--help"
        print_help
        0
      else
        @stderr.puts "Unknown command: #{cmd}"
        print_help(@stderr)
        2
      end
    rescue ConfigError, PreflightError => e
      @stderr.puts "Error: #{e.message}"
      2
    rescue LockError => e
      @stderr.puts "Error: #{e.message}"
      3
    rescue RestoreError => e
      @stderr.puts "Restore Error: #{e.message}"
      4
    rescue JitBench::Error => e
      @stderr.puts "Error: #{e.message}"
      1
    end

    private

    def cmd_doctor
      opts = { json: false }
      attrs = {}
      parser = OptionParser.new do |o|
        o.banner = "Usage: jit_bench doctor [options]"
        o.on("--state-dir DIR", "Isolated state directory") { |v| attrs[:state_dir] = v }
        o.on("--state-file PATH", "Puma state file") { |v| attrs[:state_file] = v; attrs[:restart_adapter] = "puma" }
        o.on("--restart ADAPTER", "Restart adapter (manual, puma)") { |v| attrs[:restart_adapter] = v }
        o.on("--order ORDER", "JIT order (yjit,zjit | zjit,yjit | yjit,yjit)") { |v| attrs[:order] = v }
        o.on("--health-url URL", "HTTP health check URL") { |v| attrs[:health_url] = v }
        o.on("--ruby BIN", "Ruby binary to probe") { |v| attrs[:ruby_bin] = v }
        o.on("--release ID", "Expected release identifier") { |v| attrs[:release_id] = v }
        o.on("--yjit-mem-size MiB", Integer, "YJIT exec_mem_size limit in MiB for YJIT probe") { |v| attrs[:yjit_mem_size] = v }
        o.on("--json", "Output JSON") { opts[:json] = true }
      end
      parser.parse!(@argv)

      config = Config.new(attrs)
      report = Doctor.new(config: config).run
      if opts[:json]
        @stdout.puts JSON.pretty_generate(report)
      else
        @stdout.puts Doctor.format_report(report)
      end
      report["ok"] ? 0 : 1
    end

    def cmd_run
      attrs = {}
      parser = OptionParser.new do |o|
        o.banner = "Usage: jit_bench run [options]"
        o.on("--mode MODE", "Preset: quick, standard, deep") { |v| attrs[:mode] = v }
        o.on("--warmup DUR", "Warmup duration with unit (e.g. 0s, 15m, 30m)") { |v| attrs[:warmup_sec] = v }
        o.on("--duration DUR", "Measured duration per JIT with unit (e.g. 90m, 2h)") { |v| attrs[:duration_sec] = v }
        o.on("--order ORDER", "JIT order: yjit,zjit | zjit,yjit | yjit,yjit | zjit,zjit") { |v| attrs[:order] = v }
        o.on("--restart ADAPTER", "Restart adapter: manual (default) or puma") { |v| attrs[:restart_adapter] = v }
        o.on("--state-file PATH", "Puma state file (required for --restart puma)") { |v| attrs[:state_file] = v }
        o.on("--state-dir DIR", "Isolated state directory") { |v| attrs[:state_dir] = v }
        o.on("--health-url URL", "HTTP health check URL") { |v| attrs[:health_url] = v }
        o.on("--sample RATE", "Histogram sample rate (e.g. 100%, 10%, 0.1)") { |v| attrs[:sample_rate] = v }
        o.on("--log-file PATH", "Append [JitBench] output to log file") { |v| attrs[:log_file] = v }
        o.on("--ruby BIN", "Ruby binary to probe") { |v| attrs[:ruby_bin] = v }
        o.on("--release ID", "Release identifier") { |v| attrs[:release_id] = v }
        o.on("--original-jit JIT", "Original JIT name for restore label") { |v| attrs[:original_jit] = v }
        o.on("--yjit-mem-size MiB", Integer, "YJIT exec_mem_size limit in MiB during YJIT phase") { |v| attrs[:yjit_mem_size] = v }
        o.on("--boot-timeout DUR", "Timeout waiting for new VM boot (e.g. 120s, 3m)") { |v| attrs[:boot_timeout_sec] = v }
        o.on("--command-timeout DUR", "Timeout waiting for boundary flush ack (e.g. 30s)") { |v| attrs[:command_timeout_sec] = v }
        o.on("--heartbeat-timeout DUR", "Timeout for stale collector heartbeats (e.g. 180s)") { |v| attrs[:heartbeat_timeout_sec] = v }
        o.on("--min-coverage RATIO", Float, "Min window time coverage ratio in (0, 1]") { |v| attrs[:min_coverage_ratio] = v }
        o.on("--flush-interval SEC", Float, "Collector flush interval seconds") { |v| attrs[:flush_interval_sec] = v }
        o.on("--poll-interval SEC", Float, "Coordinator poll interval seconds") { |v| attrs[:poll_interval_sec] = v }
        o.on("--max-rss-mib N", Float, "Abort if RSS exceeds N MiB") { |v| attrs[:max_rss_mib] = v }
        o.on("--max-error-pct N", Float, "Abort if error rate exceeds N%") { |v| attrs[:max_error_pct] = v }
        o.on("--max-p95-ms N", Float, "Abort if p95 latency exceeds N ms") { |v| attrs[:max_p95_ms] = v }
        o.on("--min-events N", Integer, "Minimum measured events per JIT") { |v| (attrs[:thresholds] ||= {})[:min_events] = v }
        o.on("--dry-run", "Print plan without changing state or restarting") { attrs[:dry_run] = true }
        o.on("--yes", "Non-interactive confirmation") { attrs[:assume_yes] = true }
      end
      parser.parse!(@argv)

      config = Config.new(attrs)
      coordinator = Coordinator.new(config: config, output: @stdout)
      result = coordinator.run!
      return 0 if config.dry_run

      restore_status = result.dig("restore", "status")
      return 4 if %w[failed manual_pending].include?(restore_status)

      status = result.dig("evaluation", "status")
      status == "invalid_run" ? 1 : 0
    end

    def cmd_status
      opts = { state_dir: nil, json: false }
      parser = OptionParser.new do |o|
        o.banner = "Usage: jit_bench status [options]"
        o.on("--state-dir DIR", "Isolated state directory") { |v| opts[:state_dir] = v }
        o.on("--json", "Output JSON") { opts[:json] = true }
      end
      parser.parse!(@argv)

      store = Store.new(Config.resolve_state_dir(explicit: opts[:state_dir]))
      state = store.read_state
      assignment = store.read_assignment(ignore_corrupt: true)
      latest_snap = store.read_latest_snapshot
      payload = {
        "state_dir" => store.dir,
        "state" => state,
        "assignment" => assignment,
        "latest_snapshot" => latest_snap
      }

      if opts[:json]
        @stdout.puts JSON.pretty_generate(payload)
      elsif state.nil? && assignment.nil?
        @stdout.puts "No JitBench run found in #{store.dir}"
      else
        @stdout.puts "run_id: #{state&.dig("run_id") || assignment&.dig("run_id")}"
        @stdout.puts "phase: #{state&.dig("phase") || assignment&.dig("phase")}"
        @stdout.puts "expected_jit: #{state&.dig("expected_jit") || assignment&.dig("expected_jit")}"
        @stdout.puts "updated_at: #{state&.dig("updated_at")}" if state&.dig("updated_at")
        if latest_snap
          @stdout.puts "latest_boot: #{latest_snap["boot_id"]} (jit=#{latest_snap["active_jit"]}, seq=#{latest_snap["seq"]}, heartbeat=#{latest_snap["heartbeat_at"]})"
        end
        @stdout.puts "result: #{state["result_status"]} (restore=#{state["restore_status"]})" if state&.dig("result_status")
      end
      0
    end

    def cmd_abort
      opts = { state_dir: nil, reason: "requested via CLI" }
      parser = OptionParser.new do |o|
        o.banner = "Usage: jit_bench abort [options]"
        o.on("--state-dir DIR", "Isolated state directory") { |v| opts[:state_dir] = v }
        o.on("--reason TEXT", "Reason for aborting") { |v| opts[:reason] = v }
      end
      parser.parse!(@argv)

      store = Store.new(Config.resolve_state_dir(explicit: opts[:state_dir]))
      state = store.read_state
      unless state && state["phase"] != "done"
        @stdout.puts "No active JitBench run to abort in #{store.dir}"
        return 1
      end

      store.write_abort(
        "run_id" => state["run_id"],
        "reason" => opts[:reason],
        "requested_at" => Time.now.utc.iso8601(3)
      )
      @stdout.puts "Abort requested for run=#{state["run_id"]} (#{opts[:reason]})"
      0
    end

    def cmd_report
      opts = { state_dir: nil, last: true, run_id: nil, json: false }
      parser = OptionParser.new do |o|
        o.banner = "Usage: jit_bench report [--last | --run ID] [options]"
        o.on("--state-dir DIR", "Isolated state directory") { |v| opts[:state_dir] = v }
        o.on("--last", "Show latest report") { opts[:last] = true; opts[:run_id] = nil }
        o.on("--run ID", "Show report for specific run ID") { |v| opts[:run_id] = v; opts[:last] = false }
        o.on("--json", "Output full JSON report") { opts[:json] = true }
      end
      parser.parse!(@argv)

      store = Store.new(Config.resolve_state_dir(explicit: opts[:state_dir]))
      report = store.read_report(opts[:run_id])
      unless report
        @stderr.puts "No report found in #{store.reports_dir}"
        return 1
      end

      if opts[:json]
        @stdout.puts JSON.pretty_generate(report)
      else
        Reporter.format_summary_lines(report).each { |line| @stdout.puts line }
      end
      0
    end

    def cmd_recover
      attrs = {}
      opts = { confirm_manual: false, run_id: nil }
      parser = OptionParser.new do |o|
        o.banner = "Usage: jit_bench recover [options]"
        o.on("--state-dir DIR", "Isolated state directory") { |v| attrs[:state_dir] = v }
        o.on("--restart ADAPTER", "Restart adapter: manual or puma") { |v| attrs[:restart_adapter] = v }
        o.on("--state-file PATH", "Puma state file (required for --restart puma)") { |v| attrs[:state_file] = v }
        o.on("--health-url URL", "HTTP health check URL") { |v| attrs[:health_url] = v }
        o.on("--original-jit JIT", "Expected original JIT after restore") { |v| attrs[:original_jit] = v }
        o.on("--release ID", "Expected release identifier") { |v| attrs[:release_id] = v }
        o.on("--boot-timeout DUR", "Timeout waiting for restored VM boot") { |v| attrs[:boot_timeout_sec] = v }
        o.on("--confirm-manual", "Confirm manual restore after restarting with original flags") { opts[:confirm_manual] = true }
        o.on("--run-id ID", "Run ID to confirm (required with --confirm-manual)") { |v| opts[:run_id] = v }
      end
      parser.parse!(@argv)

      config = Config.new(attrs)
      info = Coordinator.new(config: config, output: @stdout).recover!(
        confirm_manual: opts[:confirm_manual],
        confirm_run_id: opts[:run_id]
      )
      if info.nil?
        @stdout.puts "No unfinished JitBench run to recover in #{config.state_dir}"
        return 0
      end

      @stdout.puts "[JitBench] recovery status=#{info["status"]}#{info["details"] ? " details=#{info["details"]}" : ""}#{info["error"] ? " error=#{info["error"]}" : ""}"
      %w[failed manual_pending].include?(info["status"]) ? 4 : 0
    end

    def print_help(io = @stdout)
      io.puts <<~HELP
        JitBench #{JitBench::VERSION} — compare YJIT and ZJIT on live Rails traffic

        Usage: jit_bench <command> [options]

        Commands:
          doctor   Run preflight checks (Ruby JIT probes, RUBYOPT, state dir, Puma, health check)
          run      Start a single-instance YJIT vs ZJIT experiment (supports --dry-run)
          status   Show active or last run state and latest heartbeat
          abort    Signal the active coordinator to abort and restore
          report   Print the last or specified run report (--last | --run ID | --json)
          recover  Recover an interrupted run (release-aware, bounded restore retries)
          version  Print gem version
          help     Show this help
      HELP
    end
  end
end
