# frozen_string_literal: true

require_relative "../helper"

class TestCalleeSaved < ZRuby::TestCase
  def noop
    nil
  end

  def clobber_all_callee_saved tag
    a = +"#{tag}-a"
    b = +"#{tag}-b"
    c = +"#{tag}-c"
    d = +"#{tag}-d"
    e = +"#{tag}-e"
    f = +"#{tag}-f"
    g = +"#{tag}-g"
    h = +"#{tag}-h"
    noop
    [a, b, c, d, e, f, g, h]
  end

  def clobber_and_raise tag
    a = +"#{tag}-a"
    b = +"#{tag}-b"
    c = +"#{tag}-c"
    d = +"#{tag}-d"
    e = +"#{tag}-e"
    f = +"#{tag}-f"
    g = +"#{tag}-g"
    h = +"#{tag}-h"
    noop
    raise RuntimeError, "boom"
    [a, b, c, d, e, f, g, h]
  end

  # Deliberately uses no callee-saved registers itself while rescuing a callee that clobbers all 8.
  def rescue_without_callee_saved tag
    clobber_and_raise tag
  rescue RuntimeError => e
    e.message
  end

  def yield_once
    yield
  end

  def yield_with_ensure log
    yield
  ensure
    log << :ensured
  end

  def return_from_block_helper tag, with_ensure, log
    a = +"#{tag}-0"
    b = +"#{tag}-1"
    c = +"#{tag}-2"
    d = +"#{tag}-3"
    e = +"#{tag}-4"
    f = +"#{tag}-5"
    g = +"#{tag}-6"
    h = +"#{tag}-7"
    noop
    if with_ensure
      yield_with_ensure(log) do
        x0 = +"blk-0"; x1 = +"blk-1"; x2 = +"blk-2"; x3 = +"blk-3"
        x4 = +"blk-4"; x5 = +"blk-5"; x6 = +"blk-6"; x7 = +"blk-7"
        noop
        return [x0, x1, x2, x3, x4, x5, x6, x7]
      end
    else
      yield_once do
        x0 = +"blk-0"; x1 = +"blk-1"; x2 = +"blk-2"; x3 = +"blk-3"
        x4 = +"blk-4"; x5 = +"blk-5"; x6 = +"blk-6"; x7 = +"blk-7"
        noop
        return [x0, x1, x2, x3, x4, x5, x6, x7]
      end
    end
    [a, b, c, d, e, f, g, h]
  end

  def return_callee_saved_value val
    kept = +"kept-#{val}"
    clobber_all_callee_saved "inner"
    kept
  end

  def test_values_survive_nested_calls_and_spills
    a = +"v0"; b = +"v1"; c = +"v2"; d = +"v3"
    e = +"v4"; f = +"v5"; g = +"v6"; h = +"v7"
    i = +"v8"; j = +"v9"; k = +"v10"
    inner = clobber_all_callee_saved "nested"
    GC.start
    assert_equal %w[nested-a nested-b nested-c nested-d nested-e nested-f nested-g nested-h], inner
    assert_equal %w[v0 v1 v2 v3 v4 v5 v6 v7 v8 v9 v10], [a, b, c, d, e, f, g, h, i, j, k]
  end

  def test_exception_unwinding_restores_callee_saved_through_non_preserving_rescuer
    a = +"s0"; b = +"s1"; c = +"s2"; d = +"s3"
    e = +"s4"; f = +"s5"; g = +"s6"; h = +"s7"
    msg = rescue_without_callee_saved "unwind"
    assert_equal "boom", msg
    assert_equal %w[s0 s1 s2 s3 s4 s5 s6 s7], [a, b, c, d, e, f, g, h]
  end

  def test_break_and_return_restore_callee_saved_registers
    a = +"r0"; b = +"r1"; c = +"r2"; d = +"r3"
    e = +"r4"; f = +"r5"; g = +"r6"; h = +"r7"

    broke = yield_once do
      x0 = +"b0"; x1 = +"b1"; x2 = +"b2"; x3 = +"b3"
      x4 = +"b4"; x5 = +"b5"; x6 = +"b6"; x7 = +"b7"
      noop
      break [x0, x1, x2, x3, x4, x5, x6, x7]
    end
    assert_equal %w[b0 b1 b2 b3 b4 b5 b6 b7], broke
    assert_equal %w[r0 r1 r2 r3 r4 r5 r6 r7], [a, b, c, d, e, f, g, h]

    log = []
    broke_ensured = yield_with_ensure(log) do
      x0 = +"e0"; x1 = +"e1"; x2 = +"e2"; x3 = +"e3"
      x4 = +"e4"; x5 = +"e5"; x6 = +"e6"; x7 = +"e7"
      noop
      break x7
    end
    assert_equal "e7", broke_ensured
    assert_equal [:ensured], log
    assert_equal %w[r0 r1 r2 r3 r4 r5 r6 r7], [a, b, c, d, e, f, g, h]

    ret_direct = return_from_block_helper("d", false, [])
    assert_equal %w[blk-0 blk-1 blk-2 blk-3 blk-4 blk-5 blk-6 blk-7], ret_direct
    assert_equal %w[r0 r1 r2 r3 r4 r5 r6 r7], [a, b, c, d, e, f, g, h]

    log2 = []
    ret_ensured = return_from_block_helper("e", true, log2)
    assert_equal %w[blk-0 blk-1 blk-2 blk-3 blk-4 blk-5 blk-6 blk-7], ret_ensured
    assert_equal [:ensured], log2
    assert_equal %w[r0 r1 r2 r3 r4 r5 r6 r7], [a, b, c, d, e, f, g, h]
  end

  def test_return_value_from_callee_saved_register_and_trace_point
    a = +"t0"; b = +"t1"; c = +"t2"; d = +"t3"
    e = +"t4"; f = +"t5"; g = +"t6"; h = +"t7"

    seen = []
    tp = TracePoint.new(:return) do |t|
      seen << t.return_value if t.method_id == :return_callee_saved_value
    end
    res = tp.enable { return_callee_saved_value("ok") }
    assert_equal "kept-ok", res
    assert_equal ["kept-ok"], seen
    assert_equal %w[t0 t1 t2 t3 t4 t5 t6 t7], [a, b, c, d, e, f, g, h]

    # Raising from a :return TracePoint callback after popframe must not corrupt caller's callee-saved regs.
    tp_raise = TracePoint.new(:return) do |t|
      raise RuntimeError, "from-trace" if t.method_id == :return_callee_saved_value
    end
    caught = begin
      tp_raise.enable { return_callee_saved_value("err") }
    rescue RuntimeError => ex
      ex.message
    end
    assert_equal "from-trace", caught
    assert_equal %w[t0 t1 t2 t3 t4 t5 t6 t7], [a, b, c, d, e, f, g, h]
  end
end
