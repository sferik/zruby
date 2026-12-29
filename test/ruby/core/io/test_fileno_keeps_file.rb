require_relative "../../helper"
require "socket"

# A descriptor's number is good while the frame that has its IO in a local runs, even if
# nothing uses the local again. Built with -Dgc-stress, a collection comes at every chance.
class TestFilenoKeepsFile < ZRuby::TestCase
  # Uses plenty of registers, so that none still holds the IO by accident.
  def churn
    GC.start
    10.times.map { |i| {i: i, "k#{i}" => [i, i.to_s]} }.group_by { |h| h[:i].odd? }
      .transform_values(&:size).sort_by { |k, v| [v, k.to_s] }.inspect.sub(/a(.)/) { $1.upcase }
      .then { |s| format("%s %d %p", s, 3, [s, *s.chars.each_slice(3)]) }
    GC.start
  end

  def open?(fd)
    IO.for_fd(fd, autoclose: false).close_on_exec?
    true
  rescue Errno::EBADF
    false
  end

  def yo = yield

  def test_fileno
    file = File.open(__FILE__)
    fd = file.fileno
    churn
    assert_equal true, open?(fd)
  end

  def test_safe_navigation
    file = File.open(__FILE__)
    fd = file&.fileno
    churn
    assert_equal true, open?(fd)
  end

  def fileno_of_argument(file)
    fd = file.fileno
    churn
    open?(fd)
  end

  def test_argument
    assert_equal true, fileno_of_argument(File.open(__FILE__))
  end

  def test_symbol_block
    files = [File.open(__FILE__), File.open(__FILE__)]
    fds = files.map(&:fileno)
    churn
    assert_equal [true, true], fds.map { |fd| open?(fd) }
  end

  def test_socket
    server = UNIXServer.new(path = "/tmp/zruby-fileno-#{$$}.sock")
    File.unlink(path)
    fd = server.fileno
    churn
    assert_equal true, open?(fd)
  end

  def test_spawn
    file = File.open(__FILE__)
    Process.wait spawn("true", file.fileno => file.fileno)
    assert_equal true, $?.success?
  end

  Numbered = Struct.new(:fileno)

  # A closure may write the local after it was asked for its number, on some paths only.
  def maybe(asked, captured)
    value = Numbered.new(1)
    number = value.fileno if asked
    yo { value = Numbered.new(2) } if captured
    churn
    [value.to_a[0], number]
  end

  def test_local_a_block_writes
    assert_equal [1, 1], maybe(true, false)
    assert_equal [2, 1], maybe(true, true)
    assert_equal [1, nil], maybe(false, false)
    assert_equal [2, nil], maybe(false, true)
  end

  def loop_with_block
    value = Numbered.new(1)
    seen = []
    while value.fileno < 10
      seen << value.fileno
      yo { value = Numbered.new(value.fileno + 4) }
      seen << value.fileno
    end
    value = Numbered.new(0) if seen.size > 9
    yo { seen << value.fileno }
    seen
  end

  def test_loop
    assert_equal [1, 5, 5, 9, 9, 13, 13], loop_with_block
  end

  def rescued(value)
    number = value.fileno
    value = Numbered.new(2)
    raise "x" if number == 1
    value.to_a
  rescue RuntimeError
    [number, value.to_a]
  end

  def test_rescue
    assert_equal [1, [2]], rescued(Numbered.new(1))
    assert_equal [2], rescued(Numbered.new(3))
  end
end
