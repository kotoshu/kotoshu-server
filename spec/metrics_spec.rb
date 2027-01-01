# frozen_string_literal: true

RSpec.describe "kotoshu-server Prometheus metrics (GET /metrics)" do
  before(:all) do
    Kotoshu.setup(:en) unless Kotoshu.setup?(:en, :spelling)
    Kotoshu.reset_spellchecker
  end

  before do
    Kotoshu::Server::App.metrics.reset!
  end

  def scrape
    get "/metrics"
    expect(last_response.status).to eq(200)
    expect(last_response.content_type).to include("text/plain")
    expect(last_response.content_type).to include("version=0.0.4")
    last_response.body
  end

  def sample(body, name, labels = {})
    line = body.lines.find do |candidate|
      next false unless candidate.start_with?("#{name}{")

      labels.all? { |key, value| candidate.include?(%(#{key}="#{value}")) }
    end
    line && line.split(" ").last.to_f
  end

  it "exposes HELP and TYPE lines and the build info gauge" do
    body = scrape
    expect(body).to include("# TYPE kotoshu_server_requests_total counter")
    expect(body).to include("# TYPE kotoshu_server_request_duration_seconds histogram")
    expect(body).to include("# TYPE kotoshu_server_model_load_seconds histogram")
    expect(body).to include("# TYPE kotoshu_server_resident_memory_bytes gauge")
    expect(body).to include(
      %(kotoshu_server_info{version="#{Kotoshu::Server::VERSION}") +
      %(,kotoshu_version="#{Kotoshu::VERSION}"} 1)
    )
  end

  it "counts requests by method, endpoint and status" do
    post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
         { "CONTENT_TYPE" => "application/json" }
    post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
         { "CONTENT_TYPE" => "application/json" }
    post "/v1/check", JSON.generate({ language: "en" }), { "CONTENT_TYPE" => "application/json" }

    body = scrape
    expect(sample(body, "kotoshu_server_requests_total",
                  "method" => "POST", "endpoint" => "/v1/check", "status" => "200")).to eq(2)
    expect(sample(body, "kotoshu_server_requests_total",
                  "method" => "POST", "endpoint" => "/v1/check", "status" => "400")).to eq(1)
  end

  it "records a latency histogram per endpoint" do
    post "/v1/check", JSON.generate({ text: "helo", language: "en", model: false }),
         { "CONTENT_TYPE" => "application/json" }

    body = scrape
    count = sample(body, "kotoshu_server_request_duration_seconds_count",
                   "method" => "POST", "endpoint" => "/v1/check")
    expect(count).to eq(1)
    expect(body).to include(%(kotoshu_server_request_duration_seconds_bucket{method="POST",endpoint="/v1/check",le="+Inf"} 1))
    sum = body.lines.find { |l| l.start_with?(%(kotoshu_server_request_duration_seconds_sum{method="POST",endpoint="/v1/check"})) }
    expect(sum.split(" ").last.to_f).to be >= 0.0
  end

  it "labels unknown paths as unmatched so cardinality stays bounded" do
    get "/no/such/route"
    expect(last_response.status).to eq(404)

    body = scrape
    expect(sample(body, "kotoshu_server_requests_total",
                  "endpoint" => "unmatched", "status" => "404")).to eq(1)
    expect(body).not_to include("/no/such/route")
  end

  it "exposes the model load histogram with the known model series" do
    body = scrape
    expect(body).to include(%(kotoshu_server_model_load_seconds_count{model="semantic"} 0))
    expect(body).to include(%(kotoshu_server_model_load_seconds_count{model="grammar"} 0))
    expect(body).to include(%(kotoshu_server_model_load_seconds_bucket{model="grammar",le="+Inf"} 0))
  end

  it "reports the process resident memory as a positive gauge" do
    body = scrape
    line = body.lines.find { |l| l.start_with?("kotoshu_server_resident_memory_bytes ") }
    expect(line).not_to be_nil
    expect(line.split(" ").last.to_f).to be > 0
  end
end
