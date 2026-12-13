# frozen_string_literal: true

require "minitest/autorun"

require_relative "asset"
require_relative "asset_chunker"

class Klenod::Build::AssetChunker::Test < Minitest::Test
  def test_joins_assets_that_are_adjacent_in_every_sequence
    root, layout, card, home, about = assets(:root, :layout, :card, :home, :about)

    chunks = chunk([[root, layout, card, home], [root, layout, about]], max_extra_bytes: 0)

    assert_equal([%w[root layout], %w[card home]], names(chunks))
  end

  def test_does_not_join_assets_that_another_sequence_separates
    root, card, home = assets(:root, :card, :home)

    chunks = chunk([[root, home], [root, card, home]], max_extra_bytes: 0)

    assert_equal([], names(chunks))
  end

  def test_does_not_join_assets_that_sequences_order_differently
    first, second = assets(:first, :second)

    chunks = chunk([[first, second], [second, first]], max_extra_bytes: 1_000_000)

    assert_equal([], names(chunks))
  end

  def test_without_extra_bytes_keeps_assets_of_different_sequences_apart
    root, home, about = assets(:root, :home, :about)

    chunks = chunk([[root, home], [root, about]], max_extra_bytes: 0)

    assert_equal([], names(chunks))
  end

  def test_joins_assets_of_different_sequences_within_the_extra_bytes
    root = asset(:root, bytes: "r" * 100)
    home = asset(:home, bytes: "h" * 10)
    about = asset(:about, bytes: "a" * 500)

    chunks = chunk([[root, home], [root, about]], max_extra_bytes: 10)

    assert_equal([%w[root home]], names(chunks))
  end

  def test_extra_bytes_add_up_for_each_sequence
    root = asset(:root, bytes: "r" * 100)
    first = asset(:first, bytes: "1" * 6)
    second = asset(:second, bytes: "2" * 6)

    # The third sequence would load both `first` and `second` as extras.
    chunks = chunk([[root, first, second], [root, first], [root]], max_extra_bytes: 10)

    assert_equal([%w[root first]], names(chunks))
  end

  def test_keeps_an_unchunkable_asset_out_of_chunks
    root, layout, home = assets(:root, :layout, :home)
    mapped = asset(:mapped, metadata: {chunk: false})

    chunks = chunk([[root, mapped, layout, home]])

    assert_equal([%w[layout home]], names(chunks))
  end

  def test_rechecks_the_budget_for_already_queued_merges
    first = asset(:first, bytes: "f" * 100)
    second = asset(:second, bytes: "s" * 100)
    first_extra = asset(:first_extra, bytes: "f" * 6)
    second_extra = asset(:second_extra, bytes: "s" * 6)
    separator = asset(:separator, metadata: {chunk: false})

    chunks = chunk([[first, first_extra], [second, second_extra], [first, separator, second]], max_extra_bytes: 10)

    assert_equal([%w[first first_extra]], names(chunks))
  end

  def test_updates_neighbors_when_groups_share_only_part_of_a_chunk
    first = asset(:first, bytes: "f" * 10)
    extra = asset(:extra, bytes: "x")
    last = asset(:last, bytes: "l" * 10)

    chunks = chunk([[first, extra, last], [first, last]], max_extra_bytes: 1)

    assert_equal([%w[first extra last]], names(chunks))
  end

  def test_a_head_asset_only_starts_a_chunk
    root, home = assets(:root, :home)
    fonts = asset(:fonts, metadata: {chunk: :head})

    chunks = chunk([[root, fonts, home]])

    assert_equal([%w[fonts home]], names(chunks))
  end

  def test_ignores_an_asset_repeated_in_a_sequence
    root, home = assets(:root, :home)

    chunks = chunk([[root, home, root]])

    assert_equal([%w[root home]], names(chunks))
  end

  def test_no_sequences_give_no_chunks
    assert_equal([], chunk([]))
    assert_equal([], chunk([[]]))
  end

  private

  def chunk(sequences, **options)
    Klenod::Build::AssetChunker.new(sequences, **options).chunks
  end

  def names(chunks)
    chunks.map { |members| members.map(&:logical_name) }
  end

  def assets(*names)
    names.map { asset(it) }
  end

  def asset(name, bytes: ".#{name} {}", metadata: {})
    Klenod::Build::Asset.new(name.to_s, "hash", "/#{name}.css", nil, bytes, "text/css", {type: :css, **metadata})
  end
end
