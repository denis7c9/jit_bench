# frozen_string_literal: true

require_relative "test_helper"

class StoreTest < Minitest::Test
  def test_atomic_write_and_read_adds_schema_version
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_assignment("run_id" => "r1", "expected_jit" => "yjit")

      data = store.read_assignment
      assert_equal JitBench::Store::SCHEMA_VERSION, data["schema_version"]
      assert_equal "r1", data["run_id"]
      assert_empty Dir.glob(File.join(dir, "*.tmp.*"))
    end
  end

  def test_corrupt_json_can_be_ignored_or_raised
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.ensure_dirs!
      File.write(store.assignment_path, "{broken json")

      assert_nil store.read_assignment(ignore_corrupt: true)
      assert_raises(JitBench::CorruptStateError) { store.read_assignment(ignore_corrupt: false) }
    end
  end

  def test_flock_prevents_concurrent_coordinators
    with_tmpdir do |dir|
      store1 = JitBench::Store.new(dir)
      store2 = JitBench::Store.new(dir)

      store1.with_lock do
        assert_raises(JitBench::LockError) { store2.with_lock { flunk "should not acquire lock" } }
      end

      entered = false
      store2.with_lock { entered = true }
      assert entered
    end
  end

  def test_snapshots_sorted_by_seq
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_snapshot("run_id" => "r1", "boot_id" => "b1", "seq" => 10)
      store.write_snapshot("run_id" => "r1", "boot_id" => "b1", "seq" => 2)
      store.write_snapshot("run_id" => "r1", "boot_id" => "b1", "seq" => 1)

      seqs = store.read_snapshots_for(run_id: "r1", boot_id: "b1").map { |s| s["seq"] }
      assert_equal [1, 2, 10], seqs

      store.write_snapshot("run_id" => "r1", "boot_id" => "b1", "seq" => 3)
      after = store.read_snapshots_after(run_id: "r1", boot_id: "b1", after_seq: 2).map { |s| s["seq"] }
      assert_equal [3], after
    end
  end

  def test_clear_owned_assignment_and_command_respect_run_id
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      store.write_assignment("run_id" => "other-run", "expected_jit" => "yjit")
      store.write_command("run_id" => "other-run", "command_id" => "c1", "action" => "flush")

      refute store.clear_assignment!(run_id: "my-run")
      refute store.clear_command!(run_id: "my-run")
      assert_equal "other-run", store.read_assignment["run_id"]
      assert_equal "other-run", store.read_command["run_id"]

      assert store.clear_assignment!(run_id: "other-run")
      assert store.clear_command!(run_id: "other-run")
      assert_nil store.read_assignment
      assert_nil store.read_command
    end
  end

  def test_read_snapshots_after_avoids_dir_scan_and_detects_gaps_via_latest
    with_tmpdir do |dir|
      store = JitBench::Store.new(dir)
      (1..20).each do |seq|
        store.write_snapshot("run_id" => "r1", "boot_id" => "b1", "seq" => seq)
      end

      reads = 0
      orig_read = store.method(:read_json)
      store.define_singleton_method(:read_json) do |path, **kwargs|
        reads += 1
        orig_read.call(path, **kwargs)
      end

      new_snaps = store.read_snapshots_after(run_id: "r1", boot_id: "b1", after_seq: 19)
      assert_equal [20], new_snaps.map { |s| s["seq"] }
      assert_equal 1, reads

      # Verify Dir.each_child is NOT called on steady-state polls, while gaps are still detected via latest.json
      store.write_snapshot("run_id" => "r1", "boot_id" => "b1", "seq" => 25)
      orig_each_child = Dir.method(:each_child)
      Dir.singleton_class.send(:define_method, :each_child) { |*| raise "must not scan snapshots dir" }
      begin
        gap_snaps = store.read_snapshots_after(run_id: "r1", boot_id: "b1", after_seq: 20)
      ensure
        Dir.singleton_class.send(:define_method, :each_child, orig_each_child)
      end
      assert_equal [25], gap_snaps.map { |s| s["seq"] }
    end
  end
end
