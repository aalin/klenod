# frozen_string_literal: true

require "fileutils"

require_relative "../hashing"

module Klenod
  module Build
    module Plugins
      # Keeps the Ruby that a Markdown file compiles to on disk between runs.
      # Compiling is most of the cost of loading a Markdown module, and the
      # result depends only on the text and the plugin's options, so a file
      # that has not changed is not compiled again.
      #
      # There is one entry per name, and a new key replaces it, so the
      # directory does not grow as a file is edited.
      class MarkdownCache
        PARSER_GEMS = %w[kramdown kramdown-parser-gfm].freeze

        # Everything that decides the result apart from the inputs: the code
        # of this gem and the parser it runs. An edit to either makes every
        # entry stale.
        def self.compiler_key
          @compiler_key ||=
            Hashing.hexdigest(
              [
                *Dir[File.join(__dir__, "..", "**", "*.rb")].sort.map { Hashing.file_hexdigest(it) },
                *PARSER_GEMS.map { Gem.loaded_specs[it]&.version.to_s }
              ].join("\0")
            )
        end

        def initialize(path)
          @path = path.to_s
        end

        # `name` says which entry, `inputs` are the strings the result is
        # compiled from. The block compiles them when the entry is missing or
        # was written for other inputs.
        def fetch(name, *inputs)
          key = Hashing.hexdigest([self.class.compiler_key, *inputs].join("\0"))
          path = File.join(@path, "#{Hashing.hexdigest(name)}.rb")

          read(path, key) || write(path, key, yield)
        end

        private

        def read(path, key)
          stored_key, compiled = File.read(path, encoding: Encoding::UTF_8).split("\n", 2)
          compiled if stored_key == key
        rescue SystemCallError
          nil
        end

        def write(path, key, compiled)
          temp_path = "#{path}.tmp.#{$$}.#{object_id}"
          FileUtils.mkdir_p(@path)
          File.write(temp_path, "#{key}\n#{compiled}")
          File.rename(temp_path, path)
          compiled
        rescue
          FileUtils.rm_f(temp_path) if temp_path
          raise
        end
      end
    end
  end
end
