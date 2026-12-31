# frozen_string_literal: true

require "json"
require_relative "../script/sbom"

RSpec.describe ImageSbom do
  def gem_spec(name, version, licenses: [], deps: [])
    Gem::Specification.new do |s|
      s.name = name
      s.version = version
      s.summary = name
      s.authors = ["test"]
      s.homepage = "https://example.org/#{name}"
      licenses.each { |l| s.licenses << l }
      deps.each { |d| s.add_runtime_dependency d }
    end
  end

  let(:root_spec) { gem_spec("kotoshu-server", "1.2.3", licenses: ["MIT"], deps: ["kotoshu"]) }
  let(:kotoshu_spec) { gem_spec("kotoshu", "1.0.24", licenses: ["MIT"]) }
  let(:bom) { described_class.build([root_spec, kotoshu_spec]) }

  it "describes the installed gems as a CycloneDX 1.6 document" do
    expect(bom["bomFormat"]).to eq("CycloneDX")
    expect(bom["specVersion"]).to eq("1.6")
    expect(bom["serialNumber"]).to start_with("urn:uuid:")
    expect(bom["metadata"]["component"]).to include(
      "name" => "kotoshu-server", "version" => "1.2.3",
      "bom-ref" => "pkg:gem/kotoshu-server@1.2.3"
    )
    expect(bom["components"].map { |c| c["name"] }).to eq(["kotoshu"])
    expect(bom["components"].first["licenses"]).to eq([{ "license" => { "id" => "MIT" } }])
    expect(JSON.parse(JSON.generate(bom))["serialNumber"]).to eq(bom["serialNumber"])
  end

  it "derives a stable serial number and links runtime dependencies" do
    expect(described_class.build([root_spec, kotoshu_spec])["serialNumber"]).to eq(bom["serialNumber"])
    expect(bom["dependencies"]).to include(
      "ref" => "pkg:gem/kotoshu-server@1.2.3",
      "dependsOn" => ["pkg:gem/kotoshu@1.0.24"]
    )
  end
end
