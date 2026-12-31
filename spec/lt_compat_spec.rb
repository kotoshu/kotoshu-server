# frozen_string_literal: true

RSpec.describe "kotoshu-server LanguageTool-compatible surface (/v2)" do
  before(:all) do
    Kotoshu.setup(:en) unless Kotoshu.setup?(:en, :spelling)
    Kotoshu.reset_spellchecker
  end

  it "GET /v2/languages lists the supported languages in LanguageTool shape" do
    get "/v2/languages"
    expect(last_response.status).to eq(200)
    body = JSON.parse(last_response.body)
    expect(body).to be_an(Array)
    en = body.find { |l| l["code"] == "en-US" }
    expect(en).to include("name" => "English", "longCode" => "en-US", "isVariant" => true)
    expect(body.find { |l| l["code"] == "en" }).to include("isVariant" => false)
  end

  it "POST /v2/check accepts the LanguageTool form encoding and maps spelling matches" do
    # Rack::Test encodes a Hash body as application/x-www-form-urlencoded,
    # which is what the LanguageTool clients send.
    post "/v2/check", { text: "helo wrold", language: "en-US" }
    expect(last_response.status).to eq(200)
    body = JSON.parse(last_response.body)

    expect(body["software"]).to include("name" => "Kotoshu")
    expect(body["language"]).to include("code" => "en-US")
    expect(body["warnings"]).to eq("incompleteResults" => false)

    match = body["matches"].find { |m| m["offset"] == 0 }
    expect(match).not_to be_nil
    expect(match["length"]).to eq(4)
    expect(match["replacements"].map { |r| r["value"] }).to include("hello")
    expect(match["rule"]["id"]).to eq("KOTOSHU_SPELLING")
    expect(match["rule"]["issueType"]).to eq("misspelling")
    expect(match["rule"]["category"]["id"]).to eq("TYPOS")
    expect(match["context"]["text"]).to eq("helo wrold")
    expect(match["context"]["offset"]).to eq(0)
    expect(match["sentence"]).to eq("helo wrold")

    second = body["matches"].find { |m| m["offset"] == 5 }
    expect(second["length"]).to eq(5)
    expect(second["replacements"].map { |r| r["value"] }).to include("world")
  end

  it "POST /v2/check also accepts a JSON body" do
    post "/v2/check", JSON.generate({ text: "helo", language: "en" }),
         { "CONTENT_TYPE" => "application/json" }
    expect(last_response.status).to eq(200)
    body = JSON.parse(last_response.body)
    expect(body["matches"].first["offset"]).to eq(0)
  end

  it "POST /v2/check returns an empty match list for clean text" do
    post "/v2/check", { text: "hello world", language: "en-US" }
    body = JSON.parse(last_response.body)
    expect(body["matches"]).to eq([])
  end

  it "POST /v2/check maps grammar findings when kotoshuGrammar=true",
     if: Kotoshu.respond_to?(:grammar_check) do
    post "/v2/check", { text: "He go to school.", language: "en-US", kotoshuGrammar: "true" }
    expect(last_response.status).to eq(200)
    body = JSON.parse(last_response.body)
    grammar = body["matches"].find { |m| m["rule"]["id"] == "EN_SV_AGREEMENT_3SG" }
    expect(grammar).not_to be_nil
    expect(grammar["rule"]["issueType"]).to eq("grammar")
    expect(grammar["offset"]).to eq(0)
    expect(grammar["length"]).to be > 0
    expect(grammar["replacements"].map { |r| r["value"] }).to include("goes")
  end

  it "POST /v2/check leaves grammar out unless kotoshuGrammar is set" do
    post "/v2/check", { text: "He go to school.", language: "en-US" }
    body = JSON.parse(last_response.body)
    expect(body["matches"].select { |m| m["rule"]["issueType"] == "grammar" }).to eq([])
  end

  it "POST /v2/check rejects a request without text" do
    post "/v2/check", { language: "en-US" }
    expect(last_response.status).to eq(400)
    body = JSON.parse(last_response.body)
    expect(body["error"]).to eq("invalid_request")
  end

  it "context offsets are relative to the sentence and trimmed" do
    post "/v2/check", { text: "  Helo there.  Wrold again.", language: "en-US" }
    body = JSON.parse(last_response.body)
    first = body["matches"].find { |m| m["offset"] == 2 }
    expect(first).not_to be_nil
    expect(first["sentence"]).to eq("Helo there.")
    expect(first["context"]["text"]).to eq("Helo there.")
    expect(first["context"]["offset"]).to eq(0)
    second = body["matches"].find { |m| m["offset"] == 15 }
    expect(second["sentence"]).to eq("Wrold again.")
    expect(second["context"]["offset"]).to eq(0)
  end
end
