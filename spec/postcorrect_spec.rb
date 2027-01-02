# frozen_string_literal: true

# POST /v1/postcorrect (issue #529): post-correction for ASR transcripts
# and OCR text over the gem's Kotoshu.postcorrect (kotoshu >= 1.0.25).
# The response is the same JSON payload as `kotoshu postcorrect --format
# json`. The endpoint tests skip on a kotoshu gem without the surface;
# the 422 test covers that case.
RSpec.describe "kotoshu-server post-correction (POST /v1/postcorrect)" do
  before(:all) do
    Kotoshu.setup(:en) unless Kotoshu.setup?(:en, :spelling)
    Kotoshu.setup(:it) unless Kotoshu.setup?(:it, :spelling)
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
    vars.each do |key, value|
      value.nil? ? ENV.delete(key) : ENV[key] = value
    end
    yield
  ensure
    saved.each do |key, value|
      value.nil? ? ENV.delete(key) : ENV[key] = value
    end
  end

  def postcorrect_supported?
    Kotoshu.respond_to?(:postcorrect)
  end

  def require_postcorrect!
    skip "requires a kotoshu gem with Kotoshu.postcorrect (>= 1.0.25)" unless postcorrect_supported?
  end

  it "corrects an OCR line and returns the CLI JSON shape with per-token edits" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect",
                          { text: "he11o wrold", source: "ocr", language: "en" })
    expect(res.status).to eq(200)
    expect(res.content_type).to include("application/json")
    expect(body.keys).to contain_exactly(
      "source", "language", "input", "corrected", "changed", "editCount",
      "tokenCount", "realWordCorrections", "limits", "edits"
    )
    expect(body["source"]).to eq("ocr")
    expect(body["language"]).to eq("en")
    expect(body["input"]).to eq("he11o wrold")
    expect(body["corrected"]).to eq("hello world")
    expect(body["changed"]).to be(true)
    expect(body["editCount"]).to eq(2)
    expect(body["tokenCount"]).to eq(2)
    expect(body["realWordCorrections"]).to be(false)
    expect(body["limits"]).to be_an(Array)
    expect(body["limits"].any? { |line| line.include?("real-word corrections are disabled") }).to be(true)
    expect(body["limits"].any? { |line| line.include?("no punctuation restoration") }).to be(true)

    first = body["edits"].first
    expect(first).to include(
      "start" => 0, "end" => 5, "byteStart" => 0, "byteEnd" => 5,
      "line" => 1, "column" => 1,
      "before" => "he11o", "after" => "hello",
      "kind" => "ocr_confusion", "rule" => "ocr:1->l+ocr:1->l",
      "distance" => 2
    )
    expect(first["confidence"]).to be_between(0.0, 1.0)
    expect(first["alternatives"]).to be_an(Array)
    expect(first["alternatives"].first).to include("text" => "hello")

    second = body["edits"].last
    expect(second).to include(
      "start" => 6, "end" => 11, "byteStart" => 6, "byteEnd" => 11,
      "line" => 1, "column" => 7,
      "before" => "wrold", "after" => "world",
      "kind" => "edit_sweep", "distance" => 1
    )
  end

  it "corrects ASR transcripts with the edit sweep and leaves dictionary words alone" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect",
                          { text: "helo wrold hello world", source: "asr", language: "en" })
    expect(res.status).to eq(200)
    expect(body["source"]).to eq("asr")
    expect(body["corrected"]).to eq("hello world hello world")
    expect(body["edits"].map { |e| [e["before"], e["after"], e["kind"]] }).to eq(
      [["helo", "hello", "edit_sweep"], ["wrold", "world", "edit_sweep"]]
    )
    expect(body["tokenCount"]).to eq(4)
  end

  it "joins and splits tokens through the dictionary" do
    require_postcorrect!
    res, split = post_json("/v1/postcorrect",
                           { text: "helloworld", source: "asr", language: "en" })
    expect(res.status).to eq(200)
    expect(split["corrected"]).to eq("hello world")
    expect(split["edits"].length).to eq(1)
    expect(split["edits"].first).to include(
      "start" => 0, "end" => 10, "before" => "helloworld", "after" => "hello world",
      "kind" => "split"
    )

    res, merge = post_json("/v1/postcorrect",
                           { text: "hel lo", source: "asr", language: "en" })
    expect(res.status).to eq(200)
    expect(merge["corrected"]).to eq("hello")
    expect(merge["edits"].first).to include(
      "start" => 0, "end" => 6, "before" => "hel lo", "after" => "hello",
      "kind" => "merge"
    )
  end

  it "reports line, column and character vs byte offsets on multi-line text" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect",
                          { text: "He11o\ncafé he11o", source: "ocr", language: "en" })
    expect(res.status).to eq(200)
    expect(body["corrected"]).to eq("Hello\ncafé hello")
    second = body["edits"].last
    expect(second).to include(
      "start" => 11, "end" => 16, "byteStart" => 12, "byteEnd" => 17,
      "line" => 2, "column" => 6, "before" => "he11o", "after" => "hello"
    )
  end

  it "protects vocabulary terms from correction" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect",
                          { text: "helo wrold", source: "asr", language: "en",
                            vocabulary: ["helo"] })
    expect(res.status).to eq(200)
    expect(body["corrected"]).to eq("helo world")
    expect(body["edits"].map { |e| e["before"] }).to eq(["wrold"])

    res, body = post_json("/v1/postcorrect",
                          { text: "helo wrold", source: "asr", language: "en",
                            vocabulary: "wrold" })
    expect(res.status).to eq(200)
    expect(body["corrected"]).to eq("hello wrold")
    expect(body["edits"].map { |e| e["before"] }).to eq(["helo"])
  end

  it "uses the default language when language is omitted" do
    require_postcorrect!
    with_env("KOTOSHU_SERVER_DEFAULT_LANG" => nil) do
      res, body = post_json("/v1/postcorrect", { text: "helo", source: "asr" })
      expect(res.status).to eq(200)
      expect(body["language"]).to eq("en")
      expect(body["corrected"]).to eq("hello")
    end
  end

  it "uses the requested language dictionary" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect",
                          { text: "ciaoo mondo", source: "asr", language: "it" })
    expect(res.status).to eq(200)
    expect(body["language"]).to eq("it")
    expect(body["corrected"]).to eq("ciao mondo")
    expect(body["edits"].map { |e| [e["before"], e["after"]] }).to eq([["ciaoo", "ciao"]])
  end

  it "leaves clean text and empty text unchanged" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect",
                          { text: "hello world", source: "asr", language: "en" })
    expect(res.status).to eq(200)
    expect(body["corrected"]).to eq("hello world")
    expect(body["changed"]).to be(false)
    expect(body["editCount"]).to eq(0)
    expect(body["edits"]).to eq([])

    res, body = post_json("/v1/postcorrect",
                          { text: "", source: "asr", language: "en" })
    expect(res.status).to eq(200)
    expect(body["corrected"]).to eq("")
    expect(body["tokenCount"]).to eq(0)
    expect(body["edits"]).to eq([])
  end

  it "answers 400 for missing or non-string text" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect", { source: "asr", language: "en" })
    expect(res.status).to eq(400)
    expect(body).to include("error" => "invalid_request", "message" => "missing 'text'")

    res, body = post_json("/v1/postcorrect", { text: 42, source: "asr", language: "en" })
    expect(res.status).to eq(400)
    expect(body["message"]).to eq("missing 'text'")
  end

  it "answers 400 for a missing or unknown source" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect", { text: "helo", language: "en" })
    expect(res.status).to eq(400)
    expect(body).to include(
      "error" => "invalid_request",
      "message" => "'source' must be 'asr' or 'ocr'"
    )

    res, body = post_json("/v1/postcorrect",
                          { text: "helo", source: "photo", language: "en" })
    expect(res.status).to eq(400)
    expect(body["message"]).to eq("'source' must be 'asr' or 'ocr'")
  end

  it "answers 400 for a malformed vocabulary or language" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect",
                          { text: "helo", source: "asr", language: "en", vocabulary: 5 })
    expect(res.status).to eq(400)
    expect(body).to include(
      "error" => "invalid_request",
      "message" => "'vocabulary' must be an array of strings"
    )

    res, body = post_json("/v1/postcorrect",
                          { text: "helo", source: "asr", language: "en",
                            vocabulary: ["ok", 7] })
    expect(res.status).to eq(400)
    expect(body["message"]).to eq("'vocabulary' must be an array of strings")

    res, body = post_json("/v1/postcorrect",
                          { text: "helo", source: "asr", language: 5 })
    expect(res.status).to eq(400)
    expect(body["message"]).to eq("'language' must be a non-empty string")
  end

  it "answers 400 for a non-object body and malformed JSON" do
    require_postcorrect!
    post "/v1/postcorrect", "[]", { "CONTENT_TYPE" => "application/json" }
    expect(last_response.status).to eq(400)
    expect(JSON.parse(last_response.body)).to include(
      "error" => "invalid_request", "message" => "request body must be a JSON object"
    )

    post "/v1/postcorrect", "{not json", { "CONTENT_TYPE" => "application/json" }
    expect(last_response.status).to eq(400)
    expect(JSON.parse(last_response.body)["error"]).to eq("invalid_json")
  end

  it "answers 422 with a hint when the language is not set up" do
    require_postcorrect!
    res, body = post_json("/v1/postcorrect",
                          { text: "hallo", source: "asr", language: "de" })
    expect(res.status).to eq(422)
    expect(body["error"]).to eq("resource_not_setup")
    expect(body["message"]).to include("de")
    expect(body["hint"]).to include("POST /v1/admin/setup")
  end

  it "answers 422 when the gem has no post-correction surface" do
    allow(Kotoshu::Server::App).to receive(:postcorrect_supported?).and_return(false)
    res, body = post_json("/v1/postcorrect",
                          { text: "helo", source: "asr", language: "en" })
    expect(res.status).to eq(422)
    expect(body["error"]).to eq("postcorrect_not_available")
    expect(body["hint"]).to include("1.0.25")
    expect(body["hint"]).to include("Kotoshu.postcorrect")
  end

  it "is labelled and listed as an API route" do
    expect(Kotoshu::Server::App.endpoint_label("POST", "/v1/postcorrect")).to eq("/v1/postcorrect")
    get "/"
    expect(JSON.parse(last_response.body)["docs"]).to include("/v1/postcorrect")
  end
end
