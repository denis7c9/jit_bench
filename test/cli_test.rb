# frozen_string_literal: true

require_relative "test_helper"

class CLITest < Minitest::Test
  def test_help_and_version
    out = StringIO.new
    assert_equal 0, JitBench::CLI.new(["version"], stdout: out, stderr: StringIO.new).start
    assert_match(/jit_bench #{JitBench::VERSION}/, out.string)

    help = StringIO.new
    assert_equal 0, JitBench::CLI.new(["help"], stdout: help, stderr: StringIO.new).start
    assert_match(/doctor/, help.string)
  end

  def test_dry_run_via_cli
    with_tmpdir do |dir|
      out = StringIO.new
      code = JitBench::CLI.new(
        ["run", "--mode", "standard", "--warmup", "45m", "--duration", "3h", "--state-dir", dir, "--dry-run"],
        stdout: out,
        stderr: StringIO.new
      ).start
      assert_equal 0, code
      assert_match(/warmup=45m, duration=3h/, out.string)
      assert_match(/dry-run complete/, out.string)
    end
  end

  def test_status_abort_and_report_commands
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state("run_id" => "r99", "phase" => "measure_A", "expected_jit" => "yjit", "updated_at" => Time.now.utc.iso8601)

      status_out = StringIO.new
      assert_equal 0, JitBench::CLI.new(["status", "--state-dir", dir], stdout: status_out, stderr: StringIO.new).start
      assert_match(/run_id: r99/, status_out.string)

      abort_out = StringIO.new
      assert_equal 0, JitBench::CLI.new(["abort", "--state-dir", dir, "--reason", "test stop"], stdout: abort_out, stderr: StringIO.new).start
      assert_equal "test stop", store.read_abort["reason"]

      report = {
        "run_id" => "r99",
        "config" => { "warmup_sec" => 900, "duration_sec" => 3600, "sample_rate" => 1.0 },
        "evaluation" => { "status" => "aborted", "reasons" => ["test stop"] },
        "restore" => { "status" => "manual_pending" }
      }
      store.write_report(report)

      rep_out = StringIO.new
      assert_equal 0, JitBench::CLI.new(["report", "--last", "--state-dir", dir], stdout: rep_out, stderr: StringIO.new).start
      assert_match(/result=aborted/, rep_out.string)
    end
  end

  def test_doctor_json_via_cli
    with_tmpdir do |dir|
      out = StringIO.new
      code = JitBench::CLI.new(["doctor", "--state-dir", dir, "--order", "yjit,zjit", "--json"], stdout: out, stderr: StringIO.new).start
      parsed = JSON.parse(out.string)
      assert parsed.key?("checks")
      assert_includes [0, 1], code
    end
  end

  def test_cli_commands_honor_jit_bench_state_dir_env
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state("run_id" => "env-run", "phase" => "measure_A", "expected_jit" => "yjit")
      prev = ENV["JIT_BENCH_STATE_DIR"]
      ENV["JIT_BENCH_STATE_DIR"] = dir

      out = StringIO.new
      assert_equal 0, JitBench::CLI.new(["status"], stdout: out, stderr: StringIO.new).start
      assert_match(/run_id: env-run/, out.string)

      abort_out = StringIO.new
      assert_equal 0, JitBench::CLI.new(["abort", "--reason", "env test"], stdout: abort_out, stderr: StringIO.new).start
      assert_equal "env test", store.read_abort["reason"]
    ensure
      ENV["JIT_BENCH_STATE_DIR"] = prev
    end
  end

  def test_recover_returns_exit_code_4_when_restore_fails
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "r-fail",
        "phase" => "boot_A",
        "release_id" => "rel-1",
        "restore_attempts" => 3
      )
      store.write_assignment("run_id" => "r-fail", "expected_jit" => "yjit", "release_id" => "rel-1")

      out = StringIO.new
      code = JitBench::CLI.new(
        ["recover", "--state-dir", dir, "--restart", "puma", "--state-file", File.join(dir, "puma.state"), "--release", "rel-1"],
        stdout: out,
        stderr: StringIO.new
      ).start
      assert_equal 4, code
      assert_match(/recovery status=failed/, out.string)
    end
  end

  def test_recover_confirm_manual_via_cli
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_state(
        "run_id" => "r-man",
        "phase" => "restore_pending",
        "restore_status" => "manual_pending",
        "release_id" => "rel-1",
        "original_jit" => "yjit",
        "assignment_written" => true
      )

      out = StringIO.new
      code = JitBench::CLI.new(
        ["recover", "--state-dir", dir, "--restart", "manual", "--release", "rel-1", "--confirm-manual", "--run-id", "r-man"],
        stdout: out,
        stderr: StringIO.new
      ).start
      assert_equal 0, code
      assert_match(/recovery status=ok/, out.string)
      assert_equal "done", store.read_state["phase"]
      assert_equal "ok", store.read_state["restore_status"]
    end

    # Empty state dir with --confirm-manual must fail with exit code 2 (not 0).
    with_tmpdir do |empty_dir|
      err = StringIO.new
      code = JitBench::CLI.new(
        ["recover", "--state-dir", empty_dir, "--restart", "manual", "--confirm-manual", "--run-id", "ghost"],
        stdout: StringIO.new,
        stderr: err
      ).start
      assert_equal 2, code
      assert_match(/No pending manual restore/, err.string)
    end
  end

  def test_yjit_mem_size_cli_option_and_validation
    with_tmpdir do |dir|
      out = StringIO.new
      code = JitBench::CLI.new(
        ["run", "--mode", "quick", "--state-dir", dir, "--yjit-mem-size", "32", "--dry-run"],
        stdout: out,
        stderr: StringIO.new
      ).start
      assert_equal 0, code
      assert_match(/yjit_mem_size: 32 MiB/, out.string)

      err = StringIO.new
      bad = JitBench::CLI.new(
        ["run", "--mode", "quick", "--state-dir", dir, "--yjit-mem-size", "0", "--dry-run"],
        stdout: StringIO.new,
        stderr: err
      ).start
      assert_equal 2, bad
      assert_match(/yjit_mem_size must be > 0/, err.string)
    end
  end
end
