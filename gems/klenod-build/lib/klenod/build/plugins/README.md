# Built-in Build Plugins

This directory contains the built-in plugins for `klenod-build`.

Plugins can:

- resolve dependencies
- load source content
- transform source
- emit assets
- add watched companion file patterns
- provide import values
- provide runtime import values

Collection hooks run before application code evaluation. Runtime import values must serialize cleanly and must not require build-only dependencies.

Read [Graph And Plugin Phases](../../../../../../docs/graph-and-plugin-phases.md) for the full collection and evaluation model.

## Hook Summary

Plugins participate in graph collection through these hooks:

- `resolve`: maps a dependency to a module id.
- `load`: provides source for virtual modules or custom files.
- `transform`: rewrites source and records dependencies, assets, metadata, source maps, and watched patterns.
- `finalize`: adjusts a transform after eager dependency records are collected.
- `import_value`: provides the value that development code receives from an evaluated import.
- `runtime_import_value`: provides the value or instruction that a runtime bundle stores.

Plugins can also implement `invalidate_module_ids` for custom invalidation, and `join_assets` to join the assets of a chunk themselves.

When `context.analysis?` is true, the graph is being collected for tooling rather than a build. Keep the record shape but skip fetches, whole-file hashing, compilation, and asset bytes; see [Graph and Plugin Phases](../../../../../../docs/graph-and-plugin-phases.md).

## Default Plugin Set

`Klenod::Build::Context.default_plugins` includes:

- `RubyPlugin`
- `IntlPlugin`
- `HamlPlugin`
- `MarkdownPlugin`
- `GemImportPlugin`
- `SvgPlugin`
- `ImagePlugin`
- `JsonPlugin`
- `YamlPlugin`
- `TomlPlugin`
- `TextPlugin`

`GoogleFontsPlugin` and `RouterPlugin` are built in but opt-in. Application testing is provided separately by `klenod-test`.

CSS and JavaScript support live in separate plugin gems:

- `klenod-plugin-css`
- `klenod-plugin-javascript`

Each built-in plugin namespace provides `.new(...)` as its public constructor.
The returned implementation class is available as `Plugin`, leaving room for
helpers, errors, and value objects beside it.

## RubyPlugin

Handles `.rb` modules.

- Rewrites `import(...)` and `lazy_import(...)` calls into Klenod runtime imports.
- Rewrites `import_glob(...)` calls into deterministic import hashes.
- Collects Ruby import dependencies.
- Records watched patterns for glob imports so file add/remove updates invalidate the importer.
- Leaves non-Ruby files untouched.

Configuration: none.

Glob imports are eager by default:

```ruby
Images = import_glob("./gallery/*.{jpg,png}?width=320&format=webp")
```

The returned hash uses matched path specifiers without query strings as keys.

The query string applies to each generated dependency. Use `eager: false` for lazy values:

```ruby
Pages = import_glob("./pages/*.rb", eager: false)
```

## HamlPlugin

Handles `.haml` modules.

- Transforms Haml templates into Ruby component classes exported as `Default`.
- Rewrites Haml-side imports.
- Supports `import_glob(...)` in Haml Ruby code and Ruby filters.
- Supports `:markdown` filters rendered through factory calls and `:plain` filters as literal text.
- Accepts empty `:ruby` filters and Ruby keyword splats in dynamic brace-style attributes.
- Supports Haml component references such as `%Card`.
- Adds companion dependencies for `Component.css` and translations from `Component.intl.*.toml`.
- Emits source maps so runtime errors can be mapped back to Haml source.

Configuration:

```ruby
Klenod::Build::Plugins::HamlPlugin.new(
  component_base_class: "Example::Component",
  factory: "Example::H",
  component_children: :lazy,
  refinements: %w[Example::TextRefinements],
  variables: {
    global: "@__props",
    class: "Example::Context.current",
    instance: "@__state"
  },
  i18n: {
    class: "Example::Translator",
    constant: "I18n"
  },
  cache_static_subtrees: false
)
```

- `component_base_class`: Ruby constant path used as the generated component superclass. Defaults to `"Object"`.
- `factory`: Ruby constant path used for generated HTML/component calls. Defaults to `"Object"`.
- `component_children`: controls how children of constant-named component tags such as `%Card` are passed to the factory. `:eager` generates positional children and is the default; `:lazy` generates a block whose result is an array of children. Lazy mode lets a framework defer and memoize child or slot evaluation.
- `variables`: optional receiver expressions for app-style global, class, and instance variables in Haml Ruby code. For example, `global: "@__props"` compiles `$title` to `(@__props)[:title]` and `$*` to `@__props`, while `instance: "@__state"` makes `@count` read and assign `(@__state)[:count]`. Use `**$*` to forward all global props; no separate splat option is needed. Built-in Ruby globals, underscore-prefixed framework variables, and variable names in symbols such as `:@count` are left untouched.
- Bare method names in parenthesized event attributes are preserved as symbols, so `(on-change=handle_change)` passes `on_change: :handle_change` without calling the method during rendering. Set `event_handler` to a framework constant path to compile those references through its `callback(component, method_name)` method instead.
- `i18n`: optional translation helper configuration. `class` is the helper's Ruby constant path. `constant` names the generated component constant and defaults to `I18n`.
- `refinements`: ordered array of Ruby constant-path strings, defaulting to `[]`. Each path is passed to `using` inside the generated class before its Ruby code and render method. Load these modules before evaluating components in development or from a production bundle; the plugin does not require or import them. Undefined constants raise `NameError` at evaluation time.
- `cache_static_subtrees`: optional experimental optimization. When enabled, fully static Haml tag subtrees are compiled once into frozen constants and reused across renders. Defaults to `false`.

