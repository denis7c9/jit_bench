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
      assert_equal ["pumactl", "-S", state_file, "status"], calls[0]
      assert_equal ["pumactl", "-S", state_file, "restart"], calls[1]
    end
  end

  def test_puma_restarter_fails_cleanly_when_state_file_missing
    restarter = JitBench::Restarter::Puma.new(state_file: "/nonexistent/puma.state")
    res = restarter.preflight!
    refute res["ok"]
    assert_match(/not found/, res["error"])
  end
end
