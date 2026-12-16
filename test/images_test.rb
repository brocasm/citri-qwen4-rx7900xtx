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