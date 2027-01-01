# frozen_string_literal: true

RSpec.describe "kotoshu-server batch endpoint (POST /v1/check/batch)" do
  before(:all) do
    Kotoshu.setup(:en) unless Kotoshu.setup?(:en, :spelling)
    Kotoshu.reset_spellchecker
  end

  def post_json(path, body)
    post path, JSON.generate(body), { "CONTENT_TYPE" => "application/json" }
    begin
      parsed = JSON.parse(last_response.body)
    rescue JSON::ParserError
      parsed = nil
    end
    [last_response, parsed]
  end

  def with_env(vars)
    saved = vars.keys.to_h { |key| [key, ENV[key]] }
    vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  it "checks many texts in one request with per-item results" do
    res, body = post_json("/v1/check/batch", {
                            texts: ["helo wrold", "hello world"]
                          })
    expect(res.status).to eq(200)
    expect(body["count"]).to eq(2)
    expect(body["failed"]).to eq(0)

    first = body["results"][0]
    expect(first["index"]).to eq(0)
    expect(first["status"]).to eq(200)
    expect(first["result"]["errors"].map { |e| e["word"] }).to contain_exactly("helo", "wrold")

    second = body["results"][1]
    expect(second["index"]).to eq(1)
    expect(second["status"]).to eq(200)
    expect(second["result"]["errors"]).to eq([])
  end

  it "applies top-level defaults and lets items override them" do
    res, body = post_json("/v1/check/batch", {
                            language: "en",
                            format: "errors",
                            texts: [
                              "helo",
                              { text: "helo", format: "full" },
                              { text: "ciaoo", language: "it" }
                            ]
                          })
    expect(res.status).to eq(200)
    expect(body["failed"]).to eq(0)

    # top-level format: errors -> a plain array of errors
    expect(body["results"][0]["result"]).to be_an(Array)
    expect(body["results"][0]["result"].first["word"]).to eq("helo")

    # item override -> full document shape
    expect(body["results"][1]["result"]["errors"].first["word"]).to eq("helo")

    # item language override -> Italian fixture dictionary
    expect(body["results"][2]["result"].map { |e| e["word"] }).to include("ciaoo")
  end

  it "records a failing item without failing the batch" do
    res, body = post_json("/v1/check/batch", {
                            texts: [
                              "helo",
                              {},
                              { text: "helo", language: "zz" },
                              42
                            ]
                          })
    expect(res.status).to eq(200)
    expect(body["count"]).to eq(4)
    expect(body["failed"]).to eq(3)

    expect(body["results"][0]["status"]).to eq(200)
    expect(body["results"][0]["result"]["errors"]).not_to be_empty

    missing_text = body["results"][1]
    expect(missing_text["status"]).to eq(400)
    expect(missing_text["error"]).to include("error" => "invalid_request", "message" => "missing 'text'")

    unknown_lang = body["results"][2]
    expect(unknown_lang["status"]).to eq(422)
    expect(unknown_lang["error"]["error"]).to eq("resource_not_setup")

    not_an_item = body["results"][3]
    expect(not_an_item["status"]).to eq(400)
    expect(not_an_item["error"]["error"]).to eq("invalid_request")
  end

  it "includes grammar findings per item when requested",
     if: Kotoshu.respond_to?(:grammar_check) do
    res, body = post_json("/v1/check/batch", {
                            texts: [
                              { text: "He go to school.", language: "en", grammar: true },
                              { text: "He go to school.", language: "en" }
                            ]
                          })
    expect(res.status).to eq(200)
    with_grammar = body["results"][0]["result"]
    expect(with_grammar["grammar_errors"].map { |e| e["rule_id"] }).to include("EN_SV_AGREEMENT_3SG")
    expect(body["results"][1]["result"]).not_to have_key("grammar_errors")
  end

  it "answers 400 when texts is missing or not an array" do
    res, body = post_json("/v1/check/batch", { language: "en" })
    expect(res.status).to eq(400)
    expect(body["error"]).to eq("invalid_request")

    res, body = post_json("/v1/check/batch", { texts: "helo" })
    expect(res.status).to eq(400)
    expect(body["error"]).to eq("invalid_request")
  end

  it "returns an empty result list for an empty batch" do
    res, body = post_json("/v1/check/batch", { texts: [] })
    expect(res.status).to eq(200)
    expect(body).to eq("results" => [], "count" => 0, "failed" => 0)
  end

  it "bounds the item count with KOTOSHU_SERVER_BATCH_MAX_ITEMS" do
    with_env("KOTOSHU_SERVER_BATCH_MAX_ITEMS" => "2") do
      res, body = post_json("/v1/check/batch", { texts: %w[helo wrold helo] })
      expect(res.status).to eq(400)
      expect(body["error"]).to eq("batch_too_large")
      expect(body["limit"]).to eq(2)

      res, body = post_json("/v1/check/batch", { texts: %w[helo wrold] })
      expect(res.status).to eq(200)
      expect(body["count"]).to eq(2)
    end
  end

  it "rejects invalid JSON" do
    post "/v1/check/batch", "{not json", { "CONTENT_TYPE" => "application/json" }
    expect(last_response.status).to eq(400)
    expect(JSON.parse(last_response.body)["error"]).to eq("invalid_json")
  end
end
