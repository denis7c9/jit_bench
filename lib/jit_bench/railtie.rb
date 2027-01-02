# frozen_string_literal: true

require "time"

module JitBench
  # Integrates JitBench into a single explicitly opted-in Rails web process.
  # Never activates in console, rake, migrations, runner, or background job workers
  # (Sidekiq, GoodJob, Solid Queue, Resque, etc.) even if env vars are inherited.
  module RailsIntegration
    EXCLUDED_PROGS = %w[
      pumactl rake rspec minitest irb pry sidekiq good_job resque solid_queue
      jobs queue_worker
    ].freeze

    EXCLUDED_RAILS_SUBCOMMANDS = %w[
      console c runner r db:migrate db:prepare db:seed db:reset
      assets:precompile assets:clobber test generate g destroy d routes notes
    ].freeze

    ALLOWED_WEB_PROGS = %w[puma rackup].freeze

    class << self
      attr_reader :collector, :active_assignment, :last_boot_beacon

      # Returns true ONLY when the current process is explicitly opted in AND
      # is an actual target web server process (not a worker, rake, runner, or console).
      def eligible_process?(env: ENV, program_name: $PROGRAM_NAME, argv: ARGV,
                            rails_server: defined?(::Rails::Server),
                            rails_console: defined?(::Rails::Console),
                            sidekiq_cli: defined?(::Sidekiq::CLI))
        return false unless env["JIT_BENCH_ENABLED"] == "1"
        return false if env["JIT_BENCH_ROLE"] && env["JIT_BENCH_ROLE"] != "web"
        return false if rails_console || sidekiq_cli

        prog = File.basename(program_name.to_s)
        return false if EXCLUDED_PROGS.include?(prog)
        return false if argv.any? { |a| EXCLUDED_RAILS_SUBCOMMANDS.include?(a) || a.start_with?("db:", "assets:") }

        return true if rails_server
        return true if ALLOWED_WEB_PROGS.include?(prog)
        return true if prog == "rails" && %w[s server].include?(argv[0])

        false
      end

      def state_dir(env: ENV, app_root: nil)
        Config.resolve_state_dir(env: env, app_root: app_root)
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

        if assignment["release_id"] && assignment["release_id"] != "unknown"
          return nil unless current_release_id == assignment["release_id"]
        end

        assignment
      rescue ArgumentError, StandardError
        nil
      end

      # Writes a single boot beacon file so the coordinator can verify new VM
      # boot_id, active_jit, and release changes (including normal restore boots
      # and boots that rejected a stale/mismatched assignment).
      def write_boot_beacon!(store:, boot_id:, mode:, release_id:, active_jit:, run_id: nil, rejected_reason: nil)
        beacon = {
          "boot_id" => boot_id,
          "pid" => Process.pid,
          "mode" => mode,
          "run_id" => run_id,
          "active_jit" => active_jit,
          "release_id" => release_id,
          "ruby_version" => RUBY_VERSION,
          "rejected_reason" => rejected_reason,
          "booted_at" => Time.now.utc.iso8601(3)
        }
        store.write_boot_beacon(beacon)
        @last_boot_beacon = beacon
        beacon
      rescue StandardError
        nil
      end

      # Called before Rails automatically enables YJIT/ZJIT.
      def configure_rails!(config, env: ENV, app_root: nil, store: nil, eligibility_opts: {})
        return false unless eligible_process?(env: env, **eligibility_opts)

        store ||= Store.new(state_dir(env: env, app_root: app_root))
        release = Runtime.release_id(app_root: app_root || Dir.pwd, env: env)
        assignment = load_valid_assignment(store: store, current_release_id: release)
        return false unless assignment

        config.yjit = false if config.respond_to?(:yjit=)
        config.zjit = false if config.respond_to?(:zjit=)
        @active_assignment = assignment
        true
      end

      # Called inside the initializer to enable the assigned JIT and start collecting.
      # For normal boots (no active assignment), beacon emission happens later in
      # emit_normal_boot_beacon! (config.after_initialize) so Rails' own
      # :enable_yjit / :enable_zjit initializers have already run.
      def activate!(env: ENV, app_root: nil, store: nil, collector_options: {}, eligibility_opts: {})
        return nil unless eligible_process?(env: env, **eligibility_opts)

        store ||= Store.new(state_dir(env: env, app_root: app_root))
        root = app_root || Dir.pwd
        release = Runtime.release_id(app_root: root, env: env)
        assignment = @active_assignment || load_valid_assignment(store: store, current_release_id: release)
        return nil unless assignment

        boot_id = Runtime.boot_id
        target_jit = assignment.fetch("expected_jit")
        yjit_mem_size = assignment["yjit_mem_size"]
        Runtime.enable_jit!(target_jit, yjit_mem_size: yjit_mem_size)

        fp = Runtime.fingerprint(env: env, app_root: root)
        fp["yjit_mem_size"] = yjit_mem_size if target_jit.to_s.downcase == "yjit" && yjit_mem_size
        runtime_info = {
          "boot_id" => boot_id,
          "active_jit" => Runtime.active_jit,
          "release_id" => release,
          "ruby_version" => RUBY_VERSION,
          "fingerprint" => fp
        }

        write_boot_beacon!(
          store: store,
          boot_id: boot_id,
          mode: "experiment",
          release_id: release,
          active_jit: Runtime.active_jit,
          run_id: assignment["run_id"]
        )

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

      # Emits a normal-mode boot.json beacon after Rails finishes initializing
      # (including :enable_yjit / :enable_zjit), so active_jit reflects reality.
      def emit_normal_boot_beacon!(env: ENV, app_root: nil, store: nil, eligibility_opts: {})
        return nil unless eligible_process?(env: env, **eligibility_opts)
        return nil if @collector&.running? || @active_assignment

        store ||= Store.new(state_dir(env: env, app_root: app_root))
        root = app_root || Dir.pwd
        release = Runtime.release_id(app_root: root, env: env)
        raw_assignment = store.read_assignment(ignore_corrupt: true)
        rejected_reason =
          if raw_assignment && raw_assignment["release_id"] && release != "unknown" && raw_assignment["release_id"] != release
            "release_mismatch:#{raw_assignment["release_id"]}->#{release}"
          elsif raw_assignment
            "expired_or_invalid_assignment"
          end

        write_boot_beacon!(
          store: store,
          boot_id: Runtime.boot_id,
          mode: "normal",
          release_id: release,
          active_jit: Runtime.active_jit,
          run_id: raw_assignment&.dig("run_id"),
          rejected_reason: rejected_reason
        )
      end

      def reset!
        @collector&.stop!(flush_final: false)
        @collector = nil
        @active_assignment = nil
        @last_boot_beacon = nil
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

    # Register the post-enable_yjit beacon directly on Rails::Application::Finisher
    # (NOT on JitBench::Railtie). Declaring `after: :enable_yjit` on a Railtie
    # loaded before engines forces Rails' tsort to run :eager_load! before
    # active_storage.attached, crashing production boot with missing has_one_attached.
    if defined?(::Rails::Application)
      require "rails/application/finisher"
      unless ::Rails::Application::Finisher.initializers.any? { |i| i.name == "jit_bench.normal_boot_beacon" }
        ::Rails::Application::Finisher.initializer "jit_bench.normal_boot_beacon", after: :enable_yjit do
          JitBench::RailsIntegration.emit_normal_boot_beacon!
        end
      end
    end
  end
end
