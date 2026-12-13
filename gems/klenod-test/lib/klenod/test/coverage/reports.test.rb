# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "stringio"
require "tmpdir"

require "klenod/build"

require_relative "../coverage"
require_relative "../plugin"

class Klenod::Test::CoverageReports::Test < Minitest::Test
  class Terminal < StringIO
    def initialize(columns)
      super()
      @columns = columns
    end

    def tty? = true

    def winsize = [24, @columns]
  end

  SOURCE = <<~RUBY
    def covered
      "<b>"
    end

    def missed(value)
      first = value

      # A comment does not split the range.
      first + 1
    end
  RUBY

  def test_table_lists_uncovered_ranges_and_unloaded_files
    output = StringIO.new
    report(:table, output)

    assert_match(/^lib +71\.4% .+ 5\/7$/, output.string)
    assert_match(/^  partial\.rb +60\.0% .+ 3\/5  6-9$/, output.string)
    assert_match(/^All files +71\.4%/, output.string)
    assert_includes(output.string, "1 file fully covered")
    assert_includes(output.string, "2 files not loaded by any test")
    refute_includes(output.string, "complete.rb")
    refute_includes(output.string, "value.test.rb")
    refute_includes(output.string, "\e[")
  end

  def test_table_uses_colors_in_a_terminal_unless_disabled
    colored = Terminal.new(100)
    report(:table, colored)
    assert_includes(colored.string, "\e[31m6-9\e[0m")

    plain = Terminal.new(100)
    with_result { |result| table(env: {"NO_COLOR" => "1"}).call(result, plain) }
    refute_includes(plain.string, "\e[")
  end

  def test_table_shortens_ranges_to_the_terminal_width
    source = (1..40).map { |number| "def m#{number}\n  #{number}\nend\n" }.join

    with_result("many.rb" => source) do |result|
      output = Terminal.new(80)
      table(env: {"NO_COLOR" => "1"}).call(result, output)
      row = output.string.lines(chomp: true).find { it.start_with?("  many.rb") }

      assert_operator(row.length, :<=, 80)
      assert(row.end_with?(", …"), row)
    end
  end

  def test_html_shows_escaped_source_with_links_to_uncovered_lines
    with_result do |result, directory|
      output = StringIO.new
      path = File.join(directory, "coverage/index.html")
      Klenod::Test::CoverageReports::HtmlReport.new(path:).call(result, output)
      html = File.read(path)

      assert_includes(output.string, "Wrote #{path}")
      assert_includes(html, '<a href="#file-1-L6">6-9</a>')
      assert_includes(html, '<tr id="file-1-L6" class="uncovered"><th scope="row">6</th><td>0</td>')
      assert_includes(html, "&lt;b&gt;")
      refute_includes(html, "<b>")
      assert_includes(html, "<li>Unused.haml</li>")
      refute_includes(html, "<script")
    end
  end

  def test_incomplete_coverage_is_never_rounded_up_to_100_percent
    coverage = Covered::Coverage.new(Covered::Source.for("value.rb"), [nil, 0, *([1] * 9999)])
    file = Klenod::Test::CoverageReports::SourceFile.new("value.rb", coverage)

    assert_equal(99.9, file.percent)
  end

  private

  def table(**) = Klenod::Test::CoverageReports::TableReport.new(**)

  def report(name, output)
    with_result { |result| Klenod::Test::CoverageRunner::REPORTS.fetch(name).new(env: {}).call(result, output) }
  end

  def with_result(loaded = {"lib/partial.rb" => SOURCE, "lib/complete.rb" => "A = 1\nB = 2\n"})
    Dir.mktmpdir do |directory|
      directory = File.realpath(directory)
      files = loaded.merge("unused.rb" => "C = 1\n", "ui/Unused.haml" => "%p\n", "value.test.rb" => "")
      files.each do |path, source|
        full_path = File.join(directory, path)
        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, source)
      end

      plugin = Klenod::Test::Plugin.new
      context = Klenod::Build::Context.new(
        source_dir: directory,
        plugins: [plugin, Klenod::Build::Plugins::RubyPlugin.new]
      )
      policy = Covered::Policy.new
      policy.root(directory)
      policy.start
      begin
        loaded.each_key do |path|
          exports = context.entry(path).exports
          Object.new.extend(exports).covered if exports.method_defined?(:covered)
        end
      ensure
        policy.finish
      end

      yield Klenod::Test::CoverageResult.new(policy, context:, plugin:), directory
    end
  end
end
