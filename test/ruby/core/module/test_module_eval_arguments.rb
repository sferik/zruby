require_relative "../../helper"

class TestModuleEvalArguments < ZRuby::TestCase
  Str = Struct.new(:to_str)
  Int = Struct.new(:to_int)

  def test_converts_them
    target = Module.new
    code = Str.new("[__FILE__, __LINE__]")
    assert_equal ["f.rb", 7], target.module_eval(code, Str.new("f.rb"), Int.new(7))
    assert_equal ["f.rb", 7], target.class_eval(code, Str.new("f.rb"), Int.new(7))
    assert_equal 2, target.module_eval("__LINE__", "f.rb", 2.9)
  end

  class Basic < BasicObject
    def initialize(string) = @string = string
    def to_str = @string
  end

  def test_converts_a_basic_object
    target = Module.new
    assert_equal "f.rb", target.module_eval(Basic.new("__FILE__"), Basic.new("f.rb"))
    assert_equal "f.rb", target.class_eval(Basic.new("__FILE__"), Basic.new("f.rb"))
  end

  def test_type_errors
    target = Module.new
    assert_raise(TypeError) { target.module_eval(1) }
    assert_raise(TypeError) { target.module_eval(nil) }
    assert_raise(TypeError) { target.module_eval("1", 1) }
    assert_raise(TypeError) { target.module_eval("1", "f.rb", "1") }
    assert_raise(TypeError) { target.module_eval("1", "f.rb", nil) }
    assert_raise(TypeError) { target.class_eval(Str.new(1)) }
  end

  def test_still_sees_the_callers_locals
    x = 5
    assert_equal 5, Module.new.module_eval("x")
    Module.new.class_eval(Str.new("x = 6"))
    assert_equal 6, x
  end
end
