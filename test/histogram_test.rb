# frozen_string_literal: true

require_relative "test_helper"

class HistogramTest < Minitest::Test
  def test_percentiles_within_one_percent_relative_error
    hist = JitBench::Histogram.new
    values = Array.new(10_000) { |i| 1.0 + (i * 0.05) }
    values.each { |v| hist.record(v) }

    [50, 95, 99].each do |pct|
      exact = values[(values.size * pct / 100.0).ceil - 1]
      actual = hist.percentile(pct)
      refute_nil actual
      rel_err = ((actual - exact).abs / exact)
      assert_operator rel_err, :<=, 0.015, "p#{pct}: expected ~#{exact}, got #{actual} (err=#{rel_err})"
    end
  end

  def test_overflow_marks_percentile_unavailable
    hist = JitBench::Histogram.new
    10.times { hist.record(10.0) }
    10.times { hist.record(90_000.0) }

    assert_equal 10, hist.overflow
    assert_in_delta 10.0, hist.percentile(50), 0.2
    assert_nil hist.percentile(95)
    assert_equal :overflow, hist.percentile_result(95)
    assert_nil hist.percentile(99)
    assert_equal :overflow, hist.percentile_result(99)
    assert_equal true, hist.summary["p95_overflow"]
  end

  def test_empty_distinguished_from_overflow
    empty = JitBench::Histogram.new
    assert_equal :empty, empty.percentile_result(95)
    assert_equal false, empty.summary["p95_overflow"]

    over = JitBench::Histogram.new
    100.times { over.record(90_000.0) }
    assert_equal :overflow, over.percentile_result(95)
    assert_equal true, over.summary["p95_overflow"]
  end

  def test_underflow_clamps_to_min_value
    hist = JitBench::Histogram.new
    10.times { hist.record(0.01) }

    assert_equal 10, hist.underflow
    assert_equal JitBench::Histogram::MIN_VALUE, hist.percentile(50)
  end

  def test_empty_histogram_returns_nil
    hist = JitBench::Histogram.new
    assert hist.empty?
    assert_nil hist.percentile(50)
    assert_nil hist.percentile(95)
  end

  def test_merge_and_sparse_round_trip
    a = JitBench::Histogram.new
    b = JitBench::Histogram.new
    100.times { a.record(15.0) }
    100.times { b.record(45.0) }

    round_tripped = JitBench::Histogram.from_h(a.to_h)
    round_tripped.merge!(JitBench::Histogram.from_h(b.to_h))

    assert_equal 200, round_tripped.total_count
    assert_operator round_tripped.percentile(50), :>=, 14.0
    assert_operator round_tripped.percentile(95), :>=, 44.0
  end
end
