# frozen_string_literal: true

require "open3"

module JitBench
  # Runs external commands directly via argv (no shell) with a hard wall-clock
  # timeout, safe TERM -> KILL escalation, and guaranteed reaping of the child.
  module Subprocess
    module_function

    def run(env = nil, *cmd, timeout_sec: 15, kill_grace_sec: 2.0)
      args = env ? [env, *cmd] : cmd
      stdout_str = +""
      stderr_str = +""
      timed_out = false
      status = nil

      Open3.popen3(*args) do |stdin, stdout, stderr, wait_thr|
        stdin.close
        out_reader = Thread.new { stdout_str = stdout.read.to_s }
        err_reader = Thread.new { stderr_str = stderr.read.to_s }

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_sec.to_f
        while wait_thr.alive?
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if remaining <= 0
            timed_out = true
            terminate_process(wait_thr, kill_grace_sec: kill_grace_sec)
            break
          end
          wait_thr.join([remaining, 0.1].min)
        end

        status = wait_thr.value
        out_reader.join(2)
        err_reader.join(2)
      end

      [stdout_str, stderr_str, status, timed_out]
    end

    def terminate_process(wait_thr, kill_grace_sec: 2.0)
      pid = wait_thr.pid
      begin
        Process.kill("TERM", pid)
      rescue Errno::ESRCH, Errno::EPERM
        return
      end

      grace_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + kill_grace_sec.to_f
      while wait_thr.alive?
        remaining = grace_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        break if remaining <= 0

        wait_thr.join([remaining, 0.05].min)
      end

      if wait_thr.alive?
        begin
          Process.kill("KILL", pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
        wait_thr.join(2)
      end
    end
  end
end
