# frozen_string_literal: true

require "json_schemer"

# LanguageTool /v2/check and /v2/languages conformance suite (issue #533).
#
# Every response is validated against the LanguageTool-compatible JSON
# schemas in spec/fixtures/languagetool/, and the request fields named in
# the compatibility contract (language, text, enabledRules, disabledRules,
# enabledCategories, disabledCategories, level, preferredVariants) are
# exercised end to end. The field-by-field support table is in
# docs/LANGUAGETOOL-COMPATIBILITY.md.
RSpec.describe "kotoshu-server LanguageTool conformance suite (/v2)" do
  CHECK_SCHEMA = JSONSchemer.schema(
    JSON.parse(File.read(File.expand_path("fixtures/languagetool/check-response.schema.json", __dir__)))
  )
  LANGUAGES_SCHEMA = JSONSchemer.schema(
    JSON.parse(File.read(File.expand_path("fixtures/languagetool/languages-response.schema.json", __dir__)))
  )

  before(:all) do
    Kotoshu.setup(:en) unless Kotoshu.setup?(:en, :spelling)
    Kotoshu.reset_spellchecker
  end

  def expect_schema(schema, document, label)
    errors = schema.validate(document).map do |error|
      "#{error['data_pointer']}: #{error['type']} #{error['error']}"
    end
    expect(errors).to eq([]), "#{label} violated the schema:\n#{errors.join("\n")}\n#{JSON.pretty_generate(document)}"
  end

  def form_check(params)
    post "/v2/check", params
    expect(last_response.status).to eq(200)
    expect(last_response.content_type).to include("application/json")
    body = JSON.parse(last_response.body)
    expect_schema(CHECK_SCHEMA, body, "POST /v2/check")
    body
  end

  def json_check(params)
    post "/v2/check", JSON.generate(params), { "CONTENT_TYPE" => "application/json" }
    expect(last_response.status).to eq(200)
    body = JSON.parse(last_response.body)
    expect_schema(CHECK_SCHEMA, body, "POST /v2/check (JSON)")
    body
  end

  # LanguageTool offsets and lengths count UTF-16 code units.
  def utf16_length(text)
    text.encode("UTF-16LE").bytesize / 2
  end

  describe "GET /v2/languages" do
    it "returns a schema-valid language list with consistent variant flags" do
      get "/v2/languages"
      expect(last_response.status).to eq(200)
      body = JSON.parse(last_response.body)
      expect_schema(LANGUAGES_SCHEMA, body, "GET /v2/languages")

      codes = body.map { |entry| entry["code"] }
      expect(codes.uniq.length).to eq(codes.length)
      expect(codes).to include("en", "en-US", "it")
      body.each do |entry|
        expect(entry["longCode"]).to eq(entry["code"])
        expect(entry["isVariant"]).to eq(entry["code"].match?(/[-_]/))
      end
      expect(body.find { |e| e["code"] == "en-US" }).to include("name" => "English", "isVariant" => true)
    end
  end

  describe "POST /v2/check request fields" do
    it "accepts the LanguageTool form encoding with language=text and language=en-US" do
      body = form_check({ text: "helo wrold", language: "en-US" })
      expect(body["language"]).to include("name" => "English", "code" => "en-US")
      expect(body["language"]).not_to have_key("detectedLanguage")
      expect(body["software"]).to include("name" => "Kotoshu", "apiVersion" => 1, "premium" => false)
      expect(body["warnings"]).to eq("incompleteResults" => false)

      offsets = body["matches"].map { |m| m["offset"] }
      expect(offsets).to eq([0, 5])
    end

    it "accepts a JSON body with the same contract" do
      body = json_check({ text: "helo wrold", language: "en-US" })
      expect(body["matches"].map { |m| m["rule"]["id"] }).to all(eq("KOTOSHU_SPELLING"))
    end

    it "checks a base language code and non-English languages" do
      expect(form_check({ text: "helo", language: "en" })["matches"].first["offset"]).to eq(0)
      italian = form_check({ text: "ciaoo", language: "it" })
      expect(italian["language"]).to include("code" => "it")
      expect(italian["matches"].map { |m| m["offset"] }).to include(0)
      expect(italian["matches"].first["length"]).to eq(5)
    end

    it "detects the language for language=auto and reports detectedLanguage" do
      body = form_check({ text: "This is a simple English sentence.", language: "auto" })
      expect(body["language"]).to include("detectedLanguage")
      expect(body["language"]["code"]).to start_with("en")
      expect(body["language"]["detectedLanguage"]["code"]).to eq(body["language"]["code"])
    end

    it "honours preferredVariants when language=auto picks a variant" do
      body = form_check({
                          text: "This is a simple English sentence.",
                          language: "auto",
                          preferredVariants: "en-US,de-DE"
                        })
      expect(body["language"]["code"]).to eq("en-US")
      expect(body["language"]["name"]).to eq("English")
      expect(body["language"]["detectedLanguage"]["code"]).to eq("en-US")
    end

    it "returns an empty matches array for clean and empty text" do
      expect(form_check({ text: "hello world", language: "en-US" })["matches"]).to eq([])
      expect(form_check({ text: "", language: "en-US" })["matches"]).to eq([])
    end

    it "counts offsets and lengths in UTF-16 code units" do
      text = "😀 helo"
      body = form_check({ text: text, language: "en-US" })
      match = body["matches"].find { |m| m["offset"] == 3 }
      expect(match).not_to be_nil
      expect(match["length"]).to eq(4)
      expect(utf16_length(text)).to eq(7)
      expect(match["context"]["text"]).to eq(text)
      expect(match["context"]["offset"]).to eq(3)
      expect(match["sentence"]).to eq(text)
      # the match span inside the UTF-16 text is the misspelled word
      utf16 = text.encode("UTF-16LE")
      span = utf16.byteslice(match["offset"] * 2, match["length"] * 2).force_encoding("UTF-16LE").encode("UTF-8")
      expect(span).to eq("helo")
    end

    it "accepts level (default and picky produce the same findings)" do
      default = form_check({ text: "helo wrold", language: "en-US", level: "default" })
      picky = form_check({ text: "helo wrold", language: "en-US", level: "picky" })
      expect(picky["matches"]).to eq(default["matches"])
    end

    it "accepts unknown LanguageTool request parameters without error" do
      body = form_check({ text: "helo", language: "en-US", motherTongue: "de", dicts: "en-US" })
      expect(body["matches"]).not_to be_empty
    end

    it "reports a 400 for missing text and a 422 for an unknown language" do
      post "/v2/check", { language: "en-US" }
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body)["error"]).to eq("invalid_request")

      post "/v2/check", { text: "helo", language: "zz-ZZ" }
      expect(last_response.status).to eq(422)
      expect(JSON.parse(last_response.body)["error"]).to eq("resource_not_setup")
    end
  end

  describe "POST /v2/check rule and category filters" do
    it "disabledRules removes a spelling match" do
      body = form_check({ text: "helo wrold", language: "en-US", disabledRules: "KOTOSHU_SPELLING" })
      expect(body["matches"]).to eq([])
    end

    it "disabledCategories removes a spelling match" do
      body = form_check({ text: "helo", language: "en-US", disabledCategories: "TYPOS" })
      expect(body["matches"]).to eq([])
    end

    it "ignores enabledRules and enabledCategories unless enabledOnly is true" do
      # LanguageTool's default is every rule enabled; enabledRules alone
      # does not restrict the result.
      body = form_check({ text: "helo", language: "en-US", enabledRules: "MORFOLOGIK_RULE_EN_US" })
      expect(body["matches"]).not_to be_empty

      only = form_check({ text: "helo", language: "en-US",
                          enabledRules: "MORFOLOGIK_RULE_EN_US", enabledOnly: "true" })
      expect(only["matches"]).to eq([])

      category_only = form_check({ text: "helo", language: "en-US",
                                   enabledCategories: "TYPOS", enabledOnly: "true" })
      expect(category_only["matches"]).not_to be_empty
    end

    it "filters rule-based grammar findings when kotoshuGrammar=true",
       if: Kotoshu.respond_to?(:grammar_check) do
      text = "He go to school."
      with_grammar = form_check({ text: text, language: "en-US", kotoshuGrammar: "true" })
      grammar = with_grammar["matches"].find { |m| m["rule"]["id"] == "EN_SV_AGREEMENT_3SG" }
      expect(grammar).not_to be_nil
      expect(grammar["rule"]["issueType"]).to eq("grammar")

      disabled = form_check({ text: text, language: "en-US", kotoshuGrammar: "true",
                              disabledRules: "EN_SV_AGREEMENT_3SG" })
      expect(disabled["matches"].map { |m| m["rule"]["id"] }).not_to include("EN_SV_AGREEMENT_3SG")

      disabled_category = form_check({ text: text, language: "en-US", kotoshuGrammar: "true",
                                       disabledCategories: "GRAMMAR" })
      expect(disabled_category["matches"].map { |m| m["rule"]["issueType"] }).not_to include("grammar")

      only = form_check({ text: text, language: "en-US", kotoshuGrammar: "true",
                          enabledRules: "EN_SV_AGREEMENT_3SG", enabledOnly: "true" })
      expect(only["matches"].map { |m| m["rule"]["id"] }).to eq(["EN_SV_AGREEMENT_3SG"])
    end
  end

  describe "match invariants" do
    it "keeps every match inside the UTF-16 text with a sentence and context" do
      text = "  Helo there.  Wrold again."
      body = form_check({ text: text, language: "en-US" })
      expect(body["matches"]).not_to be_empty
      total = utf16_length(text)
      body["matches"].each do |match|
        expect(match["offset"]).to be >= 0
        expect(match["length"]).to be > 0
        expect(match["offset"] + match["length"]).to be <= total
        expect(match["message"]).not_to be_empty
        expect(match["replacements"]).to be_an(Array)
        expect(match["rule"]["id"]).not_to be_empty
        expect(match["rule"]["category"]["id"]).not_to be_empty
        expect(match["context"]["text"]).to include(match["sentence"].strip)
        expect(match["context"]["offset"]).to be >= 0
        expect(match["context"]["length"]).to eq(match["length"])
      end
    end
  end
end
