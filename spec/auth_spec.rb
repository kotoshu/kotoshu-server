# frozen_string_literal: true

RSpec.describe "kotoshu-server optional API-key auth" do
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
  end

  def post_check(headers = {})
    post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
         { "CONTENT_TYPE" => "application/json" }.merge(headers)
    JSON.parse(last_response.body)
  end

  it "leaves the API open when KOTOSHU_SERVER_API_KEYS is unset" do
    with_env("KOTOSHU_SERVER_API_KEYS" => nil) do
      expect(Kotoshu::Server::App.auth_enabled?).to be(false)
      res = post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
                 { "CONTENT_TYPE" => "application/json" }
      expect(last_response.status).to eq(200)
      expect(JSON.parse(res.body)["errors"]).not_to be_empty
    end
  end

  describe "with KOTOSHU_SERVER_API_KEYS set" do
    around do |example|
      with_env("KOTOSHU_SERVER_API_KEYS" => "key-one, key-two") { example.run }
    end

    it "rejects a request without a key with 401 and WWW-Authenticate" do
      body = post_check
      expect(last_response.status).to eq(401)
      expect(last_response.headers["WWW-Authenticate"]).to eq('Bearer realm="kotoshu-server"')
      expect(body).to eq("error" => "unauthorized", "message" => "missing or invalid API key")
    end

    it "rejects a wrong key" do
      body = post_check("HTTP_AUTHORIZATION" => "Bearer not-a-key")
      expect(last_response.status).to eq(401)
      expect(body["error"]).to eq("unauthorized")
      expect(last_response.body).not_to include("not-a-key")
    end

    it "accepts a key in Authorization: Bearer" do
      post_check("HTTP_AUTHORIZATION" => "Bearer key-one")
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)["errors"]).not_to be_empty
    end

    it "accepts a key in X-API-Key" do
      post_check("HTTP_X_API_KEY" => "key-two")
      expect(last_response.status).to eq(200)
    end

    it "protects every API route, including batch and the /v2 surface" do
      post "/v1/check/batch", JSON.generate({ texts: ["helo"] }), { "CONTENT_TYPE" => "application/json" }
      expect(last_response.status).to eq(401)

      post "/v1/postcorrect", JSON.generate({ text: "helo", source: "asr", language: "en" }),
           { "CONTENT_TYPE" => "application/json" }
      expect(last_response.status).to eq(401)

      post "/v2/check", { text: "helo", language: "en-US" }
      expect(last_response.status).to eq(401)

      get "/v2/languages"
      expect(last_response.status).to eq(401)

      get "/v1/languages"
      expect(last_response.status).to eq(401)

      post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
           { "CONTENT_TYPE" => "application/json", "HTTP_AUTHORIZATION" => "Bearer key-one" }
      expect(last_response.status).to eq(200)
    end

    it "keeps health, version and service metadata public for probes" do
      get "/v1/health"
      expect(last_response.status).to eq(200)
      get "/v1/version"
      expect(last_response.status).to eq(200)
      get "/"
      expect(last_response.status).to eq(200)
    end

    it "keeps /metrics public by default" do
      get "/metrics"
      expect(last_response.status).to eq(200)
    end

    it "requires a key on /metrics when KOTOSHU_SERVER_METRICS_REQUIRE_AUTH=1" do
      with_env("KOTOSHU_SERVER_METRICS_REQUIRE_AUTH" => "1") do
        get "/metrics"
        expect(last_response.status).to eq(401)

        get "/metrics", {}, { "HTTP_AUTHORIZATION" => "Bearer key-one" }
        expect(last_response.status).to eq(200)
        expect(last_response.body).to include("kotoshu_server_requests_total")
      end
    end
  end

  it "validates the security configuration at boot" do
    with_env("KOTOSHU_SERVER_API_KEYS" => "key-one") do
      expect { Kotoshu::Server::App.validate_security_config! }.not_to raise_error
    end

    with_env("KOTOSHU_SERVER_MAX_BODY_BYTES" => "nope") do
      expect { Kotoshu::Server::App.validate_security_config! }
        .to raise_error(Kotoshu::Server::ConfigError, /KOTOSHU_SERVER_MAX_BODY_BYTES/)
    end

    with_env("KOTOSHU_SERVER_RATE_LIMIT" => "-1") do
      expect { Kotoshu::Server::App.validate_security_config! }
        .to raise_error(Kotoshu::Server::ConfigError, /KOTOSHU_SERVER_RATE_LIMIT/)
    end

    with_env("KOTOSHU_SERVER_BATCH_MAX_ITEMS" => "0") do
      expect { Kotoshu::Server::App.validate_security_config! }
        .to raise_error(Kotoshu::Server::ConfigError, /KOTOSHU_SERVER_BATCH_MAX_ITEMS/)
    end
  end
end
