# frozen_string_literal: true

module Klenod
  module Runtime
    module SourceMap
      MARK_PREFIX = "SourceMapMark"

      Mark = Data.define(:line) do
        def self.parse(value)
          return value if value.is_a?(self)
          return nil unless value

          if value =~ /\A#{MARK_PREFIX}:(?<line>\d+):?\z/
            new($~[:line].to_i)
          end
        end

        def to_s
          "#{MARK_PREFIX}:#{line}"
        end
      end

      SourceMap = Data.define(:input, :output, :marks_by_output_line) do
        def self.parse(input, output)
          marks = {}
          return new(input, output, marks.freeze) unless output.include?(MARK_PREFIX)

          output.each_line.with_index(1) do |line, line_no|
            mark, following_lines = parse_line_mark(line)
            next unless mark

            marks[line_no] = mark
            # `SourceMapMark:2+3` says that the generated line after the mark is
            # source line 2 and that the three lines after it are 3, 4, and 5.
            1.upto(following_lines) do |offset|
              marks[line_no + 1 + offset] = Mark.new(mark.line + offset)
            end
          end

          new(input, output, marks.freeze)
        end

        def self.parse_line_mark(line)
          start = line.index(MARK_PREFIX)
          return nil unless start

          index = start + MARK_PREFIX.length
          return nil unless line.getbyte(index) == 58 # :

          source_line, index = parse_number(line, index + 1)
          return nil unless source_line

          following_lines, _index = parse_number(line, index + 1) if line.getbyte(index) == 43 # +

          [Mark.new(source_line), following_lines || 0]
        end

        def self.parse_number(line, start)
          index = start
          index += 1 while (byte = line.getbyte(index)) && byte >= 48 && byte <= 57
          return nil if index == start

          [line.byteslice(start, index - start).to_i, index]
        end

        def find_original_line_no(output_line_no)
          # Marks apply until the next mark, so generated code only needs a mark
          # before the expression it came from.
          marks_by_output_line
            .select { |line_no, _mark| line_no <= output_line_no }
            .max_by { |line_no, _mark| line_no }
            &.last
            &.line
        end
      end
    end
  end
end
