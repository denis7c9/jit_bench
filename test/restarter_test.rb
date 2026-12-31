# frozen_string_literal: true

require_relative "test_helper"

class RestarterTest < Minitest::Test
  def test_manual_restarter_prints_instructions
    io = StringIO.new
    restarter = JitBench::Restarter::Manual.new
    assert restarter.preflight!["ok"]
    assert restarter.restart!(assignment: { "run_id" => "r1", "phase" => "boot_A", "expected_jit" => "yjit" }, output: io)
    assert_match(/phase=boot_A expected_jit=yjit/, io.string)
  end

  def test_puma_restarter_preflight_and_restart_with_stub_runner
    with_tmpdir do |dir|
      state_file = File.join(dir, "puma.state")
      File.write(state_file, "pid: 1234\n")
      calls = []
      ok_status = Struct.new(:success?).new(true)
      runner = lambda do |*args|
        calls << args
        ["Puma is running", "", ok_status]
      end

      restarter = JitBench::Restarter::Puma.new(state_file: state_file, runner: runner)
      assert restarter.preflight!["ok"]

      io = StringIO.new
      assert restarter.restart!(assignment: { "phase" => "boot_A", "expected_jit" => "yjit" }, output: io)
      assert_equal [nil, "pumactl", "-S", state_file, "status"], calls[0][0..4]
      assert_equal [nil, "pumactl", "-S", state_file, "restart"], calls[1][0..4]
    end
  end

  def test_puma_restarter_times_out_and_terminates_hanging_child
    with_tmpdir do |dir|
      state_file = File.join(dir, "puma.state")
      File.write(state_file, "pid: 1234\n")
      fake_bin = File.join(dir, "fake_pumactl")
      File.write(fake_bin, "#!#{RbConfig.ruby}\nsleep 30\n")
      File.chmod(0o755, fake_bin)

      restarter = JitBench::Restarter::Puma.new(
        state_file: state_file,
        pumactl_bin: fake_bin,
        status_timeout_sec: 0.3,
        restart_timeout_sec: 0.3
      )

      preflight = restarter.preflight!
      refute preflight["ok"]
      assert_match(/timed out/i, preflight["error"])

      err = assert_raises(JitBench::RestartError) do
        restarter.restart!(assignment: { "phase" => "boot_A", "expected_jit" => "yjit" }, output: StringIO.new)
      end
      assert_match(/timed out/i, err.message)
    end
  end

  def test_puma_restarter_fails_cleanly_when_state_file_missing
    restarter = JitBench::Restarter::Puma.new(state_file: "/nonexistent/puma.state")
    res = restarter.preflight!
    refute res["ok"]
    assert_match(/not found/, res["error"])
  end
end
