# frozen_string_literal: true

require "io/console"

require_relative "summary"

module Klenod
  module Test
    module CoverageReports
      # Prints the files with uncovered lines, grouped by directory.
      class TableReport
        BAR_WIDTH = 10
        MAX_NAME_WIDTH = 44
        MAX_UNLOADED_DIRECTORIES = 8
        COLORS = {good: 32, fair: 33, poor: 31, bold: 1, dim: 2}.freeze

        def initialize(env: ENV)
          @env = env
        end

        def call(result, output)
          @output = output
          summary = Summary.from(result)

          output.puts
          print_table(summary)
          print_unloaded(summary.unloaded_paths)
        end

        private

        attr_reader :env, :output

        def print_table(summary)
          directories = summary.directories.reject { |_, directory| directory.complete? }
          names = directories.flat_map do |path, directory|
            [path, *directory.incomplete_files.map { "  #{it.name}" }]
          end
          @name_width = ["All files", *names].map(&:length).max.clamp(0, MAX_NAME_WIDTH)
          lines = [summary, *directories.values].map { lines_text(it) }
          @lines_width = ["Lines", *lines].map(&:length).max

          header = ["File".ljust(@name_width), "Cover".rjust(6), " " * BAR_WIDTH, "Lines".rjust(@lines_width), "Uncovered lines"].join("  ")
          output.puts color(header, :bold)
          print_rule

          directories.each do |path, directory|
            print_row(path, directory, :bold)
            directory.incomplete_files.each { print_row("  #{it.name}", it, ranges: it.uncovered_ranges) }
          end

          print_rule unless directories.empty?
          print_row("All files", summary, :bold)

          complete = summary.complete_files.length
          return if complete.zero?

          output.puts
          output.puts "#{color("✓", :good)} #{CoverageReports.count(complete, "file")} fully covered"
        end

        def print_row(name, item, *styles, ranges: [])
          cells = [
            color(shorten(name).ljust(@name_width), *styles),
            color("#{item.percent}%".rjust(6), item.level, *styles),
            bar(item),
            lines_text(item).rjust(@lines_width)
          ]
          cells << color(ranges_text(ranges), item.level) unless ranges.empty?
          output.puts cells.join("  ")
        end

        def print_rule
          output.puts color("─" * (width || ranges_column + 24), :dim)
        end

        def print_unloaded(paths)
          return if paths.empty?

          output.puts
          output.puts "#{color("!", :fair)} #{CoverageReports.count(paths.length, "file")} not loaded by any test, and not part of the total"

          directories = paths.group_by { File.dirname(it) }.sort_by { |path, files| [-files.length, path] }
          shown = directories.first(MAX_UNLOADED_DIRECTORIES)
          shown.each { |path, files| output.puts color("#{files.length.to_s.rjust(5)}  #{path}", :dim) }

          rest = directories.drop(shown.length)
          return if rest.empty?

          count = rest.sum { |_, files| files.length }
          output.puts color("#{count.to_s.rjust(5)}  in #{CoverageReports.count(rest.length, "other directory", "other directories")} (--report html lists them all)", :dim)
        end

        def bar(item)
          filled = (item.ratio * BAR_WIDTH).floor
          color("█" * filled, item.level) + color("░" * (BAR_WIDTH - filled), :dim)
        end

        def lines_text(item)
          "#{item.executed_count}/#{item.executable_count}"
        end

        # Shows as many whole ranges as the terminal has room for.
        def ranges_text(ranges)
          texts = ranges.map { CoverageReports.format_range(it) }
          full = texts.join(", ")
          return full unless width

          space = [width - ranges_column, 12].max
          return full if full.length <= space

          shown = texts.length
          shown -= 1 while shown > 1 && "#{texts.first(shown).join(", ")}, …".length > space
          "#{texts.first(shown).join(", ")}, …"
        end

        def ranges_column
          @name_width + 6 + BAR_WIDTH + @lines_width + 8
        end

        def shorten(name)
          return name if name.length <= MAX_NAME_WIDTH

          "…#{name[-(MAX_NAME_WIDTH - 1)..]}"
        end

        def tty?
          output.respond_to?(:tty?) && output.tty?
        end

        def width
          return unless tty? && output.respond_to?(:winsize)

          columns = output.winsize.last
          columns.positive? ? columns : nil
        end

        def color(text, *styles)
          return text if styles.empty? || env.key?("NO_COLOR") || !tty?

          "\e[#{styles.map { COLORS.fetch(it) }.join(";")}m#{text}\e[0m"
        end
      end
    end
  end
end
