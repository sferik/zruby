require_relative "../../helper"

class TestMarshalLoadProc < ZRuby::TestCase
  Point = Struct.new(:x, :y)

  class Node
    attr_accessor :link
  end

  class Money
    attr_reader :cents

    def initialize(cents) = @cents = cents
    def marshal_dump = @cents
    def marshal_load(cents) = @cents = cents
  end

  class Label
    def _dump(_) = "a"
    def self._load(text) = "label " + text
  end

  class BinaryLabel < Label
    def _dump(_) = "a".b
  end

  def seen(obj, **opts)
    values = []
    Marshal.load(Marshal.dump(obj), proc { |v| values << v; v }, **opts)
    values
  end

  def test_sees_immediates
    assert_equal [nil], seen(nil)
    assert_equal [5], seen(5)
    assert_equal [1, nil, false, :a, [1, nil, false, :a]], seen([1, nil, false, :a])
  end

  # `true` is the encoding, which is an instance variable in the dump.
  def test_sees_each_object_once
    assert_equal [true, "a"], seen("a")
    assert_equal [true, "a", 1, { "a" => 1 }], seen({ "a" => 1 })
    assert_equal [1, 2, Point.new(1, 2)], seen(Point.new(1, 2))
    assert_equal [false, 1, 3, 1..3], seen(1..3)
  end

  def test_links
    s = "a"
    assert_equal [true, "a", "a", ["a", "a"]], seen([s, s])
    assert_equal [:a, [:a, :a]], seen([:a, :a])
  end

  def test_links_to_an_object_marshal_load_built
    money = Money.new(5)
    assert_equal [Integer, Money, Array], seen([money, money]).map(&:class)
  end

  # The encoding of the dumped String makes the difference, as in CRuby.
  def test_links_to_an_object_load_built
    plain = BinaryLabel.new
    assert_equal ["label a", ["label a", "label a"]], seen([plain, plain])
    with_ivar = Label.new
    assert_equal [true, "label a", "label a", ["label a", "label a"]], seen([with_ivar, with_ivar])
  end

  def test_freeze_shares_a_string_load_built
    interned = -"label a"
    { Label.new => 4, BinaryLabel.new => 2 }.each do |label, calls|
      values = []
      a, b = Marshal.load(Marshal.dump([label, label]), proc { |v| values << v; v }, freeze: true)
      assert_same a, b
      assert a.frozen?
      assert_equal calls, values.size
    end
    refute_nil interned
  end

  def test_link_to_an_unfinished_object
    node = Node.new
    node.link = node
    assert_equal [Node], seen(node).map(&:class)
  end

  def test_result_replaces_the_value
    double = proc { |v| v.is_a?(Integer) ? v * 2 : v }
    assert_equal [2, { a: 4 }], Marshal.load(Marshal.dump([1, { a: 2 }]), double)
    bang = proc { |v| v.is_a?(String) ? "#{v}!" : v }
    assert_equal ["a!", ["b!"]], Marshal.load(Marshal.dump(["a", ["b"]]), bang)
  end

  def test_proc_gets_frozen_objects
    values = seen(["a", [1], Point.new("b", 2)], freeze: true)
    assert values.all?(&:frozen?)
  end

  def test_freeze_shares_equal_strings
    a, b, binary = Marshal.load(Marshal.dump(["marshal", "marshal".dup, "marshal".b]), freeze: true)
    assert_same a, b
    refute_same a, binary
    s = "marshal linked".dup
    c, d, e = Marshal.load(Marshal.dump([s.dup, s, s]), freeze: true)
    assert_same c, d
    assert_same c, e
  end
end
