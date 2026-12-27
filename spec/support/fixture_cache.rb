# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "time"

# The suite must never touch the network. The server resolves its
# checkers from the cache and falls back to Kotoshu.setup — a
# download — on a miss, so a CI leg went red whenever the dictionary
# fetch failed (kotoshu/kotoshu-server#38). This builds a fixture
# spelling cache for every language the specs use and returns the env
# overrides that point the gem at it.
module FixtureCache
  LANGUAGES = %w[en it].freeze

  module_function

  # Builds the fixture cache under dir and returns the env overrides.
  def build(dir)
    cache = File.join(dir, "cache")
    LANGUAGES.each do |lang|
      fixture = File.expand_path("../fixtures/dictionaries/hunspell", __dir__)
      spelling = File.join(cache, "languages", lang, "spelling")
      FileUtils.mkdir_p(spelling)
      FileUtils.cp(File.join(fixture, "#{lang}.aff"), File.join(spelling, "index.aff"))
      FileUtils.cp(File.join(fixture, "#{lang}.dic"), File.join(spelling, "index.dic"))
      File.write(File.join(spelling, "metadata.json"), JSON.generate(
        "language" => lang, "type" => "spelling",
        "version" => "2026-01-01T00:00:00Z",
        "cached_at" => Time.now.utc.iso8601, "source" => "fixture"
      ))
    end
    {
      "KOTOSHU_CACHE_PATH" => cache,
      "XDG_CONFIG_HOME" => File.join(dir, "config"),
      "XDG_DATA_HOME" => File.join(dir, "local")
    }
  end
end
