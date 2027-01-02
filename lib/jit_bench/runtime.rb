# frozen_string_literal: true

require "open3"
require "rbconfig"
require "securerandom"
require "json"

module JitBench
  # Runtime inspection, JIT activation, boot identity, fingerprinting, and
  # isolated child-process JIT probes.
  module Runtime
    CONFLICTING_RUBYOPT_RE = /(?:^|\s)(?:--yjit|--zjit|--(?:enable|disable)(?:=|\s+)(?:yjit|zjit)(?:[^\s]*)|--(?:yjit|zjit)-[^\s]*)(?=\s|$)/i

    module_function

    def boot_id
      "#{Process.pid}-#{Time.now.utc.strftime("%Y%m%dT%H%M%S")}-#{SecureRandom.hex(6)}"
    end

    def yjit_defined?
      !!defined?(RubyVM::YJIT)
    end

    def zjit_defined?
      !!defined?(RubyVM::ZJIT)
    end

    def yjit_enabled?
      yjit_defined? && RubyVM::YJIT.respond_to?(:enabled?) && !!RubyVM::YJIT.enabled?
    end

    def zjit_enabled?
      zjit_defined? && RubyVM::ZJIT.respond_to?(:enabled?) && !!RubyVM::ZJIT.enabled?
    end

    def active_jit
      return "yjit" if yjit_enabled?
      return "zjit" if zjit_enabled?

      "none"
    end

    def jit_support_config
      {
        "yjit_support" => RbConfig::CONFIG["YJIT_SUPPORT"],
        "zjit_support" => RbConfig::CONFIG["ZJIT_SUPPORT"],
        "yjit_defined" => yjit_defined?,
        "zjit_defined" => zjit_defined?
      }
    end

    def yjit_supports_mem_size?(mod = (yjit_defined? ? RubyVM::YJIT : nil))
      return false unless mod && mod.respond_to?(:enable)

      params = mod.method(:enable).parameters
      params.any? { |type, name| type == :keyrest || ((type == :key || type == :keyreq) && name == :mem_size) }
    rescue StandardError
      false
    end

    # Enables the requested JIT in the current VM and verifies only that JIT is enabled.
    def enable_jit!(jit_name, yjit_mem_size: nil)
      target = jit_name.to_s.downcase
      case target
      when "yjit"
        raise PreflightError, "RubyVM::YJIT is not available in this Ruby build" unless yjit_defined?
        raise PreflightError, "Cannot enable YJIT while ZJIT is already enabled" if zjit_enabled?

        if yjit_mem_size
          mem = yjit_mem_size.to_i
          raise ConfigError, "yjit_mem_size must be > 0 (got #{yjit_mem_size.inspect})" if mem <= 0
          if yjit_enabled?
            raise PreflightError, "YJIT is already enabled before activation; cannot apply mem_size=#{mem} MiB"
          end
          unless yjit_supports_mem_size?
            raise PreflightError, "RubyVM::YJIT.enable does not support mem_size: on Ruby #{RUBY_VERSION}"
          end

          applied = RubyVM::YJIT.enable(mem_size: mem)
          unless applied
            raise PreflightError, "Failed to apply YJIT mem_size=#{mem} MiB (enable returned #{applied.inspect})"
          end
        else
          RubyVM::YJIT.enable
        end
        unless yjit_enabled? && !zjit_enabled?
          raise PreflightError, "Failed to verify YJIT activation (active: #{active_jit})"
        end
      when "zjit"
        raise PreflightError, "RubyVM::ZJIT is not available in this Ruby build" unless zjit_defined?
        raise PreflightError, "Cannot enable ZJIT while YJIT is already enabled" if yjit_enabled?

        RubyVM::ZJIT.enable
        unless zjit_enabled? && !yjit_enabled?
          raise PreflightError, "Failed to verify ZJIT activation (active: #{active_jit})"
        end
      when "none"
        # Explicitly keep both JITs disabled.
      else
        raise ConfigError, "Unsupported JIT '#{jit_name}' (expected: yjit, zjit, or none)"
      end

      active_jit
    end

    # Detects conflicting JIT flags in RUBYOPT.
    def conflicting_rubyopt_flags(rubyopt = ENV["RUBYOPT"].to_s)
      rubyopt.scan(CONFLICTING_RUBYOPT_RE).map(&:strip).uniq
    end

    # Determines a stable release identifier from env or git/app directory.
    def release_id(app_root: Dir.pwd, env: ENV)
      %w[JIT_BENCH_RELEASE RELEASE_ID GIT_REV REVISION KAMAL_VERSION].each do |key|
        val = env[key].to_s.strip
        return val unless val.empty?
      end

      revision_file = File.join(app_root, "REVISION")
      if File.readable?(revision_file)
        content = File.read(revision_file).strip
        return content unless content.empty?
      end

      # Symlinked deploy releases often embed the release name in the path.
      basename = File.basename(File.realpath(app_root))
      if File.symlink?(app_root) || basename.match?(/\A\d{8,}\z/)
        return basename
      end

      if Dir.exist?(File.join(app_root, ".git"))
        out, status = Open3.capture2("git", "-C", app_root, "rev-parse", "--short=12", "HEAD")
        return "git:#{out.strip}" if status.success? && !out.strip.empty?
      end

      "unknown"
    rescue StandardError
      "unknown"
    end

    # Runtime environment fingerprint used to detect config drift between phases.
    def fingerprint(env: ENV, app_root: Dir.pwd)
      {
        "ruby_version" => RUBY_VERSION,
        "ruby_description" => RUBY_DESCRIPTION,
        "ruby_platform" => RUBY_PLATFORM,
        "release_id" => release_id(app_root: app_root, env: env),
        "rails_env" => env["RAILS_ENV"] || env["RACK_ENV"],
        "puma_threads_min" => env["RAILS_MIN_THREADS"],
        "puma_threads_max" => env["RAILS_MAX_THREADS"],
        "web_concurrency" => env["WEB_CONCURRENCY"],
        "cpu_count" => SystemMetrics.cpu_count,
        "mem_total_mib" => SystemMetrics.mem_total_mib
      }
    end

    # Runs a short isolated child process with the same Ruby binary and env
    # to confirm no JIT is pre-enabled and that the target JIT activates cleanly.
    def probe_jit(jit_name, ruby_bin: RbConfig.ruby, env: ENV.to_h, timeout_sec: 15, runner: Subprocess.method(:run), yjit_mem_size: nil)
      target = jit_name.to_s.downcase
      mem_arg = (target == "yjit" && yjit_mem_size && yjit_mem_size.to_i > 0) ? yjit_mem_size.to_i.to_s : ""
      script = <<~'RUBY'
        require "json"
        target = ARGV[0]
        mem_size = ARGV[1].to_s.empty? ? nil : ARGV[1].to_i
        def safe_enabled?(mod)
          mod && mod.respond_to?(:enabled?) ? !!mod.enabled? : false
        end
        yjit_mod = defined?(RubyVM::YJIT) ? RubyVM::YJIT : nil
        zjit_mod = defined?(RubyVM::ZJIT) ? RubyVM::ZJIT : nil
        result = {
          "target" => target,
          "ruby_version" => RUBY_VERSION,
          "yjit_support" => RbConfig::CONFIG["YJIT_SUPPORT"],
          "zjit_support" => RbConfig::CONFIG["ZJIT_SUPPORT"],
          "yjit_defined" => !yjit_mod.nil?,
          "zjit_defined" => !zjit_mod.nil?,
          "pre_yjit_enabled" => safe_enabled?(yjit_mod),
          "pre_zjit_enabled" => safe_enabled?(zjit_mod),
          "yjit_mem_size" => mem_size,
          "ok" => false,
          "error" => nil
        }
        if result["pre_yjit_enabled"] || result["pre_zjit_enabled"]
          result["error"] = "JIT already enabled before activation (yjit=#{result['pre_yjit_enabled']}, zjit=#{result['pre_zjit_enabled']})"
          puts JSON.generate(result)
          exit 0
        end
        mod = target == "yjit" ? yjit_mod : zjit_mod
        if mod.nil?
          result["error"] = "RubyVM::#{target.upcase} is not available in this Ruby build"
          puts JSON.generate(result)
          exit 0
        end
        if target == "yjit" && mem_size
          params = mod.method(:enable).parameters
          supports_mem = params.any? { |type, name| type == :keyrest || ((type == :key || type == :keyreq) && name == :mem_size) }
          result["yjit_supports_mem_size"] = supports_mem
          unless supports_mem
            result["error"] = "RubyVM::YJIT.enable does not support mem_size: on Ruby #{RUBY_VERSION}"
            puts JSON.generate(result)
            exit 0
          end
        end
        enabled = (target == "yjit" && mem_size) ? mod.enable(mem_size: mem_size) : mod.enable
        result["enable_returned"] = enabled
        result["post_yjit_enabled"] = safe_enabled?(yjit_mod)
        result["post_zjit_enabled"] = safe_enabled?(zjit_mod)
        want_yjit = target == "yjit"
        want_zjit = target == "zjit"
        if result["post_yjit_enabled"] == want_yjit && result["post_zjit_enabled"] == want_zjit
          result["ok"] = true
        else
          result["error"] = "Unexpected post-enable state (yjit=#{result['post_yjit_enabled']}, zjit=#{result['post_zjit_enabled']})"
        end
        puts JSON.generate(result)
      RUBY

      stdout, stderr, status, timed_out = runner.call(env, ruby_bin, "-e", script, target, mem_arg, timeout_sec: timeout_sec)
      if timed_out
        return {
          "target" => target,
          "ok" => false,
          "timed_out" => true,
          "error" => "JIT probe timed out after #{timeout_sec}s"
        }
      end

      parsed = JSON.parse(stdout.lines.last.to_s)
      unless status&.success?
        parsed["ok"] = false
        parsed["error"] ||= "Child exited with #{status&.exitstatus}: #{stderr.strip}"
      end
      parsed
    rescue StandardError => e
      {
        "target" => target,
        "ok" => false,
        "error" => "#{e.class}: #{e.message}"
      }
    end
  end
end
