# frozen_string_literal: true

module JitBench
  # Aggregates per-phase snapshots into steady-state, warmup, and full-cycle
  # summaries, evaluates comparison rules from the JitBench spec, and renders
  # both compact log lines and versioned JSON reports.
  class Reporter
    def self.aggregate_snapshots(snapshots)
      hist = Histogram.new
      requests = 0
      errors = 0
      http_5xx = 0
      exceptions = 0
      sampled = 0
      duration_sec = 0.0
      actions = {}
      rss_values = []
      cpu_ms_total = 0.0
      has_cpu = false
      sample_rates = []
      started_at = nil
      ended_at = nil

      snapshots.each do |snap|
        requests += snap["requests"].to_i
        errors += snap["errors"].to_i
        http_5xx += snap["http_5xx"].to_i
        exceptions += snap["exceptions"].to_i
        sampled += snap["sampled"].to_i
        duration_sec += snap["duration_sec"].to_f
        sample_rates << snap["sample_rate"].to_f if snap["sample_rate"]

        if snap["histogram"]
          hist.merge!(Histogram.from_h(snap["histogram"]))
        end

        if snap["actions"].is_a?(Hash)
          snap["actions"].each do |key, count|
            actions[key] = (actions[key] || 0) + count.to_i
          end
        end

        rss_values << snap["rss_mib"].to_f if snap["rss_mib"]
        if snap["cpu_ms"]
          has_cpu = true
          cpu_ms_total += snap["cpu_ms"].to_f
        end

        s_at = snap["started_at"]
        e_at = snap["ended_at"]
        started_at = s_at if s_at && (started_at.nil? || s_at < started_at)
        ended_at = e_at if e_at && (ended_at.nil? || e_at > ended_at)
      end

      rps = duration_sec.positive? ? (requests / duration_sec) : 0.0
      error_pct = requests.positive? ? (errors.to_f / requests * 100.0) : 0.0
      cpu_ms_per_req = has_cpu && requests.positive? ? (cpu_ms_total / requests) : nil
      top_actions = actions.sort_by { |k, v| [-v, k] }.first(5).map do |key, count|
        {
          "action" => key,
          "count" => count,
          "share_pct" => requests.positive? ? (count.to_f / requests * 100.0).round(2) : 0.0
        }
      end
      other_count = actions[Sampler::OTHER_KEY].to_i
      other_share_pct = requests.positive? ? (other_count.to_f / requests * 100.0) : 0.0

      {
        "snapshot_count" => snapshots.size,
        "started_at" => started_at,
        "ended_at" => ended_at,
        "duration_sec" => duration_sec.round(3),
        "requests" => requests,
        "errors" => errors,
        "http_5xx" => http_5xx,
        "exceptions" => exceptions,
        "error_pct" => error_pct.round(4),
        "rps" => rps.round(4),
        "sample_rate" => sample_rates.empty? ? nil : sample_rates.min.round(4),
        "sampled" => sampled,
        "histogram" => hist.summary,
        "p50_ms" => hist.summary["p50_ms"],
        "p95_ms" => hist.summary["p95_ms"],
        "p99_ms" => hist.summary["p99_ms"],
        "rss_max_mib" => rss_values.empty? ? nil : rss_values.max.round(2),
        "cpu_ms_total" => has_cpu ? cpu_ms_total.round(3) : nil,
        "cpu_ms_per_req" => cpu_ms_per_req&.round(4),
        "other_share_pct" => other_share_pct.round(2),
        "actions" => actions,
        "top_actions" => top_actions
      }
    end

    def self.evaluate(phase_a:, phase_b:, thresholds: Config::DEFAULT_THRESHOLDS,
                      invalid_reasons: [], aborted: false)
      th = Config::DEFAULT_THRESHOLDS.merge(thresholds.transform_keys(&:to_sym))

      if aborted
        return {
          "status" => "aborted",
          "winner" => nil,
          "reasons" => ["run aborted manually"],
          "p95_delta_pct" => nil,
          "rss_delta_pct" => nil,
          "error_delta_pp" => nil
        }
      end

      if invalid_reasons && !invalid_reasons.empty?
        return {
          "status" => "invalid_run",
          "winner" => nil,
          "reasons" => Array(invalid_reasons),
          "p95_delta_pct" => nil,
          "rss_delta_pct" => nil,
          "error_delta_pp" => nil
        }
      end

      a = phase_a.fetch("measured")
      b = phase_b.fetch("measured")
      inconclusive_reasons = []

      # Minimum histogram observations (sampled count) required for p95 comparison.
      # RPS and error rates remain based on full request/error counts.
      min_events = th[:min_events].to_i
      sampled_a = a.key?("sampled") ? a["sampled"].to_i : a.dig("histogram", "count").to_i
      sampled_b = b.key?("sampled") ? b["sampled"].to_i : b.dig("histogram", "count").to_i
      if sampled_a < min_events
        inconclusive_reasons << "phase A (#{phase_a["jit"]}) sampled histogram observations #{sampled_a} < #{min_events}"
      end
      if sampled_b < min_events
        inconclusive_reasons << "phase B (#{phase_b["jit"]}) sampled histogram observations #{sampled_b} < #{min_events}"
      end

      # RPS drift check relative to A
      if a["rps"].to_f <= 0.0
        inconclusive_reasons << "phase A (#{phase_a["jit"]}) RPS is zero"
      else
        rps_diff_pct = ((b["rps"].to_f / a["rps"].to_f) - 1.0).abs * 100.0
        if rps_diff_pct > th[:max_rps_diff_pct]
          inconclusive_reasons << format("RPS changed by %.1f%% (limit %.1f%%)", rps_diff_pct, th[:max_rps_diff_pct])
        end
      end

      # Action mix shift check
      max_shift = max_action_shift_pp(a, b)
      if max_shift > th[:max_action_shift_pp]
        inconclusive_reasons << format("action share shifted by %.1fpp (limit %.1fpp)", max_shift, th[:max_action_shift_pp])
      end

      # `other` share check
      if a["other_share_pct"].to_f > th[:max_other_share_pct]
        inconclusive_reasons << format("phase A `other` share %.1f%% > %.1f%%", a["other_share_pct"], th[:max_other_share_pct])
      end
      if b["other_share_pct"].to_f > th[:max_other_share_pct]
        inconclusive_reasons << format("phase B `other` share %.1f%% > %.1f%%", b["other_share_pct"], th[:max_other_share_pct])
      end

      # Ongoing warmup trend check (first third vs last third of measured window)
      [phase_a, phase_b].each do |phase|
        drop = warmup_drop_pct(phase["measured_first_third"], phase["measured_last_third"], max_rps_diff_pct: th[:max_rps_diff_pct])
        if drop && drop > th[:max_warmup_drop_pct]
          inconclusive_reasons << format("%s still warming up (p95 dropped %.1f%% between first and last third)", phase["jit"].to_s.upcase, drop)
        end
      end

      # Missing/zero p95 check
      p95_a = a["p95_ms"]
      p95_b = b["p95_ms"]
      if p95_a.nil? || p95_b.nil? || p95_a.to_f <= 0.0 || p95_b.to_f <= 0.0
        inconclusive_reasons << "p95 unavailable or zero (check histogram overflow/underflow or traffic)"
      end

      unless inconclusive_reasons.empty?
        return {
          "status" => "inconclusive",
          "winner" => nil,
          "reasons" => inconclusive_reasons,
          "p95_delta_pct" => compute_delta_pct(p95_a, p95_b),
          "rss_delta_pct" => compute_delta_pct(a["rss_max_mib"], b["rss_max_mib"]),
          "error_delta_pp" => compute_delta_pp(a["error_pct"], b["error_pct"])
        }
      end

      p95_delta_pct = compute_delta_pct(p95_a, p95_b)
      rss_delta_pct = compute_delta_pct(a["rss_max_mib"], b["rss_max_mib"])
      error_delta_pp = compute_delta_pp(a["error_pct"], b["error_pct"])

      if p95_delta_pct.abs < th[:min_p95_diff_pct]
        return {
          "status" => "no_clear_difference",
          "winner" => nil,
          "reasons" => [format("p95 delta %.1f%% is within +/-%.1f%% threshold", p95_delta_pct, th[:min_p95_diff_pct])],
          "p95_delta_pct" => p95_delta_pct,
          "rss_delta_pct" => rss_delta_pct,
          "error_delta_pp" => error_delta_pp
        }
      end

      faster = p95_delta_pct.negative? ? phase_b : phase_a
      slower = p95_delta_pct.negative? ? phase_a : phase_b
      faster_m = faster["measured"]
      slower_m = slower["measured"]

      tradeoff_reasons = []
      faster_rss_growth = compute_delta_pct(slower_m["rss_max_mib"], faster_m["rss_max_mib"])
      faster_err_delta = compute_delta_pp(slower_m["error_pct"], faster_m["error_pct"])

      if faster_rss_growth && faster_rss_growth > th[:max_rss_growth_pct]
        tradeoff_reasons << format("%s RSS grew %.1f%% (> %.1f%%)", faster["jit"].to_s.upcase, faster_rss_growth, th[:max_rss_growth_pct])
      end
      if faster_err_delta && faster_err_delta > th[:max_error_delta_pp]
        tradeoff_reasons << format("%s error rate increased %.2fpp (> %.2fpp)", faster["jit"].to_s.upcase, faster_err_delta, th[:max_error_delta_pp])
      end

      status = tradeoff_reasons.empty? ? "lower_p95_observed" : "tradeoff"
      {
        "status" => status,
        "winner" => faster["jit"],
        "reasons" => tradeoff_reasons,
        "p95_delta_pct" => p95_delta_pct,
        "rss_delta_pct" => rss_delta_pct,
        "error_delta_pp" => error_delta_pp
      }
    end

    def self.format_summary_lines(report)
      cfg = report["config"] || {}
      warmup_lbl = Config.format_duration(cfg["warmup_sec"].to_i)
      measured_lbl = Config.format_duration(cfg["duration_sec"].to_i)
      sample_pct = ((cfg["sample_rate"] || 1.0).to_f * 100.0).round
      lines = [
        "[JitBench] run=#{report["run_id"]} warmup=#{warmup_lbl} measured=#{measured_lbl} per_jit sample=#{sample_pct}%"
      ]

      %w[phase_a phase_b].each do |key|
        phase = report[key]
        next unless phase

        m = phase["measured"] || {}
        jit_lbl = phase["jit"].to_s.upcase
        lines << format(
          "[JitBench] %s n=%d rps=%.1f p50=%s p95=%s p99=%s rss_max=%s errors=%.2f%%",
          jit_lbl,
          m["requests"].to_i,
          m["rps"].to_f,
          fmt_ms(m["p50_ms"]),
          fmt_ms(m["p95_ms"]),
          fmt_ms(m["p99_ms"]),
          fmt_mib(m["rss_max_mib"]),
          m["error_pct"].to_f
        )
      end

      eval_res = report["evaluation"] || {}
      parts = ["result=#{eval_res["status"] || "unknown"}"]
      parts << "jit=#{eval_res["winner"].to_s.upcase}" if eval_res["winner"]
      parts << format("p95_delta=%+.1f%%", eval_res["p95_delta_pct"]) unless eval_res["p95_delta_pct"].nil?
      parts << format("rss_delta=%+.1f%%", eval_res["rss_delta_pct"]) unless eval_res["rss_delta_pct"].nil?
      parts << "restore=#{report.dig("restore", "status") || "unknown"}"
      lines << "[JitBench] #{parts.join(" ")}"

      if eval_res["reasons"].is_a?(Array) && !eval_res["reasons"].empty?
        lines << "[JitBench] notes=#{eval_res["reasons"].join("; ")}"
      end

      lines
    end

    def self.max_action_shift_pp(summary_a, summary_b)
      actions_a = summary_a["actions"] || {}
      actions_b = summary_b["actions"] || {}
      total_a = summary_a["requests"].to_f
      total_b = summary_b["requests"].to_f
      return 0.0 if total_a <= 0.0 || total_b <= 0.0

      keys = (actions_a.keys + actions_b.keys).uniq
      max_diff = 0.0
      keys.each do |key|
        share_a = (actions_a[key].to_i / total_a) * 100.0
        share_b = (actions_b[key].to_i / total_b) * 100.0
        diff = (share_a - share_b).abs
        max_diff = diff if diff > max_diff
      end
      max_diff.round(2)
    end

    def self.warmup_drop_pct(first_third, last_third, max_rps_diff_pct: 20.0)
      return nil unless first_third && last_third
      return nil if first_third["p95_ms"].nil? || last_third["p95_ms"].nil?
      return nil if first_third["p95_ms"].to_f <= 0.0 || first_third["rps"].to_f <= 0.0

      rps_diff = ((last_third["rps"].to_f / first_third["rps"].to_f) - 1.0).abs * 100.0
      return nil if rps_diff > max_rps_diff_pct

      ((first_third["p95_ms"].to_f - last_third["p95_ms"].to_f) / first_third["p95_ms"].to_f) * 100.0
    end

    def self.compute_delta_pct(base, other)
      return nil if base.nil? || other.nil? || base.to_f <= 0.0

      (((other.to_f / base.to_f) - 1.0) * 100.0).round(2)
    end

    def self.compute_delta_pp(base, other)
      return nil if base.nil? || other.nil?

      (other.to_f - base.to_f).round(3)
    end

    def self.fmt_ms(val)
      return "n/a" if val.nil?

      format("%.0fms", val.to_f)
    end

    def self.fmt_mib(val)
      return "n/a" if val.nil?

      format("%.0fMiB", val.to_f)
    end
  end
end
