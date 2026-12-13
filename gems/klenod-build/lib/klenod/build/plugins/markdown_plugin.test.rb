# frozen_string_literal: true

require "fileutils"
require "minitest/autorun"
require "tmpdir"

require "klenod/runtime"
require_relative "../context"
require_relative "markdown_plugin"

class Klenod::Build::Plugins::MarkdownPlugin::Test < Minitest::Test
  module FakeFramework
    class ComponentBase
    end

    module H
      def self.[](tag, *children, **props, &lazy_children)
        children = lazy_children.call if lazy_children
        return tag.new(**props, children: children).render if tag.is_a?(Class)

        props.empty? ? [tag, *children] : [tag, *children, props]
      end
    end
  end

  def test_markdown_import_exports_component_class
    with_context(
      {
        "page.md" => <<~MARKDOWN
          # Hello

          A [link](https://example.com).
        MARKDOWN
      }
    ) do |context|
      record = context.evaluate("page.md")
      component = context.exports(record)::Default

      assert_operator(component, :<, FakeFramework::ComponentBase)
      assert_equal(
        [
          [:h1, "Hello", {id: "hello"}],
          [:p, "A ", [:a, "link", {href: "https://example.com"}], "."]
        ],
        component.new.render
      )
    end
  end

  def test_markdown_import_exposes_frontmatter_on_component_class
    with_context(
      {
        "post.md" => <<~MARKDOWN
          ---
          title: Hello
          slug: hello
          date: 2026-07-25
          tags:
            - ruby
            - markdown
          author:
            name: Ada
          ---

          # Hello
        MARKDOWN
      }
    ) do |context|
      record = context.evaluate("post.md")
      component = context.exports(record)::Default

      assert_equal(
        {
          title: "Hello",
          slug: "hello",
          date: "2026-07-25",
          tags: ["ruby", "markdown"],
          author: {
            name: "Ada"
          }
        },
        component::Frontmatter
      )
      assert_equal([:h1, "Hello", {id: "hello"}], component.new.render)
    end
  end

  def test_markdown_import_exposes_empty_frontmatter_without_frontmatter_block
    with_context({"post.md" => "# Hello\n"}) do |context|
      component = context.exports(context.evaluate("post.md"))::Default

      assert_equal({}, component::Frontmatter)
    end
  end

  def test_markdown_uses_markdown_components_file_when_present
    with_context(
      {
        "markdown-components.rb" => <<~RUBY,
          class Heading
            def initialize(children: nil, **props)
              @children = children
              @props = props
            end

            def render
              [:heading, *@children, @props]
            end
          end

          Default = {h1: Heading}.freeze
        RUBY
        "page.md" => "# Hello\n"
      }
    ) do |context|
      record = context.evaluate("page.md")

      assert_equal([:heading, "Hello", {id: "hello"}], context.exports(record)::Default.new.render)
      assert_equal(["/markdown-components", "virtual:klenod/class_names"], record.dependencies.map(&:specifier))
      assert_empty(context.exports(record)::Default::ClassNames.keys)
    end
  end

  def test_markdown_renders_raw_html_elements_as_factory_calls
    with_context(
      {
        "page.md" => <<~MARKDOWN
          <section class="intro"><p>Raw <strong>HTML</strong></p></section>
        MARKDOWN
      }
    ) do |context|
      component = context.exports(context.evaluate("page.md"))::Default

      assert_equal(
        [:section, [:p, "Raw ", [:strong, "HTML"]], {class: "intro"}],
        component.new.render
      )
    end
  end

  def test_markdown_renders_gfm_code_fences_and_tables
    with_context(
      {
        "page.md" => <<~MARKDOWN
          ```ruby
          puts 1
          ```

          | A | B |
          | - | - |
          | 1 | 2 |
        MARKDOWN
      }
    ) do |context|
      component = context.exports(context.evaluate("page.md"))::Default

      assert_equal(
        [
          [:pre, [:code, "puts 1\n", {class: "language-ruby"}]],
          [
            :table,
            [:thead, [:tr, [:th, "A"], [:th, "B"]]],
            [:tbody, [:tr, [:td, "1"], [:td, "2"]]]
          ]
        ],
        component.new.render
      )
    end
  end

  def test_markdown_keeps_soft_line_breaks_as_whitespace
    with_context("page.md" => "one\ntwo\nthree\n") do |context|
      component = context.exports(context.evaluate("page.md"))::Default

      assert_equal([:p, "one\ntwo\nthree"], component.new.render)
    end
  end

  def test_markdown_renders_typographic_replacements_and_entities_as_text
    with_context("page.md" => "He said \"hi\" -- it's &copy; << x >> *fine*...\n") do |context|
      component = context.exports(context.evaluate("page.md"))::Default

      assert_equal([:p, "He said “hi” – it’s © «\u00A0x\u00A0» ", [:em, "fine"], "…"], component.new.render)
    end
  end

  def test_runtime_bundle_preserves_markdown_imports_without_build_plugins
    Dir.mktmpdir do |dir|
      File.write("#{dir}/page.md", "# Hello\n")
      output = "#{dir}/bundle.mpk"
      context = context_for(dir)

      context.build(entrypoints: ["page.md"], output: output)
      component = Klenod::Runtime.load_bundle(output).exports("page.md")::Default

      assert_equal([:h1, "Hello", {id: "hello"}], component.new.render)
    end
  end

  def test_adding_markdown_components_file_invalidates_markdown_importer
    Dir.mktmpdir do |dir|
      File.write("#{dir}/page.md", "# Hello\n")
      context = context_for(dir)
      record = context.evaluate("page.md")

      assert_equal([:h1, "Hello", {id: "hello"}], context.exports(record)::Default.new.render)

      File.write(
        "#{dir}/markdown-components.rb",
        <<~RUBY
          class Heading
            def initialize(children: nil, **props)
              @children = children
              @props = props
            end

            def render = [:heading, *@children, @props]
          end

          Default = {h1: Heading}.freeze
        RUBY
      )
      result = context.invalidate_paths(["#{dir}/markdown-components.rb"])

      assert_equal(["app:/page.md"], result.reloaded_module_ids.map(&:to_s))
      assert_equal([:heading, "Hello", {id: "hello"}], context.exports(record)::Default.new.render)
    end
  end

  def test_text_plugin_does_not_handle_markdown_files
    Dir.mktmpdir do |dir|
      File.write("#{dir}/page.md", "# Hello\n")
      context = Klenod::Build::Context.new(source_dir: dir, plugins: [Klenod::Build::Plugins::RubyPlugin.new, Klenod::Build::Plugins::TextPlugin.new])

      assert_raises(Klenod::Build::UnsupportedFileError) { context.evaluate("page.md") }
    end
  end

  def test_malformed_frontmatter_reports_the_file_line_not_the_frontmatter_line
    error =
      with_context("page.md" => "---\ntitle: ok\nbad: [1, 2\n---\n\n# Hello\n") do |context|
        assert_raises(Klenod::Build::Plugins::MarkdownPlugin::FrontmatterError) { context.evaluate("page.md") }
      end

    assert_equal("Markdown frontmatter error", error.kind)
    # Psych counts from the start of the frontmatter, which begins after "---".
    assert_equal(3, error.line)
    assert_equal(6, error.column)
    assert_equal("did not find expected ',' or ']'", error.detail)
    assert_equal(["While parsing a flow sequence"], error.hints)
    assert_includes(error.message, "> 3 │ bad: [1, 2")
  end

  def test_frontmatter_that_is_not_a_mapping_reports_the_file
    error =
      with_context("page.md" => "---\n- one\n- two\n---\n\n# Hello\n") do |context|
        assert_raises(Klenod::Build::Plugins::MarkdownPlugin::FrontmatterError) { context.evaluate("page.md") }
      end

    assert_equal("app:/page.md", error.module_id.to_s)
    assert_includes(error.message, "Markdown frontmatter must be a mapping")
  end

  def test_malformed_markdown_body_is_not_an_error
    # Kramdown collects warnings rather than raising, so frontmatter is the only
    # parse failure a .md file has.
    with_context("page.md" => "# Hello\n\n| broken | table\n| --\n\n<span>unclosed\n") do |context|
      context.evaluate("page.md")
    end
  end

  def test_cached_markdown_is_not_compiled_again_until_its_text_changes
    Dir.mktmpdir do |dir|
      cache_path = File.join(dir, "cache")
      source_dir = File.join(dir, "src")
      FileUtils.mkdir_p(source_dir)
      compiled = []
      load_post = lambda do |source|
        File.write(File.join(source_dir, "post.md"), source)
        component = nil
        counting_compiles(compiled) do
          context = context_for(source_dir, cache_path: cache_path)
          component = context.exports(context.evaluate("post.md"))::Default
        end
        [component::Frontmatter, component.new.render]
      end

      hello = [:h1, "Hello", {id: "hello"}]
      assert_equal([{title: "First"}, hello], load_post.call("---\ntitle: First\n---\n\n# Hello\n"))
      assert_equal([{title: "First"}, hello], load_post.call("---\ntitle: First\n---\n\n# Hello\n"))
      assert_equal(["\n# Hello\n"], compiled)

      # Front matter is not part of the compiled text, so it is read anew.
      assert_equal([{title: "Second"}, hello], load_post.call("---\ntitle: Second\n---\n\n# Hello\n"))
      assert_equal(1, compiled.length)

      assert_equal([{title: "Second"}, [:h1, "Goodbye", {id: "goodbye"}]], load_post.call("---\ntitle: Second\n---\n\n# Goodbye\n"))
      assert_equal(2, compiled.length)
      assert_equal(1, Dir.children(cache_path).length)
    end
  end

  def test_cached_markdown_is_compiled_again_when_the_components_file_appears
    Dir.mktmpdir do |dir|
      cache_path = File.join(dir, "cache")
      source_dir = File.join(dir, "src")
      FileUtils.mkdir_p(source_dir)
      File.write(File.join(source_dir, "post.md"), "# Hello\n")
      render = lambda do
        context = context_for(source_dir, cache_path: cache_path)
        context.exports(context.evaluate("post.md"))::Default.new.render
      end

      assert_equal([:h1, "Hello", {id: "hello"}], render.call)

      File.write(File.join(source_dir, "markdown-components.rb"), "Default = {h1: :h2}.freeze\n")
      assert_equal([:h2, "Hello", {id: "hello"}], render.call)
    end
  end

  SVG = '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"></svg>'

  def test_relative_markdown_images_are_imported
    with_context(
      "images/graph.svg" => SVG,
      "posts/page.md" => "![Graph](../images/graph.svg)\n\n![Again](../images/graph.svg)\n"
    ) do |context|
      record = context.evaluate("posts/page.md")
      first, second = context.exports(record)::Default.new.render
      image = first.fetch(1).last

      assert_match(/graph\.\h+\.svg\z/, image.fetch(:src))
      assert_equal({alt: "Graph", width: 40, height: 20}, image.except(:src))
      assert_equal(image.fetch(:src), second.fetch(1).last.fetch(:src))
      assert_equal(["../images/graph.svg"], image_specifiers(record))
    end
  end

  def test_a_size_in_the_markdown_replaces_the_size_of_the_image
    with_context("graph.svg" => SVG, "page.md" => "![Graph](./graph.svg){: width=\"10\"}\n") do |context|
      image = context.exports(context.evaluate("page.md"))::Default.new.render.fetch(1).last

      assert_equal({alt: "Graph", width: "10"}, image.except(:src))
    end
  end

  def test_other_markdown_images_keep_their_urls
    %w[/logo.png logo.png https://example.com/logo.png].each do |url|
      with_context("page.md" => "![Logo](#{url})\n") do |context|
        record = context.evaluate("page.md")

        assert_equal([:p, [:img, {src: url, alt: "Logo"}]], context.exports(record)::Default.new.render)
        assert_empty(image_specifiers(record))
      end
    end
  end

  def test_missing_markdown_image_is_an_error
    with_context("page.md" => "![Graph](./missing.svg)\n") do |context|
      error = assert_raises(Klenod::Build::ResolveError) { context.evaluate("page.md") }

      assert_includes(error.message, "./missing.svg")
    end
  end

  def test_cached_markdown_still_imports_its_images
    Dir.mktmpdir do |dir|
      cache_path = File.join(dir, "cache")
      source_dir = File.join(dir, "src")
      FileUtils.mkdir_p(source_dir)
      File.write(File.join(source_dir, "graph.svg"), SVG)
      File.write(File.join(source_dir, "page.md"), "![Graph](./graph.svg)\n")
      compiled = []

      renders =
        counting_compiles(compiled) do
          Array.new(2) do
            context = context_for(source_dir, cache_path: cache_path)
            context.exports(context.evaluate("page.md"))::Default.new.render
          end
        end

      assert_equal(1, compiled.length)
      assert_equal(40, renders.last.fetch(1).last.fetch(:width))
      assert_equal(renders.first, renders.last)
    end
  end

  def test_runtime_bundle_preserves_markdown_images
    Dir.mktmpdir do |dir|
      File.write("#{dir}/graph.svg", SVG)
      File.write("#{dir}/page.md", "![Graph](./graph.svg)\n")
      output = "#{dir}/bundle.mpk"
      context_for(dir).build(entrypoints: ["page.md"], output: output)
      image = Klenod::Runtime.load_bundle(output).exports("page.md")::Default.new.render.fetch(1).last

      assert_match(/graph\.\h+\.svg\z/, image.fetch(:src))
      assert_equal(40, image.fetch(:width))
    end
  end

  def test_changing_a_markdown_image_updates_its_url
    Dir.mktmpdir do |dir|
      File.write("#{dir}/graph.svg", SVG)
      File.write("#{dir}/page.md", "![Graph](./graph.svg)\n")
      context = context_for(dir)
      record = context.evaluate("page.md")
      before = context.exports(record)::Default.new.render.fetch(1).last

      File.write("#{dir}/graph.svg", SVG.sub("40", "80"))
      context.invalidate_paths(["#{dir}/graph.svg"])
      after = context.exports(record)::Default.new.render.fetch(1).last

      refute_equal(before.fetch(:src), after.fetch(:src))
      assert_equal(80, after.fetch(:width))
    end
  end

  def image_specifiers(record)
    record.dependencies.select { it.kind == :markdown_image }.map(&:specifier)
  end

  def counting_compiles(compiled)
    compiler = Klenod::Build::Plugins::MarkdownCompiler
    original = compiler.instance_method(:compile)
    compiler.remove_method(:compile)
    compiler.define_method(:compile) do |source, **options|
      compiled << source
      original.bind_call(self, source, **options)
    end
    yield
  ensure
    compiler.remove_method(:compile)
    compiler.define_method(:compile, original)
  end

  def with_context(files)
    Dir.mktmpdir do |dir|
      files.each do |path, source|
        full_path = File.join(dir, path)
        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, source)
      end

      yield context_for(dir)
    end
  end

  def context_for(dir, cache_path: nil)
    Klenod::Build::Context.new(
      source_dir: dir,
      plugins: [
        Klenod::Build::Plugins::RubyPlugin.new,
        Klenod::Build::Plugins::MarkdownPlugin.new(
          component_base_class: "#{self.class.name}::FakeFramework::ComponentBase",
          factory: "#{self.class.name}::FakeFramework::H",
          cache_path: cache_path
        ),
        Klenod::Build::Plugins::SvgPlugin.new,
        Klenod::Build::Plugins::TextPlugin.new
      ]
    )
  end
end
