# frozen_string_literal: true

module JitBench
  class Error < StandardError; end
  class ConfigError < Error; end
  class LockError < Error; end
  class PreflightError < Error; end
  class CorruptStateError < Error; end
  class RestartError < Error; end
  class BootTimeoutError < Error; end
  class BoundaryTimeoutError < Error; end
  class ReleaseChangedError < Error; end
  class RestoreError < Error; end
  class AbortedError < Error; end
end
