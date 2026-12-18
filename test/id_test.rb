require_relative "test_helper"

class IDTest < Minitest::Test
  # A UUIDv7, never the same twice, in the order made: within one
  # millisecond too.
  def test_ids_are_uuidv7_in_the_order_made
    ids = Array.new(5000) { Mio::ID.new }
    assert(ids.all? { Mio::ID::FULL.match?(_1) })
    assert_equal ids.size, ids.uniq.size
    assert_equal ids, ids.sort
  end

  # An id held from before (a clock that went back) is never sorted after
  # one made now.
  def test_an_id_from_later_is_passed
    before = Mio::ID.instance_variable_get(:@last)
    later = "ffffffff-ffff-7000-8000-000000000000"
    Mio::ID.past(later)
    assert_operator Mio::ID.new, :>, later
  ensure
    Mio::ID.instance_variable_set(:@last, before) # the ids of the other tests stay in order
  end

  # A model is shown the last digits, and may give either form back.
  def test_short_and_parse
    id = Mio::ID.new
    assert_equal id[-8..], Mio::ID.short(id)
    assert_equal id, Mio::ID.parse(" #{id.upcase} ")
    assert_equal id[-8..], Mio::ID.parse("##{Mio::ID.short(id)}")
    assert_nil Mio::ID.parse("12")
    assert_nil Mio::ID.parse("not an id")
  end
end
