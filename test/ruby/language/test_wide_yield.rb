require_relative "../helper"

# A yield passes 7 arguments in registers. Any more go on the stack.
class TestWideYield < ZRuby::TestCase
  SIZES = [0, 6, 7, 8, 9, 20, 71, 300, 5000].freeze

  def eight = [:before, yield(1, 2, 3, 4, 5, 6, 7, 8), :after]
  def eight_and_keywords = [:before, yield(1, 2, 3, 4, 5, 6, 7, 8, k: 9), :after]
  def eight_and_no_keywords = [:before, yield(1, 2, 3, 4, 5, 6, 7, 8, **{}), :after]
  def seven_and_keywords = [:before, yield(1, 2, 3, 4, 5, 6, 7, k: 9), :after]
  def splat(args) = [:before, yield(*args), :after]
  def lead(args) = [:before, yield(:a, :b, *args), :after]
  def wide_lead(args) = [:before, yield(1, 2, 3, 4, 5, 6, 7, *args), :after]
  def splat_and_keywords(args, **opts) = [:before, yield(*args, **opts), :after]
  def splat_in_the_middle(args) = [:before, yield(1, *args, 2, *args, 3), :after]

  def test_arguments
    want = (1..8).to_a
    assert_equal [:before, want, :after], eight { |*rest| rest }
    assert_equal [:before, want, :after], eight { |a, b, c, d, e, f, g, h| [a, b, c, d, e, f, g, h] }
    assert_equal [:before, want + [nil], :after], eight { |a, b, c, d, e, f, g, h, i| [a, b, c, d, e, f, g, h, i] }
    assert_equal [:before, [1, 2], :after], eight { |a, b| [a, b] }
    assert_equal [:before, 1, :after], eight { |a| a }
    assert_equal [:before, nil, :after], eight {}
    assert_equal [:before, [1, [2, 3, 4, 5, 6, 7], 8], :after], eight { |a, *b, c| [a, b, c] }
    assert_equal [:before, [1, 2, [3, 4, 5, 6, 7, 8]], :after], eight { |a, b = 0, *c| [a, b, c] }
    assert_equal [:before, [1, 8, 10], :after], eight { |a, b, c, d, e, f, g, h, i = 10| [a, h, i] }
  end

  def test_lambdas
    assert_equal [:before, 36, :after], eight(&->(a, b, c, d, e, f, g, h) { a + b + c + d + e + f + g + h })
    assert_equal [:before, (1..8).to_a, :after], eight(&->(*rest) { rest })
    error = assert_raise(ArgumentError) { eight(&->(a) { a }) }
    assert_equal "wrong number of arguments (given 8, expected 1)", error.message
  end

  def test_symbols_and_methods
    assert_equal [:before, [[1, 2, 3], 4, 5, 6, 7, 8, 9, 10], :after], wide_symbol([[1, 2, 3], 4, 5, 6, 7, 8, 9, 10])
    assert_equal [:before, (1..8).to_a, :after], eight(&[].method(:push))
  end

  def wide_symbol(args) = splat([[args.first]] + args.drop(1), &:push).then { |a, b, c| [a, [b.first, *b.drop(1)], c] }

  def test_keywords
    want = (1..8).to_a
    assert_equal [:before, [want, {k: 9}], :after], eight_and_keywords { |*rest, **opts| [rest, opts] }
    assert_equal [:before, [1, 9], :after], eight_and_keywords { |a, k: 0| [a, k] }
    assert_equal [:before, want + [{k: 9}], :after], eight_and_keywords { |*rest| rest }
    assert_equal [:before, [(1..7).to_a, {k: 9}], :after], seven_and_keywords { |*rest, **opts| [rest, opts] }
    assert_equal [:before, want, :after], eight_and_no_keywords { |*rest| rest }
    assert_equal [:before, 8, :after], eight_and_no_keywords(&->(a, b, c, d, e, f, g, h) { h })
  end

  def test_splat
    SIZES.each do |size|
      args = (1..size).to_a
      assert_equal [:before, args, :after], splat(args) { |*rest| rest }
      assert_equal [:before, [:a, :b, *args], :after], lead(args) { |*rest| rest }
      assert_equal [:before, [:a, args.last || :b], :after], lead(args) { |first, *, last| [first, last] }
      assert_equal [:before, [1, 2, 3, 4, 5, 6, 7, *args], :after], wide_lead(args) { |*rest| rest }
      assert_equal [:before, [1, *args, 2, *args, 3], :after], splat_in_the_middle(args) { |*rest| rest }
      assert_equal [:before, :ignored, :after], lead(args) { |a, b| :ignored }
    end
  end

  def test_splat_and_keywords
    args = (1..100).to_a
    assert_equal [:before, [args, {k: 1}], :after], splat_and_keywords(args, k: 1) { |*rest, **opts| [rest, opts] }
    assert_equal [:before, args, :after], splat_and_keywords(args) { |*rest| rest }
    assert_equal [:before, (1..8).to_a, :after], splat_and_keywords((1..8).to_a) { |*rest| rest }
    assert_equal [:before, (1..7).to_a, :after], splat_and_keywords((1..7).to_a) { |*rest| rest }
  end

  def test_array_is_not_shared
    args = (1..10).to_a
    splat(args) { |*rest| rest << 11 }
    wide_lead(args) { |*rest| rest << 11 }
    assert_equal (1..10).to_a, args
  end

  def test_leaving_the_block_early
    assert_equal :broken, eight { |*rest| break :broken }
    assert_equal [:before, 8, :after], eight { |*rest| next rest.last }
    assert_raise(RuntimeError) { eight { |*rest| raise "no" } }
    assert_equal [[:before, 1, :after]] * 3, Array.new(3) { eight { |a| a } }
  end

  # CRuby's stack has room for these. Ours doesn't, and it has to say so.
  def test_too_many
    assert_raise(SystemStackError) { splat(Array.new(1_000_000)) { |*rest| rest } }
  end

  def collect(*args, **opts) = [args, opts]

  # A call has the same number of registers, and its splat has to be in one.
  def test_call_with_many_arguments_before_a_splat
    assert_equal [(1..9).to_a, {}], collect(1, 2, 3, 4, 5, 6, 7, *[8, 9])
    assert_equal [(1..10).to_a, {}], collect(1, 2, 3, 4, 5, 6, 7, 8, *[9], 10)
    assert_equal [(1..9).to_a, {k: 1}], collect(1, 2, 3, 4, 5, 6, 7, 8, *[9], k: 1)
    assert_equal [(1..9).to_a, {k: 1}], collect(1, 2, 3, 4, 5, 6, 7, 8, *[9], **{k: 1})
  end

  def test_evaluation_order
    seen = []
    note = ->(x) { seen << x; x }
    collect(note[1], note[2], note[3], note[4], note[5], note[6], note[7], note[8], *note[[9]], note[10])
    assert_equal [1, 2, 3, 4, 5, 6, 7, 8, [9], 10], seen
  end
end
