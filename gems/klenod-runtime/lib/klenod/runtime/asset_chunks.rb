# frozen_string_literal: true

module Klenod
  module Runtime
    # A chunk is an asset whose bytes are several other assets joined in
    # order. It lists them as `metadata[:members]`, by output path. The
    # members stay in the bundle, so a chunk only replaces them where that
    # keeps the order of the references and fits the extra-byte budget.
    class AssetChunks
      def initialize(assets)
        @chunks_by_member = {}
        @member_positions = {}

        assets.each do |asset|
          members = asset.metadata && asset.metadata[:members]
          next unless members

          @member_positions[asset.output_path] = members.each_with_index.to_h
          members.each { |member| @chunks_by_member[member] = asset }
        end
      end

      def empty?
        @chunks_by_member.empty?
      end

      # Replaces each run of references with the chunk that contains them. A
      # chunk whose members are not next to each other here, or not in the
      # chunk's order, would reorder the assets, so those members are kept as
      # they are.
      def apply(references)
        return references if empty?

        usable = usable_chunks(references)
        return references if usable.empty?

        emitted = {}
        references.filter_map do |reference|
          chunk = @chunks_by_member[reference.asset.output_path]
          next reference unless chunk && usable.key?(chunk.output_path)
          next if emitted.key?(chunk.output_path)

          emitted[chunk.output_path] = true
          AssetReference.new(index: reference.index, asset: chunk)
        end
      end

      private

      def usable_chunks(references)
        positions = {}
        references.each_with_index do |reference, position|
          chunk = @chunks_by_member[reference.asset.output_path]
          (positions[chunk.output_path] ||= []) << position if chunk
        end

        extra_bytes_by_type = Hash.new(0)
        positions.select do |chunk_output_path, chunk_positions|
          next false unless contiguous?(chunk_positions)

          member_positions = @member_positions.fetch(chunk_output_path)
          member_paths = chunk_positions.map { |position| references.fetch(position).asset.output_path }
          member_indices = member_paths.map { |path| member_positions.fetch(path) }
          next false unless member_indices.each_cons(2).all? { |previous, following| previous < following }
          next true if member_indices.length == member_positions.length

          metadata = @chunks_by_member.fetch(member_paths.first).metadata
          limit = metadata[:max_extra_bytes]
          sizes = metadata[:member_bytesizes]
          next false unless limit && sizes

          type = metadata.fetch(:type)
          extra_bytes = sizes.sum - member_indices.sum { |index| sizes.fetch(index) }
          total = extra_bytes_by_type[type] + extra_bytes
          next false if total > limit

          extra_bytes_by_type[type] = total
          true
        end
      end

      def contiguous?(positions)
        positions.last - positions.first == positions.length - 1
      end
    end
  end
end
