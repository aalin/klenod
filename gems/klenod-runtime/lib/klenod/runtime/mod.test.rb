# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "tempfile"
require "tmpdir"

require_relative "mod"
require_relative "bundle"
require_relative "../runtime"

class Klenod::Runtime::Mod::Test < Minitest::Test
  def test_evaluates_exports_with_import_helper
    mod =
      Klenod::Runtime::Mod.new(
        "entry.rb",
        "VALUE = __klenod_import__(\"dep\") + 1",
        imports: {"dep" => 41}
      )

    assert_equal(42, mod.const_get(:Exports)::VALUE)
    assert_match(/\AMod_/, mod.constant_name)
    assert_same(mod, Klenod::Runtime::Generated.const_get(mod.constant_name))
  end

  def test_evaluates_exports_with_lazy_import_helper
    lazy = Klenod::Runtime::LazyImport.new { 41 }
    mod =
      Klenod::Runtime::Mod.new(
        "entry.rb",
        "DEP = __klenod_lazy_import__(\"dep\")\nVALUE = DEP.call + 1",
        imports: {"dep" => lazy}
      )

    assert_equal(42, mod.const_get(:Exports)::VALUE)
    assert(lazy.loaded?)
  end

  def test_assigns_exports_a_name_before_evaluating_nested_classes
    mod = Klenod::Runtime::Mod.new("entry.rb", "class Page; end")

    assert_equal("Page", mod.const_get(:Exports)::Page.name.split("::").last)
    refute_equal(Encoding::BINARY, mod.const_get(:Exports)::Page.name.encoding)
  end

  def test_evaluates_string_literals_frozen
    mod = Klenod::Runtime::Mod.new("entry.rb", "VALUE = \"text\"")

    assert_predicate(mod.const_get(:Exports)::VALUE, :frozen?)
  end

  def test_explicit_frozen_string_literal_comment_opts_out
    mod =
      Klenod::Runtime::Mod.new(
        "entry.rb",
        "# Comment\n\n# frozen_string_literal: false\nVALUE = \"text\""
      )

    refute_predicate(mod.const_get(:Exports)::VALUE, :frozen?)
  end

  def test_frozen_string_literal_prefix_keeps_line_numbers
    mod =
      Klenod::Runtime::Mod.new(
        "entry.rb",
        "LINE = __LINE__\n\ndef self.fail!\n  raise \"boom\"\nend",
        eval_path: "/app/src/entry.rb"
      )
    exports = mod.const_get(:Exports)
    error = assert_raises(RuntimeError) { exports.fail! }

    assert_equal(1, exports::LINE)
    assert_equal(4, error.backtrace_locations.find { it.path == "/app/src/entry.rb" }.lineno)
  end

  def test_marshal_round_trip_preserves_identity_fields
    mod = Klenod::Runtime::Mod.new("entry.rb", "VALUE = 1", version: 3)
    copy = Marshal.load(Marshal.dump(mod))

    assert_equal("entry.rb", copy.path)
    assert_equal("entry.rb", copy.eval_path)
    assert_equal(3, copy.version)
    assert_equal(mod.constant_name, copy.constant_name)
    assert_equal(1, copy.const_get(:Exports)::VALUE)
  end

  def test_mod_uses_eval_path_for_file_constant
    mod =
      Klenod::Runtime::Mod.new(
        "entry.rb",
        "FILE_PATH = __FILE__",
        eval_path: "/app/src/entry.rb"
      )

    assert_equal("/app/src/entry.rb", mod.eval_path)
    assert_equal("/app/src/entry.rb", mod.const_get(:Exports)::FILE_PATH)
  end

  def test_bundle_rebases_eval_paths_after_format_load
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "pages/page.rb"},
        {
          "pages/page.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "pages/page.rb",
              "pages/page.rb",
              "FILE_PATH = __FILE__",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("pages/page.rb")
            )
        },
        {},
        source_root: "/build/src"
      )

    copy = Klenod::Runtime.load_bundle(StringIO.new(Klenod::Runtime::BundleFormat.dump(bundle)))
    assert_equal("/build/src/pages/page.rb", copy.load("entry").const_get(:Exports)::FILE_PATH)

    copy.source_root = "/app/src"

    assert_equal("/app/src/pages/page.rb", copy.load("entry").const_get(:Exports)::FILE_PATH)
    assert_equal("pages/page.rb", copy.module_id_for("/app/src/pages/page.rb"))
  end

  def test_bundle_load_instantiates_imported_modules
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "dep.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "dep.rb",
              "dep.rb",
              "VALUE = 41",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("dep.rb")
            ),
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              "Dep = __klenod_import__(\"dep\")\nVALUE = Dep::VALUE + 1",
              {"dep" => "dep.rb"},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            )
        },
        []
      )

    mod = bundle.load("entry")

    assert_equal(42, mod.const_get(:Exports)::VALUE)
    assert_same(mod.const_get(:Exports), bundle.exports("entry"))
    assert_equal(41, bundle.mod("dep.rb").const_get(:Exports)::VALUE)
  end

  def test_default_imports_do_not_resolve_inherited_constants
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "dep.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "dep.rb",
              "dep.rb",
              "",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("dep.rb")
            ),
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              "Dep = __klenod_import__(\"dep\")",
              {"dep" => Klenod::Runtime::ImportSpec.new("dep.rb", Klenod::Runtime::DefaultImport.new(:String), true)},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            )
        },
        []
      )

    assert_raises(NameError) { bundle.load("entry") }
  end

  def test_bundles_with_the_same_module_ids_use_separate_namespaces
    module_spec = lambda do |value|
      Klenod::Runtime::ModuleSpec.new(
        "entry.rb",
        "entry.rb",
        "VALUE = #{value}",
        {},
        nil,
        0,
        Klenod::Runtime::Mod.constant_name_for("entry.rb")
      )
    end

    first = Klenod::Runtime::Bundle.new({"entry" => "entry.rb"}, {"entry.rb" => module_spec.call(1)}, {})
    second = Klenod::Runtime::Bundle.new({"entry" => "entry.rb"}, {"entry.rb" => module_spec.call(2)}, {})

    assert_equal(1, first.exports("entry")::VALUE)
    assert_equal(2, second.exports("entry")::VALUE)
    refute_same(first.namespace, second.namespace)
    assert_same(first.load("entry"), first.namespace.const_get(first.load("entry").constant_name))
    assert_same(second.load("entry"), second.namespace.const_get(second.load("entry").constant_name))
  end

  module NamedNamespace
  end

  def test_runtime_load_bundle_evaluates_modules_in_given_namespace
    loaded = Klenod::Runtime.load_bundle(StringIO.new(board_bundle_payload), namespace: NamedNamespace)
    board_class = loaded.exports("entry")::Board

    assert_same(NamedNamespace, loaded.namespace)
    assert_same(board_class, Object.const_get(board_class.name))

    copy = Marshal.load(Marshal.dump(board_class.new("Todo")))

    assert_instance_of(board_class, copy)
    assert_equal("Todo", copy.title)
  end

  def test_runtime_load_bundle_uses_anonymous_namespace_by_default
    loaded = Klenod::Runtime.load_bundle(StringIO.new(board_bundle_payload))
    board_class = loaded.exports("entry")::Board

    assert_nil(loaded.namespace.name)
    assert_raises(TypeError) { Marshal.dump(board_class.new("Todo")) }
  end

  def test_bundle_namespace_can_change_after_loading
    loaded = Klenod::Runtime.load_bundle(StringIO.new(board_bundle_payload))
    anonymous_mod = loaded.load("entry")

    loaded.namespace = NamedNamespace
    named_mod = loaded.load("entry")

    refute_same(anonymous_mod, named_mod)
    assert_same(named_mod, NamedNamespace.const_get(named_mod.constant_name))
  end

  def test_bundle_marshal_keeps_named_namespace
    named = Klenod::Runtime.load_bundle(StringIO.new(board_bundle_payload), namespace: NamedNamespace)
    anonymous = Klenod::Runtime.load_bundle(StringIO.new(board_bundle_payload))

    assert_same(NamedNamespace, Marshal.load(Marshal.dump(named)).namespace)

    anonymous_copy = Marshal.load(Marshal.dump(anonymous))

    assert_nil(anonymous_copy.namespace.name)
    refute_same(anonymous.namespace, anonymous_copy.namespace)
  end

  def test_bundle_load_defers_lazy_imported_modules
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "dep.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "dep.rb",
              "dep.rb",
              "VALUE = 41",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("dep.rb")
            ),
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              "Dep = __klenod_lazy_import__(\"dep\")\ndef self.value = Dep.call::VALUE + 1",
              {"dep" => Klenod::Runtime::ImportSpec.new("dep.rb", nil, false)},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            )
        },
        []
      )

    mod = bundle.load("entry")
    exports = mod.const_get(:Exports)

    assert_raises(KeyError) { bundle.mod("dep.rb") }
    refute(exports::Dep.loaded?)
    assert_equal(42, exports.value)
    assert_equal(41, bundle.mod("dep.rb").const_get(:Exports)::VALUE)
    assert(exports::Dep.loaded?)
  end

  def test_bundle_preload_evaluates_reachable_lazy_import_targets
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "dep.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "dep.rb",
              "dep.rb",
              "VALUE = 41",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("dep.rb")
            ),
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              "Dep = __klenod_lazy_import__(\"dep\")",
              {"dep" => Klenod::Runtime::ImportSpec.new("dep.rb", nil, false)},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            )
        },
        {}
      )

    mods = bundle.preload("entry")
    exports = bundle.exports("entry")

    assert_equal(["entry.rb", "dep.rb"], mods.map(&:path))
    assert_equal(41, bundle.mod("dep.rb").const_get(:Exports)::VALUE)
    refute(exports::Dep.loaded?)
    assert_equal(41, exports::Dep.call::VALUE)
  end

  def test_bundle_preload_without_ref_evaluates_all_modules
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              "VALUE = 1",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            ),
          "unused.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "unused.rb",
              "unused.rb",
              "VALUE = 2",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("unused.rb")
            )
        },
        {}
      )

    bundle.preload

    assert_equal(1, bundle.mod("entry.rb").const_get(:Exports)::VALUE)
    assert_equal(2, bundle.mod("unused.rb").const_get(:Exports)::VALUE)
  end

  def test_bundle_preload_entrypoints_evaluates_reachable_modules_for_each_entrypoint
    bundle =
      Klenod::Runtime::Bundle.new(
        {"a" => "a.rb", "b" => "b.rb"},
        {
          "shared.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "shared.rb",
              "shared.rb",
              "VALUE = 1",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("shared.rb")
            ),
          "a.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "a.rb",
              "a.rb",
              "Shared = __klenod_import__(\"shared\")",
              {"shared" => "shared.rb"},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("a.rb")
            ),
          "b.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "b.rb",
              "b.rb",
              "Shared = __klenod_import__(\"shared\")",
              {"shared" => "shared.rb"},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("b.rb")
            )
        },
        {}
      )

    mods = bundle.preload_entrypoints

    assert_equal(["a.rb", "shared.rb", "b.rb"], mods.map(&:path))
  end

  def test_runtime_load_bundle_accepts_io
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              "VALUE = 1",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            )
        },
        {}
      )

    payload = Klenod::Runtime::BundleFormat.dump(bundle)
    loaded = Klenod::Runtime.load_bundle(StringIO.new(payload))

    assert_equal(1, loaded.exports("entry")::VALUE)
    assert(payload.start_with?(Klenod::Runtime::BundleFormat::MAGIC))
  end

  def test_module_spec_computes_transformed_hash_when_omitted
    spec = Klenod::Runtime::ModuleSpec.new("entry.rb", "entry.rb", "VALUE = 1\n", {}, nil, 0, "Mod_entry")

    assert_equal(Digest::SHA256.hexdigest("VALUE = 1\n"), spec.transformed_hash)
    assert_equal("given", spec.with(transformed_hash: "given").transformed_hash)
  end

  def test_runtime_bundle_format_round_trips_transformed_hash
    payload = board_bundle_payload
    parsed = JSON.parse(payload.delete_prefix(Klenod::Runtime::BundleFormat::MAGIC))
    spec_payload = parsed.fetch("modules").fetch("entry.rb")
    loaded = Klenod::Runtime.load_bundle(StringIO.new(payload))

    assert_equal(Digest::SHA256.hexdigest(spec_payload.fetch("source")), spec_payload.fetch("transformed_hash"))
    assert_equal(spec_payload.fetch("transformed_hash"), loaded.modules.fetch("entry.rb").transformed_hash)
  end

  def test_runtime_bundle_format_computes_transformed_hash_for_older_bundles
    parsed = JSON.parse(board_bundle_payload.delete_prefix(Klenod::Runtime::BundleFormat::MAGIC))
    spec_payload = parsed.fetch("modules").fetch("entry.rb")
    spec_payload.delete("transformed_hash")
    payload = Klenod::Runtime::BundleFormat::MAGIC + JSON.generate(parsed)

    loaded = Klenod::Runtime.load_bundle(StringIO.new(payload))

    assert_equal(Digest::SHA256.hexdigest(spec_payload.fetch("source")), loaded.modules.fetch("entry.rb").transformed_hash)
  end

  def test_runtime_bundle_format_does_not_duplicate_transformed_source_in_source_maps
    source = "# SourceMapMark:1\nVALUE = 1\n"
    source_map = Klenod::Runtime::SourceMap::SourceMap.parse("VALUE = 1\n", source)
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              source,
              {},
              source_map,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            )
        },
        {}
      )

    payload = Klenod::Runtime::BundleFormat.dump(bundle)
    parsed = JSON.parse(payload.delete_prefix(Klenod::Runtime::BundleFormat::MAGIC))
    loaded = Klenod::Runtime.load_bundle(StringIO.new(payload))

    refute_includes(parsed.fetch("modules").fetch("entry.rb").fetch("source_map"), "output")
    assert_equal(1, parsed.fetch("modules").fetch("entry.rb").fetch("source_map").fetch("marks_by_output_line").fetch("1"))
    assert_equal(source, loaded.load("entry").source_map.output)
  end

  def test_runtime_load_bundle_rejects_invalid_format
    error = assert_raises(Klenod::Runtime::BundleFormatError) do
      Klenod::Runtime.load_bundle(StringIO.new("not a klenod bundle"))
    end

    assert_includes(error.message, "Invalid Klenod bundle header")
  end

  def test_runtime_load_bundle_rejects_invalid_json
    error = assert_raises(Klenod::Runtime::BundleFormatError) do
      Klenod::Runtime.load_bundle(StringIO.new("#{Klenod::Runtime::BundleFormat::MAGIC}{"))
    end

    assert_includes(error.message, "Invalid Klenod bundle JSON")
  end

  def test_runtime_load_bundle_rejects_unsupported_format_version
    payload =
      JSON.generate(
        "format_version" => 999,
        "runtime_version" => Klenod::Runtime::VERSION,
        "entrypoints" => {},
        "modules" => {},
        "assets" => {}
      )

    error = assert_raises(Klenod::Runtime::BundleFormatError) do
      Klenod::Runtime.load_bundle(StringIO.new("#{Klenod::Runtime::BundleFormat::MAGIC}#{payload}"))
    end

    assert_includes(error.message, "Unsupported Klenod bundle format version")
  end

  def test_bundle_format_round_trips_dates_times_and_non_finite_floats
    value = {
      date: Date.new(1979, 5, 27),
      utc: Time.utc(1979, 5, 27, 7, 32, 0.5r),
      offset: Time.new(1979, 5, 27, 7, 32, 0, "-05:00"),
      floats: [Float::INFINITY, -Float::INFINITY, 1.5]
    }
    format = Klenod::Runtime::BundleFormat

    copy = format.decode_value(JSON.parse(JSON.generate(format.encode_value(value))))

    assert_equal(value.except(:floats), copy.except(:floats))
    assert_predicate(copy.fetch(:utc), :utc?)
    assert_equal(-18_000, copy.fetch(:offset).utc_offset)
    assert_equal(value.fetch(:floats), copy.fetch(:floats))
    assert_predicate(format.decode_value(format.encode_value(Float::NAN)), :nan?)
  end

  def test_bundle_load_entrypoints_evaluates_each_entrypoint_once
    Dir.mktmpdir do |dir|
      result_path = "#{dir}/entries.txt"
      bundle =
        Klenod::Runtime::Bundle.new(
          {"one" => "one.rb", "two" => "two.rb"},
          {
            "one.rb" =>
              Klenod::Runtime::ModuleSpec.new(
                "one.rb",
                "one.rb",
                "File.open(#{result_path.inspect}, \"a\") { |file| file.write(\"one\\n\") }",
                {},
                nil,
                0,
                Klenod::Runtime::Mod.constant_name_for("one.rb")
              ),
            "two.rb" =>
              Klenod::Runtime::ModuleSpec.new(
                "two.rb",
                "two.rb",
                "File.open(#{result_path.inspect}, \"a\") { |file| file.write(\"two\\n\") }",
                {},
                nil,
                0,
                Klenod::Runtime::Mod.constant_name_for("two.rb")
              )
          },
          {}
        )

      bundle.load_entrypoints
      bundle.load_entrypoints

      assert_equal("one\ntwo\n", File.binread(result_path))
    end
  end

  def test_runtime_load_executable_bundle_reads_payload_after_end_marker
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              "VALUE = 1",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            )
        },
        {}
      )

    Tempfile.create("klenod-executable") do |file|
      file.binmode
      file.write("# encoding: ASCII-8BIT\n__END__\n")
      file.write(Klenod::Runtime::BundleFormat.dump(bundle))
      file.close

      loaded = Klenod::Runtime.load_executable_bundle(file.path)

      assert_equal(1, loaded.exports("entry")::VALUE)
    end
  end

  def test_bundle_asset_helpers
    asset =
      Klenod::Runtime::AssetSpec.new(
        "styles/home.css",
        "abc123",
        "/assets/home.abc123.css",
        "text/css",
        {}
      )
    bundle = Klenod::Runtime::Bundle.new({}, {}, {asset.output_path => asset})

    assert_same(asset, bundle.asset("/assets/home.abc123.css"))
    assert_equal([asset], bundle.assets_for("styles/home.css"))
    assert_equal([asset], bundle.each_asset.to_a)
    assert_raises(KeyError) { bundle.asset("/assets/missing.css") }
  end

  def test_bundle_assets_for_module_returns_reachable_filtered_assets
    root_css_asset =
      Klenod::Runtime::AssetSpec.new(
        "styles/root.css",
        "root123",
        "/assets/root.root123.css",
        "text/css",
        {type: :css}
      )
    layout_css_asset =
      Klenod::Runtime::AssetSpec.new(
        "styles/layout.css",
        "layout123",
        "/assets/layout.layout123.css",
        "text/css",
        {type: :css}
      )
    entry_css_asset =
      Klenod::Runtime::AssetSpec.new(
        "entry.rb",
        "entry123",
        "/assets/entry.entry123.css",
        "text/css",
        {type: :css}
      )
    css_asset =
      Klenod::Runtime::AssetSpec.new(
        "styles/card.css",
        "abc123",
        "/assets/card.abc123.css",
        "text/css",
        {type: :css}
      )
    image_asset =
      Klenod::Runtime::AssetSpec.new(
        "images/logo.png",
        "def456",
        "/assets/logo.def456.png",
        "image/png",
        {type: :image}
      )
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "styles/root.css" =>
            Klenod::Runtime::ModuleSpec.new(
              "styles/root.css",
              "styles/root.css",
              "",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("styles/root.css")
            ),
          "styles/layout.css" =>
            Klenod::Runtime::ModuleSpec.new(
              "styles/layout.css",
              "styles/layout.css",
              "",
              {"root" => Klenod::Runtime::ImportSpec.new("styles/root.css", nil, true)},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("styles/layout.css")
            ),
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              "",
              {"component" => Klenod::Runtime::ImportSpec.new("components/card.rb", nil, true)},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            ),
          "components/card.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "components/card.rb",
              "components/card.rb",
              "",
              {"styles" => Klenod::Runtime::ImportSpec.new("styles/card.css", {title: "title_hash"}, true)},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("components/card.rb")
            ),
          "styles/card.css" =>
            Klenod::Runtime::ModuleSpec.new(
              "styles/card.css",
              "styles/card.css",
              "",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("styles/card.css")
            )
        },
        {
          root_css_asset.output_path => root_css_asset,
          layout_css_asset.output_path => layout_css_asset,
          entry_css_asset.output_path => entry_css_asset,
          css_asset.output_path => css_asset,
          image_asset.output_path => image_asset
        }
      )

    assert_equal([entry_css_asset, css_asset], bundle.assets_for_module("entry.rb", type: :css))
    assert_equal([entry_css_asset, css_asset], bundle.assets_for_module("entry.rb", content_type: "text/css"))
    assert_equal([entry_css_asset], bundle.assets_for_module("entry.rb", type: :css, recursive: false))
    assert_equal([], bundle.assets_for_module("entry.rb", type: :image))
    assert_equal([root_css_asset, layout_css_asset, entry_css_asset, css_asset], bundle.assets_for_module(["styles/layout.css", "entry.rb"], type: :css))
    assert_equal(
      [
        Klenod::Runtime::AssetReference.new(index: 0, asset: root_css_asset),
        Klenod::Runtime::AssetReference.new(index: 1, asset: layout_css_asset),
        Klenod::Runtime::AssetReference.new(index: 2, asset: entry_css_asset),
        Klenod::Runtime::AssetReference.new(index: 4, asset: css_asset)
      ],
      bundle.asset_references_for_module(["styles/layout.css", "entry.rb"], type: :css)
    )
    assert_equal([layout_css_asset, entry_css_asset], bundle.assets_for_module(["styles/layout.css", "entry.rb"], type: :css, recursive: false))
    assert_equal([0, 1], bundle.asset_references_for_module(["styles/layout.css", "entry.rb"], type: :css, recursive: false).map(&:index))
  end

  def test_bundle_assets_for_module_keeps_bundle_order_across_module_names
    id = "app:/entry.rb"
    assets =
      ["entry.rb", id, "other.rb", "entry.rb"].each_with_index.to_h do |logical_name, index|
        path = "/#{index}.css"
        [path, Klenod::Runtime::AssetSpec.new(logical_name, index.to_s, path, "text/css", {type: :css})]
      end
    spec = Klenod::Runtime::ModuleSpec.new(id, "entry.rb", "", {}, nil, 0, Klenod::Runtime::Mod.constant_name_for(id))
    bundle = Klenod::Runtime::Bundle.new({"entry" => id}, {id => spec}, assets)

    [bundle, Marshal.load(Marshal.dump(bundle))].each do |subject|
      assert_equal(
        ["/0.css", "/1.css", "/3.css"],
        subject.assets_for_module("entry", type: :css).map(&:output_path)
      )
    end
  end

  def test_bundle_assets_for_module_finds_assets_named_for_virtual_module_ids
    virtual_id = "virtual:klenod/google_fonts/source_sans.rb?url=source-sans"
    google_css_asset =
      Klenod::Runtime::AssetSpec.new(
        virtual_id,
        "font123",
        "/assets/google-fonts.font123.css",
        "text/css",
        {type: :css, google_fonts: true}
      )
    root_css_asset =
      Klenod::Runtime::AssetSpec.new(
        "styles/root.css",
        "root123",
        "/assets/root.root123.css",
        "text/css",
        {type: :css}
      )
    bundle =
      Klenod::Runtime::Bundle.new(
        {"root" => "app:/styles/root.css"},
        {
          "app:/styles/root.css" =>
            Klenod::Runtime::ModuleSpec.new(
              "app:/styles/root.css",
              "styles/root.css",
              "",
              {"font" => Klenod::Runtime::ImportSpec.new(virtual_id, nil, true)},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("app:/styles/root.css")
            ),
          virtual_id =>
            Klenod::Runtime::ModuleSpec.new(
              virtual_id,
              "klenod/google_fonts/source_sans.rb",
              "",
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for(virtual_id)
            )
        },
        {
          google_css_asset.output_path => google_css_asset,
          root_css_asset.output_path => root_css_asset
        }
      )

    assert_equal(
      [google_css_asset, root_css_asset],
      bundle.assets_for_module("root", type: :css)
    )
  end

  private

  def board_bundle_payload
    source = <<~RUBY
      class Board
        attr_reader :title

        def initialize(title)
          @title = title
        end
      end
    RUBY
    bundle =
      Klenod::Runtime::Bundle.new(
        {"entry" => "entry.rb"},
        {
          "entry.rb" =>
            Klenod::Runtime::ModuleSpec.new(
              "entry.rb",
              "entry.rb",
              source,
              {},
              nil,
              0,
              Klenod::Runtime::Mod.constant_name_for("entry.rb")
            )
        },
        {}
      )

    Klenod::Runtime::BundleFormat.dump(bundle)
  end
end
