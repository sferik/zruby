# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCSuperMissing < ZRuby::TestCase
  include ZRuby::ExtHelper

  def test_super_with_no_method_above
    res = run_with_extension("super_missing", <<~C, <<~'RUBY')
      #include <ruby.h>
      static VALUE call_super(int argc, VALUE *argv, VALUE self) { return rb_call_super(argc, argv); }
      void Init_super_missing(void) {
        rb_define_method(rb_define_class("Plain", rb_cObject), "over", call_super, -1);
      }
    C
      class Delegating < Plain
        def method_missing(name, *args, &block) = [name, args, block.call]
      end

      begin
        Plain.new.over(1, *2..12)
      rescue NoMethodError => e
        p e.message, e.args, e.private_call?
      end
      p Delegating.new.over(1, 2) { 3 }
    RUBY
    assert_equal <<~'OUT', res
      "super: no superclass method 'over' for an instance of Plain"
      [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
      true
      [:over, [1, 2], 3]
    OUT
  end
end
