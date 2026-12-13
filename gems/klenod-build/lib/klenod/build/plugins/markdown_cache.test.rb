# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"

require_relative "markdown_cache"

class Klenod::Build::Plugins::MarkdownCache::Test < Minitest::Test
  def test_compiles_once_for_the_same_inputs
    with_cache do |cache, dir|
      calls = 0
      compile = -> { "compiled #{calls += 1}" }

      assert_equal("compiled 1", cache.fetch("/site/post.md", "H", "# Hello", &compile))
      assert_equal("compiled 1", cache.fetch("/site/post.md", "H", "# Hello", &compile))
      assert_equal("compiled 1", Klenod::Build::Plugins::MarkdownCache.new(dir).fetch("/site/post.md", "H", "# Hello", &compile))
    end
  end

  def test_other_inputs_replace_the_entry
    with_cache do |cache, dir|
      cache.fetch("/site/post.md", "H", "# Hello") { "first" }

      assert_equal("second", cache.fetch("/site/post.md", "H", "# Hello again") { "second" })
      assert_equal("third", cache.fetch("/site/post.md", "Other::H", "# Hello again") { "third" })
      assert_equal("third", cache.fetch("/site/post.md", "Other::H", "# Hello again") { flunk("compiled again") })
      assert_equal(1, Dir.children(dir).length)
    end
  end

  def test_inputs_are_not_confused_by_where_one_ends
    with_cache do |cache, _dir|
      cache.fetch("/site/post.md", "ab", "c") { "first" }

      assert_equal("second", cache.fetch("/site/post.md", "a", "bc") { "second" })
    end
  end

  def test_each_name_has_its_own_entry
    with_cache do |cache, dir|
      cache.fetch("/site/a.md", "H", "# Same") { "a" }

      assert_equal("b", cache.fetch("/site/b.md", "H", "# Same") { "b" })
      assert_equal("a", cache.fetch("/site/a.md", "H", "# Same") { flunk("compiled again") })
      assert_equal(2, Dir.children(dir).length)
    end
  end

  def test_keeps_compiled_text_with_line_breaks_and_non_ascii
    with_cache do |cache, _dir|
      compiled = "[\"å\",\n \"b\"]\n"
      cache.fetch("/site/post.md", "H", "text") { compiled }

      assert_equal(compiled, cache.fetch("/site/post.md", "H", "text") { flunk("compiled again") })
    end
  end

  def test_a_damaged_entry_is_compiled_again
    with_cache do |cache, dir|
      cache.fetch("/site/post.md", "H", "text") { "first" }
      File.write(File.join(dir, Dir.children(dir).fetch(0)), "")

      assert_equal("second", cache.fetch("/site/post.md", "H", "text") { "second" })
      assert_equal("second", cache.fetch("/site/post.md", "H", "text") { flunk("compiled again") })
    end
  end

  def test_a_change_to_the_compiler_changes_the_key
    with_cache do |cache, _dir|
      cache.fetch("/site/post.md", "H", "text") { "first" }
      singleton = Klenod::Build::Plugins::MarkdownCache.singleton_class
      original = Klenod::Build::Plugins::MarkdownCache.method(:compiler_key)
      singleton.remove_method(:compiler_key)
      singleton.define_method(:compiler_key) { "another compiler" }

      assert_equal("second", cache.fetch("/site/post.md", "H", "text") { "second" })
    ensure
      singleton.remove_method(:compiler_key)
      singleton.define_method(:compiler_key, original)
    end
  end

  private

  def with_cache
    Dir.mktmpdir do |dir|
      path = File.join(dir, "cache")
      yield Klenod::Build::Plugins::MarkdownCache.new(path), path
    end
  end
end
