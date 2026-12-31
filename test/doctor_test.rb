# frozen_string_literal: true

require_relative "test_helper"

class DoctorTest < Minitest::Test
  def test_doctor_fails_when_zjit_is_missing
    with_tmpdir do |dir|
      cfg = JitBench::Config.new(state_dir: dir, order: "yjit,zjit")
      probe = lambda do |jit, ruby_bin:|
        if jit == "zjit"
          { "ok" => false, "error" => "RubyVM::ZJIT is not available in this Ruby build" }
        else
          { "ok" => true, "ruby_version" => RUBY_VERSION }
        end
      end

      report = JitBench::Doctor.new(config: cfg, probe_runner: probe).run
      refute report["ok"]
      formatted = JitBench::Doctor.format_report(report)
      assert_match(/\[FAIL\] jit_probe_zjit/, formatted)
      assert_match(/\[OK\] jit_probe_yjit/, formatted)
      assert_match(/Result: blocked/, formatted)
    end
  end

  def test_doctor_succeeds_for_yjit_aa_mode_when_zjit_absent
    with_tmpdir do |dir|
      cfg = JitBench::Config.new(state_dir: dir, order: "yjit,yjit", release_id: "rel-1")
      probe = ->(jit, ruby_bin:) { { "ok" => true, "ruby_version" => RUBY_VERSION } }

      report = JitBench::Doctor.new(config: cfg, probe_runner: probe).run
      assert report["ok"]
      formatted = JitBench::Doctor.format_report(report)
      assert_match(/\[OK\] jit_probe_yjit/, formatted)
      assert_match(/zjit_support_info/, formatted)
      assert_match(/Result: ready/, formatted)
    end
  end
end
