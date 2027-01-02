# frozen_string_literal: true

module JitBench
  # Runs preflight checks before touching assignment files or restarting Puma.
  class Doctor
    def initialize(config:, probe_runner: Runtime.method(:probe_jit), restarter: nil, health_check: nil)
      @config = config
      @probe_runner = probe_runner
      @restarter = restarter || Restarter.build(config)
      @health_check = health_check || (@config.health_url ? HealthCheck.new(url: @config.health_url) : nil)
    end

    def run
      checks = []
      checks << check_ruby_flags
      @config.order.uniq.each do |jit|
        checks << check_jit_probe(jit)
      end
      checks << check_state_dir
      checks << check_restarter
      checks << check_health_url if @health_check
      checks << check_release_id

      # Report ZJIT support explicitly even during an A/A YJIT run so the user knows.
      unless @config.order.include?("zjit")
        support = Runtime.jit_support_config
        checks << {
          "name" => "zjit_support_info",
          "ok" => true,
          "severity" => support["zjit_defined"] ? "info" : "warning",
          "details" => "ZJIT_SUPPORT=#{support["zjit_support"] || "unknown"}, defined=#{support["zjit_defined"]}"
        }
      end

      ok = checks.all? { |c| c["ok"] }
      {
        "ok" => ok,
        "ruby_version" => RUBY_VERSION,
        "ruby_bin" => @config.ruby_bin,
        "order" => @config.order,
        "checks" => checks
      }
    end

    def self.format_report(report)
      lines = [
        "JitBench doctor (Ruby #{report["ruby_version"]}, order: #{report["order"].join(",")})"
      ]
      report["checks"].each do |check|
        tag =
          if !check["ok"]
            "FAIL"
          elsif check["severity"] == "warning"
            "WARN"
          else
            "OK"
          end
        detail = check["details"] || check["error"]
        lines << "  [#{tag}] #{check["name"]}: #{detail}"
      end
      lines << "Result: #{report["ok"] ? "ready" : "blocked"}"
      lines.join("\n")
    end

    private

    def check_ruby_flags
      flags = Runtime.conflicting_rubyopt_flags
      if flags.empty?
        { "name" => "rubyopt_flags", "ok" => true, "details" => "no conflicting JIT flags in RUBYOPT" }
      else
        {
          "name" => "rubyopt_flags",
          "ok" => false,
          "error" => "Conflicting JIT flags found in RUBYOPT: #{flags.join(", ")}"
        }
      end
    end

    def check_jit_probe(jit_name)
      probe_kwargs = { ruby_bin: @config.ruby_bin }
      probe_kwargs[:yjit_mem_size] = @config.yjit_mem_size if jit_name == "yjit" && @config.yjit_mem_size
      res = @probe_runner.call(jit_name, **probe_kwargs)
      if res["ok"]
        mem_note = (jit_name == "yjit" && @config.yjit_mem_size) ? ", mem_size=#{@config.yjit_mem_size} MiB" : ""
        {
          "name" => "jit_probe_#{jit_name}",
          "ok" => true,
          "details" => "#{jit_name.upcase} activated cleanly in isolated child VM (Ruby #{res["ruby_version"]}#{mem_note})"
        }
      else
        {
          "name" => "jit_probe_#{jit_name}",
          "ok" => false,
          "error" => res["error"] || "Failed to activate #{jit_name.upcase}"
        }
      end
    end

    def check_state_dir
      store = Store.new(@config.state_dir)
      store.ensure_dirs!
      probe = File.join(store.dir, ".doctor-write-test.#{Process.pid}")
      File.write(probe, "ok")
      File.delete(probe)
      { "name" => "state_dir", "ok" => true, "details" => "writable (#{store.dir})" }
    rescue StandardError => e
      { "name" => "state_dir", "ok" => false, "error" => "State directory not writable (#{@config.state_dir}): #{e.message}" }
    end

    def check_restarter
      res = @restarter.preflight!
      {
        "name" => "restart_#{@restarter.name}",
        "ok" => !!res["ok"],
        "details" => res["details"],
        "error" => res["error"]
      }.compact
    end

    def check_health_url
      res = @health_check.check
      {
        "name" => "health_check",
        "ok" => !!res["ok"],
        "details" => res["ok"] ? "HTTP #{res["status"]} (#{@config.health_url})" : nil,
        "error" => res["error"]
      }.compact
    end

    def check_release_id
      rid = @config.release_id || Runtime.release_id
      {
        "name" => "release_id",
        "ok" => true,
        "severity" => rid == "unknown" ? "warning" : "info",
        "details" => rid == "unknown" ? "unknown (set JIT_BENCH_RELEASE to catch deploys mid-run)" : rid
      }
    end
  end
end
