require_relative "../../helper"

# IO.popen("-") forks, and the child gets nil instead of an IO.
class TestIOPopenFork < ZRuby::TestCase
  # What the child prints in the block, its status, and what it reports if it goes on after it.
  def popen_child
    parent = Process.pid
    went_on, report = IO.pipe
    begin
      output = IO.popen("-") { |io| io ? io.read : yield }
      report.write "went on" unless Process.pid == parent
    ensure
      unless Process.pid == parent
        report.write "ensure"
        report.close
        exit!(9)
      end
    end
    report.close
    [output, $?.exitstatus, went_on.read]
  ensure
    went_on&.close
  end

  def test_the_child_ends_with_its_block
    assert_equal ["hi\n", 0, ""], popen_child { puts "hi" }
  end

  def test_what_the_child_printed_is_flushed
    assert_equal ["no newline", 0, ""], popen_child { $stdout.sync = false; print "no newline" }
  end

  def test_the_ways_to_leave_the_block
    assert_equal ["a", 0, ""], popen_child { print "a"; raise "unseen" }
    assert_equal ["b", 0, ""], popen_child { print "b"; exit 3 }
    assert_equal ["c", 4, ""], popen_child { $stdout.syswrite "c"; exit! 4 }
    assert_equal ["d", 0, ""], catch(:out) { popen_child { print "d"; throw :out } }
  end

  def test_an_ensure_inside_the_block_runs
    assert_equal ["ab", 0, ""], popen_child { begin; print "a"; ensure; print "b"; end }
  end

  def test_the_child_goes_on_without_a_block
    io = IO.popen("-")
    if io.nil?
      $stdout.syswrite "child"
      exit! 5
    end
    assert_equal "child", io.read
    io.close
    assert_equal 5, $?.exitstatus
  end

  def test_the_read_write_modes_connect_both_directions
    ["r+", "w+", "a+", "r+b", IO::RDWR].each do |mode|
      result = IO.popen("-", mode) do |io|
        if io
          io.write "hello"
          io.close_write
          [io.read, io.pid.class]
        else
          print $stdin.read.upcase
        end
      end
      assert_equal ["HELLO", Integer], result
      assert_equal 0, $?.exitstatus
    end
  end

  def test_a_conversation_with_the_child
    IO.popen("-", "r+") do |io|
      if io
        3.times do |i|
          io.puts i
          assert_equal "#{i * 2}\n", io.gets
        end
        io.close_write
        assert_nil io.gets
      else
        $stdout.sync = true
        while (line = $stdin.gets) do puts line.to_i * 2 end
      end
    end
  end

  def test_the_child_does_not_hold_back_what_it_prints
    sync = $stdout.sync
    $stdout.sync = false
    synced = IO.popen("-", "r+") do |io|
      if io
        io.gets
      else
        puts $stdout.sync
        $stdin.gets
      end
    end
    assert_equal "true\n", synced
  ensure
    $stdout.sync = sync
  end

  def test_the_one_way_modes
    assert_equal "out", IO.popen("-", "r") { |io| io ? io.read : print("out") }
    reader, writer = IO.pipe
    IO.popen("-", "w") { |io| io ? io.write("in") : writer.syswrite($stdin.read.upcase) }
    writer.close
    assert_equal "IN", reader.read
  ensure
    reader&.close
  end

  def test_the_stdio_of_the_child_is_blocking
    assert_equal "[false, false]", IO.popen("-", "r+") { |io| io ? io.read : print([$stdin.nonblock?, $stdout.nonblock?].inspect) }
    assert_equal "false", IO.popen("-") { |io| io ? io.read : print($stdout.nonblock?.inspect) }
  end

  def test_the_child_can_exec_a_program
    { "r+" => "through cat", "w" => nil }.each do |mode, expected|
      reader, writer = IO.pipe
      io = IO.popen("-", mode)
      if io.nil?
        $stdout.reopen(writer) if mode == "w"
        exec "cat"
      end
      writer.close
      io.write "through cat"
      io.close_write
      assert_equal expected, io.read if expected
      io.close unless io.closed?
      assert_equal 0, $?.exitstatus
      assert_equal expected ? "" : "through cat", reader.read
      reader.close
    end
  end
end
