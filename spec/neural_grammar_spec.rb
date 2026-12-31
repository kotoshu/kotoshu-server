# frozen_string_literal: true

RSpec.describe "neural grammar correction surface (issue #499)" do
  before(:all) do
    Kotoshu.setup(:en) unless Kotoshu.setup?(:en, :spelling)
    Kotoshu.reset_spellchecker
  end

  around do |example|
    old = ENV.fetch("KOTOSHU_SERVER_GRAMMAR_LANGS", nil)
    example.run
  ensure
    old.nil? ? ENV.delete("KOTOSHU_SERVER_GRAMMAR_LANGS") : ENV["KOTOSHU_SERVER_GRAMMAR_LANGS"] = old
  end

  def post_check(body)
    post "/v1/check", JSON.generate(body), { "CONTENT_TYPE" => "application/json" }
    [last_response, JSON.parse(last_response.body)]
  end

  it "does not add grammar_edits when no grammar model is available" do
    expect(Kotoshu::Server::App.grammar_model_available?("en")).to be(false)
    res, body = post_check({ text: "helo wrold", language: "en", model: false })
    expect(res.status).to eq(200)
    expect(body).not_to have_key("grammar_edits")
  end

  it "answers 422 when grammar_model is requested without a model" do
    res, body = post_check({ text: "He go to school.", language: "en", model: false, grammar_model: true })
    expect(res.status).to eq(422)
    expect(body["error"]).to eq("resource_not_setup")
    if Kotoshu::Server::App.neural_grammar_supported?
      expect(body["message"]).to include("no grammar model set up for language 'en'")
    else
      expect(body["message"]).to include("neural grammar correction is not available in this kotoshu gem")
    end
  end

  it "validates KOTOSHU_SERVER_GRAMMAR_LANGS against the installed gem" do
    ENV["KOTOSHU_SERVER_GRAMMAR_LANGS"] = "en"
    if Kotoshu::Server::App.neural_grammar_supported?
      expect { Kotoshu::Server::App.validate_grammar_config! }.not_to raise_error
    else
      expect { Kotoshu::Server::App.validate_grammar_config! }
        .to raise_error(Kotoshu::Server::ModelConfigError, /KOTOSHU_SERVER_GRAMMAR_LANGS requires/)
    end
  end
end
