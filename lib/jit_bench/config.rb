# frozen_string_literal: true

module JitBench
  class Config
    SCHEMA_VERSION = 1

    PRESETS = {
      "quick" => { warmup: 15 * 60, duration: 60 * 60 },
      "standard" => { warmup: 30 * 60, duration: 2 * 60 * 60 },
      "deep" => { warmup: 45 * 60, duration: 6 * 60 * 60 }
    }.freeze

    ALLOWED_ORDERS = [
      %w[yjit zjit].freeze,
      %w[zjit yjit].freeze,
      %w[yjit yjit].freeze,
      %w[zjit zjit].freeze
    ].freeze

    ALLOWED_RESTART_ADAPTERS = %w[manual puma].freeze

    DEFAULT_THRESHOLDS = {
      min_events: 5_000,
      max_rps_diff_pct: 20.0,
      max_action_shift_pp: 10.0,
      max_other_share_pct: 20.0,
      max_warmup_drop_pct: 10.0,
      min_p95_diff_pct: 5.0,
      max_rss_growth_pct: 15.0,
      max_error_delta_pp: 0.5
    }.freeze

    DURATION_RE = /\A(\d+)(s|m|h)\z/
    UNIT_SECONDS = { "s" => 1, "m" => 60, "h" => 3600 }.freeze

    attr_accessor :state_dir, :log_file, :mode, :warmup_sec, :duration_sec,
                  :order, :restart_adapter, :state_file, :health_url,
                  :sample_rate, :flush_interval_sec, :poll_interval_sec,
                  :boot_timeout_sec, :command_timeout_sec, :heartbeat_timeout_sec,
                  :min_coverage_ratio, :max_restart_attempts, :assignment_ttl_sec,
                  :max_rss_mib, :max_error_pct, :max_p95_ms,
                  :excluded_actions, :excluded_paths, :thresholds,
                  :ruby_bin, :release_id, :original_jit, :yjit_mem_size, :dry_run, :assume_yes

    # Single source of truth for state_dir priority across CLI and Railtie:
    #   1. explicit flag (--state-dir)
    #   2. JIT_BENCH_STATE_DIR environment variable
    #   3. <app_root>/tmp/jit_bench
    def self.resolve_state_dir(explicit: nil, env: ENV, app_root: nil)
      if explicit && !explicit.to_s.strip.empty?
        return File.expand_path(explicit.to_s.strip)
      end

      env_dir = env["JIT_BENCH_STATE_DIR"].to_s.strip
      return File.expand_path(env_dir) unless env_dir.empty?

      root = app_root || (defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root ? ::Rails.root.to_s : Dir.pwd)
      File.expand_path(File.join(root, "tmp", "jit_bench"))
    end

    def initialize(attrs = {})
      @state_dir = self.class.resolve_state_dir(
        explicit: attrs[:state_dir],
        env: attrs.fetch(:env, ENV),
        app_root: attrs[:app_root]
      )
      @log_file = attrs[:log_file]
      @mode = attrs.fetch(:mode, "standard").to_s
      preset = PRESETS.fetch(@mode) { raise ConfigError, "Unknown mode '#{@mode}' (expected: #{PRESETS.keys.join(", ")})" }

      @warmup_sec = attrs.key?(:warmup_sec) && !attrs[:warmup_sec].nil? ? parse_duration(attrs[:warmup_sec], allow_zero: true) : preset[:warmup]
      @duration_sec = attrs.key?(:duration_sec) && !attrs[:duration_sec].nil? ? parse_duration(attrs[:duration_sec], allow_zero: false) : preset[:duration]
      @order = normalize_order(attrs.fetch(:order, %w[yjit zjit]))
      @restart_adapter = attrs.fetch(:restart_adapter, "manual").to_s
      @state_file = attrs[:state_file]
      @health_url = attrs[:health_url]
      @sample_rate = normalize_sample_rate(attrs.fetch(:sample_rate, 1.0))
      @flush_interval_sec = attrs.fetch(:flush_interval_sec, 60.0).to_f
      @poll_interval_sec = attrs.fetch(:poll_interval_sec, 5.0).to_f
      @boot_timeout_sec = attrs.key?(:boot_timeout_sec) && !attrs[:boot_timeout_sec].nil? ? parse_duration(attrs[:boot_timeout_sec], allow_zero: false) : 120
      @command_timeout_sec = attrs.key?(:command_timeout_sec) && !attrs[:command_timeout_sec].nil? ? parse_duration(attrs[:command_timeout_sec], allow_zero: false) : 30
      @heartbeat_timeout_sec = attrs.key?(:heartbeat_timeout_sec) && !attrs[:heartbeat_timeout_sec].nil? ? parse_duration(attrs[:heartbeat_timeout_sec], allow_zero: false) : [@flush_interval_sec * 3, 180].max.to_i
      @min_coverage_ratio = attrs.fetch(:min_coverage_ratio, 0.90).to_f
      @max_restart_attempts = attrs.fetch(:max_restart_attempts, 3).to_i
      @assignment_ttl_sec = attrs[:assignment_ttl_sec]
      @max_rss_mib = attrs[:max_rss_mib]&.to_f
      @max_error_pct = attrs[:max_error_pct]&.to_f
      @max_p95_ms = attrs[:max_p95_ms]&.to_f
      @excluded_actions = Array(attrs.fetch(:excluded_actions, ["Rails::HealthController#show"])).map(&:to_s)
      @excluded_paths = Array(attrs.fetch(:excluded_paths, ["/up"])).map(&:to_s)
      @thresholds = DEFAULT_THRESHOLDS.merge((attrs[:thresholds] || {}).transform_keys(&:to_sym))
      @ruby_bin = attrs.fetch(:ruby_bin, RbConfig.ruby)
      @release_id = attrs[:release_id]
      @original_jit = attrs[:original_jit]&.to_s&.downcase
      @yjit_mem_size = attrs[:yjit_mem_size]&.to_i
      @dry_run = !!attrs.fetch(:dry_run, false)
      @assume_yes = !!attrs.fetch(:assume_yes, false)

      validate!
    end

    def validate!
      unless ALLOWED_RESTART_ADAPTERS.include?(@restart_adapter)
        raise ConfigError, "Unknown restart adapter '#{@restart_adapter}' (expected: #{ALLOWED_RESTART_ADAPTERS.join(", ")})"
      end

      if @restart_adapter == "puma" && (@state_file.nil? || @state_file.to_s.strip.empty?)
        raise ConfigError, "--state-file is required when --restart puma is used"
      end

      if @original_jit && !%w[yjit zjit none].include?(@original_jit)
        raise ConfigError, "Invalid --original-jit '#{@original_jit}' (expected: yjit, zjit, or none)"
      end

      if @yjit_mem_size && @yjit_mem_size <= 0
        raise ConfigError, "yjit_mem_size must be > 0 (got #{@yjit_mem_size})"
      end

      raise ConfigError, "warmup must be >= 0 seconds" if @warmup_sec.negative?
      raise ConfigError, "duration must be > 0 seconds" if @duration_sec <= 0
      raise ConfigError, "flush_interval_sec must be > 0" if @flush_interval_sec <= 0
      raise ConfigError, "poll_interval_sec must be > 0" if @poll_interval_sec <= 0
      raise ConfigError, "command_timeout_sec must be > 0" if @command_timeout_sec <= 0
      raise ConfigError, "heartbeat_timeout_sec must be > 0" if @heartbeat_timeout_sec <= 0
      raise ConfigError, "min_coverage_ratio must be in (0, 1]" if @min_coverage_ratio <= 0.0 || @min_coverage_ratio > 1.0
      raise ConfigError, "max_restart_attempts must be >= 1" if @max_restart_attempts < 1
      raise ConfigError, "max_rss_mib must be > 0" if @max_rss_mib && @max_rss_mib <= 0
      raise ConfigError, "max_error_pct must be between 0 and 100" if @max_error_pct && (@max_error_pct.negative? || @max_error_pct > 100)
      raise ConfigError, "max_p95_ms must be > 0" if @max_p95_ms && @max_p95_ms <= 0
      self
    end

    def computed_assignment_ttl_sec
      return @assignment_ttl_sec.to_i if @assignment_ttl_sec

      (@warmup_sec + @duration_sec + @boot_timeout_sec + 300).to_i
    end

    def total_planned_sec
      (@warmup_sec + @duration_sec) * 2
    end

    def planned_restarts
      3
    end

    def to_h
      {
        "state_dir" => @state_dir,
        "log_file" => @log_file,
        "mode" => @mode,
        "warmup_sec" => @warmup_sec,
        "duration_sec" => @duration_sec,
        "order" => @order,
        "restart_adapter" => @restart_adapter,
        "state_file" => @state_file,
        "health_url" => @health_url,
        "sample_rate" => @sample_rate,
        "flush_interval_sec" => @flush_interval_sec,
        "poll_interval_sec" => @poll_interval_sec,
        "boot_timeout_sec" => @boot_timeout_sec,
        "command_timeout_sec" => @command_timeout_sec,
        "heartbeat_timeout_sec" => @heartbeat_timeout_sec,
        "min_coverage_ratio" => @min_coverage_ratio,
        "max_restart_attempts" => @max_restart_attempts,
        "max_rss_mib" => @max_rss_mib,
        "max_error_pct" => @max_error_pct,
        "max_p95_ms" => @max_p95_ms,
        "original_jit" => @original_jit,
        "yjit_mem_size" => @yjit_mem_size,
        "excluded_actions" => @excluded_actions,
        "excluded_paths" => @excluded_paths,
        "thresholds" => @thresholds.transform_keys(&:to_s)
      }
    end

    def self.parse_duration(value, allow_zero: false)
      new_val =
        case value
        when Integer, Float
          value.to_i
        when String
          match = DURATION_RE.match(value.strip)
          unless match
            raise ConfigError, "Invalid duration '#{value}': explicit unit required (e.g. 30s, 15m, 2h)"
          end

          match[1].to_i * UNIT_SECONDS.fetch(match[2])
        else
          raise ConfigError, "Invalid duration '#{value.inspect}'"
        end

      if allow_zero
        raise ConfigError, "Duration must be >= 0" if new_val.negative?
      elsif new_val <= 0
        raise ConfigError, "Duration must be > 0"
      end

      new_val
    end

    def self.format_duration(seconds)
      sec = seconds.to_i
      return "#{sec}s" if sec < 60
      return "#{sec / 60}m" if (sec % 60).zero? && sec < 3600
      return "#{sec / 3600}h" if (sec % 3600).zero?

      hours = sec / 3600
      mins = (sec % 3600) / 60
      rem = sec % 60
      parts = []
      parts << "#{hours}h" if hours.positive?
      parts << "#{mins}m" if mins.positive?
      parts << "#{rem}s" if rem.positive?
      parts.join(" ")
    end

    def self.parse_sample_rate(value)
      return value.to_f if value.is_a?(Numeric)

      str = value.to_s.strip
      if str.end_with?("%")
        Float(str.delete_suffix("%")) / 100.0
      else
        Float(str)
      end
    rescue ArgumentError
      raise ConfigError, "Invalid sample rate '#{value}' (expected e.g. 10%, 100%, or 0.1)"
    end

    private

    def parse_duration(value, allow_zero:)
      self.class.parse_duration(value, allow_zero: allow_zero)
    end

    def normalize_order(raw)
      list =
        case raw
        when String then raw.split(",").map { |s| s.strip.downcase }
        when Array then raw.map { |s| s.to_s.strip.downcase }
        else raise ConfigError, "Invalid order '#{raw.inspect}'"
        end

      unless ALLOWED_ORDERS.include?(list)
        raise ConfigError, "Invalid order '#{list.join(",")}' (expected: yjit,zjit, zjit,yjit, yjit,yjit, or zjit,zjit)"
      end

      list
    end

    def normalize_sample_rate(raw)
      rate = self.class.parse_sample_rate(raw)
      if rate <= 0.0 || rate > 1.0
        raise ConfigError, "sample rate must be in (0, 1] (or 1%..100%), got #{raw}"
      end

      rate
    end
  end
end
