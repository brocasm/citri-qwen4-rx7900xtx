require 'minitest/autorun'
require_relative '../lib/citron/images'

class ImagesTest < Minitest::Test
  # Appending no tokens must not touch the table: the text-only path builds
  # its rows from a range, and an empty range packs to nil.
  def test_append_empty_ids_is_a_no_op
    rope = Citron::RotaryPositions.new
    rope.append([])
    assert_equal 0, rope.size
    assert_equal 0, rope.instance_variable_get(:@table).bytesize
  end

  # sync() drops a prefix then appends the remainder; when the token list is
  # exactly the current prefix the remainder is empty.
  def test_sync_with_unchanged_tokens_is_a_no_op
    rope = Citron::RotaryPositions.new
    rope.append([1, 2, 3])
    rope.sync([1, 2, 3])
    assert_equal 3, rope.size
  end

  # Restoring a parked session replaces the history with a possibly longer one.
  # sync() must grow the table to match, not leave it short (rewind relies on it).
  def test_sync_grows_to_a_longer_history
    rope = Citron::RotaryPositions.new
    rope.append([1, 2, 3])
    rope.sync([1, 2, 3, 4, 5])
    assert_equal 5, rope.size
    assert_equal [1, 2, 3, 4, 5], rope.ids
  end

  # The invariant forward() checks: after sync to any history, size matches.
  def test_sync_keeps_size_equal_to_history_length
    rope = Citron::RotaryPositions.new
    rope.append((0...10).to_a)
    rope.sync((0...15).to_a)
    assert_equal 15, rope.size
    rope.sync((0...7).to_a)
    assert_equal 7, rope.size
  end

  # The fast text-only path and the general path must agree on non-empty input.
  def test_append_text_matches_general_path
    fast = Citron::RotaryPositions.new
    fast.append([10, 11, 12, 13, 14, 15])
    slow = Class.new(Citron::RotaryPositions) do
      private
      def append_text(ids, slot, upcoming, base)
        ids.each_with_index do |id, j|
          @table << ([upcoming + j]*3 + [upcoming + j + 1, base]).pack('L5')
        end
        @ids.concat(ids)
        words(slot, ids.size)
      end
    end.new
    slow.append([10, 11, 12, 13, 14, 15])
    assert_equal slow.instance_variable_get(:@table), fast.instance_variable_get(:@table)
  end
end