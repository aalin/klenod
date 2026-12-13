# frozen_string_literal: true

require "tsort"
require "async"

require "klenod/runtime/mod"
require "klenod/runtime/bundle"
require_relative "asset"
require_relative "asset_chunker"
require_relative "asset_generation_queue"
require_relative "errors"
require_relative "source_error"
require_relative "graph/invalidator"
require_relative "hashing"
require_relative "invalidation_result"
require_relative "joined_assets"
require_relative "load_result"
require_relative "module_id"
require_relative "module_record"
require_relative "profiler"
require_relative "resolver"
require_relative "transform_result"
require_relative "watched_pattern"

module Klenod
  module Build
    class Graph
      include TSort

      AsyncResult = Data.define(:value, :error) do
        # ScriptError too, so a syntax error in a module comes back to the
        # parent graph path instead of surfacing as an unhandled Async::Task
        # exception.
        def self.capture
          new(yield, nil)
        rescue StandardError, ScriptError => e
          new(nil, e)
        end

        def self.unwrap(value)
          return value unless value.is_a?(self)

          raise value.error if value.error

          value.value
        end
      end

      FailedModule = Data.define(:error)

      InFlightLoad = Struct.new(:result, :condition) do
        def self.create
          new(nil, Async::Condition.new)
        end

        def wait
          AsyncResult.unwrap(result || condition.wait)
        end

        def finish(result)
          self.result = result
          condition.signal(result)
        end
      end

      attr_reader :records, :mods, :asset_generation_queue, :mode, :profiler, :base, :namespace
      attr_reader :plugins

      def initialize(
        source_dir:,
        plugins:,
        mode: :development,
        base: Runtime::AssetUrl::DEFAULT_BASE,
        asset_generation_concurrency: AssetGenerationQueue::DEFAULT_CONCURRENCY,
        asset_download_concurrency: AssetGenerationQueue::DEFAULT_DOWNLOAD_CONCURRENCY,
        profiler: nil,
        namespace: Module.new,
        analysis: false
      )
        @profiler = profiler || Profiler.new
        @analysis = analysis
        @resolver = Resolver.new(source_dir: source_dir, profiler: @profiler)
        @plugins = plugins
        @mode = mode
        @base = Runtime::AssetUrl.normalize(base)
        @asset_generation_queue =
          AssetGenerationQueue.new(
            concurrency: asset_generation_concurrency,
            download_concurrency: asset_download_concurrency
          )
        @records = {}
        @mods = {}
        @namespace = namespace
        @virtual_sources = {}
        @virtual_metadata = {}
        @virtual_owners = {}
        @loading_tasks = {}
        @source_overrides = {}
        @dependents = {}
        @outdated_module_ids = Set.new
        @chunk_assets = {}
      end

      # Analysis mode collects the graph for tooling such as the language
      # server. Plugins must keep the record shape but skip work whose result
      # is never used there: network fetches, hashing whole files, compiling
      # JavaScript, and building asset bytes.
      def analysis?
        @analysis
      end

      def load(specifier)
        dependency = Dependency.create(specifier: specifier, importer_id: nil, kind: :entrypoint)
        resolved = resolve_dependency(dependency)
        load_module(resolved.module_id)
      end

      def collect(specifier)
        dependency = Dependency.create(specifier: specifier, importer_id: nil, kind: :entrypoint)
        resolved = resolve_dependency(dependency)
        collect_module(resolved.module_id)
      end

      # `asset_groups` lists, for each page, the modules whose assets it
      # loads. Giving it joins their CSS assets into chunks.
      def bundle(entrypoints:, asset_groups: nil, max_extra_bytes: AssetChunker::DEFAULT_MAX_EXTRA_BYTES)
        loaded_entrypoints =
          @profiler.measure(:entrypoints, count: entrypoints.length) do
            entrypoints.to_h do |entrypoint|
              dependency = Dependency.create(specifier: entrypoint, importer_id: nil, kind: :entrypoint)
              resolved = resolve_dependency(dependency)
              [entrypoint, collect_module(resolved.module_id).id.to_s]
            end
          end
        @profiler.measure(:runtime_dependencies) { collect_all_runtime_dependencies }
        if asset_groups
          @profiler.measure(:chunk_assets) { chunk_assets(groups: asset_groups, max_extra_bytes: max_extra_bytes) }
        else
          @chunk_assets.delete(:css)
        end

        @profiler.measure(:bundle_specs) do
          Runtime::Bundle.new(
            loaded_entrypoints,
            runtime_module_specs,
            runtime_asset_specs,
            source_root: source_dir.to_s,
            base: base
          )
        end
      end

      def assets
        [
          *@records.values.select { |record| record.status == :loaded }.flat_map(&:assets),
          *@chunk_assets.values.flatten
        ].to_h { |asset| [asset.output_path, asset] }
      end

      # Joins assets of one type into chunks, so a page loads fewer files.
      # Each group lists the modules one page loads its assets for, and the
      # modules must already be collected. The chunks are added to the assets
      # and replace the earlier chunks of that type, together with any assets
      # a plugin emits beside them. Only build mode chunks.
      def chunk_assets(groups:, type: :css, max_extra_bytes: AssetChunker::DEFAULT_MAX_EXTRA_BYTES)
        @chunk_assets.delete(type)
        return [] unless mode == :build

        sequences = groups.map { |group| assets_for_module(group, type: type) }
        @chunk_assets[type] =
          with_async_task do
            AssetChunker.new(sequences, max_extra_bytes: max_extra_bytes).chunks.flat_map do |members|
              chunk_assets_for(members, type, max_extra_bytes)
            end
          end
      end

      def asset(output_path)
        assets.fetch(output_path)
      end

      def asset_url(asset_or_output_path)
        if asset_or_output_path.respond_to?(:output_path)
          asset = assets.fetch(asset_or_output_path.output_path, asset_or_output_path)
          return asset.url || Runtime::AssetUrl.join(base, asset.output_path)
        end

        Runtime::AssetUrl.join(base, asset_or_output_path)
      end

      def exports(record_or_module_id)
        module_id = module_id_for(record_or_module_id)
        evaluate_module(module_id).const_get(:Exports)
      end

      def evaluated?(record_or_module_id)
        mod = @mods[module_id_for(record_or_module_id)]
        mod && !mod.is_a?(FailedModule)
      end

      def assets_for(logical_name)
        assets.values.select { |asset| asset.logical_name == logical_name.to_s }
      end

      def assets_for_module(record_or_module_id, type: nil, content_type: nil, recursive: true)
        asset_references_for_module(record_or_module_id, type: type, content_type: content_type, recursive: recursive)
          .map(&:asset)
      end

      def asset_references_for_module(record_or_module_id, type: nil, content_type: nil, recursive: true)
        seen_assets = {}
        module_ids_for_assets(record_or_module_id, recursive: recursive, type: type)
          .each_with_index
          .flat_map do |module_id, index|
            module_assets = @records.fetch(module_id).assets
            module_assets.filter_map do |asset|
              next unless asset_matches?(asset, type: type, content_type: content_type)
              next if seen_assets.key?(asset.output_path)

              seen_assets[asset.output_path] = true
              Runtime::AssetReference.new(index:, asset:)
            end
          end
      end

      def each_asset(&block)
        return enum_for(:each_asset) unless block

        assets.each_value(&block)
      end

      def wait_for_assets
        with_async_task do |task|
          each_asset.map { |asset| task.async { asset.wait } }.each(&:wait)
        end
      end

      def resolve_dependency(dependency)
        if (virtual_module_id = dependency.metadata[:virtual_module_id])
          @profiler.count(:resolve_virtual_metadata_hit)
          return ResolvedDependency.new(dependency, virtual_module_id, {virtual: true})
        end

        @plugins.each do |plugin|
          @profiler.count(:plugin_resolve_check)
          resolved =
            @profiler.measure(:plugin_resolve, plugin: plugin.class.name, specifier: dependency.specifier) do
              plugin.resolve(dependency, self)
            end
          @profiler.count(:plugin_resolve_hit) if resolved
          return resolved if resolved
        end

        @profiler.measure(:resolver_resolve, specifier: dependency.specifier) do
          @resolver.resolve(dependency)
        end
      end

      # Editor buffers take precedence over files on disk for the given
      # module until cleared. The next collection re-reads and, when the text
      # changed, re-transforms the module. A caller that already transformed
      # the same text can pass that `transform` so collection reuses it.
      def override_source(module_id, source, transform: nil)
        @source_overrides[module_id] = LoadResult.new(source, nil, transform)
      end

      def clear_source_override(module_id)
        @source_overrides.delete(module_id)
      end

      def source_override?(module_id)
        @source_overrides.key?(module_id)
      end

      # Module ids whose collected record imports the given module, eagerly
      # or lazily.
      def dependents(module_id)
        @dependents.fetch(module_id) { [] }.to_a
      end

      def store_record(module_id, record)
        previous = @records[module_id]
        previous&.resolved_dependencies&.each { |dependency| @dependents[dependency.module_id]&.delete(module_id) }
        record.resolved_dependencies.each { |dependency| (@dependents[dependency.module_id] ||= Set.new) << module_id }
        @outdated_module_ids.delete(module_id)
        @records[module_id] = record
      end

      def remove_record(module_id)
        @outdated_module_ids.delete(module_id)
        record = @records.delete(module_id)
        record&.resolved_dependencies&.each { |dependency| @dependents[dependency.module_id]&.delete(module_id) }
        record
      end

      # During the block, importing one of these modules loads it again even
      # if its own source is unchanged, until it has a new record.
      def with_outdated(module_ids)
        @outdated_module_ids.merge(module_ids)
        yield
      ensure
        @outdated_module_ids.clear
      end

      def outdated?(module_id)
        @outdated_module_ids.include?(module_id)
      end

      # Collect everything reachable from a collected module through eager
      # and lazy dependencies. Each module the walk collects itself is
      # yielded with `nil`; a module that fails to collect is yielded with
      # its error and the walk continues past it.
      def collect_reachable(module_id)
        queue = @records.fetch(module_id).resolved_dependencies.dup
        seen = Set.new([module_id])
        index = 0

        while index < queue.length
          dependency_id = queue[index].module_id
          index += 1
          next unless seen.add?(dependency_id)

          record = @records[dependency_id]
          unless record
            begin
              record = collect_module(dependency_id)
            rescue StandardError, ScriptError => error
              yield dependency_id, error if block_given?
              next
            end
            yield dependency_id, nil if block_given?
          end
          queue.concat(record.resolved_dependencies)
        end
      end

      # Transform source for a module without collecting it. Editor tooling
      # such as the language server uses this to analyze unsaved text with the
      # same plugins as a build, without adding a record or evaluating anything.
      def transform_source(module_id, source)
        transform = transform_module_source(module_id, source)
        assert_supported_transform!(module_id, source, transform)
        transform
      end

      def absolute_path(module_id)
        @resolver.absolute_path(module_id)
      end

      # Forget resolved paths so files created, renamed, or deleted outside
      # a build invalidation are looked up again. Invalidation does this
      # itself; tooling that only transforms must ask for it.
      def clear_resolver_cache
        @resolver.clear_cache
      end

      def source_dir
        @resolver.source_dir
      end

      def register_virtual_module(module_id, source, owner_id: nil, metadata: {})
        @virtual_sources[module_id] = source
        @virtual_metadata[module_id] = metadata.freeze
        @virtual_owners[module_id] = owner_id if owner_id
      end

      def virtual_module_metadata(module_id)
        @virtual_metadata.fetch(module_id, {})
      end

      def unregister_virtual_modules(owner_id)
        module_ids = @virtual_owners.filter_map { |module_id, owner| module_id if owner == owner_id }
        module_ids.each do |module_id|
          @virtual_sources.delete(module_id)
          @virtual_metadata.delete(module_id)
          @virtual_owners.delete(module_id)
          remove_record(module_id)
          @mods.delete(module_id)
        end
      end

      def invalidate_paths(changed_paths, removed_paths: [])
        Invalidator.new(self, @resolver, source_loader: method(:read_module_source))
          .invalidate_paths(changed_paths, removed_paths: removed_paths)
      end

      def load_module(module_id, force: false, reevaluate: false)
        raise_import_cycle_if_present(module_id) unless force || reevaluate

        if !force && !reevaluate
          return @loading_tasks.fetch(module_id).wait if @loading_tasks.key?(module_id)

          begin
            in_flight_load = InFlightLoad.create
            @loading_tasks[module_id] = in_flight_load
            result = AsyncResult.capture { load_module_now(module_id, force: force, reevaluate: reevaluate) }
            in_flight_load.finish(result)
            return AsyncResult.unwrap(result)
          ensure
            @loading_tasks.delete(module_id) if @loading_tasks[module_id].equal?(in_flight_load)
          end
        end

        load_module_now(module_id, force: force, reevaluate: reevaluate)
      end

      def load_module_now(module_id, force: false, reevaluate: false)
        with_loading_stack(module_id) do
          loaded_source = read_module_source(module_id)
          source = loaded_source.source
          source_hash = loaded_source.source_hash || Hashing.hexdigest(source)
          cached = @records[module_id]

          if cached&.source_hash == source_hash && !force && !reevaluate && !outdated?(module_id)
            raise_failed_module!(cached)
            @profiler.count(:load_module_cache_hit)
            evaluate_module(module_id) unless @mods.key?(module_id)
            return cached
          end
          @profiler.count(:load_module_cache_miss)

          transform = loaded_source.transform || transform_module_source(module_id, source)
          resolved_dependencies = resolve_transform_dependencies(module_id, transform)
          dependency_records = load_eager_dependency_records(resolved_dependencies)
          assert_eager_import_names!(module_id, source, resolved_dependencies, dependency_records)
          transform = finalize_transform_result(module_id, transform, resolved_dependencies, dependency_records)
          assert_supported_transform!(module_id, source, transform)
          assert_generated_ruby_parses!(module_id, transform)
          transformed_hash = Hashing.hexdigest(transform.code)
          mod = instantiate_module(module_id, transform, resolved_dependencies, dependency_records, cached, source)
          record = build_module_record(module_id, source, source_hash, transformed_hash, transform, resolved_dependencies, mod)

          store_record(module_id, record)
          @mods[module_id] = mod
          record
        end
      rescue SourceError => error
        error.path ||= source_path_for(error.module_id)
        raise
      end

      # The file behind an app module, so error reports can link to it.
      def source_path_for(module_id)
        return nil unless module_id.is_a?(ModuleId) && module_id.scheme == :app

        absolute_path(module_id).to_s
      rescue ResolveError
        nil
      end

      def collect_module(module_id, force: false)
        raise_import_cycle_if_present(module_id) unless force

        if !force
          if @mode == :build && (cached = @records[module_id])
            @profiler.count(:collect_module_cache_hit)
            raise_failed_module!(cached)
            return cached
          end

          return @loading_tasks.fetch(module_id).wait if @loading_tasks.key?(module_id)

          begin
            in_flight_load = InFlightLoad.create
            @loading_tasks[module_id] = in_flight_load
            result = AsyncResult.capture { collect_module_now(module_id, force: force) }
            in_flight_load.finish(result)
            return AsyncResult.unwrap(result)
          ensure
            @loading_tasks.delete(module_id) if @loading_tasks[module_id].equal?(in_flight_load)
          end
        end

        collect_module_now(module_id, force: force)
      end

      def collect_module_now(module_id, force: false)
        with_loading_stack(module_id) do
          loaded_source = read_module_source(module_id)
          source = loaded_source.source
          source_hash = loaded_source.source_hash || Hashing.hexdigest(source)
          cached = @records[module_id]

          if cached&.source_hash == source_hash && !force && !outdated?(module_id)
            raise_failed_module!(cached)
            @profiler.count(:collect_module_cache_hit)
            return cached
          end
          @profiler.count(:collect_module_cache_miss)

          transform = loaded_source.transform || transform_module_source(module_id, source)
          resolved_dependencies = resolve_transform_dependencies(module_id, transform)
          dependency_records = collect_eager_dependency_records(resolved_dependencies)
          assert_eager_import_names!(module_id, source, resolved_dependencies, dependency_records)
          transform = finalize_transform_result(module_id, transform, resolved_dependencies, dependency_records)
          assert_supported_transform!(module_id, source, transform)
          assert_generated_ruby_parses!(module_id, transform)
          transformed_hash = Hashing.hexdigest(transform.code)
          record = build_module_record(module_id, source, source_hash, transformed_hash, transform, resolved_dependencies, cached)

          store_record(module_id, record)
          @mods.delete(module_id)
          @profiler.progress(:collect_module, module_id: record.id.to_s, total_records: @records.length)
          record
        end
      rescue SourceError => error
        error.path ||= source_path_for(error.module_id)
        raise
      end

      def evaluate_module(module_id)
        if @mods.key?(module_id)
          mod = @mods.fetch(module_id)
          # A failed reload is remembered so later demand raises the stored
          # error rather than serving stale exports.
          raise mod.error if mod.is_a?(FailedModule)

          return mod
        end

        record = @records.fetch(module_id) { collect_module(module_id) }
        raise_failed_module!(record)
        evaluate_eager_dependencies(record.resolved_dependencies)
        dependency_records = dependency_records_for(eager_dependencies(record.resolved_dependencies))
        mod =
          evaluating(module_id, record.transformed_source, record.source) do
            Runtime::Mod.new(
              module_id.to_s,
              record.transformed_source,
              imports: imports_for(module_id, record.source, record.resolved_dependencies, dependency_records),
              source_map: record.source_map,
              version: record.version,
              eval_path: eval_path_for(module_id),
              namespace: namespace
            )
          end

        @mods[module_id] = mod
      end

      def tsort_each_node(&block)
        @records.each_key(&block)
      end

      def tsort_each_child(node, &block)
        record = @records.fetch(node)
        return if record.status != :loaded

        record.resolved_dependencies.map(&:module_id).each(&block)
      end

      def module_id_for(record_or_module_id)
        case record_or_module_id
        when ModuleRecord
          record_or_module_id.id
        when ModuleId
          record_or_module_id
        else
          ref = record_or_module_id.to_s
          @records.each_key.find { |module_id| module_id.to_s == ref } ||
            module_id_for_canonical_ref(ref) ||
            module_id_for_absolute_ref(ref) ||
            raise(KeyError, "No module loaded for #{record_or_module_id.inspect}")
        end
      end

      private

      def module_id_for_canonical_ref(ref)
        canonical = ModuleId.parse(ref)
        @records.key?(canonical) ? canonical : nil
      rescue
        nil
      end

      def module_id_for_absolute_ref(ref)
        absolute_path = Pathname.new(ref).expand_path
        relative = absolute_path.relative_path_from(source_dir).to_s

        @records.each_key.find { |module_id| module_id.path == relative }
      rescue ArgumentError
        nil
      end

      def reachable_module_ids(record_or_module_id)
        root_id = module_id_for(record_or_module_id)
        seen = Set.new
        queue = [root_id]

        until queue.empty?
          module_id = queue.shift
          next if seen.include?(module_id)
          next unless @records.key?(module_id)

          seen << module_id
          record = @records.fetch(module_id)
          queue.concat(record.resolved_dependencies.map(&:module_id)) if record.status == :loaded
        end

        seen.to_a
      end

      def module_ids_for_assets(record_or_module_id, recursive:, type: nil)
        return Array(record_or_module_id).map { |module_ref| module_id_for(module_ref) }.uniq unless recursive

        # A hash, because a page of a large site reaches thousands of modules
        # and each of them asks whether it was seen.
        seen = {}
        Array(record_or_module_id).flat_map do |module_ref|
          ordered_module_ids_for_assets(module_id_for(module_ref), seen, type: type)
        end
      end

      def ordered_module_ids_for_assets(module_id, seen, type: nil)
        return [] if seen.key?(module_id)
        return [] unless @records.key?(module_id)

        seen[module_id] = true
        record = @records.fetch(module_id)
        dependency_ids =
          record
            .resolved_dependencies
            .reject { skip_asset_dependency?(it, type:) }
        if type == :css
          regular_dependencies, companion_styles = dependency_ids.partition { |dependency| dependency.dependency.kind != :companion_style }
          dependency_ids = [*regular_dependencies, *companion_styles]
        end
        dependency_ids = dependency_ids.map(&:module_id)

        if module_id.extname == ".css"
          dependency_ids.flat_map { |dependency_id| ordered_module_ids_for_assets(dependency_id, seen, type: type) } + [module_id]
        else
          [module_id] + dependency_ids.flat_map { |dependency_id| ordered_module_ids_for_assets(dependency_id, seen, type: type) }
        end
      end

      # The chunk, followed by the assets a plugin emits beside it.
      def chunk_assets_for(members, type, max_extra_bytes)
        joined = join_assets(members, type)
        hash = Hashing.short(joined.bytes)
        member_paths = members.map(&:output_path)
        member_hash = Hashing.short(member_paths.join("\0"))
        output_path = "/chunk.#{member_hash}.#{hash}#{File.extname(members.first.output_path)}"
        chunk =
          Asset.new(
            "chunk:#{type}",
            hash,
            output_path,
            nil,
            joined.bytes,
            members.first.content_type,
            {
              type: :"#{type}_chunk",
              members: member_paths,
              member_bytesizes: members.map { |asset| asset.bytes.bytesize },
              max_extra_bytes: max_extra_bytes
            },
            url: asset_url(output_path)
          )

        [chunk, *joined.assets]
      end

      def join_assets(members, type)
        @plugins.each do |plugin|
          joined = plugin.join_assets(members, type, self)
          return joined if joined
        end

        JoinedAssets.new(bytes: members.map { |asset| asset.bytes.chomp }.join("\n"))
      end

      def skip_asset_dependency?(resolved_dependency, type:)
        type == :css &&
          resolved_dependency.module_id.extname == ".css" &&
          resolved_dependency.dependency.kind.to_s.start_with?("javascript_")
      end

      def asset_matches?(asset, type:, content_type:)
        return false if type && asset.metadata[:type] != type
        return false if content_type && asset.content_type != content_type

        true
      end

      def loading_stack
        Fiber[:klenod_loading_stack] || []
      end

      def raise_import_cycle_if_present(module_id)
        stack = loading_stack
        cycle_start = stack.index(module_id)
        return unless cycle_start

        raise ImportCycleError, stack[cycle_start..] + [module_id]
      end

      def with_loading_stack(module_id)
        previous_stack = loading_stack
        Fiber[:klenod_loading_stack] = previous_stack + [module_id]
        yield
      ensure
        Fiber[:klenod_loading_stack] = previous_stack
      end

      def read_module_source(module_id)
        loaded =
          @profiler.measure(:module_source_read, module_id: module_id.to_s) do
            load_source(module_id)
          end
        return loaded if loaded.is_a?(LoadResult)

        LoadResult.new(loaded, nil, nil)
      end

      def transform_module_source(module_id, source)
        transform(module_id, source).tap do |result|
          @profiler.count(:transform_dependencies, result.dependencies.length)
          @profiler.count(:transform_assets, result.assets.length)
        end
      end

      def resolve_transform_dependencies(module_id, transform)
        @profiler.measure(:dependency_resolution, count: transform.dependencies.length) do
          transform.dependencies.map do |dependency|
            resolve_dependency(dependency)
          rescue ResolveError => error
            raise error.with_resolution_context(dependency: dependency, importer_id: module_id)
          end
        end
      end

      def load_eager_dependency_records(resolved_dependencies)
        load_dependency_records(eager_dependencies(resolved_dependencies))
      end

      def finalize_transform_result(module_id, transform, resolved_dependencies, dependency_records)
        finalize(module_id, transform, resolved_dependencies, dependency_records)
      end

      def assert_supported_transform!(module_id, source, transform)
        return if ruby_module_extension?(module_id.extname)
        return unless transform.code == source && transform.dependencies.empty? && transform.assets.empty?

        raise UnsupportedFileError, "No plugin transformed #{module_id.path.inspect}. Add a plugin for #{module_id.extname.inspect} files."
      end

      # A plugin that generates Ruby can generate Ruby that does not parse.
      # Without this the failure waits until the module is evaluated, and a
      # production build never evaluates application modules, so the bundle
      # would ship broken. Ruby modules are already checked by RubyPlugin
      # against their original source, which reports better locations.
      def assert_generated_ruby_parses!(module_id, transform)
        return if ruby_module_extension?(module_id.extname)
        return if Prism.parse_success?(transform.code)

        raise GeneratedRubyError.new(Prism.parse(transform.code), source: transform.code, module_id: module_id)
      end

      def ruby_module_extension?(extname)
        extname.empty? || extname == ".rb"
      end

      def instantiate_module(module_id, transform, resolved_dependencies, dependency_records, cached, source)
        evaluating(module_id, transform.code, source) do
          Runtime::Mod.new(
            module_id.to_s,
            transform.code,
            imports: imports_for(module_id, source, resolved_dependencies, dependency_records),
            source_map: transform.source_map,
            version: cached ? cached.version + 1 : 0,
            eval_path: eval_path_for(module_id),
            namespace: namespace
          )
        end
      end

      # Evaluating a module runs its Ruby, and a syntax error there is a
      # ScriptError that escapes every `rescue => e` in the build. Only a syntax
      # error is wrapped: a LoadError from the module's own `require` is also a
      # ScriptError, and reporting that as a syntax error would be wrong.
      #
      # The reported line refers to the evaluated source, so the excerpt has to
      # come from that -- except for a Ruby module, whose transform only
      # rewrites import calls in place and leaves every line where it was. There
      # the original source reads better.
      def evaluating(module_id, evaluated_source, original_source)
        yield
      rescue ::SyntaxError => error
        excerpt_source = ruby_module_extension?(module_id.extname) ? original_source : evaluated_source
        raise GeneratedRubyError.new(error, source: excerpt_source || evaluated_source, module_id: module_id)
      end

      def eval_path_for(module_id)
        return module_id.to_s unless module_id.scheme == :app

        source_dir.join(module_id.path).to_s
      end

      def imports_for(module_id, source, resolved_dependencies, dependency_records)
        resolved_dependencies.to_h do |resolved_dependency|
          value =
            if resolved_dependency.dependency.eager
              record = dependency_records.fetch(resolved_dependency.dependency.id)
              raise_failed_module!(record)
              import_value(resolved_dependency, record)
            else
              Runtime::LazyImport.new do
                evaluate_module(resolved_dependency.module_id)
                record = @records.fetch(resolved_dependency.module_id)
                raise_failed_module!(record)
                assert_import_name!(module_id, source, resolved_dependency, record)
                import_value(resolved_dependency, record)
              end
            end

          [resolved_dependency.dependency.id, value]
        end
      end

      def evaluate_eager_dependencies(resolved_dependencies)
        eager_dependencies(resolved_dependencies).each do |resolved_dependency|
          evaluate_module(resolved_dependency.module_id)
        end
      end

      def dependency_records_for(resolved_dependencies)
        resolved_dependencies.to_h do |resolved_dependency|
          [
            resolved_dependency.dependency.id,
            @records.fetch(resolved_dependency.module_id) { collect_module(resolved_dependency.module_id) }
          ]
        end
      end

      def build_module_record(module_id, source, source_hash, transformed_hash, transform, resolved_dependencies, cached_or_mod)
        bind_asset_urls(transform.assets)
        version =
          if cached_or_mod.is_a?(Runtime::Mod)
            cached_or_mod.version
          elsif cached_or_mod
            cached_or_mod.version + 1
          else
            0
          end

        ModuleRecord.new(
          module_id,
          source_hash,
          transformed_hash,
          transform.dependencies,
          resolved_dependencies,
          source,
          transform.code,
          transform.source_map,
          transform.assets,
          transform.watched_patterns,
          transform.metadata,
          version,
          :loaded
        )
      end

      def bind_asset_urls(assets)
        assets.each { |asset| asset.url ||= Runtime::AssetUrl.join(base, asset.output_path) }
      end

      def load_dependency_records(resolved_dependencies)
        return {} if resolved_dependencies.empty?

        if resolved_dependencies.length == 1
          resolved_dependency = resolved_dependencies.fetch(0)
          return {
            resolved_dependency.dependency.id => load_module(resolved_dependency.module_id)
          }
        end

        with_async_task do |task|
          wait_for_dependency_tasks(
            resolved_dependencies.map do |resolved_dependency|
              [
                resolved_dependency.dependency.id,
                task.async { AsyncResult.capture { load_module(resolved_dependency.module_id) } }
              ]
            end
          )
        end
      end

      def collect_dependency_records(resolved_dependencies)
        return {} if resolved_dependencies.empty?

        if resolved_dependencies.length == 1
          resolved_dependency = resolved_dependencies.fetch(0)
          return {
            resolved_dependency.dependency.id => collect_module(resolved_dependency.module_id)
          }
        end

        with_async_task do |task|
          wait_for_dependency_tasks(
            resolved_dependencies.map do |resolved_dependency|
              [
                resolved_dependency.dependency.id,
                task.async { AsyncResult.capture { collect_module(resolved_dependency.module_id) } }
              ]
            end
          )
        end
      end

      def wait_for_dependency_tasks(tasks)
        first_error = nil

        tasks.each_with_object({}) do |(dependency_id, child_task), records|
          records[dependency_id] = AsyncResult.unwrap(child_task.wait)
        rescue StandardError, ScriptError => e
          first_error ||= e
        end.tap do
          raise first_error if first_error
        end
      end

      def raise_failed_module!(record)
        raise record.metadata.fetch(:error) if record&.status == :failed
      end

      def collect_eager_dependency_records(resolved_dependencies)
        collect_dependency_records(eager_dependencies(resolved_dependencies))
      end

      def eager_dependencies(resolved_dependencies)
        resolved_dependencies.select { |resolved_dependency| resolved_dependency.dependency.eager }
      end

      def load_all_runtime_dependencies
        queue = @records.values.flat_map(&:resolved_dependencies)
        seen = Set.new
        index = 0

        while index < queue.length
          resolved_dependency = queue[index]
          index += 1
          next unless seen.add?(resolved_dependency.module_id)
          next if @records.key?(resolved_dependency.module_id)

          record = load_module(resolved_dependency.module_id)
          queue.concat(record.resolved_dependencies)
        end
      end

      def collect_all_runtime_dependencies
        queue =
          @profiler.measure(:runtime_dependencies_seed) do
            @records.values.flat_map(&:resolved_dependencies)
          end

        seen = Set.new
        index = 0

        while index < queue.length
          resolved_dependency = @profiler.measure(:runtime_dependencies_dequeue) { queue[index] }
          index += 1
          next unless seen.add?(resolved_dependency.module_id)
          loaded =
            @profiler.measure(:runtime_dependencies_cached_check, module_id: resolved_dependency.module_id.to_s) do
              @records.key?(resolved_dependency.module_id)
            end
          next if loaded

          record =
            @profiler.measure(:runtime_dependencies_collect_module, module_id: resolved_dependency.module_id.to_s) do
              collect_module(resolved_dependency.module_id)
            end
          @profiler.measure(:runtime_dependencies_enqueue, module_id: record.id.to_s, count: record.resolved_dependencies.length) do
            queue.concat(record.resolved_dependencies)
          end
        end
      end

      def with_async_task(&block)
        task = current_async_task

        return block.call(task) if task

        with_experimental_warnings_suppressed do
          Async { |async_task| AsyncResult.capture { block.call(async_task) } }.wait.then { AsyncResult.unwrap(it) }
        end
      end

      def current_async_task
        Async::Task.current
      rescue RuntimeError
        nil
      end

      def with_experimental_warnings_suppressed
        enabled = Warning[:experimental]
        Warning[:experimental] = false
        yield
      ensure
        Warning[:experimental] = enabled
      end

      def runtime_module_specs
        @records.to_h do |module_id, record|
          imports =
            record.resolved_dependencies.to_h do |resolved_dependency|
              target = @records.fetch(resolved_dependency.module_id)
              assert_import_name!(module_id, record.source, resolved_dependency, target)
              [resolved_dependency.dependency.id, runtime_import_spec(resolved_dependency, target)]
            end

          [
            module_id.to_s,
            Runtime::ModuleSpec.new(
              module_id.to_s,
              module_id.path,
              record.transformed_source,
              imports,
              record.source_map,
              record.version,
              Runtime::Mod.constant_name_for(module_id.to_s),
              record.transformed_hash
            )
          ]
        end
      end

      def runtime_asset_specs
        [*@records.values.flat_map(&:assets), *@chunk_assets.values.flatten].to_h do |asset|
          [
            asset.output_path,
            Runtime::AssetSpec.new(
              asset.logical_name,
              asset.content_hash,
              asset.output_path,
              asset.content_type,
              asset.metadata,
              asset.url
            )
          ]
        end
      end

      def runtime_import_spec(resolved_dependency, record)
        value = plugin_runtime_import_value(resolved_dependency, record)

        Runtime::ImportSpec.new(record.id.to_s, value, resolved_dependency.dependency.eager)
      end

      def load_source(module_id)
        if (override = @source_overrides[module_id])
          @profiler.count(:source_override_hit)
          return override
        end

        @plugins.each do |plugin|
          @profiler.count(:plugin_load_check)
          loaded =
            @profiler.measure(:plugin_load, plugin: plugin.class.name, module_id: module_id.to_s) do
              plugin.load(module_id, self)
            end
          @profiler.count(:plugin_load_hit) if loaded
          return loaded if loaded
        end
        if @virtual_sources.key?(module_id)
          @profiler.count(:virtual_source_hit)
          return @virtual_sources.fetch(module_id)
        end

        @profiler.count(:module_file_read)
        @profiler.measure(:module_file_read, module_id: module_id.to_s) { @resolver.absolute_path(module_id).read(encoding: "UTF-8") }
      end

      def transform(module_id, source)
        @plugins.reduce(TransformResult.identity(source)) do |current, plugin|
          result =
            @profiler.measure(:plugin_transform, plugin: plugin.class.name, module_id: module_id.to_s) do
              plugin.transform(module_id, current.code, self)
            end || TransformResult.identity(current.code)
          TransformResult.new(
            result.code,
            current.dependencies + result.dependencies,
            result.source_map || current.source_map,
            current.assets + result.assets,
            current.watched_patterns + result.watched_patterns,
            current.metadata.merge(result.metadata)
          )
        end
      end

      def finalize(module_id, result, resolved_dependencies, dependency_records)
        @plugins.reduce(result) do |current, plugin|
          @profiler.measure(:plugin_finalize, plugin: plugin.class.name, module_id: module_id.to_s) do
            plugin.finalize(module_id, current, resolved_dependencies, dependency_records, self)
          end
        end
      end

      # Lazy targets are not collected until bundle or call time, so only the
      # eager imports can be checked while the importer is collected.
      def assert_eager_import_names!(module_id, source, resolved_dependencies, dependency_records)
        resolved_dependencies.each do |resolved_dependency|
          next unless resolved_dependency.dependency.eager

          record = dependency_records.fetch(resolved_dependency.dependency.id)
          assert_import_name!(module_id, source, resolved_dependency, record)
        end
      end

      # A named import (`import("./x", :Bar)`) is checked against the constants
      # the target defines statically, recorded by the Ruby plugin as
      # metadata[:ruby_constants]. A missing Default is not an error: the
      # import then returns the Exports module.
      def assert_import_name!(module_id, source, resolved_dependency, record)
        name = resolved_dependency.dependency.metadata[:import_name]
        return unless name

        constants = record.metadata[:ruby_constants]
        return if constants&.include?(name)

        raise MissingExportError.new(
          MissingExportError::Report.new(resolved_dependency.dependency, record.id, name, constants),
          source: source,
          module_id: module_id
        )
      end

      def import_value(resolved_dependency, record)
        raise_failed_module!(record)

        value = plugin_import_value(resolved_dependency, record)
        return value unless value.nil?

        @mods.fetch(record.id).const_get(:Exports)
      end

      def plugin_import_value(resolved_dependency, record)
        @plugins.each do |plugin|
          value =
            @profiler.measure(:plugin_import_value, plugin: plugin.class.name, module_id: record.id.to_s) do
              plugin.import_value(resolved_dependency, record, self)
            end
          return value unless value.nil?
        end

        nil
      end

      def plugin_runtime_import_value(resolved_dependency, record)
        @plugins.each do |plugin|
          value =
            @profiler.measure(:plugin_runtime_import_value, plugin: plugin.class.name, module_id: record.id.to_s) do
              plugin.runtime_import_value(resolved_dependency, record, self)
            end
          return value unless value.nil?
        end

        nil
      end
    end
  end
end
