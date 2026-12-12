# frozen_string_literal: true

require_relative "test_support"

class Klenod::Build::Plugins::HamlPlugin::EvaluationTest < Klenod::Build::Plugins::HamlPlugin::TestSupport
  module FirstRefinement
    refine String do
      def haml_label
        "first: #{self}"
      end

      def haml_title
        upcase
      end
    end
  end

  module SecondRefinement
    refine String do
      def haml_label
        "second: #{self}"
      end
    end
  end

  def test_haml_generates_configured_component_class
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p("#{dir}/pages")
      File.write("#{dir}/pages/hello-world.haml", "%h1 Hello\n")

      plugin =
        Klenod::Build::Plugins::HamlPlugin.new(
          component_base_class: "#{self.class.name}::FakeFramework::ComponentBase",
          factory: "#{self.class.name}::FakeFramework::H"
        )
      context = Klenod::Build::Context.new(source_dir: dir, plugins: [plugin])
      record = context.evaluate("pages/hello-world.haml")
      exports = context.graph.mods.fetch(record.id).const_get(:Exports)

      assert_operator(exports::Default, :<, FakeFramework::ComponentBase)
      assert_equal([:h1, "Hello"], exports::Default.new.render)
      assert_equal(exports::Default::ClassNames, exports::ClassNames)
      assert_equal(exports::Default::Translations, exports::Translations)
    end
  end

  def test_haml_activates_refinements_in_order_in_development_and_bundles
    first_path = "#{self.class.name}::FirstRefinement"
    second_path = "::#{self.class.name}::SecondRefinement"
    refinements = [first_path, second_path]
    plugin = haml_plugin(refinements: refinements)
    first_path.replace("MissingRefinement")
    refinements.clear

    entry = "pages/page.haml"
    evaluate_haml(
      {
        entry => <<~HAML
          :ruby
            Title = "hello".haml_title

            def label
              Title.haml_label
            end

          %h1= label
          %p= "world".haml_label
        HAML
      },
      plugin: plugin
    ) do |dir, context, record, exports|
      using_lines = record.transformed_source.lines.map(&:strip).grep(/\Ausing\(/)
      assert_equal(["using(#{self.class.name}::FirstRefinement)", "using(#{second_path})"], using_lines)
      expected = [[:h1, "second: HELLO"], [:p, "second: world"]]
      assert_equal(expected, exports::Default.new.render)

      output = File.join(dir, "bundle.mpk")
      context.build(entrypoints: [entry], output: output)
      assert_equal(expected, Klenod::Runtime.load_bundle(output).exports(entry)::Default.new.render)
    end

    evaluate_haml({entry => "= 'world'.haml_label\n"}) do |_dir, _context, _record, exports|
      error = assert_raises(NoMethodError) { exports::Default.new.render }
      assert_equal(:haml_label, error.name)
    end
  end

  def test_haml_resolves_refinements_only_at_evaluation
    plugin = haml_plugin(refinements: ["::KlenodMissingHamlRefinement"])
    entry = "pages/page.haml"
    with_haml_context({entry => "%h1 Hello\n"}, plugin: plugin) do |dir, context|
      output = File.join(dir, "bundle.mpk")
      context.build(entrypoints: [entry], output: output)

      error = assert_raises(NameError) { Klenod::Runtime.load_bundle(output).exports(entry) }
      assert_equal(:KlenodMissingHamlRefinement, error.name)
    end
  end

  def test_haml_refinements_preserve_render_error_locations
    plugin = haml_plugin(refinements: ["#{self.class.name}::FirstRefinement"])
    entry = "pages/page.haml"
    evaluate_haml({entry => "%h1 Hello\n= raise 'boom'\n"}, plugin: plugin) do |dir, context, record, exports|
      error = assert_raises(RuntimeError) { exports::Default.new.render }
      Klenod::Runtime::BacktraceRewriter.new({entry => context.graph.mods.fetch(record.id)}).rewrite_exception(error)

      assert_match(/\A#{Regexp.escape(File.join(dir, entry))}:2:in /, error.backtrace.fetch(0))
    end
  end

  def test_haml_generates_configured_i18n_constant
    plugin = haml_plugin(i18n: {class: "#{self.class.name}::FakeFramework::I18n"})

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %h1= I18n.owner.name
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      assert_instance_of(FakeFramework::I18n, exports::Default::I18n)
      assert_equal(exports::Default, exports::Default::I18n.owner)
      assert_equal([:h1, exports::Default.name], exports::Default.new.render)
      assert_includes(record.transformed_source, "I18n = #{self.class.name}::FakeFramework::I18n.new(self)")
    end
  end

  def test_haml_uses_configured_i18n_constant_name
    plugin =
      haml_plugin(
        i18n: {
          class: "#{self.class.name}::FakeFramework::I18n",
          constant: "TranslationsHelper"
        }
      )

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %h1= TranslationsHelper.owner.name
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, _record, exports|
      assert_instance_of(FakeFramework::I18n, exports::Default::TranslationsHelper)
      assert_equal([:h1, exports::Default.name], exports::Default.new.render)
    end
  end

  def test_haml_requires_i18n_class
    error = assert_raises(ArgumentError) do
      haml_plugin(i18n: {constant: "I18n"})
    end

    assert_equal("i18n[:class] must be configured", error.message)
  end

  def test_haml_requires_i18n_constant_to_be_simple_constant_name
    error = assert_raises(ArgumentError) do
      haml_plugin(
        i18n: {
          class: "#{self.class.name}::FakeFramework::I18n",
          constant: "Helpers::I18n"
        }
      )
    end

    assert_equal("i18n[:constant] must be a Ruby constant name", error.message)
  end

  def test_haml_transformer_renders_with_configured_factory
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %main{ class: "shell".upcase }
            %h1 Hello
            %p= "From Ruby"
        HAML
      }
    ) do |_dir, _context, record, exports|
      assert_equal([:main, [:h1, "Hello"], [:p, "From Ruby"], {class: "SHELL"}], exports::Default.new.render)
      assert_kind_of(Klenod::Runtime::SourceMap::SourceMap, record.source_map)
    end
  end

  def test_haml_transformer_can_cache_static_subtree_descriptors
    plugin = haml_plugin(cache_static_subtrees: true)

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %article
            %h1 Hello
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      first = exports::Default.new.render
      second = exports::Default.new.render

      assert_equal([:article, [:h1, "Hello"]], first)
      assert_same(first, second)
      assert_predicate(first, :frozen?)
      assert_predicate(first.fetch(1), :frozen?)
      assert_raises(FrozenError) { first << "mutated" }
      assert_includes(record.transformed_source, "STATIC_SUBTREE_0")
      assert_includes(record.transformed_source, "HamlHelper.freeze_static")
    end
  end

  def test_haml_transformer_caches_static_children_inside_dynamic_parent
    plugin = haml_plugin(cache_static_subtrees: true)

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %main
            %header
              %h1 Static
            %p= "Dynamic"
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      first = exports::Default.new.render
      second = exports::Default.new.render

      assert_equal([:main, [:header, [:h1, "Static"]], [:p, "Dynamic"]], first)
      assert_same(first.fetch(1), second.fetch(1))
      refute_same(first, second)
      assert_predicate(first.fetch(1), :frozen?)
      assert_includes(record.transformed_source, "STATIC_SUBTREE_0")
    end
  end

  def test_haml_transformer_does_not_cache_classed_or_dynamic_subtrees
    plugin = haml_plugin(cache_static_subtrees: true)

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def title
              "Hello"
            end

          %article
            %h1.title Heading
            %p= title
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      first = exports::Default.new.render
      second = exports::Default.new.render

      assert_equal([:article, [:h1, "Heading"], [:p, "Hello"]], first)
      refute_same(first, second)
      refute_includes(record.transformed_source, "STATIC_SUBTREE_")
    end
  end

  def test_haml_transformer_supports_dynamic_attribute_fragments
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def title
              "hello"
            end

          %p{ title: title.upcase } Hello
        HAML
      }
    ) do |_dir, _context, record, exports|
      assert_equal([:p, "Hello", {title: "HELLO"}], exports::Default.new.render)
      assert_includes(record.transformed_source, "title:")
      assert_includes(record.transformed_source, "title.upcase")
    end
  end

  def test_haml_transformer_supports_index_expressions_in_parenthesized_attributes
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def link
              {href: "/docs"}
            end

          %a(href=link[:href]) Docs
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:a, "Docs", {href: "/docs"}], exports::Default.new.render)
    end
  end

  def test_haml_transformer_uses_static_values_of_symbol_and_string_attribute_keys
    evaluate_haml(
      {
        "pages/page.haml" => <<~'HAML'
          :ruby
            def title
              "Docs"
            end

          %a{:href => "/docs", "data-id" => 7, :"aria-label" => title, "say\"hi" => 1, title:} Docs
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal(
        [:a, "Docs", {href: "/docs", data_id: 7, aria_label: "Docs", 'say"hi': 1, title: "Docs"}],
        exports::Default.new.render
      )
    end
  end

  def test_haml_transformer_closes_output_scripts_after_trailing_comments
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def title
              "hello"
            end

          %p= title.upcase # shout
          %p
            = title # quiet
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([[:p, "HELLO"], [:p, "hello"]], exports::Default.new.render)
    end
  end

  def test_haml_plugin_exposes_validated_variables
    plugin = haml_plugin(variables: {global: "@__props"})

    assert_equal({global: "@__props"}, plugin.variables)
    assert(plugin.variables.frozen?)
    assert_equal({}, haml_plugin.variables)
  end

  def test_haml_transformer_rewrites_configured_global_variables_to_props
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %h1= $title
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      assert_equal([:h1, "Hello"], exports::Default.new(title: "Hello").render)
      assert_includes(record.transformed_source, "(@__props)[:title]")
    end
  end

  def test_haml_transformer_rewrites_configured_variables_in_short_string_interpolation
    plugin = haml_plugin(
      component_base_class: "#{self.class.name}::FakeFramework::ComponentBase",
      variables: {global: "@__props", class: "@__props", instance: "@__state"}
    )

    evaluate_haml(
      {
        "pages/page.haml" => <<~'HAML'
          :ruby
            def initialize(**)
              super
              @__state = @__props
            end

          %p= "#$title #@@title #@title"
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      assert_equal([:p, "Hello Hello Hello"], exports::Default.new(title: "Hello").render)
      assert_includes(record.transformed_source, "\"\#{(@__props)[:title]} \#{(@__props)[:title]} \#{(@__state)[:title]}\"")
    end
  end

  def test_haml_transformer_rewrites_configured_global_splat_to_props
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %h1= $*.fetch(:title)
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      assert_equal([:h1, "Hello"], exports::Default.new(title: "Hello").render)
      assert_includes(record.transformed_source, "(@__props).fetch(:title)")
    end
  end

  def test_haml_transformer_destructures_props_with_a_hash_pattern
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "pages/page.haml" => <<~'HAML'
          - $* => title:, count:
          %p= "#{title} #{count}"
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      assert_equal([nil, [:p, "Hello 2"]], exports::Default.new(title: "Hello", count: 2).render)
      assert_includes(record.transformed_source, "(@__props) => title:, count:")
    end
  end

  def test_haml_transformer_uses_rewritten_source_for_dynamic_attribute_values
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %p{class: [:title, $active]} Hello
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, _exports|
      assert_includes(record.transformed_source, "[:title, (@__props)[:active]]")
    end
  end

  def test_haml_transformer_rewrites_configured_class_variables_to_context
    plugin = haml_plugin(
      component_base_class: "#{self.class.name}::FakeFramework::ComponentBase",
      variables: {class: "context"}
    )

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %h1= @@request.path
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, _exports|
      assert_includes(record.transformed_source, "(context)[:request].path")
    end
  end

  def test_haml_transformer_leaves_class_variables_unmodified_without_context_configuration
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            @@value = "ordinary class variable"

          %h1= @@value
        HAML
      }
    ) do |_dir, _context, record, exports|
      assert_equal([:h1, "ordinary class variable"], exports::Default.new.render)
      assert_includes(record.transformed_source, "@@value")
    end
  end

  def test_haml_transformer_rewrites_instance_variable_reads_and_assignments_to_state
    plugin = haml_plugin(
      component_base_class: "#{self.class.name}::FakeFramework::ComponentBase",
      variables: {instance: "@__state"}
    )

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def initialize
              @__state = #{self.class.name}::FakeFramework::State.new
              @count = 1
              @count += 2
              @label ||= "ready"
              @left, @right = "L", "R"
            end

            def state_writes
              @__state.writes
            end

          %p= [@count, @label, @left, @right].join(":")
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      component = exports::Default.new
      assert_equal([:p, "3:ready:L:R"], component.render)
      assert_equal(
        [[:count, 1], [:count, 3], [:label, "ready"], [:left, "L"], [:right, "R"]],
        component.state_writes
      )
      assert_includes(record.transformed_source, "(@__state)[:count] = 1")
      assert_includes(record.transformed_source, "(@__state)[:count] += 2")
      assert_includes(record.transformed_source, "(@__state)[:label] ||= \"ready\"")
      assert_includes(record.transformed_source, "(@__state)[:left], (@__state)[:right] =")
    end
  end

  def test_haml_transformer_rewrites_instance_variables_after_multibyte_characters
    plugin = haml_plugin(
      component_base_class: "#{self.class.name}::FakeFramework::ComponentBase",
      variables: {instance: "@__state"}
    )

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def initialize(text)
              @__state = {}
              @dash = "–"
              @text = text
            end

            def label = @text.empty? ? "–" : @text

          %p= (@text.empty? ? "–" : @text)
          %span= label
          %em= @dash
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, _record, exports|
      assert_equal([[:p, "–"], [:span, "–"], [:em, "–"]], exports::Default.new("").render)
      assert_equal([[:p, "Hi"], [:span, "Hi"], [:em, "–"]], exports::Default.new("Hi").render)
    end
  end

  def test_haml_transformer_does_not_rewrite_generated_variable_receivers
    plugin = haml_plugin(
      component_base_class: "#{self.class.name}::FakeFramework::ComponentBase",
      variables: {global: "@state", instance: "@__state"}
    )

    evaluate_haml(
      {"pages/page.haml" => "%p= $title\n"},
      plugin: plugin
    ) do |_dir, _context, record, _exports|
      assert_includes(record.transformed_source, "(@state)[:title]")
      refute_includes(record.transformed_source, "(@__state)[:state]")
    end
  end

  def test_haml_transformer_preserves_internal_instance_variables_and_variable_text
    plugin = haml_plugin(
      component_base_class: "#{self.class.name}::FakeFramework::ComponentBase",
      variables: {global: "@__props", class: "context", instance: "@__state"}
    )

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def initialize
              # @ignored @@ignored $ignored
              @__state = {name: "internal"}
            end

          %p= ["@name", "@@request", "$title", @__state[:name], $LOAD_PATH.class.name].join(":")
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      assert_equal([:p, "@name:@@request:$title:internal:Array"], exports::Default.new.render)
      assert_includes(record.transformed_source, '"@name"')
      assert_includes(record.transformed_source, '"@@request"')
      assert_includes(record.transformed_source, '"$title"')
      assert_includes(record.transformed_source, "# @ignored @@ignored $ignored")
      assert_includes(record.transformed_source, "@__state[:name]")
      assert_includes(record.transformed_source, "$LOAD_PATH")
    end
  end

  def test_haml_transformer_renders_named_and_default_slots
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %nav
            %slot(name="button")
            %slot
        HAML
      }
    ) do |_dir, _context, record, exports|
      slots = {:button => ["Button"], nil => ["Default"]}
      children = FakeFramework::Children.new(slots)
      assert_equal([:nav, ["Button"], ["Default"]], exports::Default.new(children: children).render)
      assert_includes(record.transformed_source, "HamlHelper.render_slot(self, \"button\")")
      assert_includes(record.transformed_source, "HamlHelper.render_slot(self, nil)")
    end
  end

  def test_haml_transformer_rewrites_configured_global_variables_in_dynamic_attributes
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %p{ title: $title } Hello
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, "Hello", {title: "Greeting"}], exports::Default.new(title: "Greeting").render)
    end
  end

  def test_haml_transformer_rewrites_configured_global_variables_in_ruby_filters
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def title
              $title.upcase
            end

          %h1= title
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      assert_equal([:h1, "HELLO"], exports::Default.new(title: "hello").render)
      assert_includes(record.transformed_source, "(@__props)[:title].upcase")
    end
  end

  def test_haml_transformer_global_variable_props_are_available_before_custom_initialize
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "components/card.haml" => <<~HAML,
          :ruby
            def initialize
              @title = $title.upcase
            end

          %h2= @title
        HAML
        "pages/page.haml" => <<~HAML
          :ruby
            Card = import("/components/card.haml")

          %Card{ title: "Hello" }
        HAML
      },
      plugin: plugin,
      plugins: [Klenod::Build::Plugins::RubyPlugin.new, plugin]
    ) do |_dir, _context, _record, exports|
      assert_equal([:h2, "HELLO"], exports::Default.new.render)
    end
  end

  def test_haml_transformer_does_not_rewrite_global_variables_in_strings_or_special_globals
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def title
              ["$title", $LOAD_PATH.class.name, $1].compact.join(":")
            end

          %p= title
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, record, exports|
      assert_equal([:p, "$title:Array"], exports::Default.new(title: "Hello").render)
      assert_includes(record.transformed_source, '"$title"')
      assert_includes(record.transformed_source, "$LOAD_PATH")
      assert_includes(record.transformed_source, "$1")
    end
  end

  def test_haml_transformer_supports_simple_dynamic_attribute_hashes
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def title
              "hello"
            end

          %p{ title: "\#{title}, friend", value: 2 } Hello
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, "Hello", {title: "hello, friend", value: 2}], exports::Default.new.render)
    end
  end

  def test_haml_transformer_does_not_evaluate_parenthesized_event_handler_references
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def handle_click
              raise "should not be called while rendering"
            end

          %button(on-click=handle_click) Click
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:button, "Click", {on_click: :handle_click}], exports::Default.new.render)
    end
  end

  def test_haml_transformer_normalizes_parenthesized_hyphenated_attribute_names
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %li(data-role=$role) User
        HAML
      },
      plugin: plugin
    ) do |_dir, _context, _record, exports|
      assert_equal([:li, "User", {data_role: "admin"}], exports::Default.new(role: "admin").render)
    end
  end

  def test_haml_transformer_normalizes_parenthesized_aria_attribute_names
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %li(aria-label="Name") User
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:li, "User", {aria_label: "Name"}], exports::Default.new.render)
    end
  end

  def test_haml_component_reads_hyphenated_parenthesized_props_with_ruby_underscores
    plugin = haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase", variables: {global: "@__props"})

    evaluate_haml(
      {
        "components/item.haml" => <<~HAML,
          %span= $icon_color
        HAML
        "pages/page.haml" => <<~HAML
          :ruby
            Item = import("/components/item.haml")

          %Item(icon-color="#f0f")
        HAML
      },
      plugin: plugin,
      plugins: [Klenod::Build::Plugins::RubyPlugin.new, plugin]
    ) do |_dir, _context, _record, exports|
      assert_equal([:span, "#f0f"], exports::Default.new.render)
    end
  end

  def test_haml_transformer_preserves_ruby_style_attribute_shapes
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %ul
            %li{data_role: "user"} Underscore
            %li{data: {role: "user"}} Nested
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal(
        [
          :ul,
          [:li, "Underscore", {data_role: "user"}],
          [:li, "Nested", {data: {role: "user"}}]
        ],
        exports::Default.new.render
      )
    end
  end

  def test_haml_transformer_supports_nested_dynamic_attribute_hashes
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def title
              "hello"
            end

          %p{ title: title.upcase, data: { count: 1 } } Hello
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, "Hello", {title: "HELLO", data: {count: 1}}], exports::Default.new.render)
    end
  end

  def test_haml_transformer_supports_quoted_dynamic_attribute_labels
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %time(is="intl-time"){
            "date-style": "full",
            "time-style": "short",
            datetime: "2026-08-05T12:10:39-05:00"
          } 2026-08-05
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal(
        [
          :time,
          "2026-08-05",
          {
            is: "intl-time",
            date_style: "full",
            time_style: "short",
            datetime: "2026-08-05T12:10:39-05:00"
          }
        ],
        exports::Default.new.render
      )
    end
  end

  def test_haml_transformer_rejects_invalid_dynamic_attribute_hashes
    error =
      assert_raises(Klenod::Build::Plugins::HamlPlugin::ParseError) do
        evaluate_haml(
          {
            "pages/page.haml" => <<~HAML
              %time{
                datetime: time.iso8601
                "date-style": "short"
              } Hello
            HAML
          }
        ) { |_dir, _context, _record, _exports| }
      end

    assert_equal(3, error.line)
    assert_equal("Could not parse Haml dynamic attributes", error.detail)
    # What SyntaxSuggest worked out about the broken block becomes the hints.
    refute_empty(error.hints)
    assert_includes(error.message, "hint:")
  end

  def test_haml_transformer_supports_omitted_dynamic_attribute_values
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          - lang = "sv"
          %time{
            lang:,
            datetime: "2026-08-05T12:10:39-05:00"
          } 2026-08-05
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal(
        [
          nil,
          [
            :time,
            "2026-08-05",
            {
              lang: "sv",
              datetime: "2026-08-05T12:10:39-05:00"
            }
          ]
        ],
        exports::Default.new.render
      )
    end
  end

  def test_haml_transformer_maps_object_reference_to_key_prop
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            User = Data.define(:id)

            def initialize
              @user = User.new(15)
            end

          %div[@user, :greeting] Hello
        HAML
      }
    ) do |_dir, _context, record, exports|
      assert_equal([:div, "Hello", {key: [exports::Default::User.new(15), :greeting]}], exports::Default.new.render)
      assert_includes(record.transformed_source, "key:")
      assert_includes(record.transformed_source, "[@user, :greeting]")
    end
  end

  def test_haml_transformer_maps_component_object_reference_to_key_prop
    plugin = haml_plugin
    evaluate_haml(
      {
        "components/card.haml" => <<~HAML,
          :ruby
            def initialize(key:, children: nil)
              @key = key
              @children = children
            end

          %article
            = @key
            = @children
        HAML
        "page.haml" => <<~HAML
          :ruby
            Card = import("components/card.haml")
            User = Data.define(:id)

            def initialize
              @user = User.new(15)
            end

          %Card[@user]
            Hello
        HAML
      },
      entry: "page.haml",
      plugin: plugin,
      plugins: [Klenod::Build::Plugins::RubyPlugin.new, plugin]
    ) do |_dir, _context, _record, exports|
      user = exports::Default::User.new(15)

      assert_equal([:article, user, ["Hello"]], exports::Default.new.render)
    end
  end

  def test_haml_transformer_supports_glob_imports
    with_haml_context(
      {
        "pages/icons/b.txt" => "b",
        "pages/icons/a.txt" => "a",
        "pages/page.haml" => <<~HAML
          :ruby
            Icons = import_glob("./icons/*.txt")

          %p= Icons.keys.join(",")
        HAML
      }
    ) do |_dir, context, _plugin|
      record = context.collect("pages/page.haml").record

      assert_equal(["./icons/a.txt", "./icons/b.txt"], record.dependencies.select { it.kind == :haml_import }.map(&:specifier))
      assert_equal(["pages/icons/*.txt"], record.watched_patterns.select { it.kind == :import_glob }.map(&:glob))
      assert_includes(record.transformed_source, "\"./icons/a.txt\" => __klenod_import__(\"app:/pages/page.haml:dependency:0\")")
    end
  end

  def test_haml_transformer_supports_markdown_filters
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %article
            :markdown
              # Hello

              A [link](https://example.com).
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal(
        [
          :article,
          [
            [:h1, "Hello", {id: "hello"}],
            [:p, "A ", [:a, "link", {href: "https://example.com"}], "."]
          ]
        ],
        exports::Default.new.render
      )
    end
  end

  def test_haml_transformer_supports_plain_filters
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %article
            :plain
              Plain text
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:article, "Plain text\n"], exports::Default.new.render)
    end
  end

  def test_haml_markdown_filters_support_ruby_interpolation
    evaluate_haml(
      {
        "pages/page.haml" => <<~'HAML'
          :ruby
            def dynamic_value
              "abc"
            end

          :markdown
            - Value: #{dynamic_value.upcase}
            - Escaped: \#{dynamic_value}
        HAML
      }
    ) do |_dir, _context, record, exports|
      assert_equal(
        [
          :ul,
          [:li, "Value: ", "ABC"],
          [:li, "Escaped: \#{dynamic_value}"]
        ],
        exports::Default.new.render
      )
      assert_includes(record.transformed_source, "dynamic_value.upcase")
    end
  end

  def test_haml_markdown_filters_do_not_parse_markdown_inside_interpolation
    evaluate_haml(
      {
        "pages/page.haml" => <<~'HAML'
          :ruby
            def items = %w[a b]

          :markdown
            # Items: #{items.size}

            | Joined | Product |
            |---|---|
            | #{items.map { |i| i.upcase }.join("|")} | #{items.size * 2 * 3} _#{items.first}_ |

            `#{ items.first }`
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal(
        [
          [:h1, "Items: ", 2, {id: "items"}],
          [:table, [:thead, [:tr, [:th, "Joined"], [:th, "Product"]]], [:tbody, [:tr, [:td, "A|B"], [:td, 12, " ", [:em, "a"]]]]],
          [:p, [:code, "\#{ items.first }"]]
        ],
        exports::Default.new.render
      )
    end
  end

  def test_haml_markdown_filters_interpolate_link_and_image_attributes
    evaluate_haml(
      {
        "pages/page.haml" => <<~'HAML'
          :ruby
            def slug = "abc"

          :markdown
            [Post](/posts/#{slug}) ![Cover](/covers/#{slug}.png) [Raw](/raw/\#{slug})
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal(
        [
          :p,
          [:a, "Post", {href: "/posts/abc"}],
          " ",
          [:img, {src: "/covers/abc.png", alt: "Cover"}],
          " ",
          [:a, "Raw", {href: "/raw/\#{slug}"}]
        ],
        exports::Default.new.render
      )
    end
  end

  def test_haml_plain_filters_support_ruby_interpolation
    evaluate_haml(
      {
        "pages/page.haml" => <<~'HAML'
          :ruby
            def name = "Ada"

          %p
            :plain
              Hello #{name.upcase}!
              Escaped: \#{name}
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, ["Hello ", "ADA", "!\nEscaped: \#{name}\n"]], exports::Default.new.render)
    end
  end

  def test_haml_markdown_filters_use_markdown_components_file
    evaluate_haml(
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
        "pages/page.haml" => <<~HAML
          :markdown
            # Hello
        HAML
      },
      plugins: default_plugins_with(haml_plugin)
    ) do |_dir, _context, record, exports|
      assert_equal([:heading, "Hello", {id: "hello"}], exports::Default.new.render)
      assert_equal(["/markdown-components"], record.dependencies.select { it.kind == :markdown_components }.map(&:specifier))
      assert_equal(["markdown-components.rb"], record.watched_patterns.select { it.kind == :markdown_components }.map(&:glob))
    end
  end

  def test_haml_transformer_supports_parsed_inline_tag_values
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def title
              "Hello"
            end

          %p= title
        HAML
      }
    ) do |_dir, _context, record, exports|
      assert_equal([:p, "Hello"], exports::Default.new.render)
      assert_includes(record.transformed_source, "(title)")
    end
  end

  def test_haml_transformer_maps_inner_whitespace_marker_to_left_space
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %p
            before
            %a{ href: "#" }< link
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, "before", " ", [:a, "link", {href: "#"}]], exports::Default.new.render)
    end
  end

  def test_haml_transformer_does_not_add_space_around_preserve_tags_without_markers
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %p
            before
            %code code
            %pre pre
            %textarea textarea
            after
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal(
        [:p, "before", [:code, "code"], [:pre, "pre"], [:textarea, "textarea"], "after"],
        exports::Default.new.render
      )
    end
  end

  def test_haml_transformer_joins_adjacent_plain_text_children_with_spaces
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %div
            %p
              Hello
              World
            %p

              Hello World
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:div, [:p, "Hello World"], [:p, "Hello World"]], exports::Default.new.render)
    end
  end

  def test_haml_transformer_does_not_add_space_before_nested_script_tag
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def value
              "hello"
            end

          %pre
            %code= value
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:pre, [:code, "hello"]], exports::Default.new.render)
    end
  end

  def test_haml_transformer_does_not_add_space_after_silent_setup_script
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          - value = "hello"

          %code= value
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([nil, [:code, "hello"]], exports::Default.new.render)
    end
  end

  def test_haml_transformer_keeps_inner_whitespace_marker_across_silent_setup_script
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def value
              "hello"
            end

          %pre
            before
            - class_name = "language-text"
            %code<= value
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:pre, "before", nil, " ", [:code, "hello"]], exports::Default.new.render)
    end
  end

  def test_haml_transformer_keeps_outer_whitespace_marker_across_silent_setup_script
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def value
              "hello"
            end

          %p
            %span<> before
            - class_name = "language-text"
            %code= value
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, [:span, "before"], nil, " ", [:code, "hello"]], exports::Default.new.render)
    end
  end

  def test_haml_transformer_adds_space_before_nested_script_tag_with_inner_whitespace_marker
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          :ruby
            def value
              "hello"
            end

          %pre
            before
            %code<= value
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:pre, "before", " ", [:code, "hello"]], exports::Default.new.render)
    end
  end

  def test_haml_transformer_does_not_add_edge_space_for_isolated_whitespace_marker
    evaluate_haml({"pages/page.haml" => "%a{ href: \"#\" }< link\n"}) do |_dir, _context, _record, exports|
      assert_equal([:a, "link", {href: "#"}], exports::Default.new.render)
    end
  end

  def test_haml_transformer_maps_outer_whitespace_marker_to_right_space
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %p
            %a{ href: "#" }> link
            after
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, [:a, "link", {href: "#"}], " ", "after"], exports::Default.new.render)
    end
  end

  def test_haml_transformer_maps_both_whitespace_markers
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %p
            before
            %a{ href: "#" }<> link
            after
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, "before", " ", [:a, "link", {href: "#"}], " ", "after"], exports::Default.new.render)
    end
  end

  def test_haml_transformer_maps_whitespace_markers_around_nested_tag
    evaluate_haml(
      {
        "pages/page.haml" => <<~HAML
          %p
            before
            %a{ href: "#" }<> link
            after
        HAML
      }
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, "before", " ", [:a, "link", {href: "#"}], " ", "after"], exports::Default.new.render)
    end
  end

  def test_haml_transformer_supports_ruby_filter_and_attributes
    evaluate_haml(
      {
        "pages/handlers.haml" => <<~HAML
          :ruby
            def handle_click
              :clicked
            end

          %button{ onclick: handle_click } Click me
        HAML
      },
      entry: "pages/handlers.haml",
      plugin: haml_plugin(component_base_class: "#{self.class.name}::FakeFramework::ComponentBase")
    ) do |_dir, _context, record, exports|
      assert_operator(exports::Default, :<, FakeFramework::ComponentBase)
      assert_equal([:button, "Click me", {onclick: :clicked}], exports::Default.new.render)
      assert_match(/SourceMapMark:2/, record.transformed_source)
      assert_match(/SourceMapMark:6/, record.transformed_source)
    end
  end

  def test_haml_transformer_supports_script_blocks_with_children
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/list.haml" => <<~HAML
          :ruby
            Item = Data.define(:name)

            def initialize
              @items = [Item.new("A"), Item.new("B")]
            end

          %ul
            = @items.map do |item|
              %li= item.name
        HAML
      },
      entry: "pages/list.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, record, exports|
      assert_equal([:ul, [[:li, "A"], [:li, "B"]]], exports::Default.new.render)
      assert_match(/SourceMapMark:8/, record.transformed_source)
      assert_match(/SourceMapMark:9/, record.transformed_source)
    end
  end

  def test_haml_transformer_supports_brace_script_blocks_with_children
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/list.haml" => <<~HAML
          :ruby
            Item = Data.define(:name)

            def initialize
              @items = [Item.new("A"), Item.new("B")]
            end

          %ul
            = @items.map { |item|
              %li= item.name
        HAML
      },
      entry: "pages/list.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, record, exports|
      assert_equal([:ul, [[:li, "A"], [:li, "B"]]], exports::Default.new.render)
      assert_match(/SourceMapMark:8/, record.transformed_source)
      assert_match(/SourceMapMark:9/, record.transformed_source)
    end
  end

  def test_haml_transformer_supports_silent_script_blocks_with_children
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/list.haml" => <<~HAML
          :ruby
            Item = Data.define(:name)

            def initialize
              @items = [Item.new("A"), Item.new("B")]
              @seen = []
            end

            def seen
              @seen
            end

          %ul
            - @items.each do |item|
              - @seen << item.name
              %li= item.name
        HAML
      },
      entry: "pages/list.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, context, record, _exports|
      component = context.graph.mods.fetch(record.id).const_get(:Exports)::Default.new

      assert_equal([:ul, [[nil, [:li, "A"]], [nil, [:li, "B"]]]], component.render)
      assert_equal(["A", "B"], component.seen)
      assert_match(/SourceMapMark:12/, record.transformed_source)
      assert_match(/SourceMapMark:13/, record.transformed_source)
    end
  end

  def test_haml_transformer_supports_silent_brace_script_blocks_with_children
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/list.haml" => <<~HAML
          :ruby
            Item = Data.define(:name)

            def initialize
              @items = [Item.new("A"), Item.new("B")]
              @seen = []
            end

            def seen
              @seen
            end

          %ul
            - @items.each { |item|
              - @seen << item.name
              %li= item.name
        HAML
      },
      entry: "pages/list.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, context, record, _exports|
      component = context.graph.mods.fetch(record.id).const_get(:Exports)::Default.new

      assert_equal([:ul, [[nil, [:li, "A"]], [nil, [:li, "B"]]]], component.render)
      assert_equal(["A", "B"], component.seen)
      assert_match(/SourceMapMark:12/, record.transformed_source)
      assert_match(/SourceMapMark:13/, record.transformed_source)
    end
  end

  def test_iterators_with_hash_arguments_render_their_haml_children
    plugin = haml_plugin
    [
      ['- role.fetch(:spec).fetch("properties", {}).each do |name, spec|', ["title"]],
      ["- role.fetch(:editor, {}).fetch('showRelated', []).each do |name|", ["owner", "category"]],
      ["- role.fetch(:missing, {}).fetch('showRelated', []).each do |name|", []],
      ['= role.fetch(:spec).fetch("properties", {}).map { |name, spec|', ["title"]]
    ].each do |script, names|
      evaluate_haml(
        {
          "pages/list.haml" => <<~HAML
            :ruby
              def role
                {
                  spec: {"properties" => {"title" => {}}},
                  editor: {"showRelated" => ["owner", "category"]}
                }
              end

            #{script}
              %p= name
          HAML
        },
        entry: "pages/list.haml",
        plugin: plugin,
        plugins: [plugin]
      ) do |_dir, _context, _record, exports|
        assert_equal(names.map { [:p, it] }, exports::Default.new.render, script)
      end
    end
  end

  def test_silent_iterator_capture_preserves_next_and_break
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/list.haml" => <<~HAML
          :ruby
            def initialize
              @items = ["A", "skip", "B", "stop", "C"]
            end

          %ul
            - @items.each do |item|
              - next if item == "skip"
              - break if item == "stop"
              %li= item
        HAML
      },
      entry: "pages/list.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, _record, exports|
      assert_equal([:ul, [[nil, nil, [:li, "A"]], [nil, nil, [:li, "B"]]]], exports::Default.new.render)
    end
  end

  def test_silent_iterator_capture_preserves_return_with_nested_haml
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/list.haml" => <<~HAML
          :ruby
            def initialize(stop:)
              @stop = stop
            end

          %section
            - ["A", "stop"].each do |item|
              - return if @stop && item == "stop"
                %p Stopped
              %p= item
        HAML
      },
      entry: "pages/list.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, "Stopped"], exports::Default.new(stop: true).render)
      assert_equal([:section, [[nil, [:p, "A"]], [nil, [:p, "stop"]]]], exports::Default.new(stop: false).render)
    end
  end

  def test_childless_silent_script_runs_side_effects_without_rendering
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/setup.haml" => <<~HAML
          :ruby
            def initialize
              @count = 0
            end

          - @count += 1
          %p= @count
        HAML
      },
      entry: "pages/setup.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, _record, exports|
      assert_equal([nil, [:p, 1]], exports::Default.new.render)
    end
  end

  def test_haml_transformer_supports_silent_control_flow
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/conditional.haml" => <<~HAML
          :ruby
            def initialize(show:)
              @show = show
            end

          - if @show
            %p Visible
          - else
            %p Empty
        HAML
      },
      entry: "pages/conditional.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, record, exports|
      assert_equal([:p, "Visible"], exports::Default.new(show: true).render)
      assert_equal([:p, "Empty"], exports::Default.new(show: false).render)
      assert_match(/SourceMapMark:7/, record.transformed_source)
      assert_match(/SourceMapMark:9/, record.transformed_source)
    end
  end

  def test_haml_transformer_returns_children_from_silent_case_branches
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/status.haml" => <<~HAML
          :ruby
            def initialize(status:)
              @status = status
            end

          - case @status
          - when :ready
            %p Ready
          - else
            %p Waiting
        HAML
      },
      entry: "pages/status.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, _record, exports|
      assert_equal([:p, "Ready"], exports::Default.new(status: :ready).render)
      assert_equal([:p, "Waiting"], exports::Default.new(status: :waiting).render)
    end
  end

  def test_haml_transformer_supports_output_control_flow
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/conditional.haml" => <<~HAML
          :ruby
            def initialize(show:)
              @show = show
            end

          %section
            = if @show
              %p Visible
            = else
              %p Empty
        HAML
      },
      entry: "pages/conditional.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, record, exports|
      assert_equal([:section, [:p, "Visible"]], exports::Default.new(show: true).render)
      assert_equal([:section, [:p, "Empty"]], exports::Default.new(show: false).render)
      assert_match(/SourceMapMark:8/, record.transformed_source)
      assert_match(/SourceMapMark:10/, record.transformed_source)
    end
  end

  def test_haml_transformer_supports_output_control_flow_without_else
    plugin =
      Klenod::Build::Plugins::HamlPlugin.new(
        factory: "#{self.class.name}::FakeFramework::H"
      )
    context = Klenod::Build::Context.new(source_dir: TEST_FIXTURE_DIR, plugins: [plugin])
    record = context.evaluate("haml/output_conditional_without_else.haml")
    exports = context.graph.mods.fetch(record.id).const_get(:Exports)

    assert_equal([:section, [:p, "Visible"]], exports::Default.new(show: true).render)
    assert_equal([:section, nil], exports::Default.new(show: false).render)
    assert_match(/SourceMapMark:8/, record.transformed_source)
  end

  def test_haml_transformer_supports_case_pattern_matching
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/request_status.haml" => <<~HAML
          :ruby
            def initialize(result:)
              @result = result
            end

          = case @result
          = in { status: :received, message: } if message
            %p(role="status")= message
          = in { status: :invalid, errors: [first, *] }
            %p(role="alert")= first
          = else
            %p Unknown request
        HAML
      },
      entry: "pages/request_status.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, record, exports|
      component = exports::Default

      assert_equal([:p, "Received", {role: "status"}], component.new(result: {status: :received, message: "Received"}).render)
      assert_equal([:p, "Email is invalid", {role: "alert"}], component.new(result: {status: :invalid, errors: ["Email is invalid"]}).render)
      assert_equal([:p, "Unknown request"], component.new(result: {status: :pending}).render)
      assert_match(/in \{ status: :received, message: \} if message/, record.transformed_source)
    end
  end

  def test_haml_transformer_supports_begin_rescue_and_ensure
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/recover.haml" => <<~HAML
          :ruby
            attr_reader :ensured

          = begin
            - raise "Request failed"
          = rescue RuntimeError => error
            %p(role="alert")= error.message
          = ensure
            - @ensured = true
        HAML
      },
      entry: "pages/recover.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, _record, exports|
      component = exports::Default.new

      assert_equal([:p, "Request failed", {role: "alert"}], component.render)
      assert(component.ensured)
    end
  end

  def test_haml_transformer_supports_while_until_and_for_blocks
    plugin = haml_plugin
    evaluate_haml(
      {
        "pages/loops.haml" => <<~HAML
          :ruby
            attr_reader :index, :seen

            def initialize(values:)
              @values = values
              @index = 0
              @seen = []
            end

          - while @index < @values.length
            - @seen << @values.fetch(@index)
            - @index += 1
          - until @index.zero?
            - @index -= 1
          - for value in @values
            - @seen << value * 2
        HAML
      },
      entry: "pages/loops.haml",
      plugin: plugin,
      plugins: [plugin]
    ) do |_dir, _context, _record, exports|
      component = exports::Default.new(values: [1, 2])

      assert_equal([[[nil, nil], [nil, nil]], [nil, nil], [nil, nil]], component.render)
      assert_equal(0, component.index)
      assert_equal([1, 2, 2, 4], component.seen)
    end
  end

  def test_haml_imports_haml_component_classes_for_capitalized_tags
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p("#{dir}/components")
      File.write(
        "#{dir}/components/details.haml",
        <<~HAML
          :ruby
            def initialize(summary:, children: nil)
              @summary = summary
              @children = children
            end

          %details
            %summary= @summary
            = @children
        HAML
      )
      File.write(
        "#{dir}/page.haml",
        <<~HAML
          :ruby
            Details = import("components/details.haml")

          %Details{ summary: "Mer information" }
            %p Lorem ipsum
        HAML
      )
      plugin =
        Klenod::Build::Plugins::HamlPlugin.new(
          factory: "#{self.class.name}::FakeFramework::H",
          component_children: :lazy
        )
      context = Klenod::Build::Context.new(source_dir: dir, plugins: [Klenod::Build::Plugins::RubyPlugin.new, plugin])
      record = context.evaluate("page.haml")
      exports = context.graph.mods.fetch(record.id).const_get(:Exports)
      details_class = context.graph.mods.fetch(ModuleId.new("components/details.haml", nil)).const_get(:Exports)::Default

      refute_includes(record.transformed_source, "import(\"components/details.haml\")")
      assert_includes(record.transformed_source, "__klenod_import__(\"app:/page.haml:dependency:0\")")
      assert_includes(record.transformed_source, "] do")
      haml_dependency = record.dependencies.find { |dependency| dependency.kind == :haml_import }
      assert_equal("app:/page.haml:dependency:0", haml_dependency.id)
      assert_equal(Klenod::Build::SourceLocation.new("app:/page.haml", 2, 13), haml_dependency.loc)
      assert_same(details_class, exports::Default.const_get(:Details))
      assert_equal(
        [
          :details,
          [:summary, "Mer information"],
          [[:p, "Lorem ipsum"]]
        ],
        exports::Default.new.render
      )
    end
  end
end
