# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"

require "bundler/setup"
require "klenod"
require_relative "lib/framework"
require_relative "lib/server/app"
require_relative "lib/server/errors"
require_relative "lib/testing/minitest_adapter"
require_relative "lib/web_config"

class Klenod::ExampleTest < Minitest::Test
  Request = Data.define(:method, :path)
  HeaderRequest = Data.define(:method, :path, :headers)
  BodyRequest = Data.define(:method, :path, :headers, :body)
  TranslationOwner = Data.define(:module_path)

  class EarlyHintsRequest
    attr_reader :method, :path, :headers, :interim_responses

    def initialize(method, path, headers = HeaderList.new([]))
      @method = method
      @path = path
      @headers = headers
      @interim_responses = []
    end

    def send_interim_response(status, headers)
      @interim_responses << [status, headers]
    end
  end

  class HeaderList
    def initialize(headers)
      @headers = headers
    end

    def each(&)
      @headers.each(&)
    end
  end

  class ReadableBody
    attr_reader :closed

    def initialize(*chunks)
      @chunks = chunks
      @closed = false
    end

    def read
      @chunks.shift
    end

    def close
      @closed = true
    end
  end

  def test_example_h_builds_descriptors_and_escapes_when_rendering
    node = Example::Framework::H[:p, "Fish & chips", title: %("quoted"), data_theme: "light"]

    assert_instance_of(Example::Framework::H::Element, node)
    assert_equal(:p, node.tag)
    assert_equal([Example::Framework::H::Text["Fish & chips"]], node.children)
    assert_equal(%(<p title="&quot;quoted&quot;" data-theme="light">Fish &amp; chips</p>), Example::Framework::H.render(node))
    assert_equal(Example::Framework::H.render(node), Example::Framework::HTMLRenderer.render(node))
  end

  def test_example_h_flattens_grouped_data_and_aria_attributes
    node =
      Example::Framework::H[
        :button,
        "Save",
        data_foo: "foo123",
        data: {bar: "bar456"},
        aria: {label: "Save changes"}
      ]

    assert_equal(
      %(<button data-foo="foo123" data-bar="bar456" aria-label="Save changes">Save</button>),
      Example::Framework::H.render(node)
    )
  end

  def test_example_h_uses_authored_class_names_for_test_rendering
    node =
      Example::Framework::H[:section,
        Example::Framework::H[:h1, "Title", class: "components/PageHeader_h1?PwrM9_M3"],
        Example::Framework::H[:p, "Summary", class: "components/PageHeader.summary?PwrM9_M3 literal"]]

    html = Example::Framework::H.render(node, class_names: :authored)

    assert_equal(%(<section><h1>Title</h1><p class="summary literal">Summary</p></section>), html)
  end

  def test_example_minitest_adapter_exposes_framework_constants
    exports = Module.new do
      module_eval(<<~RUBY, __FILE__, __LINE__ + 1)
        def framework_constants
          [Request, Response]
        end
      RUBY
    end

    test_case = Example::Testing::MinitestAdapter.new.register("components/Example.test.rb", exports)

    assert_equal(
      [Example::Framework::Request, Example::Framework::Response],
      test_case.new("test_example").framework_constants
    )
  end

  def test_example_document_renderer_captures_the_last_title_within_context
    producer_calls = 0
    component_calls = 0
    route_component =
      Class.new(Example::Framework::Component) do
        define_method(:render) do
          component_calls += 1
          Example::Framework::H[:main, "Content"]
        end
      end
    route_children =
      Example::Framework::H::Children.new(
        Example::Framework::H::Slots.new do
          producer_calls += 1
          Example::Framework::H.fragment(
            Example::Framework::H[:title, Example::Framework::Context.current.fetch(:title)],
            Example::Framework::H[route_component]
          )
        end
      )
    node =
      Example::Framework::H[:html,
        Example::Framework::H[:head, Example::Framework::H[:title, "Fallback"]],
        Example::Framework::H[:body,
          Example::Framework::H.context(title: "Contextual title") do
            route_children
          end]]

    assert_equal(0, producer_calls)
    assert_equal(0, component_calls)
    document = Example::Framework::H.render_document(node)
    html = document.join

    assert_equal(1, producer_calls)
    assert_equal(1, component_calls)
    assert_instance_of(Example::Framework::HTMLRenderer::PreparedDocument, document)
    assert_same(document, Example::Framework::Response.html(document).body)
    assert(document.each.all? { it.is_a?(String) && it.frozen? })
    assert_includes(html, "<head><title>Contextual title</title></head>")
    assert_includes(html, "<body><main>Content</main></body>")
    assert_equal(1, html.scan("<title>").length)
    assert_equal(html, document.each.to_a.join)
    assert_equal(html, document.join)
    assert_equal(1, producer_calls)
    assert_equal(1, component_calls)
  end

  def test_example_document_renderer_uses_last_html_title_and_preserves_svg_title
    node =
      Example::Framework::H[:html,
        Example::Framework::H[:head, Example::Framework::H[:title, "Fallback", lang: "en"]],
        Example::Framework::H[:body,
          Example::Framework::H[:title, "Earlier"],
          Example::Framework::H[:title, "Final & title", "lang" => "sv", "data-kind" => "route"],
          Example::Framework::H[:svg, Example::Framework::H[:title, "Accessible icon"]]]]

    html = Example::Framework::H.render_document(node).join

    assert_includes(html, '<head><title lang="sv" data-kind="route">Final &amp; title</title></head>')
    assert_includes(html, "<svg><title>Accessible icon</title></svg>")
    refute_includes(html, "Fallback")
    refute_includes(html, "Earlier")
    assert_equal(2, html.scan(/<title(?: |>)/).length)
  end

  def test_example_document_renderer_keeps_fallback_and_does_not_invent_title
    fallback = Example::Framework::H[:html, Example::Framework::H[:head, Example::Framework::H[:title, "Fallback"]], Example::Framework::H[:body, "Content"]]
    untitled = Example::Framework::H[:html, Example::Framework::H[:head], Example::Framework::H[:body, "Content"]]

    assert_includes(Example::Framework::H.render_document(fallback).join, "<head><title>Fallback</title></head>")
    refute_includes(Example::Framework::H.render_document(untitled).join, "<title")
  end

  def test_example_document_renderer_prepares_localized_anchors_before_context_is_restored
    request = localized_request(locale: "sv")
    document = nil

    Example::Framework::Context.with(request: request, routes: localized_routes) do
      document = Example::Framework::H.render_document(Example::Framework::H[:html, Example::Framework::H[:a, "Assets", href: "/demo/assets"]])
    end

    assert_nil(Example::Framework::Context.current)
    assert_includes(document.join, 'href="/sv/demo/assets"')
  end

  def test_example_document_renderer_buffers_streamed_chunks
    content = "a" * (Example::Framework::HTMLRenderer::PreparedDocument::CHUNK_SIZE * 2)
    document = Example::Framework::H.render_document(Example::Framework::H[:main, content])
    chunks = document.each.to_a

    assert_operator(chunks.length, :>, 1)
    assert(chunks.all? { it.bytesize <= Example::Framework::HTMLRenderer::PreparedDocument::CHUNK_SIZE })
    assert_equal("<!doctype html>\n<main>#{content}</main>", chunks.join)
  end

  def test_example_context_inherits_shadows_and_restores_values
    outer_request = Object.new
    inner_request = Object.new

    Example::Framework::Context.with(request: outer_request, optional: nil) do
      assert_same(outer_request, Example::Framework::Context.current.fetch(:request))
      assert_nil(Example::Framework::Context.current.fetch(:optional))
      error = assert_raises(KeyError) { Example::Framework::Context.current.fetch(:missing) }
      assert_equal("context variable :missing is not set. Available context values: :request, :optional. Add it with Context.with(missing: ...).", error.message)

      assert_raises(RuntimeError) do
        Example::Framework::Context.with(request: inner_request, theme: :dark) do
          assert_same(inner_request, Example::Framework::Context.current.fetch(:request))
          assert_equal(:dark, Example::Framework::Context.current.fetch(:theme))
          raise "render failed"
        end
      end

      assert_same(outer_request, Example::Framework::Context.current.fetch(:request))
      assert_raises(KeyError) { Example::Framework::Context.current.fetch(:theme) }
    end

    assert_nil(Example::Framework::Context.current)
  end

  def test_example_context_boundaries_lazily_render_slotted_components_once
    renders = 0
    child =
      Class.new(Example::Framework::Component) do
        def render
          Example::Framework::H[:span, Example::Framework::Context.current.fetch(:theme)]
        end
      end
    provider =
      Class.new(Example::Framework::Component) do
        def render
          provide_context(theme: prop(:theme)) do
            children = prop(:children)
            Example::Framework::H.fragment(children[:label], children[:label], children, children)
          end
        end
      end

    node =
      Example::Framework::H[provider, theme: "dark"] do
        renders += 1
        [
          Example::Framework::H[:strong, Example::Framework::Context.current.fetch(:theme), slot: :label],
          Example::Framework::H[child]
        ]
      end

    assert_equal(0, renders)
    assert_equal("<strong>dark</strong><strong>dark</strong><span>dark</span><span>dark</span>", Example::Framework::H.render(node))
    assert_equal(1, renders)
  end

  def test_example_markdown_renderer_serializes_semantic_descriptors
    node =
      Example::Framework::H.fragment(
        Example::Framework::H[:h1, "Descriptor *rendering*"],
        Example::Framework::H[
          :p,
          "Read ",
          Example::Framework::H[:strong, "the docs"],
          " or ",
          Example::Framework::H[:a, "visit Klenod", href: "https://klenod.dev/docs", title: "Documentation"],
          "."
        ],
        Example::Framework::H[
          :ul,
          Example::Framework::H[:li, "First"],
          Example::Framework::H[:li, "Second", Example::Framework::H[:ul, Example::Framework::H[:li, "Nested"]]]
        ],
        Example::Framework::H[:pre, Example::Framework::H.fragment(Example::Framework::H[:code, "puts `ok`\n", class: "language-ruby"])],
        Example::Framework::H[
          :table,
          Example::Framework::H[:thead, Example::Framework::H[:tr, Example::Framework::H[:th, "Name"], Example::Framework::H[:th, "Value"]]],
          Example::Framework::H[:tbody, Example::Framework::H[:tr, Example::Framework::H[:td, "Klenod"], Example::Framework::H[:td, "Ruby | modules"]]]
        ],
        Example::Framework::H[:img, src: "/logo.svg", alt: "Klenod logo"],
        Example::Framework::H::Comment["not rendered"]
      )
    markdown = Example::Framework::MarkdownRenderer.render(node)

    assert_includes(markdown, "# Descriptor \\*rendering\\*")
    assert_includes(markdown, "Read **the docs** or [visit Klenod](https://klenod.dev/docs \"Documentation\").")
    assert_includes(markdown, "- First")
    assert_includes(markdown, "- Second")
    assert_includes(markdown, "  - Nested")
    assert_includes(markdown, "```ruby\nputs `ok`\n```")
    assert_includes(markdown, "| Name | Value |\n| --- | --- |\n| Klenod | Ruby \\| modules |")
    assert_includes(markdown, "![Klenod logo](/logo.svg)")
    refute_includes(markdown, "not rendered")
  end

  def test_example_markdown_renderer_separates_adjacent_elements_in_block_containers
    node =
      Example::Framework::H[
        :footer,
        Example::Framework::H[:a, "Explore demos", href: "/demo"],
        Example::Framework::H[:a, "View assets", href: "/demo/assets"]
      ]

    assert_equal("[Explore demos](/demo)\n[View assets](/demo/assets)\n", Example::Framework::MarkdownRenderer.render(node))

    paragraph = Example::Framework::H[:p, Example::Framework::H[:a, "One", href: "/one"], " and ", Example::Framework::H[:a, "two", href: "/two"]]
    assert_equal("[One](/one) and [two](/two)\n", Example::Framework::MarkdownRenderer.render(paragraph))
  end

  def test_example_markdown_renderer_serializes_definition_lists
    node =
      Example::Framework::H[
        :dl,
        Example::Framework::H[:dt, "First Term"],
        Example::Framework::H[:dd, "This is the definition of the first term."],
        Example::Framework::H[:dt, "Second Term"],
        Example::Framework::H[:dd, "This is one definition of the second term."],
        Example::Framework::H[:dd, "This is another definition of the second term."],
        Example::Framework::H[:dt, "Source"],
        Example::Framework::H[:dd, Example::Framework::H[:code, "/assets/example.avif"]]
      ]

    assert_equal(
      <<~MARKDOWN,
        First Term
        : This is the definition of the first term.

        Second Term
        : This is one definition of the second term.
        : This is another definition of the second term.

        Source
        : `/assets/example.avif`
      MARKDOWN
      Example::Framework::MarkdownRenderer.render(node)
    )
  end

  def test_example_markdown_renderer_uses_document_heading_level_for_details_summaries
    node =
      Example::Framework::H.fragment(
        Example::Framework::H[:h2, "Asset patterns"],
        Example::Framework::H[
          :div,
          Example::Framework::H[:details, Example::Framework::H[:summary, "CSS url()"], Example::Framework::H[:p, "CSS assets"]],
          Example::Framework::H[:details, Example::Framework::H[:summary, "picture"], Example::Framework::H[:h4, "Sources"]]
        ],
        Example::Framework::H[:h3, "Metadata"],
        Example::Framework::H[:details, Example::Framework::H[:summary, "Variants"], Example::Framework::H[:p, "Generated variants"]]
      )

    assert_equal(
      <<~MARKDOWN,
        ## Asset patterns

        ### CSS url()

        CSS assets

        ### picture

        #### Sources

        ### Metadata

        #### Variants

        Generated variants
      MARKDOWN
      Example::Framework::MarkdownRenderer.render(node)
    )
  end

  def test_example_representation_negotiator_honors_accept_precedence
    negotiator = Example::Framework::RepresentationNegotiator::PAGE

    assert_equal(:html, negotiator.preferred(nil, default: :html))
    assert_equal(:html, negotiator.preferred("*/*", default: :html))
    assert_equal(:markdown, negotiator.preferred("text/markdown", default: :html))
    assert_equal(:markdown, negotiator.preferred("text/markdown, text/html", default: :html))
    assert_equal(:html, negotiator.preferred("text/markdown;q=0.8, text/html;q=0.9", default: :html))
    assert_equal(:markdown, negotiator.preferred("text/*;q=0.8, text/html;q=0.7", default: :html))
    assert_equal(:markdown, negotiator.preferred("text/html;q=0, */*", default: :html))
    assert_equal(:markdown, negotiator.preferred("text/html;Q=0, text/markdown", default: :html))
    assert_nil(negotiator.preferred("text/html;q=0, text/markdown;q=0", default: :html))
    assert_nil(negotiator.preferred("application/pdf", default: :html))
    assert_equal(:html, negotiator.preferred("invalid", default: :html))
    assert_nil(negotiator.preferred("application/json, text/markdown;q=0.8", default: :html, require_top_match: true))
  end

  def test_example_h_renders_custom_element_descriptors_as_elements
    descriptor = {
      __klenod_custom_element: true,
      tag: "klenod-clock-a1b2c3d4",
      asset_path: "/assets/clock.js"
    }
    node = Example::Framework::H[descriptor, "12:00", time: "2026-08-16 12:00:00 -0500"]

    assert_instance_of(Example::Framework::H::Element, node)
    assert_equal("klenod-clock-a1b2c3d4", node.tag)
    assert_equal(%(<klenod-clock-a1b2c3d4 time="2026-08-16 12:00:00 -0500">12:00</klenod-clock-a1b2c3d4>), Example::Framework::H.render(node))
  end

  def test_example_h_serializes_style_hashes
    node =
      Example::Framework::H[
        :div,
        "Foo",
        style: {
          __background_image: "linear-gradient(#f0f, #fc0)",
          font_size: "2em",
          color: %("red"),
          display: nil,
          hidden: false
        }
      ]

    assert_equal(
      %(<div style="--background-image: linear-gradient(#f0f, #fc0); font-size: 2em; color: &quot;red&quot;">Foo</div>),
      Example::Framework::H.render(node)
    )
  end

  def test_example_h_partitions_component_slots
    component =
      Class.new(Example::Framework::Component) do
        def render
          raise "slots leaked into props" if @__props.key?(:slots)

          Example::Framework::H[
            :section,
            Example::Framework::H[:button, *prop(:children)[:button]],
            Example::Framework::H[:div, *@__props[:children]]
          ]
        end
      end

    node =
      Example::Framework::H[
        component,
        Example::Framework::H[:span, "Button", slot: "button"],
        Example::Framework::H[:p, "Default"]
      ]
    html = Example::Framework::H.render(node)

    assert_includes(html, "<button><span>Button</span></button>")
    assert_includes(html, "<div><p>Default</p></div>")
    refute_includes(html, "slot=")
  end

  def test_haml_helper_merges_scoped_and_external_classes
    Dir.mktmpdir do |dir|
      File.write("#{dir}/component.css", "button { color: red; }\n.button { display: block; }\n")
      File.write("#{dir}/component.haml", "%button.button{class: $button_class} Press\n")

      context =
        Klenod::Build::Context.new(
          source_dir: dir,
          plugins: [
            Klenod::Build::Plugins::HamlPlugin.new(
              component_base_class: "Example::Framework::Component",
              factory: "Example::Framework::H",
              variables: {global: "@__props"}
            ),
            Klenod::Build::Plugins::CSSPlugin.new
          ]
        )
      record = context.evaluate("component.haml")
      component = context.graph.mods.fetch(record.id).const_get(:Exports)::Default
      rendered = Example::Framework::H.render(component.instantiate(button_class: "external").render)

      assert_match(/class="[^"]*\bexternal\b[^"]*"/, rendered)
      assert_match(/class="[^"]*\bcomponent_button\?/, rendered)
      assert_match(/class="[^"]*\bcomponent\.button\?/, rendered)
    end
  end

  def test_example_component_reads_props_without_exposing_storage
    component =
      Class.new(Example::Framework::Component) do
        def values
          [
            prop?(:enabled),
            prop(:enabled, true),
            prop?(:missing),
            prop(:missing, "fallback")
          ]
        end
      end

    instance = component.instantiate(enabled: false)

    assert_equal([true, false, false, "fallback"], instance.values)
  end

  def test_example_haml_component_exposes_component_local_translator
    config = example_config
    context = config.context
    record = context.evaluate("root.haml")
    component = context.graph.mods.fetch(record.id).const_get(:Exports)::Default

    assert_instance_of(Example::Framework::Translator, component::I18n)
    refute_respond_to(component, :i18n)
    refute_respond_to(component.new, :i18n)
    refute_respond_to(component.new, :t)
  end

  def test_example_app_loads_renders_and_emits_assets
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, headers, body = entry.call(nil, context)
    html = body.join

    assert_equal(200, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert(html.start_with?("<!doctype html>\n<html lang=\"en\">"))
    assert_equal(1, html.scan(/<html\b/).length)
    assert_equal(1, html.scan(/<head\b/).length)
    assert_equal(1, html.scan(/<body\b/).length)
    assert_includes(html, '<meta name="viewport" content="width=device-width, initial-scale=1">')
    assert_includes(html, "<title>Build Ruby modules like a modern frontend graph</title>")
    assert_equal(1, html.scan("<title>").length)
    assert_includes(html, "<body")
    assert_includes(html, "<main")
    assert_includes(html, "Build Ruby modules like a modern frontend graph")
    assert_includes(html, "Imports define the graph")
    assert_includes(html, "Development stays live")
    assert_includes(html, "Build-time dependencies stay behind")
    assert_includes(html, "./Card.haml")
    assert_includes(html, "Get started")
    assert_includes(html, "components/Button.secondary")
    assert_includes(navigation_html(html), "href=\"/docs/plugins\"")
    assert_includes(navigation_html(html), "href=\"/demo\"")
    assert_includes(html, "/.assets/routes_layout_css")
    assert_includes(html, "/.assets/routes_page_css")
    paths = stylesheet_paths(html)
    assert_stylesheet_indexes_present(html)
    assert_stylesheet_paths_unique(paths)
    paths.each { |path| assert_includes(head_html(html), path) }
    assert_linked_stylesheets_do_not_import_linked_stylesheets(context, paths)
    assert_stylesheet_order(paths, "root_css", "components_Button_css", "routes_layout_css", "routes_page_css")
    refute(paths.any? { |path| path.include?("routes_demo_dashboard") })
    refute(paths.any? { |path| path.include?("routes_demo_assets") })
  end

  def test_web_config_uses_local_assets_in_development_and_the_cdn_in_builds
    development = Example::WebConfig.build_config(mode: :development).context
    build = Example::WebConfig.build_config(mode: :build).context

    assert_equal("/.assets/", development.base)
    assert_nil(development.asset_origin)
    assert_equal("https://assets.klenod.dev/", build.base)
    assert_equal("https://assets.klenod.dev", build.asset_origin)
  end

  def test_router_app_preconnects_an_external_asset_origin
    router_app = Example::Framework::RouterApp.allocate

    assert_equal([], router_app.send(:preconnect_links, nil))
    assert_equal(
      ["<https://assets.klenod.dev>; rel=preconnect", "<https://assets.klenod.dev>; rel=preconnect; crossorigin"],
      router_app.send(:preconnect_links, "https://assets.klenod.dev")
    )
  end

  def test_example_app_uses_system_theme_without_theme_cookie
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    _status, _headers, body = entry.call(request("/"), context)

    assert_includes(body.join, '<html lang="en">')
  end

  def test_example_app_renders_explicit_theme_attribute_from_cookie
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    %w[light dark].each do |theme|
      headers = HeaderList.new([["Cookie", "#{Example::Framework::THEME_COOKIE}=#{theme}"]])
      _status, _response_headers, body = entry.call(HeaderRequest["GET", "/", headers], context)

      assert_includes(body.join, "<html lang=\"en\" data-theme=\"#{theme}\">")
    end
  end

  def test_example_app_ignores_invalid_theme_cookie
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    headers = HeaderList.new([["Cookie", "#{Example::Framework::THEME_COOKIE}=sepia"]])
    _status, _response_headers, body = entry.call(HeaderRequest["GET", "/", headers], context)

    assert_includes(body.join, '<html lang="en">')
  end

  def test_example_app_links_route_scoped_css_assets
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, _headers, body = entry.call(request("/demo/dashboard"), context)
    html = body.join
    paths = stylesheet_paths(html)

    assert_equal(200, status)
    assert_stylesheet_indexes_present(html)
    assert_stylesheet_paths_unique(paths)
    assert(paths.any? { |path| path.include?("routes_demo_dashboard_page_css") })
    assert(paths.any? { |path| path.include?("components_MetricCard_css") })
    refute(paths.any? { |path| path.include?("routes_page_css") })
    refute(paths.any? { |path| path.include?("routes_demo_assets_page_css") })
    assert_stylesheet_order(
      paths,
      "root_css",
      "routes_layout_css",
      "routes_demo_layout_css",
      "routes_demo_dashboard_layout_css",
      "components_MetricCard_css",
      "routes_demo_dashboard_page_css"
    )
  end

  def test_example_app_sends_early_hints_for_route_stylesheets
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    request = EarlyHintsRequest.new("GET", "/demo")

    status, headers, body = entry.call(request, context)
    html = body.join
    stylesheet_paths = stylesheet_paths(html)
    script_paths = module_script_paths(html)
    _early_status, early_headers = request.interim_responses.fetch(0)
    link = early_headers.fetch(0).fetch(1)

    assert_equal(200, status)
    assert_equal(link, headers.fetch("link"))
    assert_equal([[103, [["link", link]]]], request.interim_responses)
    stylesheet_paths.each do |path|
      assert_includes(link, "<#{path}>; rel=preload; as=style")
    end
    script_paths.each do |path|
      assert_includes(link, "<#{path}>; rel=modulepreload")
    end
  end

  def test_example_app_includes_preload_link_header_without_early_hints_support
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    status, headers, body = entry.call(request("/demo"), context)
    html = body.join
    stylesheet_paths = stylesheet_paths(html)
    script_paths = module_script_paths(html)
    link = headers.fetch("link")

    assert_equal(200, status)
    stylesheet_paths.each do |path|
      assert_includes(link, "<#{path}>; rel=preload; as=style")
    end
    script_paths.each do |path|
      assert_includes(link, "<#{path}>; rel=modulepreload")
    end
  end

  def test_example_app_bundles_npm_packages_for_the_webgl_demo
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    status, _headers, body = entry.call(request("/demo/javascript"), context)
    html = body.join
    npm_assets = context.graph.each_asset.select { it.logical_name.to_s.start_with?("npm://") }
    logical_names = npm_assets.map(&:logical_name)
    sphere = context.graph.each_asset.find { it.logical_name.to_s.end_with?("NoiseSphere.tsx") }

    assert_equal(200, status)
    assert_match(/<klenod-[a-z0-9-]*noisesphere[a-z0-9-]*/i, html)

    # gl-matrix has no exports field, so it resolves through "module".
    assert_includes(logical_names, "npm://gl-matrix/esm/index.js")
    # simplex-noise exports a bare condition object, matched by "import".
    assert_includes(logical_names, "npm://simplex-noise/dist/esm/simplex-noise.js")
    # Neither CommonJS build may be pulled in.
    refute(logical_names.any? { |name| name.include?("/cjs/") })

    # Package code is emitted like any other module, source maps included.
    assert_equal(
      [:javascript, :javascript_source_map],
      npm_assets.map { it.metadata.fetch(:type) }.uniq.sort
    )
    refute_includes(sphere.bytes, "npm://")
  end

  def test_example_app_includes_route_javascript_as_module_script
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    status, _headers, body = entry.call(request("/demo"), context)
    html = body.join
    scripts = module_script_paths(html)

    assert_equal(200, status)
    assert(scripts.any? { |path| path.include?("routes_demo_demo_js") })
    scripts.each { |path| assert_includes(head_html(html), path) }
    assert_module_script_indexes_present(html)
  end

  def test_example_app_renders_nested_route_through_layout
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, headers, body = entry.call(request("/demo/blog/graph"), context)
    html = body.join

    assert_equal(200, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert_includes(html, "<body")
    assert_includes(html, "<title>Building a lazy module graph</title>")
    assert_includes(html, "Building a lazy module graph")
    assert_includes(html, "Klenod can collect dependencies without evaluating every module immediately")
    assert_includes(html, "Blog posts")
    assert_includes(html, "Generated assets as imports")
    assert_includes(html, "href=\"/demo/blog/routing\"")
  end

  def test_example_app_renders_route_gallery_pages
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    assert_route_includes(entry, context, "/demo", "Explore Klenod features")
    assert_route_includes(entry, context, "/demo/blog", "Blog posts loaded from Markdown files")
    assert_route_includes(entry, context, "/demo/blog/assets", "Generated assets as imports")
    assert_route_includes(entry, context, "/demo/data", "Imported from a plain text file.")
    assert_route_includes(entry, context, "/demo/hybrid", "Hybrid page and route handler")
    assert_route_includes(entry, context, "/demo/markdown", "Render Markdown through factory calls")
    assert_route_includes(entry, context, "/demo/markdown", "Inline Markdown")
    assert_route_includes(entry, context, "/demo/markdown", "components/markdown/Link")
    assert_route_includes(entry, context, "/demo/docs/guides/routing", "Path parts: guides / routing")
    assert_route_includes(entry, context, "/demo/shop", "No filters selected")
    assert_route_includes(entry, context, "/demo/shop/sale/red", "Filters: sale, red")
    assert_route_includes(entry, context, "/demo/assets", "Images become generated browser assets")
    assert_route_includes(entry, context, "/demo/assets", "CSS url()")
    assert_route_includes(entry, context, "/about", "inside a route group")
    assert_route_includes(entry, context, "/demo/dashboard", "Dashboard showcase")
    assert_route_includes(entry, context, "/demo/dashboard", "Showcase routes")
    assert_route_includes(entry, context, "/demo/dashboard", "Showcase notice")
    assert_route_includes(entry, context, "/demo/dashboard", "command=\"show-modal\"")
    assert_route_includes(entry, context, "/demo/dashboard", "commandfor=\"dashboard-modal\"")
    assert_route_includes(entry, context, "/demo/dashboard/settings", "Dashboard settings")
    assert_route_includes(entry, context, "/demo/dashboard/settings", "Unsaved settings")
    assert_route_includes(entry, context, "/demo/feed/photo", "Photo intercept")
    assert_route_includes(entry, context, "/profile", "Profile intercept")
    assert_route_includes(entry, context, "/login", "Login intercept")
  end

  def test_example_app_localizes_markdown_links
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, _headers, body = entry.call(request("/sv/demo/markdown"), context)
    html = body.join

    assert_equal(200, status)
    assert_includes(html, %(href="/sv/demo/markdown"))
  end

  def test_example_app_renders_docs_routes_with_scoped_components
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    html_by_path = {}

    _stdout, stderr = capture_io do
      [
        "/docs",
        "/docs/core-concepts",
        "/docs/configuration",
        "/docs/haml-components",
        "/docs/templates",
        "/docs/assets",
        "/docs/plugins",
        "/docs/plugins/RubyPlugin",
        "/docs/plugins/HamlPlugin",
        "/docs/plugins/MarkdownPlugin",
        "/docs/plugins/CssPlugin",
        "/docs/plugins/JavascriptPlugin",
        "/docs/plugins/RouterPlugin",
        "/docs/plugins/Assets",
        "/docs/plugins/DataPlugins",
        "/docs/plugins/IntlPlugin",
        "/docs/plugins/GoogleFontsPlugin"
      ].each do |path|
        status, headers, body = entry.call(request(path), context)

        assert_equal(200, status)
        assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
        html_by_path[path] = body.join
      end
    end

    assert_empty(stderr)
    assert_includes(html_by_path.fetch("/docs"), "components/DocsLinkCard")
    assert_includes(html_by_path.fetch("/docs"), "Core Concepts")
    assert_includes(html_by_path.fetch("/docs"), "<details")
    assert_includes(html_by_path.fetch("/docs"), "<summary")
    assert_includes(html_by_path.fetch("/docs/templates"), "components/DocsPage")
    assert_includes(html_by_path.fetch("/docs/templates"), "components/DocsSection")
    assert_includes(html_by_path.fetch("/docs/templates"), "components/markdown/Paragraph")
    assert_includes(html_by_path.fetch("/docs/templates"), "components/markdown/InlineCode")
    assert_includes(html_by_path.fetch("/docs/core-concepts"), "Collection Comes First")
    assert_includes(html_by_path.fetch("/docs/configuration"), "Plugin Order")
    assert_includes(html_by_path.fetch("/docs/configuration"), "language-ruby")
    assert_match(%r{components/markdown/InlineCode\.(k|nc|nb|s2)\?}, html_by_path.fetch("/docs/configuration"))
    assert_includes(html_by_path.fetch("/docs/haml-components"), "Scope Boundaries")
    assert_includes(html_by_path.fetch("/docs/haml-components"), "language-haml")
    assert_match(%r{components/markdown/InlineCode\.(k|nt|nc|s2)\?}, html_by_path.fetch("/docs/haml-components"))
    assert_includes(html_by_path.fetch("/docs/assets"), "components/markdown/ListItem")
    assert_includes(html_by_path.fetch("/docs/plugins"), "RubyPlugin")
    assert_includes(html_by_path.fetch("/docs/plugins/HamlPlugin"), "Haml Reference")
    assert_includes(html_by_path.fetch("/docs/plugins/HamlPlugin"), "Object references are a Klenod key convention")
    assert_includes(html_by_path.fetch("/docs/plugins/HamlPlugin"), "components/markdown/CodeBlock")
    assert_includes(html_by_path.fetch("/docs/plugins/HamlPlugin"), "<h2")
    assert_includes(html_by_path.fetch("/docs/plugins/HamlPlugin"), "<h3")
    assert_includes(html_by_path.fetch("/docs/plugins/IntlPlugin"), "is absent, Haml still compiles")
    assert_includes(html_by_path.fetch("/docs/plugins/GoogleFontsPlugin"), "cache_path")
    assert_includes(html_by_path.fetch("/docs/plugins/JavascriptPlugin"), "language-js")
    assert_includes(html_by_path.fetch("/docs/plugins/JavascriptPlugin"), "language-ts")
    assert_includes(html_by_path.fetch("/docs/plugins/JavascriptPlugin"), "language-tsx")
    assert_includes(html_by_path.fetch("/docs/plugins/JavascriptPlugin"), "npm Packages")
    assert_includes(html_by_path.fetch("/docs/plugins/JavascriptPlugin"), "npm://@lit/reactive-element")
    assert_match(%r{components/markdown/InlineCode\.(k|kd|nx|s2)\?}, html_by_path.fetch("/docs/plugins/JavascriptPlugin"))
    assert_match(/<details(?=[^>]*open)[^>]*>\s*<summary[^>]*>Guides/, html_by_path.fetch("/docs/haml-components"))
    assert_match(/<details(?=[^>]*open)[^>]*>\s*<summary[^>]*>Plugins/, html_by_path.fetch("/docs/plugins/HamlPlugin"))
    refute_includes(html_by_path.fetch("/docs/haml-components"), "{&quot;class&quot;")
    refute_includes(html_by_path.fetch("/docs/templates"), "docs-content p")
  end

  def test_example_app_caches_markdown_syntax_highlighting
    require "rouge"

    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    context.evaluate("components/markdown/InlineCode.haml")
    inline_code = context.exports("components/markdown/InlineCode.haml")::Default
    inline_code.const_get(:HIGHLIGHT_CACHE).clear

    ruby_lexer = Rouge::Lexer.find("ruby")
    original_lex = ruby_lexer.singleton_class.instance_method(:lex)
    lex_count = 0
    ruby_lexer.define_singleton_method(:lex) do |*args, **kwargs, &block|
      lex_count += 1
      original_lex.bind_call(self, *args, **kwargs, &block)
    end

    status, _headers, body = entry.call(request("/docs/getting-started"), context)

    assert_equal(200, status)
    assert_includes(body.join, "language-ruby")
    first_render_lex_count = lex_count
    assert_operator(first_render_lex_count, :>, 0)

    status, _headers, body = entry.call(request("/docs/getting-started"), context)

    assert_equal(200, status)
    assert_includes(body.join, "language-ruby")
    assert_equal(first_render_lex_count, lex_count)
  ensure
    ruby_lexer&.define_singleton_method(:lex, original_lex) if ruby_lexer && original_lex
  end

  def test_example_app_renders_swedish_localized_routes
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, _headers, body = entry.call(request("/sv/demo/assets"), context)
    html = body.join

    assert_equal(200, status)
    assert_includes(html, '<html lang="sv">')
    assert_includes(html, "<title>Bilder blir genererade browser assets</title>")
    assert_includes(html, "Bilder blir genererade browser assets")
    assert_includes(html, "popovertarget=\"language-menu\"")
    assert_includes(html, "popovertargetaction=\"toggle\"")
    assert_includes(html, "title=\"Choose language\"")
    language_switcher_css_path =
      stylesheet_paths(html).find { |path| path.include?("components_LanguageSwitcher_css") }
    flunk("Expected LanguageSwitcher stylesheet") unless language_switcher_css_path
    language_switcher_css = context.assets.values.find { it.url == language_switcher_css_path }
    assert_includes(language_switcher_css.bytes, "language_solid_full")
    assert_includes(html, "href=\"/demo/assets\"")
    assert_includes(html, "href=\"/sv/demo/assets\"")
    assert_includes(html, "href=\"/sv/demo/formular\"")
    assert_includes(html, "href=\"/sv/demo/blogg/graph\"")
    assert_includes(html, "href=\"/sv/demo/butik/sale/red\"")
    assert_route_includes(entry, context, "/sv/dokumentation/haml-komponenter", "Haml Components")
    assert_includes(html, "Importerad som AVIF- och WebP-varianter")
    assert_includes(html, "Varianter")
  end

  def test_example_app_keeps_dynamic_values_when_localizing_routes
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, _headers, body = entry.call(request("/sv-SE/demo/blogg/tillgangar"), context)
    html = body.join

    assert_equal(200, status)
    assert_includes(html, "Blog post: tillgangar")
    assert_includes(html, "No Markdown post exists for this slug")
    assert_includes(html, "href=\"/sv-SE/demo/blogg/graph\"")
  end

  def test_example_app_renders_translated_overview_pages
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    status, _headers, body = entry.call(request("/sv"), context)
    html = body.join

    assert_equal(200, status)
    assert_includes(html, "Bygg Ruby-moduler som en modern frontendgraf")
    assert_includes(html, "Importer definierar grafen")
    assert_includes(html, 'href="/sv/dokumentation/kom-igang"')

    status, _headers, body = entry.call(request("/sv/demo"), context)
    html = body.join

    assert_equal(200, status)
    assert_includes(html, "Utforska Klenod-funktioner i små routade exempel")
    assert_includes(html, "Importera JSON, YAML, TOML och text")
  end

  def test_example_app_imports_route_translation_files_for_reloading
    config = example_config
    context = config.context

    context.entry(config.entrypoints.fetch(0))
    server_record = context.graph.records.fetch(Klenod::Build::ModuleId.new("entrypoint.rb", nil))
    specifiers = server_record.dependencies.map(&:specifier)

    assert_includes(specifiers, "/routes.intl.en.toml")
    assert_includes(specifiers, "/routes.intl.sv.toml")
  end

  def test_example_routes_utility_prints_route_table
    stdout, stderr, status =
      Open3.capture3(
        {
          "NO_COLOR" => "1",
          "KLENOD_EXAMPLE_FAKE_GOOGLE_FONTS" => "1"
        },
        RbConfig.ruby,
        "bin/routes",
        chdir: __dir__
      )

    assert(status.success?, stderr)
    assert_includes(stdout, "METHOD")
    assert_includes(stdout, "PATH")
    assert_includes(stdout, "SOURCE")
    assert_includes(stdout, "GET      /demo/blog/:slug")
    assert_includes(stdout, "routes/demo/blog/[slug]/+page.haml")
    assert_includes(stdout, "POST     /demo/forms/submit")
    assert_includes(stdout, "routes/demo/forms/submit/+route.rb")
    assert_includes(stdout, "GET      /demo/hybrid")
    assert_includes(stdout, "OPTIONS  /demo/hybrid")
    assert_includes(stdout, "Route tree")
    assert_includes(stdout, "GET /demo/blog/:slug (page)")
    assert_includes(stdout, "layout routes/demo/blog/[slug]/+layout.haml")
    assert_includes(stdout, "page routes/demo/blog/[slug]/+page.haml")
    assert_includes(stdout, "slot @modal routes/demo/dashboard/@modal/+page.haml")
    assert_includes(stdout, "slot @sidebar routes/demo/dashboard/@sidebar/+page.haml")
    assert_includes(stdout, "POST /demo/forms/submit (handler)")
    assert_includes(stdout, "handler routes/demo/forms/submit/+route.rb:3")
    assert_includes(stdout, "GET,PUT,OPTIONS /demo/hybrid (page+handler)")
    assert_includes(stdout, "handler routes/demo/hybrid/+route.rb:1")
    assert_includes(stdout, "└─ layout routes/+layout.haml\n   page routes/feed/(.)photo/+page.haml")
    assert_includes(stdout, "└─ layout routes/+layout.haml\n   └─ layout routes/demo/+layout.haml\n      └─ layout routes/demo/dashboard/+layout.haml\n         page routes/demo/dashboard/settings/+page.haml")
  end

  def test_example_test_command_runs_colocated_component_tests
    stdout, _stderr, status = example_command("bin/test")

    assert(status.success?, "bin/test exited with #{status.exitstatus}")
    assert_match(/RUN\s+\d+ test files/, stdout)
    assert_includes(stdout, "components/Button.test.rb")
    assert_includes(stdout, "components/LanguageSwitcher.test.rb")
    assert_match(/Test Files\s+\d+ passed \(\d+\)/, stdout)
    assert_match(/Tests\s+\d+ passed \(\d+\)/, stdout)
    assert_match(/Assertions\s+\d+/, stdout)
  end

  def test_example_coverage_command_reports_original_haml_lines
    stdout, _stderr, status = example_command("bin/coverage")

    assert(status.success?, "bin/coverage exited with #{status.exitstatus}")
    assert_includes(stdout, "components/Button.haml")
    assert_includes(stdout, '%button{ type: $type || "button"')
    refute_includes(stdout, "SourceMapMark")
  end

  def test_example_app_renders_router_tree_metadata
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, _headers, body = entry.call(request("/demo/routing"), context)
    html = body.join

    assert_equal(200, status)
    assert_includes(html, "Route sitemap")
    assert_includes(html, "Sitemap")
    assert_includes(html, "/demo/blog/:slug")
    assert_includes(html, "demo/blog/[slug]/+page.haml")
    assert_includes(html, "Parallel slots")
    assert_includes(html, "@modal")
    assert_includes(html, "Error boundaries")
    assert_includes(html, "+not-found.haml")
  end

  def test_example_app_renders_not_found_page
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, headers, body = entry.call(request("/demo/missing"), context)
    html = body.join

    assert_equal(404, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert_includes(html, "Page not found")
    assert_includes(html, "No route matched /demo/missing.")
    assert_includes(html, "Browse the demo routes")
  end

  def test_example_app_rejects_malformed_path_escapes
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    ["/demo/%zz", "/sv/demo/100%", "/demo/%E9"].each do |path|
      status, headers, body = entry.call(request(path), context)

      assert_equal(400, status, path)
      assert_equal("text/plain; charset=utf-8", headers.fetch("content-type"), path)
      assert_equal("Bad request\n", body.join, path)
    end

    status, _headers, body = entry.call(request("/demo/a%20b"), context)
    assert_equal(404, status)
    assert_includes(body.join, "No route matched /demo/a%20b.")
  end

  def test_example_app_renders_not_found_page_for_not_found_error
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, headers, body = entry.call(request("/demo/not-found-error"), context)
    html = body.join

    assert_equal(404, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert_includes(html, "Page not found")
    assert_includes(html, "No route matched /demo/not-found-error.")
    refute_includes(html, "Something went wrong")
  end

  def test_example_app_renders_error_page_with_error_view_layout
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status = headers = body = nil
    _stdout, stderr = capture_io do
      status, headers, body = entry.call(request("/demo/error"), context)
    end
    html = body.join
    paths = stylesheet_paths(html)

    assert_equal(500, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert_instance_of(Example::Framework::HTMLRenderer::PreparedDocument, body)
    assert_includes(html, "Something went wrong")
    assert_includes(html, "Rendering /demo/error raised NameError.")
    assert_includes(html, "undefined local variable or method")
    assert_includes(html, "NameError")
    assert_includes(html, "at app:/routes/demo/error/+page.haml")
    assert_includes(Klenod::Build::SourceExcerpt.strip(stderr), "× NameError: undefined local variable or method")
    assert_includes(stderr, "routes/demo/error/+page.haml")
    assert(paths.any? { |path| path.include?("routes_layout_css") })
    refute(paths.any? { |path| path.include?("routes_demo_layout_css") })
  end

  def test_example_server_formats_haml_parse_errors_without_backtrace
    error = Klenod::Build::Plugins::HamlPlugin::ParseError.new(
      Klenod::Build::Plugins::HamlPlugin::RubyParseError.new("Could not build Ruby block", line: 2),
      source: "%table\n  = @columns.map { |column| )\n    %th= column\n",
      module_id: Klenod::Build::ModuleId.new("components/DataTable.haml", nil)
    )
    formatted = Example::Server::ServerErrors.format_exception(error, nil)

    assert_includes(Klenod::Build::SourceExcerpt.strip(formatted), "╭─[app:/components/DataTable.haml:2]")
    assert_includes(formatted, "> 2 │   = @columns.map { |column| )")
    refute_includes(formatted, "Backtrace:")
  end

  def test_example_server_returns_pretty_html_error_response_for_html_requests
    error_page = Example::Server::DevelopmentErrorPage.new(config: nil, context: nil)
    error = RuntimeError.new("<broken>")
    status, headers, body =
      error_page.response_for(
        HeaderRequest["GET", "/demo/data", HeaderList.new([["Accept", "text/html"]])],
        error,
        "\e[31mRuntimeError: <broken>\e[0m"
      )
    html = body.join

    assert_equal(500, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert_includes(html, "Development error")
    assert_includes(html, "Request /demo/data raised RuntimeError.")
    assert_includes(html, "&lt;broken&gt;")
    refute_includes(html, "\e[31m")
  end

  def test_example_server_formats_module_resolution_errors_as_structured_html
    config = example_config
    dependency =
      Klenod::Build::Dependency.create(
        specifier: "/components/Docssection.haml",
        importer_id: Klenod::Build::ModuleId.new("app:/entrypoint.rb"),
        kind: :haml_import,
        loc: Klenod::Build::SourceLocation.new("app:/entrypoint.rb", 1, 1)
      )
    error =
      Klenod::Build::ResolveError
        .new(
          nil,
          unresolved_path: "components/Docssection.haml",
          reason: :incorrect_case,
          requested_specifier: "app:/components/Docssection.haml",
          suggestions: ["app:/components/DocsSection.haml"]
        )
        .with_resolution_context(dependency: dependency, importer_id: dependency.importer_id)
    error.set_backtrace([])
    formatted = Example::Server::ServerErrors.format_exception(error, config.context)
    update_formatted = Example::Server::ServerErrors.format_update_error(dependency.importer_id, error, config.context)
    source_root = config.context.graph.source_dir.to_s
    error_page = Example::Server::DevelopmentErrorPage.new(config: config, context: config.context)
    status, _headers, body =
      error_page.response_for(
        HeaderRequest["GET", "/docs/assets", HeaderList.new([["Accept", "text/html"]])],
        error,
        formatted
      )
    html = body.join

    assert_equal(500, status)
    assert_includes(Example::Server::ServerFormatting.strip_ansi(formatted), "Import:      /components/Docssection.haml")
    refute_includes(formatted, "Backtrace:")
    assert_includes(update_formatted, "Imported by: entrypoint.rb:1")
    assert_includes(update_formatted, "Source root: #{source_root}")
    assert_includes(Example::Server::ServerFormatting.strip_ansi(update_formatted), "╭────\n> 1 │ # frozen_string_literal: true")
    refute_includes(update_formatted, "haml_import")
    assert_includes(html, "Incorrect import path casing")
    assert_includes(html, "<dt>Import</dt><dd><code>/components/Docssection.haml</code></dd>")
    assert_includes(html, "<dt>Imported by</dt><dd><code>entrypoint.rb:1</code></dd>")
    assert_includes(html, "<dt>Source root</dt><dd><code>#{source_root}</code></dd>")
    assert_includes(html, "<strong>Use</strong>")
    assert_includes(html, "<code>/components/DocsSection.haml</code>")
    assert_includes(html, "<h2>Source</h2>")
    assert_includes(html, "&gt; 1 │ # frozen_string_literal: true")
    refute_includes(html, "<h2>Backtrace</h2>")
    refute_includes(html, "haml_import")

    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    routed_formatted = entry.exports::App.send(:format_render_error, error, context)
    refute_includes(routed_formatted, "Backtrace:")
    error_component = context.exports("virtual:router.rb")::Default.error("/docs/assets").page
    request = Example::Framework::Request.from(Request["GET", "/docs/assets"]).with(representation: :html)
    rendered =
      Example::Framework::Context.with(request: request) do
        Example::Framework::H.render(
          error_component
            .instantiate(
              path: "/docs/assets",
              status: 500,
              error: error,
              error_details: "Resolution details\nBacktrace:\nframe.rb:1",
              error_source: nil,
              source_root: source_root
            )
            .render
        )
      end

    assert_includes(rendered, "Module resolution error")
    assert_includes(rendered, "Incorrect import path casing")
    assert_includes(rendered, "/components/DocsSection.haml")
    assert_includes(rendered, source_root)
    refute_includes(rendered, "Backtrace")
    refute_includes(rendered, "haml_import")
  end

  def test_example_server_formats_haml_parse_error_html_as_sections
    config = example_config
    error_page = Example::Server::DevelopmentErrorPage.new(config: config, context: config.context)
    error = Klenod::Build::Plugins::HamlPlugin::ParseError.new(
      Klenod::Build::Plugins::HamlPlugin::RubyParseError.new(
        "Could not build Ruby block from Haml script: \"@columns.map do |column| }\"\n\nErrors:\n  Unmatched `}', missing `{' ?\n  Unmatched keyword, missing `end' ?",
        line: 2
      ),
      source: "%table\n  = @columns.map do |column| }\n    %th= column\n",
      module_id: Klenod::Build::ModuleId.new("components/DataTable.haml", nil)
    )
    status, _headers, body =
      error_page.response_for(
        HeaderRequest["GET", "/demo/data", HeaderList.new([["Accept", "text/html"]])],
        error,
        Example::Server::ServerErrors.format_exception(error, nil)
      )
    html = body.join

    assert_equal(500, status)
    assert_includes(html, "src/components/DataTable.haml:2: Haml parse error")
    assert_includes(html, "Could not build Ruby block from Haml script:")
    assert_includes(html, "<li>Unmatched `}&#39;, missing `{&#39; ?</li>")
    assert_includes(html, "<h2>Source</h2>")
    assert_includes(html, "&gt; 2 │   = @columns.map do |column| }")
    refute_includes(html, "<h2>Backtrace</h2>")
    refute_includes(html, "ERROR  components/DataTable.haml")
  end

  def test_example_server_renders_parse_errors_from_every_plugin_not_just_haml
    config = example_config
    error_page = Example::Server::DevelopmentErrorPage.new(config: config, context: config.context)
    source = "{\n  \"a\": 1,\n  \"b\" 2\n}\n"
    error =
      begin
        JSON.parse(source)
      rescue JSON::ParserError => parser_error
        Klenod::Build::Plugins::JsonPlugin::ParseError.new(
          parser_error,
          source: source,
          module_id: Klenod::Build::ModuleId.new("data/config.json", nil)
        )
      end

    status, _headers, body =
      error_page.response_for(
        HeaderRequest["GET", "/demo/data", HeaderList.new([["Accept", "text/html"]])],
        error,
        Example::Server::ServerErrors.format_exception(error, nil)
      )
    html = body.join

    assert_equal(500, status)
    # Filename, line and column, and a caret under the offending character.
    assert_includes(html, "src/data/config.json:3:7: JSON parse error")
    assert_includes(html, "expected &#39;:&#39; after object key")
    assert_includes(html, "<h2>Source</h2>")
    assert_includes(html, "&gt; 3 │   &quot;b&quot; 2")
    assert_includes(html, "·       ^")
    refute_includes(html, "<h2>Backtrace</h2>")
  end

  def test_example_server_keeps_plain_error_response_for_non_html_requests
    error_page = Example::Server::DevelopmentErrorPage.new(config: nil, context: nil)
    status, headers, body =
      error_page.response_for(
        HeaderRequest["GET", "/demo/data", HeaderList.new([["Accept", "application/json"]])],
        RuntimeError.new("broken"),
        "\e[31mRuntimeError: broken\e[0m"
      )

    assert_equal(500, status)
    assert_equal("text/plain; charset=utf-8", headers.fetch("content-type"))
    assert_equal(["RuntimeError: broken", "\n"], body)
  end

  def test_server_runner_serves_assets_before_app
    asset_response = Klenod::Rack::Response.new(200, {"content-type" => "text/css"}, "body {}")
    asset_app = Data.define(:response, :env) do
      def response_for(_path, env = {})
        self.env.merge!(env)
        response
      end
    end.new(asset_response, {})
    app = ->(_request) { raise "app should not be called" }
    runner = Example::Server::ServerRunner.new(port: 9292, asset_app: asset_app, app: app, error_handler: ->(_request, error) { raise error })

    response = nil
    capture_io do
      response = runner.response_for(HeaderRequest["GET", "/.assets/app.css", HeaderList.new([["Accept-Encoding", "gzip, br"]])])
    end

    assert_equal(200, response.status)
    assert_equal("text/css", response.headers["content-type"])
    assert_equal("gzip, br", asset_app.env.fetch("HTTP_ACCEPT_ENCODING"))
  end

  def test_server_runner_dispatches_non_asset_requests_to_app
    asset_app = Data.define(:response) do
      def response_for(_path, _env = {}) = response
    end.new(nil)
    app = ->(_request) { [201, {"content-type" => "text/plain"}, ["ok"]] }
    runner = Example::Server::ServerRunner.new(port: 9292, asset_app: asset_app, app: app, error_handler: ->(_request, error) { raise error })

    response = nil
    capture_io do
      response = runner.response_for(HeaderRequest["GET", "/demo", HeaderList.new([])])
    end

    assert_equal(201, response.status)
    assert_equal("text/plain", response.headers["content-type"])
  end

  def test_server_runner_streams_prepared_documents_without_consuming_them_eagerly
    reads = 0
    body_class = Class.new do
      include Example::Framework::ResponseBody
      include Enumerable

      define_method(:each) do |&block|
        return enum_for(__method__) unless block

        reads += 1
        block.call("first")
        block.call("second")
      end
    end
    prepared_body = body_class.new
    runner = Example::Server::ServerRunner.new(port: 9292, asset_app: nil, app: nil, error_handler: nil)

    response = runner.send(:protocol_response, 200, {"content-type" => "text/html"}, prepared_body)

    assert_instance_of(Example::Server::ServerRunner::EnumerableResponseBody, response.body)
    assert_predicate(response.body, :ready?)
    assert_equal(0, reads)
    assert_equal("first", response.body.read)
    assert_equal(1, reads)
    assert_equal("second", response.body.read)
    assert_nil(response.body.read)
    assert_nil(response.body.read)
  end

  def test_server_runner_leaves_array_bodies_buffered
    runner = Example::Server::ServerRunner.new(port: 9292, asset_app: nil, app: nil, error_handler: nil)
    body = ["first", "second"]

    response = runner.send(:protocol_response, 200, {"content-type" => "text/plain"}, body)

    assert_instance_of(Protocol::HTTP::Body::Buffered, response.body)
    assert_equal("firstsecond", response.body.join)
  end

  def test_server_runner_leaves_content_length_to_protocol_http
    asset_response = Klenod::Rack::Response.new(200, {"content-type" => "text/css", "content-length" => "7"}, "body {}")
    asset_app = Data.define(:response) do
      def response_for(_path, _env = {}) = response
    end.new(asset_response)
    runner = Example::Server::ServerRunner.new(port: 9292, asset_app: asset_app, app: ->(_request) { raise "unused" }, error_handler: ->(_request, error) { raise error })

    response = nil
    capture_io do
      response = runner.response_for(HeaderRequest["GET", "/.assets/app.css", HeaderList.new([])])
    end

    refute_includes(response.headers, "content-length")
  end

  def test_server_runner_supports_plaintext_http2
    runner = Example::Server::ServerRunner.new(
      port: 9292,
      tls: false,
      asset_app: nil,
      app: nil,
      error_handler: nil
    )

    assert_equal("http", runner.scheme)
    assert_equal("HTTP/2 (h2c) + HTTP/1.x", runner.protocol_name)
    assert_same(Async::HTTP::Protocol::HTTP, runner.send(:protocol))
  end

  def test_server_runner_uses_https_by_default
    runner = Example::Server::ServerRunner.new(
      port: 9292,
      asset_app: nil,
      app: nil,
      error_handler: nil
    )

    assert_equal("https", runner.scheme)
    assert_equal("HTTPS + HTTP/2 + HTTP/1.x", runner.protocol_name)
    assert_same(Async::HTTP::Protocol::HTTPS, runner.send(:protocol))
  end

  def test_dev_server_handles_chrome_devtools_probe
    source_dir = "/tmp/klenod_example/src"
    probe = Example::Server::ChromeDevtoolsProbe.new(source_dir: source_dir, uuid: "6ec0bd7f-11c0-43da-975e-2a8ad9ebae0b")
    status, headers, body =
      probe.response_for(HeaderRequest["GET", "/.well-known/appspecific/com.chrome.devtools.json", HeaderList.new([])])
    payload = JSON.parse(body.join)

    assert_equal(200, status)
    assert_equal("application/json; charset=utf-8", headers.fetch("content-type"))
    assert_equal("no-store", headers.fetch("cache-control"))
    assert_equal(source_dir, payload.dig("workspace", "root"))
    assert_equal("6ec0bd7f-11c0-43da-975e-2a8ad9ebae0b", payload.dig("workspace", "uuid"))
  end

  def test_production_server_returns_generic_error_response
    server = Example::Server::ProductionServer.allocate
    status, headers, body = nil
    _stdout, stderr = capture_io do
      status, headers, body = server.send(:error_response_for, RuntimeError.new("secret failure"))
    end

    assert_equal(500, status)
    assert_equal("text/plain; charset=utf-8", headers.fetch("content-type"))
    assert_equal(["Internal server error\n"], body)
    assert_includes(stderr, "RuntimeError")
    assert_includes(stderr, "secret failure")
    refute_includes(body.join, "secret failure")
  end

  def test_example_server_tracks_logged_update_errors
    recent_errors = Example::Server::RecentErrorLog.new
    error = RuntimeError.new("broken module")

    refute(recent_errors.include?(error))
    recent_errors.remember(error)
    assert(recent_errors.include?(error))
    recent_errors.clear
    refute(recent_errors.include?(error))
  end

  def test_example_server_suppresses_recent_logged_update_errors
    recent_errors = Example::Server::RecentErrorLog.new
    error = RuntimeError.new("broken module")

    recent_errors.remember(error, logged_at: 10.0)

    assert(recent_errors.recent?(RuntimeError.new("broken module"), now: 11.0))
    refute(recent_errors.recent?(RuntimeError.new("broken module"), now: 13.0))
  end

  def test_example_server_logs_repeated_errors_after_interval
    recent_errors = Example::Server::RecentErrorLog.new
    error = RuntimeError.new("broken module")

    recent_errors.remember(error, logged_at: -Example::Server::RecentErrorLog::DEFAULT_REPEAT_INTERVAL)

    _stdout, stderr = capture_io { recent_errors.warn_unless_recent(RuntimeError.new("broken module"), "formatted error") }

    assert_equal("formatted error\n", stderr)
  end

  def test_example_server_does_not_suppress_repeated_module_resolution_errors
    recent_errors = Example::Server::RecentErrorLog.new
    error =
      Klenod::Build::ResolveError.new(
        nil,
        unresolved_path: "components/Missing.haml",
        reason: :not_found,
        requested_specifier: "/components/Missing.haml",
        suggestions: []
      )

    recent_errors.remember(error)

    _stdout, stderr = capture_io { recent_errors.warn_unless_recent(error, "formatted error") }

    assert_equal("formatted error\n", stderr)
  end

  def test_example_app_renders_route_handler_response
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, headers, body = entry.call(request("/api/status?via=test"), context)

    assert_equal(200, status)
    assert_equal("application/json; charset=utf-8", headers.fetch("content-type"))
    assert_equal(
      {
        "status" => "ok",
        "service" => "klenod",
        "method" => "GET",
        "path" => "/api/status",
        "query" => {"via" => "test"}
      },
      JSON.parse(body.join)
    )
  end

  def test_example_app_dispatches_hybrid_route_by_accept_header
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    html_status, html_headers, html_body =
      entry.call(HeaderRequest["GET", "/demo/hybrid", HeaderList.new([["Accept", "text/html"]])], context)
    json_status, json_headers, json_body =
      entry.call(HeaderRequest["GET", "/demo/hybrid", HeaderList.new([["Accept", "application/json"]])], context)

    assert_equal(200, html_status)
    assert_equal("text/html; charset=utf-8", html_headers.fetch("content-type"))
    assert_includes(html_body.join, "Hybrid page and route handler")

    assert_equal(200, json_status)
    assert_equal("application/json; charset=utf-8", json_headers.fetch("content-type"))
    assert_equal("Accept", json_headers.fetch("vary"))
    assert_equal({"type" => "hybrid", "path" => "/demo/hybrid", "request" => "api"}, JSON.parse(json_body.join))
  end

  def test_example_app_negotiates_markdown_without_layout_or_assets
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    request = EarlyHintsRequest.new("GET", "/docs/getting-started", HeaderList.new([["Accept", "text/markdown"]]))

    status, headers, body = entry.call(request, context)
    markdown = body.join

    assert_equal(200, status)
    assert_equal("text/markdown; charset=utf-8", headers.fetch("content-type"))
    assert_equal("Cookie, Accept", headers.fetch("vary"))
    refute_includes(headers, "link")
    assert_empty(request.interim_responses)
    assert(markdown.start_with?("# Getting Started\n"))
    assert_includes(markdown, "# Getting Started")
    assert_includes(markdown, "## Create A Context")
    assert_includes(markdown, "```ruby")
    assert_includes(markdown, "bundle exec klenod build")
    refute_includes(markdown, "<!doctype html>")
    refute_includes(markdown, "Documentation\nOverview")
    refute_includes(markdown, "ThemeSwitcher")
  end

  def test_example_app_renders_homepage_as_markdown
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    headers = HeaderList.new([["Accept", "text/markdown"]])

    status, response_headers, body = entry.call(HeaderRequest["GET", "/", headers], context)
    markdown = body.join

    assert_equal(200, status)
    assert_equal("text/markdown; charset=utf-8", response_headers.fetch("content-type"))
    assert_includes(markdown, "# Build Ruby modules like a modern frontend graph.")
    assert_includes(markdown, "```ruby")
    assert_includes(markdown, 'Card = import("./Card.haml")')
    assert_includes(markdown, "## Imports define the graph")
    assert_includes(markdown, "## Build your first Klenod-app.")
    refute_includes(markdown, "MIT License")
  end

  def test_example_app_can_render_html_after_markdown
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    entry.call(HeaderRequest["GET", "/docs/getting-started", HeaderList.new([["Accept", "text/markdown"]])], context)
    status, headers, body = entry.call(HeaderRequest["GET", "/docs/getting-started", HeaderList.new([["Accept", "text/html"]])], context)

    assert_equal(200, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert_equal("Cookie, Accept", headers.fetch("vary"))
    assert_includes(body.join, "<!doctype html>")
    assert_includes(body.join, ">Docs</p>")
  end

  def test_example_app_renders_hybrid_page_as_markdown
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    status, headers, body =
      entry.call(HeaderRequest["GET", "/demo/hybrid", HeaderList.new([["Accept", "text/markdown"]])], context)

    assert_equal(200, status)
    assert_equal("text/markdown; charset=utf-8", headers.fetch("content-type"))
    assert_includes(body.join, "Hybrid page and route handler")
  end

  def test_example_app_returns_not_acceptable_for_unsupported_page_representation
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    status, headers, body =
      entry.call(HeaderRequest["GET", "/docs", HeaderList.new([["Accept", "application/pdf"]])], context)

    assert_equal(406, status)
    assert_equal("text/plain; charset=utf-8", headers.fetch("content-type"))
    assert_equal("Accept", headers.fetch("vary"))
    assert_includes(body.join, "text/html")
    assert_includes(body.join, "text/markdown")
  end

  def test_example_app_renders_localized_not_found_and_error_pages_as_markdown
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    markdown_headers = HeaderList.new([["Accept", "text/markdown"]])

    localized_status, localized_headers, localized_body =
      entry.call(HeaderRequest["GET", "/sv/demo/markdown", markdown_headers], context)
    missing_status, missing_headers, missing_body =
      entry.call(HeaderRequest["GET", "/demo/missing", markdown_headers], context)
    error_status = error_headers = error_body = nil
    _stdout, _stderr = capture_io do
      error_status, error_headers, error_body =
        entry.call(HeaderRequest["GET", "/demo/error", markdown_headers], context)
    end

    assert_equal(200, localized_status)
    assert_equal("text/markdown; charset=utf-8", localized_headers.fetch("content-type"))
    assert_includes(localized_body.join, "](/sv/demo/markdown)")
    assert_equal(404, missing_status)
    assert_equal("text/markdown; charset=utf-8", missing_headers.fetch("content-type"))
    assert_includes(missing_body.join, "Page not found")
    assert_equal(500, error_status)
    assert_equal("text/markdown; charset=utf-8", error_headers.fetch("content-type"))
    assert_includes(error_body.join, "Something went wrong")
  end

  def test_example_app_dispatches_hybrid_route_non_page_methods_to_handler
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    status, headers, body =
      entry.call(HeaderRequest["OPTIONS", "/demo/hybrid", HeaderList.new([["Accept", "text/html"]])], context)

    assert_equal(200, status)
    assert_equal("application/json; charset=utf-8", headers.fetch("content-type"))
    assert_equal({"type" => "hybrid", "path" => "/demo/hybrid", "method" => "OPTIONS"}, JSON.parse(body.join))
  end

  def test_example_request_copies_protocol_style_headers
    headers = HeaderList.new([["Accept", "application/json"]])
    request = Example::Framework::Request.from(HeaderRequest["GET", "/api/status", headers])

    assert_equal({"accept" => "application/json"}, request.headers)
  end

  def test_example_request_queries_the_selected_representation
    request = Example::Framework::Request.from(Request["GET", "/docs"]).with(representation: :markdown)

    assert(request.representation?(:markdown))
    refute(request.representation?(:html))
  end

  def test_example_request_parses_nested_query_params
    request =
      Example::Framework::Request.from(
        Request[
          "GET",
          "/demo/forms?tag=ruby&tag=klenod&user[name]=Andreas&filters[]=fresh&filters[]=smoked&items[][name]=Coffee&items[][name]=Tea"
        ]
      )

    assert_equal(
      {
        "tag" => ["ruby", "klenod"],
        "user" => {"name" => "Andreas"},
        "filters" => ["fresh", "smoked"],
        "items" => [
          {"name" => "Coffee"},
          {"name" => "Tea"}
        ]
      },
      request.query
    )
  end

  def test_example_request_parses_nested_form_params
    body = "order[customer][name]=Andreas&order[items][]=coffee&order[items][]=tea"
    request = Example::Framework::Request.from(BodyRequest["POST", "/demo/forms/submit", HeaderList.new([]), body])

    assert_equal(
      {
        "order" => {
          "customer" => {"name" => "Andreas"},
          "items" => ["coffee", "tea"]
        }
      },
      request.form
    )
  end

  def test_example_translator_uses_fiber_local_request_context
    translations = {
      "en-US" => {"title" => "Hello"},
      "sv-SE" => {"title" => "Hej"}
    }
    translator = translator(translations)
    english = localized_request(locale: "en")
    swedish = localized_request(locale: "sv")

    Example::Framework::Context.with(request: english) do
      other = Fiber.new do
        Example::Framework::Context.with(request: swedish) do
          translator.t(:title)
        end
      end

      assert_equal("Hej", other.resume)
      assert_equal("Hello", translator.t(:title))
    end
  end

  def test_example_translator_supports_an_explicit_default_locale
    translations = {
      "en-US" => {"title" => "Hello"},
      "sv-SE" => {"title" => "Hej"}
    }
    translator = translator(translations, default_locale: "sv-SE")

    assert_equal("sv-SE", translator.lang)
    assert_equal("Hej", translator.t(:title))
  end

  def test_example_translator_interpolates_values_and_pluralizes_counts
    translations = {
      "en-US" => {
        "greeting" => "Hello %{name}",
        "items" => {
          "zero" => "No items",
          "one" => "One item",
          "other" => "%{count} items"
        }
      }
    }
    translator = translator(translations)

    assert_equal("Hello Andreas", translator.t(:greeting, name: "Andreas"))
    assert_equal("No items", translator.t(:items, count: 0))
    assert_equal("One item", translator.t(:items, count: 1))
    assert_equal("3 items", translator.t(:items, count: 3))
  end

  def test_example_translator_warns_once_for_missing_interpolation_values
    translations = {
      "en-US" => {
        "greeting" => "Hello %{name}"
      }
    }
    translator = translator(translations, source: "components/Greeting.haml")

    previous_no_color = ENV.delete("NO_COLOR")
    begin
      _stdout, stderr = capture_io do
        assert_equal("Hello %{name}", translator.t(:greeting))
        assert_equal("Hello %{name}", translator.t(:greeting))
      end
    ensure
      ENV["NO_COLOR"] = previous_no_color if previous_no_color
    end

    assert_equal(1, stderr.scan("Missing interpolation").length)
    assert_includes(stderr, "Missing interpolation :name for \"greeting\" in en-US in components/Greeting.haml")
    assert_includes(stderr, "\e[1;30;43m WARNING \e[0m")
  end

  def test_example_translator_warning_format_respects_no_color
    translator = translator({"en-US" => {}}, source: "components/Greeting.haml")

    with_env("NO_COLOR" => "1") do
      _stdout, stderr = capture_io { translator.t(:title) }

      assert_includes(stderr, "WARNING Missing translation \"title\"")
      refute_includes(stderr, "\e[")
    end
  end

  def test_example_localized_routes_use_default_locale_without_prefix
    routes = localized_routes

    assert_equal("/demo/assets", routes.localized_path("/demo/assets", locale: "en"))
    assert_equal("/demo/assets", routes.canonicalize_path("/demo/assets").path)
  end

  def test_example_localized_routes_translate_static_segments
    routes = localized_routes

    assert_equal("/sv/demo/assets", routes.localized_path("/demo/assets", locale: "sv"))
    assert_equal("/demo/assets", routes.canonicalize_path("/sv/demo/assets").path)
  end

  def test_example_h_localizes_local_anchor_hrefs
    request = localized_request(locale: "sv")

    Example::Framework::Context.with(request: request, routes: localized_routes) do
      html = Example::Framework::H.render(Example::Framework::H[:a, "Assets", href: "/demo/assets"])

      assert_includes(html, %(href="/sv/demo/assets"))
    end
  end

  def test_example_h_uses_hreflang_for_local_anchor_hrefs
    request = localized_request(locale: "en")

    Example::Framework::Context.with(request: request, routes: localized_routes) do
      html = Example::Framework::H.render(Example::Framework::H[:a, "Assets", href: "/demo/assets?from=docs#top", hreflang: "sv"])

      assert_includes(html, %(href="/sv/demo/assets?from=docs#top"))
      assert_includes(html, %(hreflang="sv"))
    end
  end

  def test_example_h_canonicalizes_already_localized_anchor_hrefs
    request = localized_request(locale: "sv")

    Example::Framework::Context.with(request: request, routes: localized_routes) do
      html = Example::Framework::H.render(Example::Framework::H[:a, "Assets", href: "/sv/demo/assets"])

      assert_includes(html, %(href="/sv/demo/assets"))
      refute_includes(html, "/sv/sv/")
    end
  end

  def test_example_h_keeps_dynamic_anchor_segments_when_localizing
    request = localized_request(locale: "sv")

    Example::Framework::Context.with(request: request, routes: localized_routes) do
      html = Example::Framework::H.render(Example::Framework::H[:a, "Blog post", href: "/demo/blog/shop"])

      assert_includes(html, %(href="/sv/demo/blogg/shop"))
      refute_includes(html, "/sv/demo/blogg/butik")
    end
  end

  def test_example_h_leaves_non_app_anchor_hrefs_unchanged
    request = localized_request(locale: "sv")

    Example::Framework::Context.with(request: request, routes: localized_routes) do
      assert_includes(Example::Framework::H.render(Example::Framework::H[:a, "External", href: "https://example.com/demo/assets"]), %(href="https://example.com/demo/assets"))
      assert_includes(Example::Framework::H.render(Example::Framework::H[:a, "Protocol relative", href: "//example.com/demo/assets"]), %(href="//example.com/demo/assets"))
      assert_includes(Example::Framework::H.render(Example::Framework::H[:a, "Mail", href: "mailto:hello@example.com"]), %(href="mailto:hello@example.com"))
      assert_includes(Example::Framework::H.render(Example::Framework::H[:a, "Fragment", href: "#intro"]), %(href="#intro"))
      assert_includes(Example::Framework::H.render(Example::Framework::H[:a, "Asset", href: "/.assets/app.css"]), %(href="/.assets/app.css"))
    end
  end

  def test_example_localized_routes_use_same_language_fallback
    routes = localized_routes
    localized = routes.canonicalize_path("/sv-SE/demo/assets")

    assert_equal("/sv-SE/demo/assets", routes.localized_path("/demo/assets", locale: "sv-SE"))
    assert_equal("/demo/assets", localized.path)
    assert_equal("sv-SE", localized.locale)
    assert_equal("sv", localized.route_locale)
  end

  def test_example_localized_routes_fall_back_to_canonical_missing_segments
    routes = localized_routes(translations: {"en" => {"segments" => {}}, "sv" => {"segments" => {"demo" => "demo"}}})

    assert_equal("/sv/demo/assets", routes.localized_path("/demo/assets", locale: "sv"))
    assert_equal("/demo/assets", routes.canonicalize_path("/sv/demo/assets").path)
  end

  def test_example_localized_routes_do_not_translate_dynamic_segments
    routes = localized_routes

    assert_equal("/sv/demo/blogg/tillgangar", routes.localized_path("/demo/blog/[slug]", locale: "sv", slug: "tillgangar"))
    assert_equal("/sv/demo/blogg/shop", routes.localized_href("/demo/blog/shop", locale: "sv"))
    assert_equal("/demo/blog/tillgangar", routes.canonicalize_path("/sv/demo/blogg/tillgangar").path)
  end

  def test_example_localized_routes_encode_param_segments
    routes = localized_routes

    assert_equal("/sv/demo/blogg/a%20b%2Fc", routes.localized_path("/demo/blog/[slug]", locale: "sv", slug: "a b/c"))
    assert_equal("/sv/demo/blogg/100%25", routes.localized_path("/demo/blog/[slug]", locale: "sv", slug: "100%"))
    assert_equal("/sv/demo/blogg/caf%C3%A9", routes.localized_path("/demo/blog/[slug]", locale: "sv", slug: "café"))
    assert_equal("/sv/demo/blogg/a+b:c@d", routes.localized_path("/demo/blog/[slug]", locale: "sv", slug: "a+b:c@d"))
    assert_equal("/sv/demo/butik/sale%2Fred/blue", routes.localized_path("/demo/shop/[[...filters]]", locale: "sv", filters: ["sale/red", "blue"]))
  end

  def test_example_localized_routes_round_trip_encoded_segments
    routes = localized_routes

    assert_equal("/demo/blog/a%20b%2Fc", routes.canonicalize_path("/sv/demo/blogg/a%20b%2Fc").path)
    assert_equal("/sv/demo/blogg/a%20b%2Fc", routes.localized_href("/demo/blog/a%20b%2Fc", locale: "sv"))
    assert_equal("/sv/demo/blogg/caf%C3%A9", routes.localized_href("/demo/blog/café", locale: "sv"))
    assert_equal("/sv/missing%20page", routes.localized_href("/missing%20page", locale: "sv"))
  end

  def test_example_localized_routes_match_non_ascii_translated_segments
    routes = localized_routes(translations: {"en" => {"segments" => {}}, "sv" => {"segments" => {"assets" => "tillgångar"}}})

    assert_equal("/sv/demo/tillg%C3%A5ngar", routes.localized_path("/demo/assets", locale: "sv"))
    assert_equal("/demo/assets", routes.canonicalize_path("/sv/demo/tillg%C3%A5ngar").path)
    assert_equal("/sv/demo/tillg%C3%A5ngar", routes.localized_href("/demo/assets", locale: "sv"))
  end

  def test_example_localized_routes_leave_malformed_paths_unchanged
    routes = localized_routes

    ["/sv/demo/%zz", "/demo/blog/100%", "/sv/demo/blogg/%E9"].each do |path|
      assert_equal(path, routes.canonicalize_path(path).path)
      assert_equal(path, routes.localized_href(path, locale: "sv"))
    end
  end

  def test_example_localized_routes_keep_unknown_locale_prefixes
    routes = localized_routes
    localized = routes.canonicalize_path("/fr/demo/tillgangar")

    assert_equal("/fr/demo/tillgangar", localized.path)
    assert_equal("en", localized.locale)
    assert_equal("/sv/missing", routes.localized_href("/sv/missing", locale: "sv"))
  end

  def test_example_localized_routes_ignore_headers_without_locale_prefix
    routes = localized_routes
    localized = routes.canonicalize_path("/demo/assets")

    assert_equal("/demo/assets", localized.path)
    assert_equal("en", localized.locale)
    assert_equal("en", localized.route_locale)
  end

  def test_example_translator_warning_history_is_local_to_each_translator
    translations = {
      "en-US" => {"title" => "Hello"},
      "sv-SE" => {}
    }
    request = localized_request(locale: "sv")
    first = translator(translations, source: "components/Greeting.haml")
    second = translator(translations, source: "components/Greeting.haml")

    _stdout, stderr = capture_io do
      Example::Framework::Context.with(request: request) do
        assert_equal("Hello", first.t(:title))
        assert_equal("Hello", first.t(:title))
        assert_equal("Hello", second.t(:title))
      end
    end

    assert_equal(2, stderr.scan("Missing translation").length)
    assert_includes(stderr, "Missing translation \"title\" for sv-SE in components/Greeting.haml; falling back to en-US")
  end

  def test_example_app_stores_form_values_in_encrypted_session_cookie
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, response_headers, body = entry.call(BodyRequest["GET", "/demo/forms", HeaderList.new([]), nil], context)
    html = body.join

    assert_equal(200, status)
    assert_equal("text/html; charset=utf-8", response_headers.fetch("content-type"))
    assert_includes(html, "Session-backed form")

    cookie = response_headers.fetch("set-cookie").split(";", 2).fetch(0)
    csrf_token = csrf_token_from(html)
    headers = HeaderList.new([
      ["Content-Type", "application/x-www-form-urlencoded"],
      ["Cookie", cookie]
    ])
    form = URI.encode_www_form("csrf_token" => csrf_token, "name" => "Andreas")
    status, response_headers, body = entry.call(BodyRequest["POST", "/demo/forms/submit", headers, form], context)

    assert_equal(302, status)
    assert_equal("/demo/forms", response_headers.fetch("location"))
    assert_empty(body)

    cookie = response_headers.fetch("set-cookie").split(";", 2).fetch(0)
    status, headers, body = entry.call(BodyRequest["GET", "/demo/forms", HeaderList.new([["Cookie", cookie]]), nil], context)
    html = body.join

    assert_equal(200, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert_includes(html, "Session-backed form")
    assert_includes(html, "Welcome back, Andreas.")
    assert_includes(html, "Clear session")

    csrf_token = csrf_token_from(html)
    headers = HeaderList.new([
      ["Content-Type", "application/x-www-form-urlencoded"],
      ["Cookie", cookie]
    ])
    form = URI.encode_www_form("csrf_token" => csrf_token)
    status, response_headers, body = entry.call(BodyRequest["POST", "/demo/forms/clear", headers, form], context)

    assert_equal(302, status)
    assert_equal("/demo/forms", response_headers.fetch("location"))
    assert_includes(response_headers.fetch("set-cookie"), "#{Example::Framework::SESSION_COOKIE}=")
    assert_includes(response_headers.fetch("set-cookie"), "Max-Age=0")
    assert_empty(body)

    expired_cookie = response_headers.fetch("set-cookie").split(";", 2).fetch(0)
    status, headers, body = entry.call(BodyRequest["GET", "/demo/forms", HeaderList.new([["Cookie", expired_cookie]]), nil], context)
    html = body.join

    assert_equal(200, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert_includes(html, "Submit the form to store your name in an encrypted session cookie.")
    refute_includes(html, "Welcome back, Andreas.")
  end

  def test_example_app_localizes_form_actions_and_redirects
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, response_headers, body = entry.call(BodyRequest["GET", "/sv/demo/formular", HeaderList.new([]), nil], context)
    html = body.join

    assert_equal(200, status)
    assert_includes(html, "action=\"/sv/demo/formular/submit\"")

    cookie = response_headers.fetch("set-cookie").split(";", 2).fetch(0)
    csrf_token = csrf_token_from(html)
    headers = HeaderList.new([
      ["Content-Type", "application/x-www-form-urlencoded"],
      ["Cookie", cookie]
    ])
    form = URI.encode_www_form("csrf_token" => csrf_token, "name" => "Andreas")
    status, response_headers, body = entry.call(BodyRequest["POST", "/sv/demo/formular/submit", headers, form], context)

    assert_equal(302, status)
    assert_equal("/sv/demo/formular", response_headers.fetch("location"))
    assert_empty(body)
  end

  def test_example_app_rejects_invalid_csrf_tokens
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    _status, response_headers, _body = entry.call(BodyRequest["GET", "/demo/forms", HeaderList.new([]), nil], context)
    cookie = response_headers.fetch("set-cookie").split(";", 2).fetch(0)
    headers = HeaderList.new([
      ["Content-Type", "application/x-www-form-urlencoded"],
      ["Cookie", cookie]
    ])
    form = URI.encode_www_form("csrf_token" => "nope", "name" => "Andreas")
    status, headers, body = entry.call(BodyRequest["POST", "/demo/forms/submit", headers, form], context)

    assert_equal(403, status)
    assert_equal("text/plain; charset=utf-8", headers.fetch("content-type"))
    assert_equal("Invalid CSRF token\n", body.join)
  end

  def test_example_request_closes_readable_bodies_after_parsing_forms
    body = ReadableBody.new("name=And", "reas")
    request = Example::Framework::Request.from(BodyRequest["POST", "/demo/forms/submit", HeaderList.new([]), body])

    assert_equal({"name" => "Andreas"}, request.form)
    assert_equal(true, body.closed)
  end

  def test_example_app_renders_redirect_response
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, headers, body = entry.call(request("/api/redirect"), context)

    assert_equal(302, status)
    assert_equal("/", headers.fetch("location"))
    assert_empty(body)
  end

  def test_example_app_sets_theme_cookie
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    form = URI.encode_www_form("_method" => "put", "value" => "dark", "return_to" => "/docs")
    status, headers, body = entry.call(BodyRequest["POST", "/api/theme", HeaderList.new([]), form], context)

    assert_equal(302, status)
    assert_equal("/docs", headers.fetch("location"))
    assert_includes(headers.fetch("set-cookie"), "#{Example::Framework::THEME_COOKIE}=dark")
    assert_includes(headers.fetch("set-cookie"), "SameSite=Lax")
    refute_includes(headers.fetch("set-cookie"), "HttpOnly")
    assert_empty(body)
  end

  def test_example_app_deletes_theme_cookie_for_system_theme
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    form = URI.encode_www_form("_method" => "put", "value" => "system", "return_to" => "/demo")
    status, headers, body = entry.call(BodyRequest["POST", "/api/theme", HeaderList.new([]), form], context)

    assert_equal(302, status)
    assert_equal("/demo", headers.fetch("location"))
    assert_includes(headers.fetch("set-cookie"), "#{Example::Framework::THEME_COOKIE}=")
    assert_includes(headers.fetch("set-cookie"), "Max-Age=0")
    refute_includes(headers.fetch("set-cookie"), "HttpOnly")
    assert_empty(body)
  end

  def test_example_app_sanitizes_theme_return_to
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    form = URI.encode_www_form("_method" => "put", "value" => "dark", "return_to" => "//example.com")
    status, headers, _body = entry.call(BodyRequest["POST", "/api/theme", HeaderList.new([]), form], context)

    assert_equal(302, status)
    assert_equal("/", headers.fetch("location"))
  end

  def test_example_app_passes_route_params_to_handler_request
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, headers, body = entry.call(request("/api/posts/hello-world"), context)

    assert_equal(200, status)
    assert_equal("application/json; charset=utf-8", headers.fetch("content-type"))
    assert_equal(
      {
        "slug" => "hello-world",
        "path" => "/api/posts/hello-world"
      },
      JSON.parse(body.join)
    )
  end

  def test_example_app_passes_decoded_route_params_through_localized_paths
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))

    {
      "/api/posts/a%20b%2Fc" => "a b/c",
      "/sv/api/posts/caf%C3%A9" => "café",
      "/sv/api/posts/100%25" => "100%"
    }.each do |path, slug|
      status, _headers, body = entry.call(request(path), context)

      assert_equal(200, status, path)
      assert_equal(slug, JSON.parse(body.join).fetch("slug"), path)
    end
  end

  def test_example_app_emits_gallery_image_variants
    config = example_config
    context = config.context
    entry = context.entry(config.entrypoints.fetch(0))
    status, _headers, body = entry.call(request("/demo/assets"), context)
    html = body.join

    assert_equal(200, status)
    assert_includes(html, "srcset=")
    assert(context.assets_for("routes/demo/assets/coffee.jpg").any? { |asset| asset.metadata[:type] == :image_variant })
    assert(context.assets_for("routes/demo/assets/sailing-boat.jpg").any? { |asset| asset.metadata[:type] == :image_variant })
    assert(context.assets_for("routes/demo/assets/vegetables.jpg").any? { |asset| asset.metadata[:type] == :image_variant })
  end

  def test_example_app_builds_and_loads_runtime_bundle
    config = example_config

    Dir.mktmpdir do |dir|
      output = "#{dir}/klenod.bundle"
      assets_dir = "#{dir}/public"
      context = config.context
      bundle = context.build(entrypoints: config.entrypoints, output: output, assets_dir: assets_dir)
      loaded = Klenod::Runtime.load_bundle(output, source_root: "/app/src")
      page = loaded.exports(config.entrypoints.fetch(0))
      status, _headers, body = with_env("RACK_ENV" => "production") { page.call(nil, loaded) }

      assert_equal(200, status)
      assert_includes(body.join, "<main")
      refute_includes(navigation_html(body.join), "href=\"/demo\"")
      assert_equal("/app/src/entrypoint.rb", page.module_path)
      assert_equal(bundle.assets.keys.sort, loaded.assets.keys.sort)
      loaded.each_asset do |asset|
        disk_path = File.join(assets_dir, asset.output_path.delete_prefix("/"))

        assert(File.exist?(disk_path), "Expected #{disk_path} to exist")
      end
    end
  end

  def test_example_app_build_joins_route_css_into_chunks
    config = with_env("KLENOD_EXAMPLE_FAKE_GOOGLE_FONTS" => "1") { Example::WebConfig.build_config(mode: :build) }

    Dir.mktmpdir do |dir|
      output = "#{dir}/klenod.bundle"
      groups = config.chunk_options.fetch(:asset_groups)
      config.context.build(entrypoints: config.entrypoints, output: output, assets_dir: "#{dir}/public", **config.chunk_options)
      loaded = Klenod::Runtime.load_bundle(output, source_root: "/app/src")
      page = loaded.exports(config.entrypoints.fetch(0))
      status, _headers, body = with_env("RACK_ENV" => "production") { page.call(request("/docs"), loaded) }
      stylesheets = head_html(body.join).scan(/<link[^>]+rel="stylesheet"[^>]*>/)

      assert_equal(200, status)
      assert(stylesheets.any? { it.include?("/chunk.") }, "Expected the page to load a CSS chunk")

      groups.each do |group|
        unchunked = loaded.assets_for_module(group, type: :css, chunked: false).map(&:output_path)
        chunked = loaded.assets_for_module(group, type: :css)
        served = chunked.flat_map { |asset| asset.metadata.fetch(:members) { [asset.output_path] } }

        assert_operator(chunked.length, :<=, unchunked.length)
        assert_equal(unchunked, served & unchunked, "Expected chunks to keep the CSS order of #{group.last}")
        chunked.select { it.metadata[:type] == :css_chunk }.each do |chunk|
          bytes = File.binread(File.join(dir, "public", chunk.output_path.delete_prefix("/")))
          members = chunk.metadata.fetch(:members).map { File.binread(File.join(dir, "public", it.delete_prefix("/"))).chomp }

          assert_equal(members.join("\n"), bytes)
        end
      end
    end
  end

  private

  def navigation_html(html)
    html[/<nav\b.*?<\/nav>/m] || flunk("Expected rendered navigation")
  end

  def head_html(html)
    html[/<head\b.*?<\/head>/m] || flunk("Expected rendered document head")
  end

  def translator(translations, source: nil, default_locale: Example::Framework::Translator::DEFAULT_LOCALE)
    owner = TranslationOwner.new(source) if source
    Example::Framework::Translator.new(owner, translations:, default_locale:)
  end

  def example_config
    with_env("KLENOD_EXAMPLE_FAKE_GOOGLE_FONTS" => "1") do
      Example::WebConfig.build_config(mode: :development)
    end
  end

  def example_command(command)
    Open3.capture3(
      {
        "CI" => "1",
        "NO_COLOR" => "1",
        "KLENOD_EXAMPLE_FAKE_GOOGLE_FONTS" => "1"
      },
      RbConfig.ruby,
      command,
      chdir: __dir__
    )
  end

  def with_env(values)
    previous = values.to_h { |key, value| [key, ENV[key]] }
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each do |key, value|
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end

  def request(path, method: "GET")
    Request[method, path]
  end

  def localized_request(locale:, path: "/")
    localized = Example::Framework::LocalizedRoutes::LocalizedPath.new(path, path, locale, locale)
    Example::Framework::Request.from(Request["GET", path], localized: localized)
  end

  def localized_routes(translations: nil)
    route = Data.define(:match_parts)
    Example::Framework::LocalizedRoutes.new(
      routes: [
        route.new([[:static, "demo", nil], [:static, "assets", nil]]),
        route.new([[:static, "demo", nil], [:static, "blog", nil], [:dynamic, nil, "slug"]]),
        route.new([[:static, "demo", nil], [:static, "shop", nil], [:optional_catch_all, nil, "filters"]])
      ],
      translations: translations || {
        "en" => {"segments" => {"demo" => "demo", "assets" => "assets", "blog" => "blog", "shop" => "shop"}},
        "sv" => {"segments" => {"demo" => "demo", "assets" => "assets", "blog" => "blogg", "shop" => "butik"}}
      },
      default_locale: "en"
    )
  end

  def csrf_token_from(html)
    html.match(/<input[^>]*name="csrf_token"[^>]*value="([^"]+)"/)[1]
  end

  def stylesheet_paths(html)
    html.scan(%r{<link rel="stylesheet" href="([^"]+)"}).flatten
  end

  def stylesheet_indexes(html)
    html.scan(%r{<link rel="stylesheet" href="[^"]+" data-index="(\d+)"}).flatten.map(&:to_i)
  end

  def module_script_paths(html)
    html.scan(%r{<script type="module" src="([^"]+)"}).flatten
  end

  def module_script_indexes(html)
    html.scan(%r{<script type="module" src="[^"]+" data-index="(\d+)"}).flatten.map(&:to_i)
  end

  def assert_stylesheet_indexes_present(html)
    paths = stylesheet_paths(html)
    indexes = stylesheet_indexes(html)

    assert_equal(paths.length, indexes.length)
    assert_equal(indexes.sort, indexes)
  end

  def assert_module_script_indexes_present(html)
    paths = module_script_paths(html)
    indexes = module_script_indexes(html)

    assert_equal(paths.length, indexes.length)
    assert_equal(indexes.sort, indexes)
  end

  def assert_stylesheet_paths_unique(paths)
    assert_equal(paths.uniq, paths)
  end

  def assert_linked_stylesheets_do_not_import_linked_stylesheets(context, paths)
    paths.each do |path|
      css = context.assets.values.find { it.url == path }.bytes
      imported_linked_paths = paths.reject { |linked_path| linked_path == path }.select { |linked_path| css.include?(linked_path) }

      assert_equal([], imported_linked_paths, "Expected #{path} not to import linked stylesheets")
    end
  end

  def assert_stylesheet_order(paths, *names)
    indexes =
      names.map do |name|
        paths.find_index { |path| path.include?(name) } || flunk("Missing stylesheet #{name} in #{paths.inspect}")
      end

    assert_equal(indexes.sort, indexes, "Expected #{names.inspect} to appear in order")
  end

  def assert_route_includes(entry, context, path, text)
    status, headers, body = entry.call(request(path), context)

    assert_equal(200, status)
    assert_equal("text/html; charset=utf-8", headers.fetch("content-type"))
    assert_includes(body.join, text)
  end
end
