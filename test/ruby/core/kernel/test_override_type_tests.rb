require_relative "../../helper"

# Programs can override `is_a?`, `kind_of?` and `===`, except where the compiler
# folds a call to one of them.
class TestOverrideTypeTests < ZRuby::TestCase
  class Posing
    def is_a?(klass) = klass == Integer || super
    alias kind_of? is_a?
  end

  class Matcher
    def self.===(value) = value == 42
  end

  module Matching
    def ===(value) = value == :match || super
  end

  class Extended
    extend Matching
  end

  class Proxy
    instance_methods.each do |name|
      undef_method name unless %i[__id__ __send__ object_id instance_eval].include?(name)
    end

    def method_missing(name, *args) = [name, args]
    def respond_to_missing?(*) = true
  end

  def test_is_a_in_a_class
    posing = Posing.new
    assert_equal true, posing.is_a?(Integer)
    assert_equal true, posing.is_a?(::Integer)
    assert_equal true, posing.kind_of?(Integer)
    assert_equal true, posing.is_a?(Posing)
    assert_equal false, posing.is_a?(String)
  end

  def test_is_a_on_one_object
    object = Object.new
    def object.is_a?(klass) = klass == ::String || super
    assert_equal true, object.is_a?(::String)
    assert_equal false, Object.new.is_a?(::String)
  end

  # `===` asks for the real class, as in CRuby.
  def test_module_eqq_ignores_is_a
    assert_equal false, Integer === Posing.new
    assert_equal false, ::Integer === Posing.new
    assert_equal true, Posing === Posing.new
  end

  def test_eqq_on_a_class
    assert_equal true, Matcher === 42
    assert_equal false, Matcher === Matcher.new
    assert_equal :matched, (case 42 when Matcher then :matched end)
    assert_equal :matched, (case 42; in Matcher then :matched; end)
  end

  def test_eqq_from_an_extended_module
    assert_equal true, Extended === :match
    assert_equal true, Extended === Extended.new
    assert_equal false, Extended === 1
  end

  def test_rescue_uses_the_overridden_eqq
    not_runtime = Module.new do
      def self.===(error) = !(RuntimeError === error)
    end
    caught = begin
      raise ArgumentError, "a"
    rescue not_runtime => e
      e.class
    end
    assert_equal ArgumentError, caught

    missed = begin
      begin
        raise "b"
      rescue not_runtime
        :wrong
      end
    rescue RuntimeError
      :passed_on
    end
    assert_equal :passed_on, missed
  end

  def test_undefined_methods_reach_method_missing
    assert_equal [:is_a?, [String]], Proxy.new.is_a?(String)
    assert_equal [:kind_of?, [::String]], Proxy.new.kind_of?(::String)
    assert_equal [:===, [1]], Proxy.new === 1
    assert_equal true, Proxy === Proxy.new
  end

  def test_a_core_class_that_is_not_folded
    Time.singleton_class.class_eval do
      def ===(value) = value == :time || super
    end
    assert_equal true, Time === :time
    assert_equal true, ::Time === Time.now
    assert_equal false, ::Time === 1
  ensure
    Time.singleton_class.send(:remove_method, :===)
  end
end
