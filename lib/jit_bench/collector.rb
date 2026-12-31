# frozen_string_literal: true

require "time"

module JitBench
  # Subscribes to ActiveSupport::Notifications ("process_action.action_controller")
  # and flushes snapshots on a single background thread once per interval (and on
  # explicit phase-boundary flush commands). Does nothing when not started.
  class Collector
    EVENT_NAME = "process_action.action_controller"

    attr_reader :run_id, :boot_id, :phase, :expected_jit, :active_jit,
                :seq, :started_at_utc, :expires_at_utc

    def initialize(store:, assignment:, runtime_info: {}, flush_interval_sec: 60.0,
                   sample_rate: 1.0, excluded_actions: ["Rails::HealthController#show"],
                   excluded_paths: ["/up"], notifications: nil,
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                   utc_clock: -> { Time.now.utc },
                   metrics_reader: SystemMetrics)
      @store = store
      @assignment = assignment
      @run_id = assignment.fetch("run_id")
      @boot_id = runtime_info.fetch("boot_id") { Runtime.boot_id }
      @phase = assignment.fetch("phase", "active")
      @expected_jit = assignment["expected_jit"]
      @active_jit = runtime_info.fetch("active_jit") { Runtime.active_jit }
      @runtime_info = runtime_info
      @flush_interval_sec = flush_interval_sec.to_f
      @sample_rate = sample_rate.to_f
      @excluded_actions = excluded_actions
      @excluded_paths = excluded_paths
      @notifications = notifications || (defined?(ActiveSupport::Notifications) ? ActiveSupport::Notifications : nil)
      @clock = clock
      @utc_clock = utc_clock
      @metrics_reader = metrics_reader

      @sampler = Sampler.new(
        sample_rate: @sample_rate,
        excluded_actions: @excluded_actions,
        excluded_paths: @excluded_paths
      )

      @seq = 0
      @running = false
      @expired_stopped = false
      @subscriber = nil
      @thread = nil
      @last_command_id = nil
      @window_start_mono = nil
      @window_start_utc = nil
      @window_start_cpu_ms = nil
      @started_at_utc = nil
      @expires_at_utc = assignment["expires_at"]
      @expires_at_time = parse_time(@expires_at_utc)
      @flush_mutex = Mutex.new
      @stop_queue = Queue.new
    end

    def running?
      @running
    end

    def start!
      return false if @running

      now_mono = @clock.call
      now_utc = @utc_clock.call
      @window_start_mono = now_mono
      @window_start_utc = now_utc
      @started_at_utc = now_utc.iso8601(3)
      @window_start_cpu_ms = @metrics_reader.cpu_time_ms
      @running = true

      subscribe!
      # Publish an immediate boot snapshot (seq 0) so the coordinator can verify
      # boot_id, active_jit, release_id, and fingerprint without waiting 60s.
      flush!(reason: "boot")
      start_thread!
      true
    end

    def stop!(flush_final: true)
      return false unless @running

      @running = false
      @stop_queue << :stop
      if @thread && @thread != Thread.current
        @thread.join(5)
        @thread = nil
      end
      unsubscribe!
      flush!(reason: "stop") if flush_final
      true
    end

    # Checks if a command file targets this run/boot and executes flush/stop.
    def process_command!
      cmd = @store.read_command
      return nil unless cmd
      return nil unless cmd["run_id"] == @run_id
      return nil if cmd["boot_id"] && cmd["boot_id"] != @boot_id

      cmd_id = cmd["command_id"]
      return nil if cmd_id && cmd_id == @last_command_id

      @last_command_id = cmd_id
      case cmd["action"]
      when "flush"
        flush!(reason: "command:#{cmd["reason"] || "boundary"}", command_id: cmd_id)
      when "stop"
        stop!(flush_final: true)
      end
      cmd["action"]
    end

    # Drains the current request window outside the request lock and writes an
    # atomic snapshot file. Returns the written snapshot hash.
    def flush!(reason: "interval", command_id: nil)
      @flush_mutex.synchronize do
        now_mono = @clock.call
        now_utc = @utc_clock.call
        now_cpu_ms = @metrics_reader.cpu_time_ms
        rss = @metrics_reader.rss_mib

        drained = @sampler.drain
        duration_sec = [now_mono - (@window_start_mono || now_mono), 0.0].max
        cpu_delta_ms =
          if now_cpu_ms && @window_start_cpu_ms
            [now_cpu_ms - @window_start_cpu_ms, 0.0].max.round(3)
          end

        @seq += 1
        snapshot = {
          "run_id" => @run_id,
          "boot_id" => @boot_id,
          "seq" => @seq,
          "phase" => @assignment["phase"],
          "expected_jit" => @expected_jit,
          "active_jit" => @active_jit,
          "reason" => reason,
          "command_id" => command_id,
          "pid" => Process.pid,
          "started_at" => @window_start_utc&.iso8601(3),
          "ended_at" => now_utc.iso8601(3),
          "heartbeat_at" => now_utc.iso8601(3),
          "duration_sec" => duration_sec.round(4),
          "sample_rate" => @sample_rate,
          "requests" => drained[:requests],
          "errors" => drained[:errors],
          "http_5xx" => drained[:http_5xx],
          "exceptions" => drained[:exceptions],
          "sampled" => drained[:sampled],
          "histogram" => drained[:histogram].to_h,
          "actions" => drained[:actions],
          "rss_mib" => rss,
          "cpu_ms" => cpu_delta_ms,
          "release_id" => @runtime_info["release_id"],
          "ruby_version" => @runtime_info["ruby_version"] || RUBY_VERSION,
          "fingerprint" => @runtime_info["fingerprint"],
          "stopped" => !@running || @expired_stopped
        }

        @window_start_mono = now_mono
        @window_start_utc = now_utc
        @window_start_cpu_ms = now_cpu_ms

        @store.write_snapshot(snapshot)
        snapshot
      end
    end

    # Exposed for unit testing subscription behavior without ActiveSupport.
    def handle_event(_name, started, finished, _id, payload)
      return if @expired_stopped
      return unless payload.is_a?(Hash)

      duration_ms = (finished.to_f - started.to_f) * 1000.0
      controller = payload[:controller]
      action_name = payload[:action]
      action = controller && action_name ? "#{controller}##{action_name}" : nil
      path = payload[:path]&.to_s&.split("?")&.first
      has_exception = !payload[:exception].nil? || !payload[:exception_object].nil?

      @sampler.record(
        duration_ms: duration_ms,
        status: payload[:status],
        has_exception: has_exception,
        action: action,
        path: path
      )
    end

    private

    def subscribe!
      return unless @notifications

      if @notifications.respond_to?(:monotonic_subscribe)
        @subscriber = @notifications.monotonic_subscribe(EVENT_NAME) do |name, started, finished, id, payload|
          handle_event(name, started, finished, id, payload)
        end
      elsif @notifications.respond_to?(:subscribe)
        @subscriber = @notifications.subscribe(EVENT_NAME) do |name, started, finished, id, payload|
          handle_event(name, started, finished, id, payload)
        end
      end
    end

    def unsubscribe!
      return unless @notifications && @subscriber

      @notifications.unsubscribe(@subscriber) if @notifications.respond_to?(:unsubscribe)
      @subscriber = nil
    end

    def start_thread!
      @thread = Thread.new do
        Thread.current.name = "jit_bench-flush" if Thread.current.respond_to?(:name=)
        next_flush = @clock.call + @flush_interval_sec

        while @running
          if assignment_expired?
            @expired_stopped = true
            unsubscribe!
            flush!(reason: "expired")
            break
          end

          begin
            process_command!
          rescue StandardError
            # Never crash the web process on a transient filesystem error.
          end

          break unless @running

          if @clock.call >= next_flush
            begin
              flush!(reason: "interval")
            rescue StandardError
              # Keep serving requests even if disk temporarily fails.
            end
            next_flush = @clock.call + @flush_interval_sec
          end

          wait_slice = [next_flush - @clock.call, 1.0].min
          wait_slice = 0.05 if wait_slice < 0.05
          begin
            @stop_queue.pop(timeout: wait_slice)
          rescue ThreadError
            # timeout reached
          end
        end
      end
    end

    def assignment_expired?
      return false unless @expires_at_time

      @utc_clock.call >= @expires_at_time
    end

    def parse_time(raw)
      return nil if raw.nil? || raw.to_s.empty?

      Time.iso8601(raw.to_s)
    rescue ArgumentError
      nil
    end
  end
end
