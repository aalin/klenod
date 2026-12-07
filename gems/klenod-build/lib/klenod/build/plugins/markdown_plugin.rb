# frozen_string_literal: true

require "klenod/runtime/source_map"
require "date"
require "json"
require "yaml"

require_relative "../dependency"
require_relative "../module_id"
require_relative "../plugin"
require_relative "../source_error"
require_relative "../transform_result"
require_relative "../watched_pattern"
require_relative "class_names_runtime"
require_relative "component_defaults"
require_relative "data_plugin"
require_relative "haml_plugin"
require_relative "markdown_cache"
require_relative "markdown_compiler"

module Klenod
  module Build
    module Plugins
      module MarkdownPlugin
        def self.new(...)
          Plugin.new(...)
        end

        # Frontmatter is YAML, so the report is the YAML one, shifted to file
        # lines. Kramdown does not fail on malformed Markdown -- it collects
        # warnings -- so frontmatter is the only parse failure a .md file has.
        class FrontmatterError < YamlPlugin::ParseError
          def initialize(error, source:, module_id:, line_offset: 0)
            @line_offset = line_offset

            super(error, source: source, module_id: module_id)
          end

          def kind
            "Markdown frontmatter error"
          end

          private

          def location(error)
            found = super
            return found unless found&.line

            found.with(line: found.line + @line_offset)
          end
        end

        class Plugin < Klenod::Build::Plugin
          include ClassNamesRuntime

          DEFAULT_COMPONENT_BASE_CLASS = ComponentDefaults::DEFAULT_COMPONENT_BASE_CLASS
          DEFAULT_FACTORY = ComponentDefaults::DEFAULT_FACTORY
          COMPONENTS_MODULE_ID = ModuleId.new("markdown-components.rb", nil)
          COMPONENTS_DEPENDENCY_ID_SUFFIX = "markdown_components"
          # Images with these paths are imported. Others, such as "/logo.png"
          # and "https://...", are URLs.
          IMPORTED_IMAGE_PREFIXES = ["./", "../"].freeze

          def initialize(
            component_base_class: DEFAULT_COMPONENT_BASE_CLASS,
            factory: DEFAULT_FACTORY,
            cache_path: nil
          )
            @component_base_class = component_base_class
            @factory = factory
            @cache = cache_path && MarkdownCache.new(cache_path)
          end

          def resolve(dependency, _context)
            resolve_class_names_runtime(dependency)
          end

          def load(module_id, _context)
            load_class_names_runtime(module_id)
          end

          def transform(module_id, code, context)
            return super unless module_id.extname == ".md"

            frontmatter, markdown_source = parse_frontmatter(code, module_id)
            dependency = markdown_components_dependency(module_id, context)
            class_names_dependency = class_names_runtime_dependency(module_id)
            image_paths, generated = component_source_for(module_id, markdown_source, dependency, class_names_dependency, context)
            generated = "#{generated}\nDefault.const_set(:Frontmatter, #{frontmatter.inspect}.freeze)\n"
            image_dependencies = image_paths.map { image_dependency(module_id, it) }

            TransformResult.new(
              generated,
              [dependency, class_names_dependency, *image_dependencies].compact,
              Runtime::SourceMap::SourceMap.parse(code, generated),
              [],
              [WatchedPattern.new(module_id, COMPONENTS_MODULE_ID.path, :markdown_components, {})],
              {}
            )
          end

          def import_value(resolved_dependency, record, context)
            class_names_import = class_names_runtime_import_value(resolved_dependency, record, context)
            return class_names_import if class_names_import
            return nil unless record.id.extname == ".md"

            context.mods.fetch(record.id).const_get(:Exports)::Default
          end

          def runtime_import_value(resolved_dependency, record, _context)
            class_names_import = class_names_runtime_runtime_import_value(resolved_dependency, record)
            return class_names_import if class_names_import
            return Runtime::DefaultImport.new(:Default) if record.id.extname == ".md"

            super
          end

          private

          # Returns the paths of the images to import, and the component's Ruby.
          # The cache entry is named after the file, so each file has one.
          def component_source_for(module_id, markdown_source, dependency, class_names_dependency, context)
            inputs = [
              module_id.to_s,
              component_class_name(module_id),
              components_source_for(dependency),
              class_names_dependency.id,
              markdown_source
            ]
            compiled =
              if @cache
                @cache.fetch(context.absolute_path(module_id).to_s, @factory, @component_base_class, *inputs) do
                  compile_component(*inputs, context)
                end
              else
                compile_component(*inputs, context)
              end

            image_paths, source = compiled.split("\n", 2)
            [JSON.parse(image_paths), source]
          end

          # The image paths are the first line, so that the cache keeps them
          # with the Ruby that imports them.
          def compile_component(module_id, component_class_name, components_source, class_names_id, markdown_source, context)
            builder = HamlPlugin::Transformer::RubyBuilder.new(profiler: context.profiler)
            image_paths = []
            image_source = lambda do |path|
              next unless path.start_with?(*IMPORTED_IMAGE_PREFIXES)

              image_paths |= [path]
              builder.import_call(image_dependency_id(module_id, path)).source
            end
            compiler = MarkdownCompiler.new(factory: @factory, components_source: components_source, image_source: image_source)

            source =
              builder.component_source(
                component_class_name: component_class_name,
                component_base_class: @component_base_class,
                translations_source: "{}.freeze",
                ruby_source: "",
                render_source: compiler.compile(markdown_source),
                styles_source: "#{builder.import_call(class_names_id).source}.new({}.freeze)"
              )

            "#{JSON.generate(image_paths)}\n#{source}"
          end

          def image_dependency(module_id, path)
            Dependency
              .create(specifier: path, importer_id: module_id, kind: :markdown_image)
              .with(id: image_dependency_id(module_id, path))
          end

          def image_dependency_id(module_id, path)
            "#{module_id}:markdown_image:#{path}"
          end

          def parse_frontmatter(source, module_id)
            match = source.match(/\A---[ \t]*\r?\n(?<frontmatter>.*?\r?\n)---[ \t]*(?:\r?\n|\z)/m)
            return [{}, source] unless match

            frontmatter = load_frontmatter(match[:frontmatter], source, module_id) || {}

            unless frontmatter.is_a?(Hash)
              raise FrontmatterError.new(
                ArgumentError.new("Markdown frontmatter must be a mapping"),
                source: source,
                module_id: module_id
              )
            end

            [normalize_frontmatter(frontmatter), source.byteslice(match.end(0)..) || ""]
          end

          # Psych reports lines within the frontmatter slice, which starts after
          # the opening "---", so shift them to match the file.
          def load_frontmatter(frontmatter, source, module_id)
            YAML.safe_load(frontmatter, permitted_classes: [Date, Time, Symbol], aliases: false, symbolize_names: true)
          rescue Psych::Exception => error
            raise FrontmatterError.new(error, source: source, module_id: module_id, line_offset: 1)
          end

          def normalize_frontmatter(value)
            case value
            when Hash
              value.transform_values { normalize_frontmatter(it) }
            when Array
              value.map { normalize_frontmatter(it) }
            when Date, Time
              value.iso8601
            else
              value
            end
          end

          def markdown_components_dependency(module_id, context)
            return unless context.absolute_path(COMPONENTS_MODULE_ID).file?

            Dependency
              .create(
                specifier: "/markdown-components",
                importer_id: module_id,
                kind: :markdown_components,
                metadata: {optional: true, import_name: :Default}
              )
              .with(id: dependency_id(module_id))
          end

          def components_source_for(dependency)
            dependency ? "__klenod_import__(#{dependency.id.inspect})" : "{}"
          end

          def dependency_id(module_id)
            "#{module_id}:#{COMPONENTS_DEPENDENCY_ID_SUFFIX}"
          end

          def component_class_name(module_id)
            parts =
              module_id
                .path
                .delete_suffix(module_id.extname)
                .split(/[^A-Za-z0-9]+/)
                .reject(&:empty?)

            name = parts.map { it[0].upcase + it[1..] }.join
            name.empty? ? "Markdown" : name
          end
        end
      end
    end
  end
end
