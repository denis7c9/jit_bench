# frozen_string_literal: true

require "time"

module JitBench
  # Integrates JitBench into a single explicitly opted-in Rails web process.
  # Never activates in console, rake, migrations, or background jobs.
  module RailsIntegration
    class << self
      attr_reader :collector, :active_assignment

      # Returns true when the current process is allowed to participate.
      def eligible_process?(env: ENV, program_name: $PROGRAM_NAME, argv: ARGV)
        return false unless env["JIT_BENCH_ENABLED"] == "1"
        return false if defined?(::Rails::Console)
        return false if env["JIT_BENCH_ROLE"] && env["JIT_BENCH_ROLE"] != "web"

        prog = File.basename(program_name.to_s)
        return false if %w[rake rspec].include?(prog)
        return false if argv.any? { |a| %w[console c db:migrate db:prepare assets:precompile].include?(a) }

        true
      end

      def state_dir(env: ENV, app_root: nil)
        return env["JIT_BENCH_STATE_DIR"] if env["JIT_BENCH_STATE_DIR"] && !env["JIT_BENCH_STATE_DIR"].empty?

        root = app_root || (defined?(::Rails) && ::Rails.respond_to?(:root) && ::Rails.root ? ::Rails.root.to_s : Dir.pwd)
        File.join(root, "tmp", "jit_bench")
      end

      # Loads and validates assignment.json. Expired, corrupt, or release-mismatched
      # assignments are ignored safely so normal app defaults remain intact.
      def load_valid_assignment(store:, current_release_id:, now: Time.now.utc)
        assignment = store.read_assignment(ignore_corrupt: true)
        return nil unless assignment
        return nil unless assignment["schema_version"] == Store::SCHEMA_VERSION
        return nil unless assignment["run_id"] && assignment["expected_jit"]

        if assignment["expires_at"]
          expires = Time.iso8601(assignment["expires_at"].to_s)
          return nil if now >= expires
        end

        if assignment["release_id"] && assignment["release_id"] != "unknown" && current_release_id != "unknown"
          return nil if assignment["release_id"] != current_release_id
        end

        assignment
      rescue ArgumentError, StandardError
        nil
      end

      # Called before Rails automatically enables YJIT/ZJIT.
      def configure_rails!(config, env: ENV)
        return false unless eligible_process?(env: env)

        store = Store.new(state_dir(env: env))
        release = Runtime.release_id(env: env)
        assignment = load_valid_assignment(store: store, current_release_id: release)
        return false unless assignment

        config.yjit = false if config.respond_to?(:yjit=)
        config.zjit = false if config.respond_to?(:zjit=)
        @active_assignment = assignment
        true
      end

      # Called inside the initializer to enable the assigned JIT and start collecting.
      def activate!(env: ENV, app_root: nil, store: nil, collector_options: {})
        return nil unless eligible_process?(env: env)

        store ||= Store.new(state_dir(env: env, app_root: app_root))
        release = Runtime.release_id(app_root: app_root || Dir.pwd, env: env)
        assignment = @active_assignment || load_valid_assignment(store: store, current_release_id: release)
        return nil unless assignment

        target_jit = assignment.fetch("expected_jit")
        Runtime.enable_jit!(target_jit)

        fp = Runtime.fingerprint(env: env, app_root: app_root || Dir.pwd)
        runtime_info = {
          "boot_id" => Runtime.boot_id,
          "active_jit" => Runtime.active_jit,
          "release_id" => release,
          "ruby_version" => RUBY_VERSION,
          "fingerprint" => fp
        }

        opts = {
          store: store,
          assignment: assignment,
          runtime_info: runtime_info,
          flush_interval_sec: assignment.fetch("flush_interval_sec", 60.0),
          sample_rate: assignment.fetch("sample_rate", 1.0),
          excluded_actions: assignment.fetch("excluded_actions", ["Rails::HealthController#show"]),
          excluded_paths: assignment.fetch("excluded_paths", ["/up"])
        }.merge(collector_options)

        @collector = Collector.new(**opts)
        @collector.start!
        @collector
      end

      def reset!
        @collector&.stop!(flush_final: false)
        @collector = nil
        @active_assignment = nil
      end
    end
  end

  if defined?(::Rails::Railtie)
    class Railtie < ::Rails::Railtie
      config.before_initialize do |app|
        JitBench::RailsIntegration.configure_rails!(app.config)
      end

      initializer "jit_bench.activate", after: :load_config_initializers do
        JitBench::RailsIntegration.activate!
      end

      at_exit do
        JitBench::RailsIntegration.collector&.stop!(flush_final: true)
      end
    end
  end
end
