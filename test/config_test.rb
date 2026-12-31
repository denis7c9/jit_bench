# frozen_string_literal: true

require_relative "test_helper"

class ConfigTest < Minitest::Test
  def test_presets_match_plan
    quick = JitBench::Config.new(mode: "quick")
    assert_equal 900, quick.warmup_sec
    assert_equal 3600, quick.duration_sec

    standard = JitBench::Config.new(mode: "standard")
    assert_equal 1800, standard.warmup_sec
    assert_equal 7200, standard.duration_sec

    deep = JitBench::Config.new(mode: "deep")
    assert_equal 2700, deep.warmup_sec
    assert_equal 21_600, deep.duration_sec
  end

  def test_explicit_units_required_for_duration
    assert_raises(JitBench::ConfigError) { JitBench::Config.new(duration_sec: "90") }
    assert_raises(JitBench::ConfigError) { JitBench::Config.new(warmup_sec: "15") }

    cfg = JitBench::Config.new(warmup_sec: "0s", duration_sec: "90m")
    assert_equal 0, cfg.warmup_sec
    assert_equal 5400, cfg.duration_sec
  end

  def test_duration_must_be_positive_and_warmup_non_negative
    assert_raises(JitBench::ConfigError) { JitBench::Config.new(duration_sec: "0s") }
    assert_raises(JitBench::ConfigError) { JitBench::Config.new(warmup_sec: "-5m") }
  end

  def test_puma_adapter_requires_state_file
    assert_raises(JitBench::ConfigError) { JitBench::Config.new(restart_adapter: "puma") }
    cfg = JitBench::Config.new(restart_adapter: "puma", state_file: "tmp/pids/puma.state")
    assert_equal "puma", cfg.restart_adapter
  end

  def test_sample_rate_formats
    assert_in_delta 0.1, JitBench::Config.new(sample_rate: "10%").sample_rate, 0.0001
    assert_in_delta 1.0, JitBench::Config.new(sample_rate: "100%").sample_rate, 0.0001
    assert_in_delta 0.25, JitBench::Config.new(sample_rate: 0.25).sample_rate, 0.0001
    assert_raises(JitBench::ConfigError) { JitBench::Config.new(sample_rate: "0%") }
    assert_raises(JitBench::ConfigError) { JitBench::Config.new(sample_rate: "150%") }
  end
end
