require_relative "../../helper"

# ruby/spec covers the basics.
class TestUndefinedInstanceMethods < ZRuby::TestCase
  def test_defining_or_removing_it_again
    klass = Class.new do
      def a = 1
      def b = 1
      undef_method :a, :b
    end
    assert_equal %i[a b], klass.undefined_instance_methods.sort
    klass.class_eval { def a = 2 }
    assert_equal [:b], klass.undefined_instance_methods
    klass.class_eval { remove_method :a }
    assert_equal [:b], klass.undefined_instance_methods
  end

  def test_leaves_out_what_a_superclass_undefines
    parent = Class.new do
      def a = 1
      undef_method :a
    end
    child = Class.new(parent) do
      def b = 1
      undef_method :b
    end
    assert_equal [:b], child.undefined_instance_methods
  end

  def test_leaves_out_what_a_prepended_module_undefines
    klass = Class.new do
      def a = 1
      undef_method :a
      prepend(Module.new do
        def b = 1
        undef_method :b
      end)
    end
    assert_equal [:a], klass.undefined_instance_methods
  end

  def test_module_and_singleton_class
    mod = Module.new do
      def a = 1
      undef_method :a
    end
    assert_equal [:a], mod.undefined_instance_methods
    obj = Object.new
    obj.singleton_class.undef_method(:to_s)
    assert_equal [:to_s], obj.singleton_class.undefined_instance_methods
    assert_equal [], Class.new.undefined_instance_methods
  end
end
