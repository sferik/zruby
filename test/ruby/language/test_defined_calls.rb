require_relative "../helper"

class TestDefinedCalls < ZRuby::TestCase
  def raises(*) = raise("raises")
  def log = @log ||= []
  def logs(x) = (log << x; x)

  def forwards(...) = defined?(puts(...))
  def anonymous(*, **, &) = [defined?(puts(*)), defined?(puts(**)), defined?(puts(&))]

  def test_a_call_with_a_block_is_an_expression
    assert_equal "expression", defined?([1].map { 1 })
    assert_equal "expression", defined?(puts(missing) { 1 })
    assert_equal "expression", defined?(missing { 1 })
    assert_equal "expression", defined?(missing.foo { 1 })
    assert_equal "expression", defined?(nil&.foo { 1 })
    assert_equal "expression", defined?(logs(1).foo { 1 })
    assert_equal [], log
  end

  def test_a_receiver_with_a_block_runs
    assert_equal "method", defined?([1].each { |x| logs(x) }.size)
    assert_equal [1], log
    assert_nil defined?([1].each { 1 }.missing)
    assert_nil defined?([1].each { missing }.size)
    assert_equal "method", defined?([1].each { break 5 }.abs)
  end

  def test_block_arguments_are_ignored
    block = proc {}
    assert_equal "method", defined?([1].map(&block))
    assert_equal "method", defined?(puts(&missing))
    assert_equal "method", defined?(puts(&logs(nil)))
    assert_nil defined?(missing(&block))
    assert_equal [], log
  end

  def test_splats
    a = [1]
    assert_equal "method", defined?(puts(*a))
    assert_equal "method", defined?(a.push(0, *a, 2, k: 1))
    assert_equal "method", defined?(a[*a])
    assert_nil defined?(puts(*missing))
    assert_nil defined?(puts(1, *a, missing))
    assert_nil defined?(a.push(*missing).size)
    assert_nil defined?(missing(*a))
  end

  def test_forwarded_arguments
    assert_equal "method", forwards(1)
    assert_equal %w[method method method], anonymous
  end

  def test_receivers_that_raise
    assert_nil defined?("#{raises}".size)
    assert_nil defined?((raises; 1).abs)
    assert_nil defined?((1..raises).size)
    assert_nil defined?((true && raises).size)
  end
end
