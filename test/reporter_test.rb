# frozen_string_literal: true

require_relative "test_helper"

class ReporterTest < Minitest::Test
  def build_phase(jit:, requests: 6000, rps: 10.0, p_ms: 20.0, rss_mib: 500.0, errors: 6,
                  actions: nil, first_p_ms: nil, last_p_ms: nil)
    dur = requests / rps.to_f
    snap = make_snapshot(
      run_id: "r1", boot_id: "b-#{jit}", seq: 1, jit: jit,
      requests: requests, errors: errors, duration_sec: dur,
      p_ms: p_ms, rss_mib: rss_mib, actions: actions || { "GamesController#index" => requests }
    )
    measured = JitBench::Reporter.aggregate_snapshots([snap])
    first_t = first_p_ms ? JitBench::Reporter.aggregate_snapshots([make_snapshot(run_id: "r1", boot_id: "b-#{jit}", seq: 2, jit: jit, requests: 2000, duration_sec: 200.0, p_ms: first_p_ms)]) : nil
    last_t = last_p_ms ? JitBench::Reporter.aggregate_snapshots([make_snapshot(run_id: "r1", boot_id: "b-#{jit}", seq: 3, jit: jit, requests: 2000, duration_sec: 200.0, p_ms: last_p_ms)]) : nil
    {
      "jit" => jit,
      "measured" => measured,
      "measured_first_third" => first_t,
      "measured_last_third" => last_t
    }
  end

  def test_lower_p95_observed
    a = build_phase(jit: "yjit", p_ms: 64.0, rss_mib: 612.0)
    b = build_phase(jit: "zjit", p_ms: 59.0, rss_mib: 680.0)
    res = JitBench::Reporter.evaluate(phase_a: a, phase_b: b)
    assert_equal "lower_p95_observed", res["status"]
    assert_equal "zjit", res["winner"]
    assert_operator res["p95_delta_pct"], :<, -5.0
  end

  def test_tradeoff_on_high_rss_growth_or_error_spike
    a = build_phase(jit: "yjit", p_ms: 64.0, rss_mib: 500.0, errors: 6)
    b = build_phase(jit: "zjit", p_ms: 55.0, rss_mib: 650.0, errors: 6)
    res = JitBench::Reporter.evaluate(phase_a: a, phase_b: b)
    assert_equal "tradeoff", res["status"]
    assert_match(/RSS grew/, res["reasons"].join("; "))

    c = build_phase(jit: "zjit", p_ms: 55.0, rss_mib: 510.0, errors: 60)
    res_err = JitBench::Reporter.evaluate(phase_a: a, phase_b: c)
    assert_equal "tradeoff", res_err["status"]
    assert_match(/error rate increased/, res_err["reasons"].join("; "))
  end

  def test_no_clear_difference_within_5_percent
    a = build_phase(jit: "yjit", p_ms: 50.0)
    b = build_phase(jit: "zjit", p_ms: 48.5)
    res = JitBench::Reporter.evaluate(phase_a: a, phase_b: b)
    assert_equal "no_clear_difference", res["status"]
    assert_nil res["winner"]
  end

  def test_inconclusive_on_low_events_rps_drift_action_shift_other_and_warmup_trend
    a = build_phase(jit: "yjit", requests: 1000)
    b = build_phase(jit: "zjit", requests: 6000)
    assert_equal "inconclusive", JitBench::Reporter.evaluate(phase_a: a, phase_b: b)["status"]

    a_rps = build_phase(jit: "yjit", rps: 10.0)
    b_rps = build_phase(jit: "zjit", rps: 14.0)
    assert_equal "inconclusive", JitBench::Reporter.evaluate(phase_a: a_rps, phase_b: b_rps)["status"]

    a_act = build_phase(jit: "yjit", actions: { "A#show" => 5000, "B#show" => 1000 })
    b_act = build_phase(jit: "zjit", actions: { "A#show" => 3500, "B#show" => 2500 })
    assert_equal "inconclusive", JitBench::Reporter.evaluate(phase_a: a_act, phase_b: b_act)["status"]

    a_oth = build_phase(jit: "yjit", actions: { "A#show" => 4000, "other" => 2000 })
    b_oth = build_phase(jit: "zjit", actions: { "A#show" => 4000, "other" => 2000 })
    assert_equal "inconclusive", JitBench::Reporter.evaluate(phase_a: a_oth, phase_b: b_oth)["status"]

    a_warm = build_phase(jit: "yjit", first_p_ms: 100.0, last_p_ms: 80.0)
    b_warm = build_phase(jit: "zjit")
    res_warm = JitBench::Reporter.evaluate(phase_a: a_warm, phase_b: b_warm)
    assert_equal "inconclusive", res_warm["status"]
    assert_match(/still warming up/, res_warm["reasons"].join("; "))
  end

  def test_inconclusive_when_sampled_histogram_count_below_min_events
    a_snap = make_snapshot(run_id: "r1", boot_id: "b-y", seq: 1, jit: "yjit", requests: 5000, sampled: 1, duration_sec: 500.0, p_ms: 60.0)
    b_snap = make_snapshot(run_id: "r1", boot_id: "b-z", seq: 1, jit: "zjit", requests: 5000, sampled: 1, duration_sec: 500.0, p_ms: 40.0)
    a = { "jit" => "yjit", "measured" => JitBench::Reporter.aggregate_snapshots([a_snap]) }
    b = { "jit" => "zjit", "measured" => JitBench::Reporter.aggregate_snapshots([b_snap]) }

    res = JitBench::Reporter.evaluate(phase_a: a, phase_b: b)
    assert_equal "inconclusive", res["status"]
    assert_nil res["winner"]
    assert_match(/sampled histogram observations 1 < 5000/, res["reasons"].join("; "))
    # Full traffic RPS remains intact
    assert_in_delta 10.0, a["measured"]["rps"], 0.01
  end

  def test_aborted_and_invalid_run_and_format_lines
    a = build_phase(jit: "yjit", p_ms: 64.0, rss_mib: 612.0)
    b = build_phase(jit: "zjit", p_ms: 59.0, rss_mib: 680.0)
    assert_equal "aborted", JitBench::Reporter.evaluate(phase_a: a, phase_b: b, aborted: true)["status"]
    assert_equal "invalid_run", JitBench::Reporter.evaluate(phase_a: a, phase_b: b, invalid_reasons: ["drift"])["status"]

    report = {
      "run_id" => "42",
      "config" => { "warmup_sec" => 1800, "duration_sec" => 7200, "sample_rate" => 1.0 },
      "phase_a" => a,
      "phase_b" => b,
      "evaluation" => JitBench::Reporter.evaluate(phase_a: a, phase_b: b),
      "restore" => { "status" => "ok" }
    }
    text = JitBench::Reporter.format_summary_lines(report).join("\n")
    assert_match(/\[JitBench\] run=42 warmup=30m measured=2h per_jit sample=100%/, text)
    assert_match(/\[JitBench\] YJIT n=6000/, text)
    assert_match(/\[JitBench\] ZJIT n=6000/, text)
    assert_match(/\[JitBench\] result=lower_p95_observed jit=ZJIT.*restore=ok/, text)
  end
end
