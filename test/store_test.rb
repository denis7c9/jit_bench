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
    end
  end
end
