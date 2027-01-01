require_relative "../../helper"

# The block of a method that changes a Hash in place can change the Hash too.
class TestHashChangeInBlock < ZRuby::TestCase
  def hash = {1 => :a, 2 => :b, 3 => :c, 4 => :d}

  def test_block_deletes_its_own_entry
    %i[delete_if reject!].each do |name|
      h = hash
      assert_same h, h.send(name) { |k, _| h.delete(k); true }
      assert_equal({}, h)
      h = hash
      h.send(name) { |k, _| h.delete(k) if k.odd?; k == 2 }
      assert_equal({4 => :d}, h)
    end
    %i[keep_if select! filter!].each do |name|
      h = hash
      assert_same h, h.send(name) { |k, _| h.delete(k); false }
      assert_equal({}, h)
    end
  end

  def test_block_deletes_other_entries
    h = hash
    h.delete_if { |k, _| h.delete(k + 1); false }
    assert_equal({1 => :a, 3 => :c}, h)
  end

  def test_transform_values_when_the_block_deletes_its_own_entry
    h = hash
    assert_same h, h.transform_values! { |v| h.delete(h.key(v)) if v == :b; v.to_s }
    assert_equal({1 => "a", 3 => "c", 4 => "d"}, h)
  end

  # The new value isn't stored, so it doesn't have to be of the right type.
  def test_transform_values_of_a_typed_hash_when_the_block_deletes_the_entry
    h = {a: 1} #: Hash[Symbol, Integer]
    h.transform_values! { h.delete(:a); "not stored" }
    assert_equal({}, h)
  end

  def test_block_clears_the_hash
    %i[delete_if reject! keep_if select! each each_key each_value].each do |name|
      [true, false].each do |answer|
        h = hash
        calls = 0
        assert_same h, h.send(name) { calls += 1; h.clear; answer }, name.to_s
        assert_equal [{}, 1], [h, calls], name.to_s
      end
    end
  end

  # The entries move, so the one the block was called for can't be found again. Once,
  # this deleted whichever entry had taken its place.
  def test_block_rebuilds_the_hash
    h = hash
    assert_raise(RuntimeError) { h.delete_if { |k, _| h.delete(k); h.rehash; true } }
    assert_equal({2 => :b, 3 => :c, 4 => :d}, h)
    h = hash
    assert_raise(RuntimeError) { h.transform_values! { |v| h.delete(1); h.rehash; :changed } }
    assert_equal({2 => :b, 3 => :c, 4 => :d}, h)
  end

  def test_block_replaces_the_hash
    other = {5 => :e, 6 => :f, 7 => :g, 8 => :h}
    h = hash
    assert_raise(RuntimeError) { h.delete_if { h.replace(other); true } }
    # CRuby raises before it replaces anything.
    assert [hash, other].include?(h)
    h = hash
    assert_raise(RuntimeError) { h.each { h.replace(other) } }
    assert_equal({5 => :e, 6 => :f, 7 => :g, 8 => :h}, other)
  end

  def test_block_adds_a_key_and_deletes_everything
    %i[each delete_if].each do |name|
      assert_raise(RuntimeError, msg: name.to_s) do
        h = hash
        h.send(name) { h[5] = :e; h.keys.each { |k| h.delete(k) }; true }
      end
    end
  end

  def test_block_freezes_the_hash
    h = hash
    assert_raise(FrozenError) { h.delete_if { h.freeze; true } }
    assert_equal hash, h
  end
end
