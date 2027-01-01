require_relative "../helper"

class TestForwardWithOptionals < ZRuby::TestCase
  def target(*args, **kwargs, &block) = [args, kwargs, block&.call]

  def leading(x = 1, ...) = target(x, ...)
  def only(x = 1, ...) = target(...)
  def several(a, b = a, c = b + 1, ...) = [a, b, c, target(0, *[1], ...)]
  def in_block(x = 1, ...) = [x].map { |v| target(v, ...) }.first
  def reassigned(x = 1, ...) = (x = 9; target(x, ...))
  def unused(x = 1, ...) = [x, block_given?]
  def yields(x = 1, ...) = yield(x)

  class Parent
    attr_reader :args

    def initialize(*args, **kwargs) = @args = [args, kwargs]
    def bare(*args, **kwargs, &block) = [args, kwargs, block&.call]
  end

  class Child < Parent
    def self.build(x = 1, ...) = new(x, ...)

    def initialize(x = 0, ...) = super(...)
    def bare(x = 1, ...) = super
  end

  def test_positionals
    assert_equal [[1], {}, nil], leading
    assert_equal [[2], {}, nil], leading(2)
    assert_equal [[2, 3], {}, nil], leading(2, 3)
    assert_equal [(1..20).to_a, {}, nil], leading(*1..20)
    assert_equal [[], {}, nil], only(1)
    assert_equal [[2, 3], {}, nil], only(1, 2, 3)
    assert_equal [1, 1, 2, [[0, 1], {}, nil]], several(1)
    assert_equal [1, 2, 3, [[0, 1, 4, 5], {}, nil]], several(1, 2, 3, 4, 5)
    assert_equal [[9, 2], {}, nil], reassigned(1, 2)
  end

  def test_keywords_and_blocks
    assert_equal [[1], { k: 2 }, 3], leading(k: 2) { 3 }
    assert_equal [[1, 2], { k: 2, "s" => 3 }, 4], leading(1, 2, k: 2, "s" => 3) { 4 }
    assert_equal [[{ k: 2 }], {}, nil], leading({ k: 2 })
    assert_equal [[1], {}, nil], leading(**{})
    assert_equal [[1, 2], { k: 3 }, 4], in_block(1, 2, k: 3) { 4 }
    assert_equal [1, true], unused {}
    assert_equal 8, yields(4) { |x| x * 2 }
    assert_equal 5, leading { break 5 }
  end

  def test_super
    assert_equal [[1], {}, nil], Child.new.bare
    assert_equal [[2, 3], { k: 4 }, 5], Child.new.bare(2, 3, k: 4) { 5 }
    assert_equal [[2], { k: 3 }], Child.new(1, 2, k: 3).args
    assert_equal [[2], { k: 3 }], Child.build(1, 2, k: 3).args
  end

  def test_parameters
    forwarded = [[:rest, :*], [:keyrest, :**], [:block, :&]]
    assert_equal [[:opt, :x], *forwarded], method(:leading).parameters
    assert_equal [[:req, :a], [:opt, :b], [:opt, :c], *forwarded], method(:several).parameters
    assert_equal [-1, -2], [method(:leading).arity, method(:several).arity]
  end
end
