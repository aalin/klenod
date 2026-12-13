# frozen_string_literal: true

require "minitest/autorun"

require_relative "../runtime"

class Klenod::Runtime::AssetChunks::Test < Minitest::Test
  AssetSpec = Klenod::Runtime::AssetSpec
  AssetReference = Klenod::Runtime::AssetReference
  ModuleSpec = Klenod::Runtime::ModuleSpec

  def test_replaces_adjacent_members_with_their_chunk
    chunks = chunks_for(chunk("/chunk.1.css", "/a.css", "/b.css"))

    result = chunks.apply(references("/root.css", "/a.css", "/b.css", "/page.css"))

    assert_equal(["/root.css", "/chunk.1.css", "/page.css"], result.map { it.asset.output_path })
    assert_equal([0, 1, 3], result.map(&:index))
  end

  def test_uses_a_chunk_when_only_some_members_are_referenced
    chunks = chunks_for(chunk("/chunk.1.css", "/a.css", "/b.css", "/c.css"))

    result = chunks.apply(references("/a.css", "/c.css", "/page.css"))

    assert_equal(["/chunk.1.css", "/page.css"], result.map { it.asset.output_path })
  end

  def test_keeps_members_that_are_not_adjacent
    chunks = chunks_for(chunk("/chunk.1.css", "/a.css", "/b.css"))
    references = references("/a.css", "/other.css", "/b.css")

    assert_equal(references, chunks.apply(references))
  end

  def test_extra_byte_budget_applies_across_chunks_in_reference_order
    chunks =
      chunks_for(
        chunk("/chunk.1.css", "/a.css", "/b.css", max_extra_bytes: 10),
        chunk("/chunk.2.css", "/c.css", "/d.css", max_extra_bytes: 10)
      )

    assert_equal(
      ["/chunk.2.css", "/a.css"],
      chunks.apply(references("/c.css", "/a.css")).map { it.asset.output_path }
    )
    assert_equal(
      ["/chunk.1.css", "/chunk.2.css"],
      chunks.apply(references("/a.css", "/c.css", "/d.css")).map { it.asset.output_path }
    )
  end

  def test_legacy_chunks_require_all_members
    chunks = chunks_for(chunk("/chunk.1.css", "/a.css", "/b.css", max_extra_bytes: nil))

    assert_equal(["/a.css"], chunks.apply(references("/a.css")).map { it.asset.output_path })
    assert_equal(["/chunk.1.css"], chunks.apply(references("/a.css", "/b.css")).map { it.asset.output_path })
  end

  def test_keeps_members_that_are_not_in_chunk_order
    chunks = chunks_for(chunk("/chunk.1.css", "/a.css", "/b.css"))
    references = references("/b.css", "/a.css")

    assert_equal(references, chunks.apply(references))
  end

  def test_decides_for_each_chunk_separately
    chunks =
      chunks_for(
        chunk("/chunk.1.css", "/a.css", "/b.css"),
        chunk("/chunk.2.css", "/c.css", "/d.css")
      )

    result = chunks.apply(references("/b.css", "/a.css", "/c.css", "/d.css"))

    assert_equal(["/b.css", "/a.css", "/chunk.2.css"], result.map { it.asset.output_path })
  end

  def test_returns_references_unchanged_without_chunks
    chunks = chunks_for
    references = references("/a.css", "/b.css")

    assert_predicate(chunks, :empty?)
    assert_same(references, chunks.apply(references))
  end

  def test_bundle_returns_chunks_for_recursive_lookups
    bundle = bundle_with_chunk

    assert_equal(
      ["/chunk.1.css"],
      bundle.assets_for_module("entry.rb", type: :css).map(&:output_path)
    )
    assert_equal(
      ["/entry.css", "/card.css"],
      bundle.assets_for_module("entry.rb", type: :css, chunked: false).map(&:output_path)
    )
    assert_equal(
      ["/entry.css"],
      bundle.assets_for_module("entry.rb", type: :css, recursive: false).map(&:output_path)
    )
  end

  def test_chunks_round_trip_through_the_bundle_format
    bundle = Klenod::Runtime::BundleFormat.load_bytes(Klenod::Runtime::BundleFormat.dump(bundle_with_chunk))

    assert_equal(["/entry.css", "/card.css"], bundle.asset("/chunk.1.css").metadata.fetch(:members))
    assert_equal(0, bundle.asset("/chunk.1.css").metadata.fetch(:max_extra_bytes))
    assert_equal(["/card.css"], bundle.assets_for_module("card.css", type: :css).map(&:output_path))
    assert_equal(
      ["/chunk.1.css"],
      bundle.asset_references_for_module("entry.rb", type: :css).map { it.asset.output_path }
    )
  end

  private

  def chunks_for(*assets)
    Klenod::Runtime::AssetChunks.new(assets)
  end

  def chunk(output_path, *members, max_extra_bytes: 10)
    metadata = {type: :css_chunk, members: members}
    if max_extra_bytes
      metadata[:max_extra_bytes] = max_extra_bytes
      metadata[:member_bytesizes] = Array.new(members.length, 6)
    end
    AssetSpec.new("chunk:css", "hash", output_path, "text/css", metadata)
  end

  def references(*output_paths)
    output_paths.each_with_index.map do |output_path, index|
      AssetReference.new(index:, asset: AssetSpec.new(output_path, "hash", output_path, "text/css", {type: :css}))
    end
  end

  def bundle_with_chunk
    Klenod::Runtime::Bundle.new(
      {"entry.rb" => "app:/entry.rb"},
      {
        "app:/entry.rb" => module_spec("app:/entry.rb", "entry.rb", {"card" => "app:/card.css"}),
        "app:/card.css" => module_spec("app:/card.css", "card.css", {})
      },
      {
        "/entry.css" => AssetSpec.new("entry.rb", "hash", "/entry.css", "text/css", {type: :css}),
        "/card.css" => AssetSpec.new("card.css", "hash", "/card.css", "text/css", {type: :css}),
        "/chunk.1.css" => chunk("/chunk.1.css", "/entry.css", "/card.css", max_extra_bytes: 0)
      }
    )
  end

  def module_spec(id, source_path, imports)
    ModuleSpec.new(
      id:,
      source_path:,
      source: "",
      imports:,
      source_map: nil,
      version: 0,
      constant_name: Klenod::Runtime::Mod.constant_name_for(id)
    )
  end
end
