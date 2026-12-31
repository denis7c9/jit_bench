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
end
