# frozen_string_literal: true

module Klenod
  module Build
    Config =
      Data.define(:source_dir, :entrypoints, :output, :assets_dir, :plugins, :mode, :base_dir, :base, :asset_groups, :max_extra_bytes) do
        # `asset_groups` turns on CSS chunks in a build. It is the groups
        # themselves, or a callable that returns them for this config.
        def initialize(source_dir: "src", entrypoints: [], output: "dist/klenod.bundle", assets_dir: nil, plugins: Context::DEFAULT_PLUGINS, mode: :development, base_dir: Dir.pwd, base: Runtime::AssetUrl::DEFAULT_BASE, asset_groups: nil, max_extra_bytes: AssetChunker::DEFAULT_MAX_EXTRA_BYTES)
          super(
            source_dir: source_dir,
            entrypoints: Array(entrypoints),
            output: output,
            assets_dir: assets_dir,
            plugins: plugins,
            mode: mode,
            base_dir: base_dir,
            base: Runtime::AssetUrl.normalize(base),
            asset_groups: asset_groups,
            max_extra_bytes: max_extra_bytes
          )
        end

        def with(**attributes)
          self.class.new(**to_h.merge(attributes))
        end

        def context(**overrides)
          Context.new(
            source_dir: source_path,
            plugins: plugins,
            mode: mode,
            base: base,
            **overrides
          )
        end

        # The keyword arguments that make `Context#build` chunk as configured.
        def chunk_options
          groups = asset_groups.respond_to?(:call) ? asset_groups.call(self) : asset_groups

          {asset_groups: groups, max_extra_bytes: max_extra_bytes}
        end

        def source_path
          expand_path(source_dir)
        end

        def output_path
          expand_path(output)
        end

        def assets_path
          assets_dir && expand_path(assets_dir)
        end

        private

        def expand_path(path)
          path = path.to_s
          return File.expand_path(path) if path.start_with?("/")

          File.expand_path(path, base_dir)
        end
      end

    class ConfigBuilder
      def initialize(base_dir: Dir.pwd)
        @source_dir = "src"
        @entrypoints = []
        @output = "dist/klenod.bundle"
        @assets_dir = nil
        @plugins = Context::DEFAULT_PLUGINS
        @mode = :development
        @base_dir = base_dir
        @base = Runtime::AssetUrl::DEFAULT_BASE
        @asset_groups = nil
        @max_extra_bytes = AssetChunker::DEFAULT_MAX_EXTRA_BYTES
      end

      def source_dir(value = nil)
        return @source_dir unless value

        @source_dir = value
      end

      def entrypoint(value)
        @entrypoints << value
      end

      def entrypoints(*values)
        @entrypoints.concat(values.flatten)
      end

      def output(value = nil)
        return @output unless value

        @output = value
      end

      def assets_dir(value = nil)
        return @assets_dir unless value

        @assets_dir = value
      end

      def plugins(value = nil, &block)
        return @plugins unless value || block

        @plugins = block ? block.call : value
      end

      def mode(value = nil)
        return @mode unless value

        @mode = value
      end

      def base(value = nil)
        return @base unless value

        @base = value
      end

      # Turns on CSS chunks in a build. Takes the groups, or a block that
      # receives the config and returns them.
      def asset_groups(value = nil, &block)
        return @asset_groups unless value || block

        @asset_groups = block || value
      end

      def max_extra_bytes(value = nil)
        return @max_extra_bytes unless value

        @max_extra_bytes = value
      end

      def config
        Config.new(
          source_dir: @source_dir,
          entrypoints: @entrypoints,
          output: @output,
          assets_dir: @assets_dir,
          plugins: @plugins,
          mode: @mode,
          base_dir: @base_dir,
          base: @base,
          asset_groups: @asset_groups,
          max_extra_bytes: @max_extra_bytes
        )
      end
    end

    module ConfigLoader
      CONFIG_FILE = "klenod.config.rb"

      module_function

      def find(start_dir = Dir.pwd)
        dir = File.expand_path(start_dir)

        loop do
          path = File.join(dir, CONFIG_FILE)
          return path if File.file?(path)

          parent = File.dirname(dir)
          return nil if parent == dir

          dir = parent
        end
      end

      def load(path)
        builder = ConfigBuilder.new(base_dir: File.dirname(File.expand_path(path)))
        builder.instance_eval(File.read(path), path, 1)
        builder.config
      end
    end
  end
end
