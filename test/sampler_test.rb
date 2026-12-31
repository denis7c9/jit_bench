# frozen_string_literal: true

require_relative "test_helper"

class SamplerTest < Minitest::Test
  def test_no_double_counting_of_5xx_and_exception
    sampler = JitBench::Sampler.new
    sampler.record(duration_ms: 25.0, status: 500, has_exception: true, action: "GamesController#index")
    sampler.record(duration_ms: 15.0, status: 200, has_exception: true, action: "GamesController#show")
    sampler.record(duration_ms: 10.0, status: 503, has_exception: false, action: "CourtsController#index")
    sampler.record(duration_ms: 8.0, status: 200, has_exception: false, action: "CourtsController#show")

    drained = sampler.drain
    assert_equal 4, drained[:requests]
    assert_equal 3, drained[:errors]
    assert_equal 2, drained[:http_5xx]
    assert_equal 2, drained[:exceptions]
    assert_equal 4, drained[:sampled]
  end

  def test_excludes_health_checks_consistently
    sampler = JitBench::Sampler.new(excluded_actions: ["Rails::HealthController#show"], excluded_paths: ["/up"])
    refute sampler.record(duration_ms: 1.0, status: 200, action: "Rails::HealthController#show")
    refute sampler.record(duration_ms: 1.0, status: 200, action: "HealthController#ping", path: "/up")
    assert sampler.record(duration_ms: 5.0, status: 200, action: "GamesController#index", path: "/games")

    assert_equal 1, sampler.drain[:requests]
  end

  def test_caps_action_cardinality_at_64_plus_other
    sampler = JitBench::Sampler.new
    80.times do |i|
      sampler.record(duration_ms: 5.0, status: 200, action: "Ctrl#{i}#show")
    end

    drained = sampler.drain
    assert_equal 65, drained[:actions].size
    assert_equal 16, drained[:actions]["other"]
    assert_equal 80, drained[:requests]
  end

  def test_does_not_store_sensitive_query_or_invalid_action_names
    sampler = JitBench::Sampler.new
    sampler.record(duration_ms: 5.0, status: 200, action: "GamesController#show?token=secret123", path: "/games?user=42")
    sampler.record(duration_ms: 5.0, status: 200, action: "weird raw url /users/99/profile")

    drained = sampler.drain
    refute_includes drained[:actions].keys.join(" "), "secret123"
    refute_includes drained[:actions].keys.join(" "), "users/99"
    assert_equal 1, drained[:actions]["GamesController#show"]
    assert_equal 1, drained[:actions]["other"]
  end

  def test_sampling_keeps_full_counts_and_samples_histogram
    sampler = JitBench::Sampler.new(sample_rate: 0.1, rng: Random.new(42))
    1000.times do
      sampler.record(duration_ms: 12.0, status: 200, action: "GamesController#index")
    end

    drained = sampler.drain
    assert_equal 1000, drained[:requests]
    assert_operator drained[:sampled], :>, 50
    assert_operator drained[:sampled], :<, 160
    assert_equal drained[:sampled], drained[:histogram].total_count
  end

  def test_thread_safety_across_concurrent_threads
    sampler = JitBench::Sampler.new
    threads = 8.times.map do |t|
      Thread.new do
        250.times { |i| sampler.record(duration_ms: 1.0 + (i % 50), status: 200, action: "Worker#{t}#run") }
      end
    end
    threads.each(&:join)

    drained = sampler.drain
    assert_equal 2000, drained[:requests]
    assert_equal 2000, drained[:histogram].total_count
  end
end
