# frozen_string_literal: true

module JitBench
  module Restarter
    class Base
      def name = raise NotImplementedError
      def preflight! = { "ok" => true, "details" => name }
      def restart!(assignment:, output: $stdout) = raise NotImplementedError
    end

    # Default manual mode: prints instructions and waits for operator restart.
    class Manual < Base
      def name = "manual"

      def preflight!
        { "ok" => true, "details" => "manual restart mode (no state file required)" }
      end

      def restart!(assignment:, output: $stdout)
        jit = assignment["expected_jit"]
        phase = assignment["phase"]
        run_id = assignment["run_id"]
        if phase == "restore"
          output.puts "[JitBench] Please restart the target web instance now to restore the original JIT configuration (run=#{run_id})."
        else
          output.puts "[JitBench] Please restart the target web instance now for phase=#{phase} expected_jit=#{jit} (run=#{run_id})."
        end
        output.flush if output.respond_to?(:flush)
        true
      rescue SystemCallError, IOError
        true
      end
    end

    # Full VM replacement via `pumactl -S <state-file> restart` with hard
    # wall-clock timeouts and no shell interpolation.
    class Puma < Base
      attr_reader :state_file, :pumactl_bin, :status_timeout_sec, :restart_timeout_sec

      def initialize(state_file:, pumactl_bin: "pumactl",
                     status_timeout_sec: 10, restart_timeout_sec: 30,
                     runner: Subprocess.method(:run))
        @state_file = File.expand_path(state_file)
        @pumactl_bin = pumactl_bin
        @status_timeout_sec = status_timeout_sec
        @restart_timeout_sec = restart_timeout_sec
        @runner = runner
      end

      def name = "puma"

      def preflight!
        unless File.exist?(@state_file)
          return { "ok" => false, "error" => "Puma state file not found: #{@state_file}" }
        end

        unless File.readable?(@state_file)
          return { "ok" => false, "error" => "Puma state file is not readable: #{@state_file}" }
        end

        stdout, stderr, status, timed_out = @runner.call(
          nil, @pumactl_bin, "-S", @state_file, "status",
          timeout_sec: @status_timeout_sec
        )
        if timed_out
          return { "ok" => false, "error" => "pumactl status timed out after #{@status_timeout_sec}s" }
        end

        if status&.success?
          { "ok" => true, "details" => stdout.strip }
        else
          { "ok" => false, "error" => "pumactl status failed: #{(stderr.empty? ? stdout : stderr).strip}" }
        end
      rescue Errno::ENOENT
        { "ok" => false, "error" => "pumactl executable not found: #{@pumactl_bin}" }
      rescue StandardError => e
        { "ok" => false, "error" => "#{e.class}: #{e.message}" }
      end

      def restart!(assignment:, output: $stdout)
        stdout, stderr, status, timed_out = @runner.call(
          nil, @pumactl_bin, "-S", @state_file, "restart",
          timeout_sec: @restart_timeout_sec
        )
        if timed_out
          raise RestartError, "pumactl restart timed out after #{@restart_timeout_sec}s for phase=#{assignment["phase"]}"
        end

        unless status&.success?
          msg = (stderr.empty? ? stdout : stderr).strip
          raise RestartError, "pumactl restart failed for phase=#{assignment["phase"]}: #{msg}"
        end

        begin
          output.puts "[JitBench] Requested Puma restart for phase=#{assignment["phase"]} expected_jit=#{assignment["expected_jit"]}"
          output.flush if output.respond_to?(:flush)
        rescue SystemCallError, IOError
          nil
        end
        true
      rescue Errno::ENOENT => e
        raise RestartError, "pumactl executable not found (#{@pumactl_bin}): #{e.message}"
      end
    end

    def self.build(config)
      case config.restart_adapter
      when "manual" then Manual.new
      when "puma" then Puma.new(state_file: config.state_file)
      else raise ConfigError, "Unknown restart adapter '#{config.restart_adapter}'"
      end
    end
  end
end
