# frozen_string_literal: true

require "covered"

module Klenod
  module Test
    module CoverageReports
      module Percentage
        GOOD = 90
        FAIR = 70

        # Rounds down, so that only complete coverage is shown as 100%.
        def percent
          (ratio * 1000).floor / 10.0
        end

        def level
          return :good if percent >= GOOD

          (percent >= FAIR) ? :fair : :poor
        end
      end

      class SourceFile
        include Covered::Ratio
        include Percentage

        def initialize(path, coverage)
          @path = path
          @coverage = coverage
        end

        attr_reader :path, :coverage

        def directory = File.dirname(path)

        def name = File.basename(path)

        def executable_count = coverage.executable_count

        def executed_count = coverage.executed_count

        def missed_count = executable_count - executed_count

        # Ranges continue over blank lines, comments and other lines that can't
        # be executed, and end at the next line that was executed.
        def uncovered_ranges
          ranges = []
          first = last = nil

          coverage.counts.each_with_index do |count, line|
            next if count.nil?

            if count.zero?
              first ||= line
              last = line
            elsif first
              ranges << (first..last)
              first = nil
            end
          end

          ranges << (first..last) if first
          ranges
        end
      end

      class Summary
        include Covered::Ratio
        include Percentage

        def self.from(result)
          files = result.each.map { SourceFile.new(result.relative_path(it.path), it) }
          new(files.sort_by(&:path), result.unloaded_paths)
        end

        def initialize(files, unloaded_paths = [])
          @files = files
          @unloaded_paths = unloaded_paths
        end

        attr_reader :files, :unloaded_paths

        def executable_count = files.sum(&:executable_count)

        def executed_count = files.sum(&:executed_count)

        def complete_files = files.select(&:complete?)

        def incomplete_files = files.reject(&:complete?)

        def directories
          files.group_by(&:directory).sort.to_h { |path, files| [path, Summary.new(files)] }
        end
      end

      def self.format_range(range)
        (range.first == range.last) ? range.first.to_s : "#{range.first}-#{range.last}"
      end

      def self.count(number, singular, plural = "#{singular}s")
        "#{number} #{(number == 1) ? singular : plural}"
      end
    end
  end
end
