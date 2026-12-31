# frozen_string_literal: true

module JitBench
  # Reads lightweight process metrics (RSS from /proc/self/status and CPU time
  # via Process.clock_gettime(CLOCK_PROCESS_CPUTIME_ID)).
  module SystemMetrics
    module_function

    def rss_mib(status_path: "/proc/self/status")
      return nil unless File.readable?(status_path)

      File.foreach(status_path) do |line|
        next unless line.start_with?("VmRSS:")

        kib = line[/\d+/]&.to_f
        return (kib / 1024.0).round(2) if kib
      end
      nil
    rescue SystemCallError
      nil
    end

    def cpu_time_ms
      (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) * 1000.0).round(3)
    rescue SystemCallError, NameError
      nil
    end

    def cpu_count
      require "etc"
      Etc.nprocessors
    rescue StandardError
      nil
    end

    def mem_total_mib(meminfo_path: "/proc/meminfo")
      return nil unless File.readable?(meminfo_path)

      File.foreach(meminfo_path) do |line|
        next unless line.start_with?("MemTotal:")

        kib = line[/\d+/]&.to_f
        return (kib / 1024.0).round(2) if kib
      end
      nil
    rescue SystemCallError
      nil
    end
  end
end
