# frozen_string_literal: true

module JitBench
  # Thread-safe in-memory accumulator for a single flush window.
  # Keeps request-path work to integer/histogram updates under a brief Mutex.
  # Never stores URLs, params, headers, exception messages, or user IDs.
  class Sampler
    MAX_ACTIONS = 64
    OTHER_KEY = "other"

    attr_reader :sample_rate, :excluded_actions, :excluded_paths

    def initialize(sample_rate: 1.0, excluded_actions: ["Rails::HealthController#show"], excluded_paths: ["/up"], rng: Random.new)
      @sample_rate = sample_rate.to_f
      @excluded_actions = Array(excluded_actions).map(&:to_s)
      @excluded_paths = Array(excluded_paths).map(&:to_s)
      @rng = rng
      @mutex = Mutex.new
      @buffer = fresh_buffer
    end

    # Records a single controller event with pre-extracted scalar fields.
    def record(duration_ms:, status: nil, has_exception: false, action: nil, path: nil)
      return false if excluded?(action: action, path: path)

      is_5xx = !status.nil? && status.to_i >= 500
      is_error = is_5xx || !!has_exception
      action_key = normalize_action(action)
      sample = @sample_rate >= 1.0 || @rng.rand < @sample_rate

      @mutex.synchronize do
        buf = @buffer
        buf[:requests] += 1
        buf[:errors] += 1 if is_error
        buf[:http_5xx] += 1 if is_5xx
        buf[:exceptions] += 1 if has_exception

        if sample
          buf[:sampled] += 1
          buf[:histogram].record(duration_ms)
        end

        actions = buf[:actions]
        if actions.key?(action_key)
          actions[action_key] += 1
        elsif actions.size < MAX_ACTIONS
          actions[action_key] = 1
        else
          actions[OTHER_KEY] = (actions[OTHER_KEY] || 0) + 1
        end
      end

      true
    end

    # Atomically swaps the active buffer and returns the drained data.
    def drain
      @mutex.synchronize do
        drained = @buffer
        @buffer = fresh_buffer
        drained
      end
    end

    # Non-destructive snapshot copy for tests/inspection.
    def peek
      @mutex.synchronize do
        {
          requests: @buffer[:requests],
          errors: @buffer[:errors],
          http_5xx: @buffer[:http_5xx],
          exceptions: @buffer[:exceptions],
          sampled: @buffer[:sampled],
          histogram: Histogram.new(
            buckets: @buffer[:histogram].buckets,
            underflow: @buffer[:histogram].underflow,
            overflow: @buffer[:histogram].overflow,
            total_count: @buffer[:histogram].total_count
          ),
          actions: @buffer[:actions].dup
        }
      end
    end

    private

    def fresh_buffer
      {
        requests: 0,
        errors: 0,
        http_5xx: 0,
        exceptions: 0,
        sampled: 0,
        histogram: Histogram.new,
        actions: {}
      }
    end

    def excluded?(action:, path:)
      return true if action && @excluded_actions.include?(action.to_s)
      return true if path && @excluded_paths.include?(path.to_s)

      false
    end

    def normalize_action(action)
      str = action.to_s.strip
      return OTHER_KEY if str.empty?

      # Keep strictly Controller#action characters; strip any query/path noise.
      clean = str.split("?").first
      clean.match?(/\A[A-Za-z0-9_:]+#[A-Za-z0-9_!?=]+\z/) ? clean : OTHER_KEY
    end
  end
end
