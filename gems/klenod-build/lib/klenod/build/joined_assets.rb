# frozen_string_literal: true

module Klenod
  module Build
    # What a plugin's `join_assets` returns for one chunk: the chunk's bytes,
    # and assets to emit beside it, such as its source map.
    JoinedAssets = Data.define(:bytes, :assets) do
      def initialize(bytes:, assets: [])
        super
      end
    end
  end
end
