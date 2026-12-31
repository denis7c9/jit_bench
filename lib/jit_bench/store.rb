# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"

module JitBench
  # Manages versioned JSON files in an isolated state directory outside the
  # rotating release path. Uses flock for single-coordinator exclusion and
  # temp-file + fsync + rename for atomic writes.
  class Store
    SCHEMA_VERSION = 1

    attr_reader :dir

    def initialize(dir)
      @dir = File.expand_path(dir)
    end

    def ensure_dirs!
      FileUtils.mkdir_p(snapshots_dir)
      FileUtils.mkdir_p(reports_dir)
      @dir
    end

    def lock_path = File.join(@dir, "coordinator.lock")
    def state_path = File.join(@dir, "state.json")
    def assignment_path = File.join(@dir, "assignment.json")
    def command_path = File.join(@dir, "command.json")
    def abort_path = File.join(@dir, "abort.json")
    def boot_beacon_path = File.join(@dir, "boot.json")
    def snapshots_dir = File.join(@dir, "snapshots")
    def latest_snapshot_path = File.join(snapshots_dir, "latest.json")
    def reports_dir = File.join(@dir, "reports")
    def latest_report_path = File.join(reports_dir, "latest.json")

    def report_path(run_id)
      File.join(reports_dir, "#{sanitize_id(run_id)}.json")
    end

    def snapshot_path(run_id, boot_id, seq)
      File.join(snapshots_dir, "#{sanitize_id(run_id)}-#{sanitize_id(boot_id)}-#{seq.to_i}.json")
    end

    # Acquires an exclusive non-blocking lock for the coordinator lifetime.
    def with_lock
      ensure_dirs!
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |file|
        unless file.flock(File::LOCK_EX | File::LOCK_NB)
          raise LockError, "Another jit_bench coordinator is already running (lock: #{lock_path})"
        end

        file.rewind
        file.truncate(0)
        file.write("#{Process.pid}\n")
        file.flush
        begin
          yield
        ensure
          file.flock(File::LOCK_UN)
        end
      end
    end

    def write_json_atomic(path, payload)
      dir = File.dirname(path)
      FileUtils.mkdir_p(dir)
      data = JSON.pretty_generate(with_schema(payload)) + "\n"
      tmp = File.join(dir, ".#{File.basename(path)}.tmp.#{Process.pid}.#{SecureRandom.hex(4)}")
      File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |f|
        f.write(data)
        f.flush
        f.fsync
      end
      File.rename(tmp, path)
      path
    rescue StandardError
      File.delete(tmp) if tmp && File.exist?(tmp)
      raise
    end

    def read_json(path, allow_missing: true)
      return nil unless File.exist?(path)

      raw = File.read(path)
      parsed = JSON.parse(raw)
      raise CorruptStateError, "Expected JSON object in #{path}" unless parsed.is_a?(Hash)

      parsed
    rescue JSON::ParserError => e
      return nil if allow_missing == :ignore_corrupt

      raise CorruptStateError, "Corrupt JSON in #{path}: #{e.message}"
    end

    def read_state = read_json(state_path)
    def write_state(data) = write_json_atomic(state_path, data)

    def read_assignment(ignore_corrupt: false)
      read_json(assignment_path, allow_missing: ignore_corrupt ? :ignore_corrupt : true)
    end

    def write_assignment(data) = write_json_atomic(assignment_path, data)

    # Removes assignment.json only if run_id is nil or matches the current file's run_id.
    def clear_assignment!(run_id: nil)
      clear_owned_file!(assignment_path, run_id: run_id)
    end

    def read_command = read_json(command_path, allow_missing: :ignore_corrupt)
    def write_command(data) = write_json_atomic(command_path, data)

    # Removes command.json only if run_id is nil or matches (and command_id if given).
    def clear_command!(run_id: nil, command_id: nil)
      clear_owned_file!(command_path, run_id: run_id, command_id: command_id)
    end

    def read_abort = read_json(abort_path, allow_missing: :ignore_corrupt)
    def write_abort(data) = write_json_atomic(abort_path, data)

    def clear_abort!
      File.delete(abort_path) if File.exist?(abort_path)
    end

    # Lightweight boot beacon written on eligible web process startup (even outside
    # an experiment) so the coordinator can verify new VM boot_id, active_jit, and
    # release changes without starting a collector or thread.
    def write_boot_beacon(data) = write_json_atomic(boot_beacon_path, data)
    def read_boot_beacon = read_json(boot_beacon_path, allow_missing: :ignore_corrupt)

    def write_snapshot(snapshot)
      ensure_dirs!
      run_id = snapshot.fetch("run_id")
      boot_id = snapshot.fetch("boot_id")
      seq = snapshot.fetch("seq")
      specific = snapshot_path(run_id, boot_id, seq)
      write_json_atomic(specific, snapshot)
      write_json_atomic(latest_snapshot_path, snapshot)
      specific
    end

    def read_latest_snapshot
      read_json(latest_snapshot_path, allow_missing: :ignore_corrupt)
    end

    # O(1) incremental snapshot reader: probes sequential snapshot paths
    # starting at after_seq + 1 without scanning the entire snapshots directory.
    # Also detects sequence gaps immediately via latest.json (written after each seq).
    def read_snapshots_after(run_id:, boot_id:, after_seq: 0, limit: nil)
      return [] unless Dir.exist?(snapshots_dir)

      results = []
      next_seq = after_seq.to_i + 1

      loop do
        break if limit && results.size >= limit

        path = snapshot_path(run_id, boot_id, next_seq)
        break unless File.exist?(path)

        snap = read_json(path, allow_missing: :ignore_corrupt)
        break unless snap

        results << snap
        next_seq += 1
      end

      # If no contiguous next_seq file existed yet, check latest.json to detect a gap
      # without listing all directory entries on every poll.
      if results.empty?
        latest = read_latest_snapshot
        if latest && latest["run_id"] == run_id && latest["boot_id"] == boot_id && latest["seq"].to_i > next_seq
          results << latest
        end
      end

      results
    end

    def read_snapshots_for(run_id:, boot_id: nil)
      return [] unless Dir.exist?(snapshots_dir)

      prefix = "#{sanitize_id(run_id)}-"
      prefix += "#{sanitize_id(boot_id)}-" if boot_id
      Dir.glob(File.join(snapshots_dir, "#{prefix}*.json")).sort_by do |path|
        base = File.basename(path, ".json")
        base.split("-").last.to_i
      end.filter_map do |path|
        read_json(path, allow_missing: :ignore_corrupt)
      end
    end

    def write_report(report)
      ensure_dirs!
      run_id = report.fetch("run_id")
      specific = report_path(run_id)
      write_json_atomic(specific, report)
      write_json_atomic(latest_report_path, report)
      specific
    end

    def read_report(run_id = nil)
      path = run_id ? report_path(run_id) : latest_report_path
      read_json(path)
    end

    def list_report_ids
      return [] unless Dir.exist?(reports_dir)

      Dir.glob(File.join(reports_dir, "*.json"))
         .map { |p| File.basename(p, ".json") }
         .reject { |id| id == "latest" }
         .sort
    end

    private

    def clear_owned_file!(path, run_id: nil, command_id: nil)
      return false unless File.exist?(path)

      if run_id || command_id
        current = read_json(path, allow_missing: :ignore_corrupt)
        if current
          return false if run_id && current["run_id"] && current["run_id"] != run_id
          return false if command_id && current["command_id"] && current["command_id"] != command_id
        end
      end

      File.delete(path)
      true
    rescue Errno::ENOENT
      false
    end

    def with_schema(payload)
      data = payload.transform_keys(&:to_s)
      data["schema_version"] = SCHEMA_VERSION unless data.key?("schema_version")
      data
    end

    def sanitize_id(value)
      value.to_s.gsub(/[^a-zA-Z0-9_.-]/, "_")
    end
  end
end
