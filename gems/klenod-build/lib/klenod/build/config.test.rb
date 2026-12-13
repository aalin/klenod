# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"

require_relative "context"

class Klenod::Build::Config::Test < Minitest::Test
  def test_loads_ruby_config_file
    Dir.mktmpdir do |dir|
      path = "#{dir}/klenod.rb"
      File.write(
        path,
        <<~RUBY
          source_dir "app"
          entrypoint "pages/server"
          output "dist/app.bundle"
          assets_dir "public"
          base "https://cdn.example.test"
          mode :build
          plugins [
            Klenod::Build::Plugins::RubyPlugin.new
          ]
        RUBY
      )

      config = Klenod::Build::ConfigLoader.load(path)

      assert_equal("app", config.source_dir)
      assert_equal(["pages/server"], config.entrypoints)
      assert_equal("dist/app.bundle", config.output)
      assert_equal("public", config.assets_dir)
      assert_equal("https://cdn.example.test/", config.base)
      assert_equal(:build, config.mode)
      assert_equal([Klenod::Build::Plugins::RubyPlugin::Plugin], config.plugins.map(&:class))
      assert_equal(dir, config.base_dir)
      assert_equal("#{dir}/app", config.source_path)
      assert_equal("#{dir}/dist/app.bundle", config.output_path)
      assert_equal("#{dir}/public", config.assets_path)
    end
  end

  def test_chunking_is_off_by_default
    config = Klenod::Build::Config.new

    assert_equal({asset_groups: nil, max_extra_bytes: 1024}, config.chunk_options)
  end

  def test_config_file_turns_on_chunking_with_groups_or_a_block
    Dir.mktmpdir do |dir|
      File.write("#{dir}/groups.rb", "asset_groups [[\"layout.rb\", \"home.rb\"]]\n")
      File.write(
        "#{dir}/block.rb",
        <<~RUBY
          source_dir "app"
          max_extra_bytes 0
          asset_groups { |config| [[config.source_dir, "home.rb"]] }
        RUBY
      )

      assert_equal(
        {asset_groups: [["layout.rb", "home.rb"]], max_extra_bytes: 1024},
        Klenod::Build::ConfigLoader.load("#{dir}/groups.rb").chunk_options
      )
      assert_equal(
        {asset_groups: [["app", "home.rb"]], max_extra_bytes: 0},
        Klenod::Build::ConfigLoader.load("#{dir}/block.rb").chunk_options
      )
    end
  end

  def test_finds_nearest_config_file
    Dir.mktmpdir do |dir|
      nested = "#{dir}/app/pages"
      FileUtils.mkdir_p(nested)
      File.write("#{dir}/klenod.config.rb", "")

      assert_equal("#{dir}/klenod.config.rb", Klenod::Build::ConfigLoader.find(nested))
    end
  end
end