`:markdown` filters use `MarkdownPlugin`'s source-root component map convention when `markdown-components.rb` exists.

An empty `:ruby` filter is valid. Dynamic brace-style attributes can forward a Ruby keyword hash alongside explicit values:

```haml
%Button{ **button_props, disabled: $disabled } Save
```

With the default `component_children: :eager`, component children are generated as positional factory arguments:

```ruby
Example::H[Card, Example::H[:p, "Body"], title: "Hello"]
```

With `component_children: :lazy`, the same component call is generated with a block:

```ruby
Example::H[Card, title: "Hello"] do
  [Example::H[:p, "Body"]]
end
```

The configured factory decides when to call the block and whether to memoize its result.

## GemImportPlugin

Handles `gem://...` module ids.

- Resolves `gem://gem-name/path` through `Gem::Specification.find_by_name("gem-name")`.
- Loads files from a controlled import root inside the gem, `klenod/` by default.
- Supports extensionless imports using `.rb` and `.haml` by default.
- Keeps relative imports inside the same gem scheme, so `import("./Icon")` from `gem://ui/components/Button.rb` resolves to `gem://ui/components/Icon.rb`.
- Keeps leading-slash imports inside the gem import root, so `import("/tokens.css")` from `gem://ui/components/Button.rb` resolves to `gem://ui/tokens.css`.
- Allows app imports explicitly with `app:/...`.
- Rejects paths that escape the configured gem import root.

Configuration:

```ruby
Klenod::Build::Plugins::GemImportPlugin.new(
  import_root: "klenod",
  extensions: [".rb", ".haml"]
)
```

- `import_root`: directory inside each gem exposed to Klenod imports.
- `extensions`: extension resolution order for extensionless gem imports.

## MarkdownPlugin

Handles `.md` modules and Haml `:markdown` filters through `kramdown` with the GFM parser.

- Transforms Markdown files into Ruby component classes exported as `Default`.
- Parses optional YAML frontmatter and exposes it as `Default::Frontmatter`.
- Renders Markdown elements as factory calls, not raw HTML strings.
- Converts raw HTML elements in Markdown into factory calls too.
- Imports images in `.md` files whose path starts with `./` or `../`, and sets their `src`, `width` and `height`. Other paths, raw `<img>` elements and images in Haml `:markdown` filters are left as they are.
- Uses `/markdown-components.rb` when present to map Markdown tags to components.

Configuration:

```ruby
Klenod::Build::Plugins::MarkdownPlugin.new(
  component_base_class: "Example::Component",
  factory: "Example::H",
  cache_path: nil
)
```

- `cache_path`: optional directory that keeps the Ruby each `.md` file compiles to, so an unchanged file is not compiled again in the next process. `nil` disables the cache. There is one entry per file, replaced when the file's text, the plugin's options or the installed Klenod or kramdown changes. Frontmatter is read on every run and is not part of the entry. Haml `:markdown` filters are not cached.

Markdown component map convention:

```ruby
# src/markdown-components.rb
Heading = import("/components/MarkdownHeading.haml")
Link = import("/components/MarkdownLink.haml")

Default = {
  h1: Heading,
  a: Link
}.freeze
```

Unmapped tags fall back to symbol tags such as `:p`, `:a`, and `:code`.

Markdown modules and Haml modules with `:markdown` filters watch `markdown-components.rb`. Adding, editing, or removing the map reloads affected modules.

## IntlPlugin

Provides translation helpers for Haml companion files.

- Looks for files matching `Component.intl.<locale>.toml`.
- Parses them with `toml-rb`.
- Returns translations keyed by locale.

Configuration: none.

`HamlPlugin` uses this plugin. It does not transform standalone modules.

## GoogleFontsPlugin

Handles Google Fonts CSS imports such as `https://fonts.googleapis.com/css2?...`.

- Resolves Google Fonts CSS URLs imported from CSS.
- Downloads the raw Google CSS, optionally through a persistent raw-CSS cache.
- Parses `@font-face` metadata.
- Generates metric-adjusted local fallback faces to reduce layout shift while web fonts load.
- Rewrites `fonts.gstatic.com` font URLs to local emitted font assets.
- Emits the rewritten Google Fonts CSS as a normal CSS asset.
- Emits font files as lazy IO-generated assets.

Configuration:

