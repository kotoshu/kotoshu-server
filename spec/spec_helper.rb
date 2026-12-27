# frozen_string_literal: true

require "tmpdir"
require_relative "support/fixture_cache"

# The suite runs against a fixture spelling cache and refuses downloads
# (kotoshu/kotoshu-server#38): the env is set before the gem loads so
# every path it resolves points at the fixtures, and KOTOSHU_OFFLINE
# makes any accidental download fail loudly instead of reaching the
# network. Run with KOTOSHU_OFFLINE=0 to exercise the live paths.
FIXTURE_DIR = Dir.mktmpdir("kotoshu-server-spec")
FixtureCache.build(FIXTURE_DIR).each { |key, value| ENV[key] = value }
ENV["KOTOSHU_OFFLINE"] ||= "1"

require "rspec"
require "rack/test"
require "kotoshu"
require_relative "../lib/kotoshu/server"

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.include Rack::Test::Methods
end

def app
  Kotoshu::Server::App
end
