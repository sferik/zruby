require_relative "../../helper"

# ruby/spec covers the basics.
class TestNoMethodErrorArgs < ZRuby::TestCase
  class Target
    def zsuper(a, b = 2, *c, k: 1) = super
    def forward(...) = missing(...)

    private def hidden(*) = 1
    protected def guarded(*) = 1
  end

  # What `super` from `method_missing` raises is about the call that got there.
  class Delegator < Target
    def method_missing(name, *args)
      super
    end

    def respond_to_missing?(*) = false
    def bare_name = missing_name
  end

  def setup
    @target = Target.new
  end

  def error(&block) = assert_raise(NoMethodError, &block)

  def test_args
    many = (1..20).to_a
    assert_equal [], error { @target.missing }.args
    assert_equal [1, 2, 3], error { @target.missing(1, *[2], 3) }.args
    assert_equal many, error { @target.missing(*many) }.args
    assert_equal [*many, { a: 1 }], error { @target.missing(*many, a: 1) }.args
    assert_equal (1..9).to_a, error { @target.missing(1, 2, 3, 4, 5, 6, 7, 8, 9) }.args
    assert_equal [1, { a: 2, b: 3 }], error { @target.missing(1, a: 2, **{ b: 3 }) }.args
    assert_equal [1], error { @target.missing(1, **{}) { 2 } }.args
    assert_equal [*many, { k: 2 }], error { @target.forward(*many, k: 2) }.args
    assert_equal [1, 2, { k: 1 }], error { @target.zsuper(1) }.args
    assert_equal [5], error { @target.missing = 5 }.args
    assert_equal [1, 2], error { @target[1] = 2 }.args
    assert_equal [3], error { nil + 3 }.args
  end

  def test_args_through_send
    many = (1..20).to_a
    assert_equal many, error { @target.send(:missing, *many) }.args
    assert_equal [1], error { @target.public_send(:hidden, 1) }.args
    assert_equal [1], error { :missing.to_proc.call(@target, 1) }.args
    assert_equal [], error { [@target].each(&:missing) }.args
  end

  def test_args_with_method_missing_undefined
    target = Class.new { undef_method :method_missing }.new
    assert_equal [1], error { target.missing(1) }.args
    assert_equal [1], error { target.send(:missing, 1) }.args
  end

  def test_args_are_the_same_objects
    arg = Object.new
    assert_same arg, error { @target.missing(arg) }.args[0]
  end

  def test_private_call
    assert_equal true, error { missing(1) }.private_call?
    assert_equal true, error { @target.send(:missing) }.private_call?
    assert_equal true, error { @target.zsuper(1) }.private_call?
    assert_equal false, error { @target.missing }.private_call?
    assert_equal false, error { @target.hidden }.private_call?
    assert_equal false, error { @target.public_send(:missing) }.private_call?
  end

  def test_super_from_method_missing
    target = Delegator.new
    # The second time round, the call site has cached that it's missing.
    2.times do
      e = error { target.missing(1, 2) }
      assert_equal [[1, 2], false], [e.args, e.private_call?]
      assert_match(/\Aundefined method 'missing'/, e.message)
    end

    e = error { target.hidden(1) }
    assert_equal [1], e.args
    assert_match(/\Aprivate method 'hidden' called/, e.message)
    assert_match(/\Aprotected method 'guarded' called/, error { target.guarded }.message)
    assert_match(/\Aprivate method 'hidden' called/, error { target.public_send(:hidden) }.message)
    assert_match(/\Asuper: no superclass method 'zsuper'/, error { target.zsuper(1) }.message)

    2.times do
      e = assert_raise(NameError) { target.bare_name }
      assert_equal NameError, e.class
      assert_match(/\Aundefined local variable or method 'missing_name'/, e.message)
    end
  end
end
