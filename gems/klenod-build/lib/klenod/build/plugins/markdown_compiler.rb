# frozen_string_literal: true

previous_verbose = $VERBOSE
begin
  $VERBOSE = nil
  require "kramdown"
  require "kramdown-parser-gfm"
ensure
  $VERBOSE = previous_verbose
end

require_relative "text_interpolation"

module Klenod
  module Build
    module Plugins
      class MarkdownCompiler
        TYPOGRAPHIC_TEXT = Kramdown::Converter::Html::TYPOGRAPHIC_SYMS.transform_values { |entities| entities.map(&:char).join }.freeze

        # Ruby that an attribute is compiled to, instead of a literal value.
        RubySource = Data.define(:source)

        # `image_source` is called with the path of each Markdown image. It
        # returns the Ruby source of the imported image, or nil to leave the
        # path as it is.
        def initialize(factory:, components_source: "{}", image_source: nil)
          @factory = factory
          @components_source = components_source
          @image_source = image_source
        end

        def compile(source, interpolate: false)
          @interpolation = TextInterpolation::Source.new(source) if interpolate
          document = Kramdown::Document.new(@interpolation&.text || source, input: "GFM", hard_wrap: false)
          compile_children(document.root.children)
        ensure
          @interpolation = nil
        end

        private

        def compile_children(children, parent: nil)
          expressions = compile_child_expressions(children, parent: parent)
          return "nil" if expressions.empty?
          return expressions.fetch(0) if expressions.length == 1

          "[#{expressions.join(", ")}]"
        end

        def compile_child_expressions(children, parent:, table_section: nil)
          merge_text_nodes(children).flat_map { |child| compile_node(child, parent: parent, table_section: table_section) }.compact
        end

        # Kramdown splits typographic replacements and entities out of text.
        # Fold them back into neighboring text so "it's" stays one string.
        def merge_text_nodes(children)
          children.each_with_object([]) do |child, merged|
            text = inline_text(child)
            if text.nil?
              merged << child
            elsif merged.last&.type == :text
              merged[-1] = Kramdown::Element.new(:text, merged.last.value + text)
            else
              merged << Kramdown::Element.new(:text, text)
            end
          end
        end

        def inline_text(node)
          case node.type
          when :text then node.value
          when :smart_quote then Kramdown::Utils::Entities.entity(node.value.to_s).char
          when :typographic_sym then TYPOGRAPHIC_TEXT.fetch(node.value)
          when :entity then node.value.char
          end
        end

        def compile_node(node, parent: nil, table_section: nil)
          case node.type
          when :root
            [compile_children(node.children, parent: node)]
          when :blank
            nil
          when :text
            text_expressions(node.value)
          when :p
            return compile_child_expressions(node.children, parent: node) if node.options[:transparent]

            [factory_call(:p, node.children, attrs: node.attr, parent: node)]
          when :header
            [factory_call(:"h#{node.options.fetch(:level)}", node.children, attrs: header_attrs(node), parent: node)]
          when :em, :strong, :a, :blockquote, :ul, :ol, :li, :table
            [factory_call(node.type, node.children, attrs: node.attr, parent: node)]
          when :thead, :tbody
            [factory_call(node.type, node.children, attrs: node.attr, parent: node, table_section: node.type)]
          when :tr
            [factory_call(node.type, node.children, attrs: node.attr, parent: node, table_section: table_section)]
          when :td
            [factory_call((table_section == :thead) ? :th : :td, node.children, attrs: node.attr, parent: node, table_section: table_section)]
          when :img
            [factory_call(:img, [], attrs: image_attrs(node), parent: node)]
          when :hr, :br
            [factory_call(node.type, [], attrs: node.attr, parent: node)]
          when :codespan
            [factory_call(:code, [node], raw_text: node.value, attrs: node.attr, parent: node)]
          when :codeblock
            code = factory_call(:code, [node], raw_text: node.value, attrs: node.attr, parent: node)
            [factory_call(:pre, [], child_sources: [code], parent: node)]
          when :html_element
            [factory_call(node.value.to_sym, node.children, attrs: node.attr, parent: node)]
          when :raw
            [literal_text(node.value.to_s).inspect]
          else
            [compile_children(node.children, parent: node)]
          end
        end

        def factory_call(tag, children, parent:, attrs: {}, raw_text: nil, child_sources: nil, table_section: nil)
          child_sources ||=
            if raw_text.nil?
              compile_child_expressions(children, parent: parent, table_section: table_section)
            else
              [literal_text(raw_text).inspect]
            end
          tag_source = tag_source(tag)
          parts = [tag_source, *child_sources]
          parts << "**#{attrs_source(attrs)}" unless attrs.empty?

          "#{@factory}[#{parts.join(", ")}]"
        end

        def tag_source(tag)
          "#{@components_source}.fetch(#{tag.inspect}, #{tag.inspect})"
        end

        def attrs_source(attrs)
          pairs = attrs.map do |name, value|
            value_source =
              case value
              when RubySource then value.source
              when String then string_source(value)
              else value.inspect
              end
            "#{name.to_sym.inspect} => #{value_source}"
          end

          "{#{pairs.join(", ")}}"
        end

        # A size written in the Markdown wins. The image's own size is then
        # left out entirely, because half of it would distort the image.
        def image_attrs(node)
          image = @image_source&.call(node.attr["src"])
          return node.attr unless image

          attrs = node.attr.merge("src" => RubySource.new("#{image}.src"))
          return attrs if attrs.key?("width") || attrs.key?("height")

          attrs.merge("width" => RubySource.new("#{image}.width"), "height" => RubySource.new("#{image}.height"))
        end

        # Kramdown derives heading IDs from text that still contains
        # interpolation tokens, which leaves stray separators behind.
        def header_attrs(node)
          id = node.attr["id"]
          return node.attr unless id && @interpolation&.interpolated?(node.options[:raw_text].to_s)

          node.attr.merge("id" => id.gsub(/-{2,}/, "-").delete_prefix("-").delete_suffix("-"))
        end

        def text_expressions(text)
          @interpolation ? @interpolation.expressions(text) : [text.inspect]
        end

        def string_source(text)
          @interpolation ? @interpolation.string_source(text) : text.inspect
        end

        def literal_text(text)
          @interpolation ? @interpolation.literal(text) : text
        end
      end
    end
  end
end
