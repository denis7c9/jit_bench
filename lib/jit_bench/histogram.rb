# frozen_string_literal: true

module JitBench
  # Fixed-memory logarithmic histogram with <= 1% relative error across
  # [MIN_VALUE, MAX_VALUE] ms. Tracks underflow and overflow counts explicitly
  # so percentiles falling outside the range are distinguished from empty data.
  class Histogram
    MIN_VALUE = 0.1
    MAX_VALUE = 60_000.0
    GROWTH = 1.01
    LOG_GROWTH = Math.log(GROWTH)
    LOG_MIN = Math.log(MIN_VALUE)
    BUCKET_COUNT = ((Math.log(MAX_VALUE) - LOG_MIN) / LOG_GROWTH).ceil + 1

    attr_reader :buckets, :underflow, :overflow, :total_count

    def initialize(buckets: nil, underflow: 0, overflow: 0, total_count: nil)
      if buckets
        if buckets.length != BUCKET_COUNT
          raise ArgumentError, "Expected #{BUCKET_COUNT} buckets, got #{buckets.length}"
        end

        @buckets = buckets.map(&:to_i)
      else
        @buckets = Array.new(BUCKET_COUNT, 0)
      end

      @underflow = underflow.to_i
      @overflow = overflow.to_i
      @total_count = total_count.nil? ? (@buckets.sum + @underflow + @overflow) : total_count.to_i
    end

    def record(value_ms)
      return if value_ms.nil?

      val = value_ms.to_f
      return if val.nan?

      @total_count += 1
      if val < MIN_VALUE
        @underflow += 1
      elsif val > MAX_VALUE
        @overflow += 1
      else
        idx = bucket_index(val)
        @buckets[idx] += 1
      end
    end

    def merge!(other)
      other_buckets = other.buckets
      i = 0
      while i < BUCKET_COUNT
        @buckets[i] += other_buckets[i]
        i += 1
      end
      @underflow += other.underflow
      @overflow += other.overflow
      @total_count += other.total_count
      self
    end

    def empty?
      @total_count.zero?
    end

    # Returns:
    #   :empty    when no samples were recorded
    #   :overflow when the requested percentile exceeds MAX_VALUE
    #   Float     percentile value in ms (underflow clamps to MIN_VALUE)
    def percentile_result(pct)
      return :empty if @total_count.zero?
      raise ArgumentError, "percentile must be in (0, 100]" if pct <= 0 || pct > 100

      target = (pct / 100.0) * @total_count
      cumulative = @underflow
      return MIN_VALUE if cumulative >= target

      i = 0
      while i < BUCKET_COUNT
        cumulative += @buckets[i]
        return bucket_midpoint(i) if cumulative >= target

        i += 1
      end

      :overflow
    end

    # Returns percentile value in ms, or nil if empty or outside [MIN_VALUE, MAX_VALUE].
    def percentile(pct)
      res = percentile_result(pct)
      res.is_a?(Numeric) ? res : nil
    end

    def summary
      p50 = percentile_result(50)
      p95 = percentile_result(95)
      p99 = percentile_result(99)
      {
        "count" => @total_count,
        "underflow" => @underflow,
        "overflow" => @overflow,
        "p50_ms" => p50.is_a?(Numeric) ? p50.round(3) : nil,
        "p95_ms" => p95.is_a?(Numeric) ? p95.round(3) : nil,
        "p99_ms" => p99.is_a?(Numeric) ? p99.round(3) : nil,
        "p95_overflow" => p95 == :overflow,
        "p99_overflow" => p99 == :overflow
      }
    end

    # Compact sparse representation for JSON snapshots.
    def to_h
      sparse = {}
      @buckets.each_with_index do |count, idx|
        sparse[idx.to_s] = count if count.positive?
      end
      {
        "bucket_count" => BUCKET_COUNT,
        "min_ms" => MIN_VALUE,
        "max_ms" => MAX_VALUE,
        "growth" => GROWTH,
        "underflow" => @underflow,
        "overflow" => @overflow,
        "total_count" => @total_count,
        "buckets" => sparse
      }
    end

    def self.from_h(data)
      return new unless data.is_a?(Hash)

      buckets = Array.new(BUCKET_COUNT, 0)
      raw_buckets = data["buckets"]
      if raw_buckets.is_a?(Hash)
        raw_buckets.each do |idx_str, count|
          idx = idx_str.to_i
          buckets[idx] = count.to_i if idx >= 0 && idx < BUCKET_COUNT
        end
      end

      new(
        buckets: buckets,
        underflow: data["underflow"].to_i,
        overflow: data["overflow"].to_i,
        total_count: data["total_count"]
      )
    end

    def self.bucket_lower_bound(index)
      MIN_VALUE * (GROWTH**index)
    end

    def self.bucket_upper_bound(index)
      [MIN_VALUE * (GROWTH**(index + 1)), MAX_VALUE].min
    end

    private

    def bucket_index(val)
      idx = ((Math.log(val) - LOG_MIN) / LOG_GROWTH).floor
      return 0 if idx.negative?
      return BUCKET_COUNT - 1 if idx >= BUCKET_COUNT

      idx
    end

    def bucket_midpoint(idx)
      low = self.class.bucket_lower_bound(idx)
      high = self.class.bucket_upper_bound(idx)
      (low + high) / 2.0
    end
  end
end
