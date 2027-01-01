# frozen_string_literal: true

require "logger"
require "stringio"

RSpec.describe "kotoshu-server request pipeline (ids, logs, body limits)" do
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

  # Runs the block with the app logger replaced by a Logger writing into
  # a StringIO, using the same formatter so the lines match production.
  def capture_logs
    io = StringIO.new
    logger = Logger.new(io, formatter: Kotoshu::Server::App::LOG_FORMATTER)
    original = Kotoshu::Server::App.app_logger
    Kotoshu::Server::App.set :app_logger, logger
    yield
    io.string
  ensure
    Kotoshu::Server::App.set :app_logger, original
  end

  describe "request ids" do
    it "generates X-Request-Id and logs it as a JSON line" do
      log = capture_logs do
        post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
             { "CONTENT_TYPE" => "application/json" }
      end
      expect(last_response.status).to eq(200)
      request_id = last_response.headers["X-Request-Id"]
      expect(request_id).to match(/\A[0-9a-f-]{36}\z/)

      entry = JSON.parse(log.lines.last)
      expect(entry).to include(
        "event" => "request",
        "request_id" => request_id,
        "method" => "POST",
        "path" => "/v1/check",
        "endpoint" => "/v1/check",
        "status" => 200
      )
      expect(entry["duration_ms"]).to be_a(Numeric)
      expect(entry["ts"]).to match(/\A\d{4}-\d{2}-\d{2}T/)
    end

    it "echoes a well-formed incoming X-Request-Id and replaces unsafe ones" do
      post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
           { "CONTENT_TYPE" => "application/json", "HTTP_X_REQUEST_ID" => "req-42.abc" }
      expect(last_response.headers["X-Request-Id"]).to eq("req-42.abc")

      post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
           { "CONTENT_TYPE" => "application/json", "HTTP_X_REQUEST_ID" => "bad id\nwith newline" }
      expect(last_response.headers["X-Request-Id"]).to match(/\A[0-9a-f-]{36}\z/)
    end

    it "logs error responses too (400) and batch item counts" do
      log = capture_logs do
        post "/v1/check", JSON.generate({ language: "en" }), { "CONTENT_TYPE" => "application/json" }
      end
      expect(last_response.status).to eq(400)
      entry = JSON.parse(log.lines.last)
      expect(entry["status"]).to eq(400)
      expect(entry["request_id"]).to eq(last_response.headers["X-Request-Id"])

      log = capture_logs do
        post "/v1/check/batch", JSON.generate({ texts: %w[helo wrold] }),
             { "CONTENT_TYPE" => "application/json" }
      end
      expect(last_response.status).to eq(200)
      entry = JSON.parse(log.lines.last)
      expect(entry["endpoint"]).to eq("/v1/check/batch")
      expect(entry["items"]).to eq(2)
    end

    it "never logs the raw API key, only a digest-derived client id" do
      log = with_env("KOTOSHU_SERVER_API_KEYS" => "super-secret-key") do
        capture_logs do
          post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
               { "CONTENT_TYPE" => "application/json",
                 "HTTP_AUTHORIZATION" => "Bearer super-secret-key" }
        end
      end
      expect(last_response.status).to eq(200)
      expect(log).not_to include("super-secret-key")
      entry = JSON.parse(log.lines.last)
      expect(entry["auth"]).to eq("api_key")
      expect(entry["client"]).to match(/\Akey:[0-9a-f]{12}\z/)
    end
  end

  describe "request body limits" do
    it "answers 413 for a JSON body over KOTOSHU_SERVER_MAX_BODY_BYTES" do
      with_env("KOTOSHU_SERVER_MAX_BODY_BYTES" => "64") do
        log = capture_logs do
          post "/v1/check", JSON.generate({ text: "helo " * 40, language: "en" }),
               { "CONTENT_TYPE" => "application/json" }
        end
        expect(last_response.status).to eq(413)
        body = JSON.parse(last_response.body)
        expect(body).to include("error" => "payload_too_large", "limit" => 64)
        expect(last_response.headers["X-Request-Id"]).not_to be_nil

        entry = JSON.parse(log.lines.last)
        expect(entry).to include("status" => 413, "endpoint" => "/v1/check")
      end
    end

    it "answers 413 for an oversized form-encoded /v2/check body before parsing it" do
      with_env("KOTOSHU_SERVER_MAX_BODY_BYTES" => "32") do
        post "/v2/check", { text: "helo " * 20, language: "en-US" }
        expect(last_response.status).to eq(413)
        expect(JSON.parse(last_response.body)["error"]).to eq("payload_too_large")
      end
    end

    it "accepts a body at the limit" do
      payload = JSON.generate({ texts: ["helo"] })
      with_env("KOTOSHU_SERVER_MAX_BODY_BYTES" => payload.bytesize.to_s) do
        post "/v1/check/batch", payload, { "CONTENT_TYPE" => "application/json" }
        expect(last_response.status).to eq(200)
      end
    end
  end
end
