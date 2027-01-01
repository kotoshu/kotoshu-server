# frozen_string_literal: true

# Rule-pack selection on the HTTP surface (issues #524, #530): profile /
# rules on /v1/check and /v1/check/batch, kotoshuProfile / kotoshuRules
# on /v2/check, with rationale, advisory WCAG relations and readability.
# The profile tests skip on a kotoshu gem without the rule-pack surface
# (Kotoshu.grammar_result); the 422 test runs only on such a gem.
RSpec.describe "kotoshu-server rule profiles" do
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

  def profiles_supported?
    Kotoshu.respond_to?(:grammar_result) && Kotoshu.respond_to?(:rule_packs)
  end

  def require_profiles!
    skip "requires a kotoshu gem with the rule-pack surface" unless profiles_supported?
  end

  it "POST /v1/check selects a profile and returns rationale and severity" do
    require_profiles!
    res, body = post_json("/v1/check",
                          { text: "The device must work.", language: "en",
                            model: false, profile: "iso" })
    expect(res.status).to eq(200)
    expect(body["profile"]).to eq("iso")
    finding = body["grammar_errors"].find { |e| e["rule_id"] == "ISO_SHALL_NOT_MUST" }
    expect(finding).not_to be_nil
    expect(finding["severity"]).to eq("error")
    expect(finding["rationale"]).to be_a(String)
    expect(finding["line"]).to eq(1)
    expect(finding["column"]).to be_a(Integer)
    expect(finding["suggestions"]).to include("shall")
  end

  it "POST /v1/check returns advisory WCAG relations and readability for plain" do
    require_profiles!
    res, body = post_json("/v1/check",
                          { text: "The seal was tested by the committee.", language: "en",
                            model: false, profile: "plain" })
    expect(res.status).to eq(200)
    expect(body["profile"]).to eq("plain")
    finding = body["grammar_errors"].find { |e| e["rule_id"] == "PLAIN_PASSIVE_VOICE" }
    expect(finding).not_to be_nil
    expect(finding["wcag"]).to eq("WCAG 3.1.5 Reading Level (AAA) - advisory")

    readability = body["readability"]
    expect(readability).to include("fleschReadingEase", "fleschKincaidGrade", "lix",
                                   "automatedReadabilityIndex", "colemanLiauIndex",
                                   "formulas", "applicability", "paragraphs")
    expect(readability["paragraphs"].length).to eq(1)
  end

  it "POST /v1/check selects explicit rule ids through rules" do
    require_profiles!
    res, body = post_json("/v1/check",
                          { text: "The buyer may not resell the goods.", language: "en",
                            model: false, rules: "LEGAL_MAY_NOT,LEGAL_SHALL_NOT_MUST" })
    expect(res.status).to eq(200)
    ids = body["grammar_errors"].map { |e| e["rule_id"] }
    expect(ids).to eq(["LEGAL_MAY_NOT"])
  end

  it "POST /v1/check skips AsciiDoc code blocks for profile checks" do
    require_profiles!
    text = "= Scope\n\n----\nThe device must work.\n----\n\nThe device shall work.\n"
    res, body = post_json("/v1/check",
                          { text: text, language: "en", model: false, profile: "iso" })
    expect(res.status).to eq(200)
    expect(body["grammar_errors"]).to eq([])
  end

  it "POST /v1/check answers 422 for an unknown profile" do
    require_profiles!
    res, body = post_json("/v1/check",
                          { text: "The device shall work.", language: "en",
                            model: false, profile: "no-such-pack" })
    expect(res.status).to eq(422)
    expect(body["error"]).to eq("unknown_rule_profile")
    expect(body["message"]).to include("unknown rule profile")
  end

  it "POST /v1/check/batch applies a profile to every item" do
    require_profiles!
    res, body = post_json("/v1/check/batch",
                          { texts: ["The device must work.", "The device shall work."],
                            language: "en", model: false, profile: "iso" })
    expect(res.status).to eq(200)
    first = body["results"][0]["result"]
    second = body["results"][1]["result"]
    expect(first["profile"]).to eq("iso")
    expect(first["grammar_errors"].map { |e| e["rule_id"] }).to include("ISO_SHALL_NOT_MUST")
    expect(second["grammar_errors"]).to eq([])
  end

  it "POST /v2/check maps kotoshuProfile matches" do
    require_profiles!
    post "/v2/check",
         { text: "The device must work.", language: "en",
           kotoshuGrammar: "true", kotoshuProfile: "iso" }
    expect(last_response.status).to eq(200)
    body = JSON.parse(last_response.body)
    match = body["matches"].find { |m| m["rule"]["id"] == "ISO_SHALL_NOT_MUST" }
    expect(match).not_to be_nil
    expect(match["replacements"].map { |r| r["value"] }).to include("shall")
  end

  it "POST /v1/check answers 422 when the gem has no rule-pack surface" do
    skip "the installed kotoshu gem supports rule profiles" if profiles_supported?
    res, body = post_json("/v1/check",
                          { text: "The device shall work.", language: "en",
                            model: false, profile: "iso" })
    expect(res.status).to eq(422)
    expect(body["error"]).to eq("rule_profiles_not_available")
  end
end
