require_relative "../../helper"

# From 64 arguments past the registers, which is 71 of them, the count on the stack
# didn't fit in the frame's word and the VM crashed.
class TestProcWideCall < ZRuby::TestCase
  SIZES = [70, 71, 72, 134, 135, 262, 263, 5000].freeze

  def forward(...) = ->(*rest) { rest }.call(...)

  def around = [:before, yield(:given), :after]

  def test_splat
    SIZES.each do |size|
      args = (1..size).to_a
      assert_equal args, ->(*rest) { rest }.call(*args)
      assert_equal args, proc { |*rest| rest }.call(*args)
      assert_equal args, proc { |*rest| rest }.(*args)
      assert_equal args, instance_exec(*args) { |*rest| rest }
      assert_equal args, [].method(:push).to_proc.call(*args)
      assert_equal [1, args.drop(1)], ->(first, *rest) { [first, rest] }.call(*args)
      assert_equal [args.take(size - 1), size], ->(*rest, last) { [rest, last] }.call(*args)
      assert_equal [1, 2, args.drop(2)], proc { |a, b = 0, *rest| [a, b, rest] }.call(*args)
    end
  end

  def test_splat_with_keywords_and_a_block
    args = (1..300).to_a
    assert_equal [args, {k: 1}, 2], ->(*rest, **opts, &blk) { [rest, opts, blk.call] }.call(*args, k: 1) { 2 }
  end

  def test_forwarded_arguments
    SIZES.each do |size|
      args = (1..size).to_a
      assert_equal [0, args, 1], [0, forward(*args), 1]
    end
  end

  def test_too_many_for_a_lambda
    error = assert_raise(ArgumentError) { ->(a) { a }.call(*Array.new(300)) }
    assert_equal "wrong number of arguments (given 300, expected 1)", error.message
  end

  def test_method_with_many_parameters
    params = (1..100).map { |i| "a#{i} = #{i}" }.join(", ")
    obj = Object.new
    obj.instance_eval("def wide(#{params}) = [a1, a71, a100]")
    assert_equal [0, [:x, 71, 100], 1], [0, obj.wide(:x), 1]
    assert_equal [:x, 71, 100], obj.method(:wide).call(:x)
    assert_equal [[1, 71, 100], [2, 71, 100]], [1, 2].map { |v| obj.wide(v) }
  end

  def test_block_with_many_parameters
    [100, 300].each do |size|
      params = (1..size).map { |i| "a#{i} = #{i}" }.join(", ")
      block = eval("proc { |#{params}| [a1, a71, a#{size}] }")
      assert_equal [:before, [:given, 71, size], :after], around(&block)
      assert_equal [:x, 71, size], block.call(:x)
    end
  end
end