```ruby
Klenod::Build::Plugins::GoogleFontsPlugin.new(
  fetcher: nil,
  cache_path: nil,
  refresh_cache: false,
  adjust_font_fallback: true
)
```

- `fetcher`: optional object/lambda used for downloading. It must respond to `call(url)`. If it also responds to `write(url, io)`, font downloads stream through that method.
- `cache_path`: optional directory for raw Google CSS responses, keyed by full URL. `nil` disables the cache.
- `refresh_cache`: when true, fetches and replaces cached CSS even if a cached response exists.
- `adjust_font_fallback`: when true, emits a `"<Family> Fallback"` face backed by Times New Roman for serif fonts, Courier New for monospace fonts, or Arial for other categories. Metrics are derived from the vendored [Capsize](https://github.com/seek-oss/capsize) collection.

Add the generated family immediately after the web font in application CSS:

```css
:root {
  --font-sans: "Source Sans 3", "Source Sans 3 Fallback", system-ui, sans-serif;
}
```

If a Google Font is newer than the vendored snapshot, the plugin warns and keeps the original Google CSS without an adjusted fallback for that family. Maintainers can refresh the snapshot to the latest Capsize revision with `bundle exec rake google_fonts:metrics:update`. The generated notice records the exact upstream commit used.

## SvgPlugin

Handles `.svg` modules.

- Emits the SVG file as a browser asset.
- Exports an immutable `SvgMetadata` value with `src`, `width`, `height`, `content_type`, and `aspect_ratio`.
- Reads dimensions from `<svg width height>` or derives them from `viewBox`.
- Rejects query parameters for SVG imports.

Configuration: none.

## ImagePlugin

Handles raster image modules:

- `.avif`
- `.gif`
- `.jpeg`
- `.jpg`
- `.png`
- `.webp`

Behavior:

- Uses path-backed loading so original image bytes are not stored in graph records.
- Computes source hashes with a streaming file digest.
- Reads dimensions from the source path with `image_size`.
- Emits the original image as a source-path asset unless import query parameters require a generated default asset.
- Emits resized variants as generated CPU assets using RMagick.
- Exports an immutable `ImageMetadata` value with `src`, `width`, `height`, `content_type`, `aspect_ratio`, `variants`, `srcset`, and `sizes`.
- Represents generated variants as immutable `ImageVariant` values with matching base fields plus `format`, `descriptor`, and `quality`.

Configuration:

```ruby
Klenod::Build::Plugins::ImagePlugin.new(
  widths: [320, 640, 960],
  formats: ["webp", "jpeg"]
)
```

- `widths`: default variant widths when an import does not provide `?width=...`.
- `formats`: default variant formats when an import does not provide `?format=...`. Defaults to the source file format.

Import query parameters:

```ruby
import("hero.jpg?width=320,640&format=webp,jpeg&quality=82")
```

`format` applies to variants. When explicitly provided, it also applies to the default `src` asset.

`quality` applies to generated default and variant assets for image formats that support it.

Overlapping variants from separate imports are deduplicated by source path, source hash, width, format, and quality.

## DataPlugin And Data Formats

`DataPlugin` is a base class for structured/text data import plugins.

Built-in subclasses:

- `JsonPlugin`: `.json`, parsed with `JSON.parse`.
- `YamlPlugin`: `.yaml`, `.yml`, parsed with `YAML.safe_load`.
- `TomlPlugin`: `.toml`, parsed with `TomlRB.parse`.
- `TextPlugin`: `.txt`, `.text`, imported as strings.

Behavior:

- Transforms supported files into Ruby modules exporting `Default`.
- Development imports return the parsed/default value.
- Runtime bundle imports serialize the parsed data directly.
- Imported values are deeply frozen in development and in bundles.
- Dates import as `Date` and datetimes as `Time`. TOML local datetimes and local times become UTC `Time` values with the same clock time.
- Non-finite floats such as TOML `inf` and `nan` survive development imports and bundles.

Configuration: none for built-in subclasses.

## RouterPlugin

Generates an optional virtual router module.

- Discovers page, route, layout, error, and not-found modules under a pages directory.
- Supports dynamic, catch-all, optional catch-all, route-group, parallel, and intercepted route segment syntax.
- Uses lazy imports in generated router code so route modules are not evaluated at startup.
- Exposes route matches with page, handler, layouts, slots, params, and route metadata.

Configuration:

```ruby
Klenod::Build::Plugins::RouterPlugin.new(
  specifier: "virtual:router",
  pages_dir: "pages",
  extensions: [".rb", ".haml"],
  route_base_class: "Example::Route"
)
```

- `specifier`: import specifier for the generated router module.
- `pages_dir`: source-root-relative directory to scan.
- `extensions`: page/layout/route implementation extensions.
- `route_base_class`: optional Ruby constant path used for generated route metadata classes.

Route-adjacent tests may use any `+*.test.rb` filename, such as
`+page.test.rb`. They are ignored by route discovery and remain normal
`klenod-test` entrypoints, so they can import the neighboring page with
`Page = import("./+page.haml")`.
