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

      Chunk = Data.define(:members, :occurrences, :bytesize, :order, :placement)
      Occurrence = Struct.new(:chunk, :previous, :following)

      Merge = Data.define(:first, :second, :extra_bytes_by_group, :shared_group_count) do
        def priority
          [extra_bytes_by_group.values.sum.fdiv(shared_group_count), first.order, second.order]
        end
      end

      class MergeQueue
        def initialize
          @entries = []
        end

        def push(merge)
          entry = [merge.priority, merge]
          index = @entries.length
          while index.positive?
            parent = (index - 1) / 2
            break unless earlier?(entry, @entries[parent])

            @entries[index] = @entries[parent]
            index = parent
          end
          @entries[index] = entry
        end

        def pop
          return if @entries.empty?

          first = @entries.first
          last = @entries.pop
          return first.last if @entries.empty?

          index = 0
          while (left = index * 2 + 1) < @entries.length
            right = left + 1
            child = (right < @entries.length && earlier?(@entries[right], @entries[left])) ? right : left
            break unless earlier?(@entries[child], last)

            @entries[index] = @entries[child]
            index = child
          end
          @entries[index] = last
          first.last
        end

        private

        def earlier?(first, second)
          (first.first <=> second.first).negative?
        end
      end

      private_constant :Chunk, :Occurrence, :Merge, :MergeQueue

      def initialize(sequences, max_extra_bytes: DEFAULT_MAX_EXTRA_BYTES)
        @sequences = sequences.map { |sequence| sequence.uniq(&:output_path) }
        @max_extra_bytes = max_extra_bytes
      end

      # Arrays of two or more assets, each in the order to join them.
      def chunks
        chunks = initial_chunks
        queue = MergeQueue.new
        chunks.each { |chunk| enqueue_neighbors(chunk, queue, include_previous: false) }
        extra_bytes = Hash.new(0)

        while (merge = queue.pop)
          first = merge.first
          second = merge.second
          # A candidate can outlive an endpoint or the budget it was queued under.
          next unless chunks[first.order].equal?(first) && chunks[second.order].equal?(second)
          next if merge.extra_bytes_by_group.any? { |group, bytes| extra_bytes[group] + bytes > @max_extra_bytes }

          merge.extra_bytes_by_group.each { |group, bytes| extra_bytes[group] += bytes }
          merged = merge_chunks(first, second)
          chunks[first.order] = merged
          chunks[second.order] = nil
          enqueue_neighbors(merged, queue)
        end

        # Flatten once so growing a chunk never copies its existing members.
        chunks.filter_map { |chunk| chunk.members.flatten if chunk && chunk.members.is_a?(Array) }
      end

      private

      # One chunk per asset, in order of first appearance.
      def initial_chunks
        chunks = {}
        @sequences.each_with_index do |sequence, group|
          previous = nil
          sequence.each do |asset|
            chunk = chunks[asset.output_path] ||= Chunk.new(asset, {}, asset.bytes.bytesize, chunks.length, asset.metadata[:chunk])
            occurrence = Occurrence.new(chunk, previous)
            chunk.occurrences[group] = occurrence
            previous.following = occurrence if previous
            previous = occurrence
          end
        end
        chunks.values
      end

      def merge_chunks(first, second)
        occurrences = second.occurrences.merge(first.occurrences)
        merged = Chunk.new([first.members, second.members], occurrences, first.bytesize + second.bytesize, first.order, first.placement)

        occurrences.each do |group, occurrence|
          if first.occurrences.key?(group) && (old_second = second.occurrences[group])
            following = old_second.following
            occurrence.following = following
            following.previous = occurrence if following
          end
          occurrence.chunk = merged
        end
        merged
      end

      # A contraction leaves the adjacency of all other pairs intact.
      def enqueue_neighbors(chunk, queue, include_previous: true)
        previous_chunks = {}.compare_by_identity
        following_chunks = {}.compare_by_identity
        chunk.occurrences.each_value do |occurrence|
          previous_chunks[occurrence.previous.chunk] = true if include_previous && occurrence.previous
          following_chunks[occurrence.following.chunk] = true if occurrence.following
        end
        previous_chunks.each_key do |previous|
          merge = merge_for(previous, chunk)
          queue.push(merge) if merge
        end
        following_chunks.each_key do |following|
          merge = merge_for(chunk, following)
          queue.push(merge) if merge
        end
      end

      def merge_for(first, second)
        return if first.placement == false || second.placement == false || second.placement == :head

        shared_group_count = 0
        extra_bytes_by_group = {}
        first.occurrences.each do |group, occurrence|
          if (following = second.occurrences[group])
            return nil unless occurrence.following.equal?(following)

            shared_group_count += 1
          else
            extra_bytes_by_group[group] = second.bytesize
          end
        end
        second.occurrences.each_key do |group|
          extra_bytes_by_group[group] = first.bytesize unless first.occurrences.key?(group)
        end

        Merge.new(first, second, extra_bytes_by_group, shared_group_count)
      end
    end
  end
end
