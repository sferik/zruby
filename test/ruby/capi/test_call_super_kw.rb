# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCallSuperKw < ZRuby::TestCase
  include ZRuby::ExtHelper

  def test_keywords_reach_the_super_method
    res = run_with_extension("superkw", <<~C, <<~'RUBY')
      #include <ruby.h>
      static VALUE pass(int argc, VALUE *argv, VALUE self) { return rb_call_super_kw(argc, argv, RB_PASS_KEYWORDS); }
      static VALUE none(int argc, VALUE *argv, VALUE self) { return rb_call_super_kw(argc, argv, RB_NO_KEYWORDS); }
      static VALUE called(int argc, VALUE *argv, VALUE self) { return rb_call_super_kw(argc, argv, RB_PASS_CALLED_KEYWORDS); }
      static VALUE send_called(int argc, VALUE *argv, VALUE self) { return rb_funcallv_kw(argv[0], rb_intern("none"), argc - 1, argv + 1, RB_PASS_CALLED_KEYWORDS); }
      void Init_superkw(void) {
        VALUE m = rb_define_module("FromC");
        rb_define_method(m, "pass", pass, -1);
        rb_define_method(m, "none", none, -1);
        rb_define_method(m, "called", called, -1);
        rb_define_method(m, "only_keywords", pass, -1);
        rb_define_method(m, "no_keywords", pass, -1);
        rb_define_method(m, "block", pass, -1);
        rb_define_method(m, "chain", pass, -1);
        rb_define_method(m, "hidden", pass, -1);
        rb_define_method(m, "send_called", send_called, -1);
      }
    C
      class Top
        def chain(*args, **opts) = [:top, args, opts]
      end

      class Base < Top
        def pass(*args, **opts) = [args, opts]
        alias none pass
        alias called pass
        def only_keywords(a:, b: 2) = [a, b]
        def no_keywords(*args) = args
        def block(**opts) = yield(opts)
        def chain(*args, **opts) = [:base, super]
        private def hidden(**opts) = [__method__, opts]
      end

      class Child < Base
        include FromC
      end

      # Raises if it's called, since rb_call_super_kw doesn't go through it.
      class Child
        def __send__(*) = raise
      end

      c = Child.new
      p c.pass({a: 1}), c.pass(1, 2, {a: 1}), c.pass({})
      p c.pass({"s" => 1, 2 => 3})
      p c.none({a: 1}), c.none(a: 1)
      p c.called({a: 1}), c.called(a: 1), c.called(1, a: 1), c.called(1)
      p c.only_keywords(a: 1), c.no_keywords(1, a: 1)
      p c.block(a: 1) { |opts| [:yielded, opts] }
      p c.chain(1, a: 1), c.hidden(a: 1)
      p c.send_called(c, {a: 1}), c.send_called(c, a: 1)
      begin
        c.only_keywords(c: 1)
      rescue ArgumentError => e
        puts e.message
      end
      hash = {a: 1}
      c.pass(hash).last[:b] = 2
      p hash
    RUBY
    assert_equal <<~'OUT', res
      [[], {a: 1}]
      [[1, 2], {a: 1}]
      [[], {}]
      [[], {"s" => 1, 2 => 3}]
      [[{a: 1}], {}]
      [[{a: 1}], {}]
      [[{a: 1}], {}]
      [[], {a: 1}]
      [[1], {a: 1}]
      [[1], {}]
      [1, 2]
      [1, {a: 1}]
      [:yielded, {a: 1}]
      [:base, [:top, [1], {a: 1}]]
      [:hidden, {a: 1}]
      [[{a: 1}], {}]
      [[{a: 1}], {}]
      missing keyword: :a
      {a: 1}
    OUT
  end

  def test_keyword_given_p
    res = run_with_extension("kwgiven", <<~C, <<~'RUBY')
      #include <ruby.h>
      static VALUE given(int argc, VALUE *argv, VALUE self) { return rb_keyword_given_p() ? Qtrue : Qfalse; }
      static VALUE given_after(int argc, VALUE *argv, VALUE self) {
        rb_funcall(self, rb_intern("given"), 1, INT2FIX(1));
        if (rb_block_given_p()) rb_yield(Qnil);
        return rb_keyword_given_p() ? Qtrue : Qfalse;
      }
      static VALUE call(int argc, VALUE *argv, VALUE self) { return rb_funcallv(self, rb_intern("given"), argc, argv); }
      static VALUE call_kw(int argc, VALUE *argv, VALUE self) { return rb_funcallv_kw(self, rb_intern("given"), argc, argv, RB_PASS_KEYWORDS); }
      void Init_kwgiven(void) {
        rb_define_global_function("given", given, -1);
        rb_define_global_function("given_after", given_after, -1);
        rb_define_global_function("call", call, -1);
        rb_define_global_function("call_kw", call_kw, -1);
      }
    C
      hash = {a: 1}
      none = {}
      def forward(...) = given(...)
      def rest(*, **) = given(*, **)
      p [given(a: 1), given(**hash), given(1, 2, 3, 4, 5, 6, 7, 8, a: 1), given(*[1, 2], **hash), given("s" => 1)]
      p [given, given(1), given(hash), given({a: 1}), given(**none), given(*[hash]), given(1, 2, 3, 4, 5, 6, 7, 8, hash)]
      p [send(:given, a: 1), send(:given, hash), method(:given).call(a: 1), method(:given).call(hash), method(:given).to_proc.call(a: 1)]
      p [forward(a: 1), forward(hash), rest(a: 1), rest(hash)]
      p [given_after(a: 1) { given(1) }, given_after(hash) { given(a: 1) }]
      p [call(hash), call(a: 1), call_kw(hash), call_kw(1, hash)]
    RUBY
    assert_equal <<~OUT, res
      [true, true, true, true, true]
      [false, false, false, false, false, false, false]
      [true, false, true, false, true]
      [true, false, true, false]
      [true, false]
      [false, false, true, true]
    OUT
  end
end
