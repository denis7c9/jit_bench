# frozen_string_literal: true

require "net/http"
require "uri"

module JitBench
  # Lightweight stdlib HTTP health check for verifying readiness after restarts.
  class HealthCheck
    attr_reader :url, :timeout_sec

    def initialize(url:, timeout_sec: 5)
      @url = url
      @timeout_sec = timeout_sec
    end

    def check
      return { "ok" => true, "skipped" => true } if @url.nil? || @url.to_s.strip.empty?

      uri = URI.parse(@url)
      unless %w[http https].include?(uri.scheme)
        return { "ok" => false, "error" => "Unsupported health URL scheme: #{uri.scheme}" }
      end

      Net::HTTP.start(
        uri.host,
        uri.port,
        use_ssl: uri.scheme == "https",
        open_timeout: @timeout_sec,
        read_timeout: @timeout_sec
      ) do |http|
        response = http.get(uri.request_uri)
        code = response.code.to_i
        if code >= 200 && code < 300
          { "ok" => true, "status" => code }
        else
          { "ok" => false, "status" => code, "error" => "Health check returned HTTP #{code}" }
        end
      end
    rescue StandardError => e
      { "ok" => false, "error" => "#{e.class}: #{e.message}" }
    end
  end
end
