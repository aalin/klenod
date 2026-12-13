# frozen_string_literal: true

module Klenod
  module Build
    # Decides which assets to join into chunks. Each sequence is the ordered
    # assets one page loads, and a chunk must keep that order in every
    # sequence: two chunks merge only when the second directly follows the
    # first wherever both occur.
    #
    # A merge of chunks that occur in the same sequences costs nothing. Any
    # other merge makes a sequence that has only one of them load the other
    # too, which is allowed while the extra bytes of that sequence stay
    # within `max_extra_bytes`.
    #
    # The plugin that emits an asset can set `metadata[:chunk]` to `false` to
    # keep it out of chunks, or to `:head` when it may only start one.
    class AssetChunker
      DEFAULT_MAX_EXTRA_BYTES = 4096

      Chunk = Data.define(:members, :groups, :bytesize)
      Merge = Data.define(:first, :second, :extra_bytes_by_group, :shared_group_count) do
        def cost
          extra_bytes_by_group.values.sum.fdiv(shared_group_count)
        end
      end

      def initialize(sequences, max_extra_bytes: DEFAULT_MAX_EXTRA_BYTES)
        @sequences = sequences.map { |sequence| sequence.uniq(&:output_path) }
        @max_extra_bytes = max_extra_bytes
      end

      # Arrays of two or more assets, each in the order to join them.
      def chunks
        chunks = initial_chunks
        extra_bytes = Hash.new(0)

        while (merge = best_merge(chunks, extra_bytes))
          merge.extra_bytes_by_group.each { |group, bytes| extra_bytes[group] += bytes }
          merged =
            Chunk.new(
              merge.first.members + merge.second.members,
              merge.first.groups | merge.second.groups,
              merge.first.bytesize + merge.second.bytesize
            )
          chunks = chunks.flat_map do |chunk|
            if chunk.equal?(merge.first)
              [merged]
            elsif chunk.equal?(merge.second)
              []
            else
              [chunk]
            end
          end
        end

        chunks.map(&:members).select { |members| members.length > 1 }
      end

      private

      # One chunk per asset, in order of first appearance.
      def initial_chunks
        groups_by_output_path = {}
        assets = {}
        @sequences.each_with_index do |sequence, group|
          sequence.each do |asset|
            assets[asset.output_path] ||= asset
            (groups_by_output_path[asset.output_path] ||= Set.new) << group
          end
        end

        assets.map do |output_path, asset|
          Chunk.new([asset], groups_by_output_path.fetch(output_path), asset.bytes.bytesize)
        end
      end

      def best_merge(chunks, extra_bytes)
        order = {}.compare_by_identity
        chunks.each_with_index { |chunk, index| order[chunk] = index }

        adjacent_pairs(chunks)
          .filter_map { |first, second| merge_for(first, second, extra_bytes) }
          .min_by { |merge| [merge.cost, order.fetch(merge.first), order.fetch(merge.second)] }
      end

      # Pairs where the second chunk directly follows the first in every
      # sequence that has both.
      def adjacent_pairs(chunks)
        chunk_sequences = chunk_sequences(chunks)
        positions =
          chunk_sequences.map do |chunk_sequence|
            chunk_sequence.each_with_index.with_object({}.compare_by_identity) { |(chunk, index), result| result[chunk] = index }
          end

        chunk_sequences
          .flat_map { |chunk_sequence| chunk_sequence.each_cons(2).to_a }
          .uniq { |first, second| [first.object_id, second.object_id] }
          .select do |first, second|
            (first.groups & second.groups).all? do |group|
              positions.fetch(group).fetch(second) == positions.fetch(group).fetch(first) + 1
            end
          end
      end

      # Each sequence as the chunks it loads, in order.
      def chunk_sequences(chunks)
        chunk_by_output_path = {}
        chunks.each { |chunk| chunk.members.each { |asset| chunk_by_output_path[asset.output_path] = chunk } }

        @sequences.map do |sequence|
          sequence
            .map { |asset| chunk_by_output_path.fetch(asset.output_path) }
            .chunk_while { |previous, following| previous.equal?(following) }
            .map(&:first)
        end
      end

      def merge_for(first, second, extra_bytes)
        return nil if [*first.members, *second.members].any? { |asset| asset.metadata[:chunk] == false }
        return nil if second.members.any? { |asset| asset.metadata[:chunk] == :head }

        extra_bytes_by_group = {}
        (first.groups - second.groups).each { |group| extra_bytes_by_group[group] = second.bytesize }
        (second.groups - first.groups).each { |group| extra_bytes_by_group[group] = first.bytesize }
        return nil if extra_bytes_by_group.any? { |group, bytes| extra_bytes[group] + bytes > @max_extra_bytes }

        Merge.new(first, second, extra_bytes_by_group, (first.groups & second.groups).length)
      end
    end
  end
end
