# frozen_string_literal: true

require_relative "test_helper"

class RuntimeTest < Minitest::Test
  def test_conflicting_rubyopt_flags_detection
    assert_empty JitBench::Runtime.conflicting_rubyopt_flags("-W0 --disable-gems")
    assert_equal ["--yjit"], JitBench::Runtime.conflicting_rubyopt_flags("--yjit -W0")
    assert_equal ["--zjit"], JitBench::Runtime.conflicting_rubyopt_flags("-W0 --zjit")
    assert_equal ["--enable=yjit"], JitBench::Runtime.conflicting_rubyopt_flags("--enable=yjit")
  end

  def test_probe_jit_detects_missing_zjit_on_current_ruby_if_absent
    res = JitBench::Runtime.probe_jit("zjit")
    if JitBench::Runtime.zjit_defined?
      assert_equal true, res["zjit_defined"]
    else
      assert_equal false, res["ok"]
      assert_match(/RubyVM::ZJIT is not available/i, res["error"])
    end
  end

  def test_release_id_prefers_env_override
    rid = JitBench::Runtime.release_id(env: { "JIT_BENCH_RELEASE" => "release-2026-12-31" })
    assert_equal "release-2026-12-31", rid
  end

  def test_probe_jit_enforces_timeout_sec
    with_tmpdir do |dir|
      hang_ruby = File.join(dir, "hang_ruby")
      File.write(hang_ruby, "#!#{RbConfig.ruby}\nsleep 30\n")
      File.chmod(0o755, hang_ruby)

      res = JitBench::Runtime.probe_jit("yjit", ruby_bin: hang_ruby, timeout_sec: 0.3)
      refute res["ok"]
      assert_equal true, res["timed_out"]
      assert_match(/timed out/i, res["error"])
    end
  end

  def test_probe_jit_supports_yjit_mem_size
    res = JitBench::Runtime.probe_jit("yjit", yjit_mem_size: 32)
    if JitBench::Runtime.yjit_defined?
      assert_equal true, res["ok"]
      assert_equal 32, res["yjit_mem_size"]
    else
      refute res["ok"]
    end
  end
end
