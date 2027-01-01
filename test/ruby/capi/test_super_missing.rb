# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCSuperMissing < ZRuby::TestCase
  include ZRuby::ExtHelper

  def test_super_with_no_method_above
    res = run_with_extension("super_missing", <<~C, <<~'RUBY')
      #include <ruby.h>
      static VALUE call_super(int argc, VALUE *argv, VALUE self) { return rb_call_super(argc, argv); }
      static VALUE call_super_kw(int argc, VALUE *argv, VALUE self) { return rb_call_super_kw(argc, argv, RB_PASS_KEYWORDS); }
      void Init_super_missing(void) {
        VALUE klass = rb_define_class("Plain", rb_cObject);
        rb_define_method(klass, "over", call_super, -1);
        rb_define_method(klass, "over_kw", call_super_kw, -1);
      }
    C
      class Delegating < Plain
        private def method_missing(name, *args, **kwargs, &block) = [name, args, kwargs, block&.call]
      end

      class Delegator < Plain
        def method_missing(name, *args, **kwargs) = super
      end

      begin
        Plain.new.over(1, *2..12)
      rescue NoMethodError => e
        p e.message, e.args, e.private_call?
      end
      p Delegating.new.over(1, 2) { 3 }
      p Delegating.new.over_kw(1, a: 2) { 3 }
      p Delegating.new.over_kw(a: 2)
      begin
        Delegator.new.over_kw(1, a: 2)
      rescue NoMethodError => e
        p e.message, e.args
      end
    RUBY
    assert_equal <<~'OUT', res
      "super: no superclass method 'over' for an instance of Plain"
      [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
      false
      [:over, [1, 2], {}, 3]
      [:over_kw, [1], {a: 2}, 3]
      [:over_kw, [], {a: 2}, nil]
      "super: no superclass method 'over_kw' for an instance of Delegator"
      [1, {a: 2}]
    OUT
  end
end
