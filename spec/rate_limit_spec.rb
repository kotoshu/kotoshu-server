# frozen_string_literal: true

RSpec.describe "kotoshu-server token-bucket rate limiting" do
  before(:all) do
    Kotoshu.setup(:en) unless Kotoshu.setup?(:en, :spelling)
    Kotoshu.reset_spellchecker
  end

  def with_env(vars)
    saved = vars.keys.to_h { |key| [key, ENV[key]] }
    vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    Kotoshu::Server::App.reset_rate_limiter!
  end

  def post_check(headers = {})
    post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
         { "CONTENT_TYPE" => "application/json" }.merge(headers)
  end

  describe Kotoshu::Server::RateLimiter do
    it "takes one token per request up to the burst and refills over time" do
      limiter = described_class.new(rate: 2.0, burst: 2.0)

      expect(limiter.acquire("client", now: 0.0)).to eq([true, 0.0])
      expect(limiter.acquire("client", now: 0.0)).to eq([true, 0.0])

      allowed, retry_after = limiter.acquire("client", now: 0.0)
      expect(allowed).to be(false)
      expect(retry_after).to be_within(0.001).of(0.5)

      expect(limiter.acquire("client", now: 0.5).first).to be(true)
      expect(limiter.acquire("other", now: 0.5).first).to be(true)
    end

    it "is disabled at rate 0" do
      limiter = described_class.new(rate: 0.0)
      expect(limiter.enabled?).to be(false)
      5.times { expect(limiter.acquire("client", now: 0.0).first).to be(true) }
    end

    it "bounds the bucket map" do
      limiter = described_class.new(rate: 10.0, burst: 10.0, max_keys: 3)
      10.times { |i| limiter.acquire("client-#{i}", now: i.to_f) }
      expect(limiter.size).to be <= 3
    end
  end

  describe "over HTTP" do
    around do |example|
      with_env("KOTOSHU_SERVER_RATE_LIMIT" => "1", "KOTOSHU_SERVER_RATE_BURST" => "2") do
        Kotoshu::Server::App.reset_rate_limiter!
        example.run
      end
    end

    it "answers 429 with Retry-After after the burst is spent" do
      post_check("REMOTE_ADDR" => "10.0.0.1")
      expect(last_response.status).to eq(200)
      post_check("REMOTE_ADDR" => "10.0.0.1")
      expect(last_response.status).to eq(200)

      post_check("REMOTE_ADDR" => "10.0.0.1")
      expect(last_response.status).to eq(429)
      expect(last_response.headers["Retry-After"].to_i).to be >= 1
      body = JSON.parse(last_response.body)
      expect(body["error"]).to eq("rate_limited")
      expect(body["retry_after"]).to be >= 1
    end

    it "keeps the operational routes outside the limiter" do
      5.times { post_check("REMOTE_ADDR" => "10.0.0.2") }
      get "/v1/health"
      expect(last_response.status).to eq(200)
      get "/v1/version"
      expect(last_response.status).to eq(200)
      get "/metrics"
      expect(last_response.status).to eq(200)
    end

    it "gives each API key its own bucket" do
      with_env("KOTOSHU_SERVER_API_KEYS" => "key-a key-b") do
        post_check("HTTP_AUTHORIZATION" => "Bearer key-a")
        expect(last_response.status).to eq(200)
        post_check("HTTP_AUTHORIZATION" => "Bearer key-a")
        expect(last_response.status).to eq(200)
        post_check("HTTP_AUTHORIZATION" => "Bearer key-a")
        expect(last_response.status).to eq(429)

        post_check("HTTP_AUTHORIZATION" => "Bearer key-b")
        expect(last_response.status).to eq(200)
      end
    end
  end
end
