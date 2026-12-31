# frozen_string_literal: true

require_relative "test_helper"

class CollectorTest < Minitest::Test
  def test_subscribes_records_flushes_and_stops_cleanly
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      fake_notifications = Class.new do
        attr_reader :subscribed, :unsubscribed
        def monotonic_subscribe(name, &block)
          @subscribed = name
          @block = block
          :sub_token
        end
        def unsubscribe(token)
          @unsubscribed = token
        end
        def emit(name, s, f, id, payload)
          @block&.call(name, s, f, id, payload)
        end
      end.new

      assignment = {
        "run_id" => "run-1",
        "phase" => "measure_A",
        "expected_jit" => "yjit",
        "expires_at" => (Time.now.utc + 600).iso8601
      }
      t = 100.0
      collector = JitBench::Collector.new(
        store: store,
        assignment: assignment,
        runtime_info: { "boot_id" => "b1", "active_jit" => "yjit", "release_id" => "rel-1" },
        flush_interval_sec: 60.0,
        notifications: fake_notifications,
        clock: -> { t += 1.0 }
      )

      assert collector.start!
      assert_equal "process_action.action_controller", fake_notifications.subscribed

      fake_notifications.emit("process_action.action_controller", 1.0, 1.025, "id1",
                              controller: "GamesController", action: "index", status: 200, path: "/games")
      fake_notifications.emit("process_action.action_controller", 2.0, 2.050, "id2",
                              controller: "GamesController", action: "show", status: 500, path: "/games/1",
                              exception: ["RuntimeError", "boom"])
      fake_notifications.emit("process_action.action_controller", 3.0, 3.001, "id3",
                              controller: "Rails::HealthController", action: "show", status: 200, path: "/up")

      snap = collector.flush!(reason: "interval")
      assert_equal 2, snap["requests"]
      assert_equal 1, snap["errors"]
      assert_equal 1, snap["http_5xx"]
      assert_equal 1, snap["exceptions"]
      refute_includes snap.to_json, "boom"
      assert_equal 2, snap["seq"]

      # Test boundary flush command handling
      store.write_command("run_id" => "run-1", "boot_id" => "b1", "command_id" => "c1", "action" => "flush", "reason" => "end")
      assert_equal "flush", collector.process_command!
      assert_nil collector.process_command! # idempotent

      assert collector.stop!(flush_final: true)
      assert_equal :sub_token, fake_notifications.unsubscribed
    end
  end
end
