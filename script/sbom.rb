#!/usr/bin/env ruby
# frozen_string_literal: true

# Writes a CycloneDX 1.6 software bill of materials of the installed gem
# set — the contents of the kotoshu-server image (issue #498) — to stdout.
#
# The Dockerfile runs this in the builder stage and the runtime image
# carries the output at /app/sbom.cdx.json, so the document describes
# exactly the gems baked into the image. The document is deterministic:
# components are sorted and the serial number is derived from their
# contents, so the same gem set produces the same document.
#
# Usage: ruby script/sbom.rb

require "digest"
require "json"
require "rubygems"

module ImageSbom
  ROOT_NAME = "kotoshu-server"

  module_function

  def purl(spec)
    "pkg:gem/#{spec.name}@#{spec.version}"
  end

  def license_entry(text)
    if text.match?(/\A[A-Za-z0-9.+-]+\z/)
      { "license" => { "id" => text } }
    else
      { "license" => { "name" => text } }
    end
  end

  def component_for(spec)
    comp = {
      "type" => "library",
      "bom-ref" => purl(spec),
      "name" => spec.name,
      "version" => spec.version.to_s,
      "purl" => purl(spec)
    }
    licenses = Array(spec.licenses).compact.map(&:to_s).reject(&:empty?).sort
    comp["licenses"] = licenses.map { |l| license_entry(l) } unless licenses.empty?
    homepage = spec.homepage.to_s
    unless homepage.empty?
      comp["externalReferences"] = [{ "type" => "website", "url" => homepage }]
    end
    comp
  end

  def uuid_from(digest)
    hex = digest[0, 32].chars
    hex[12] = "5"
    hex[16] = "89ab"[hex[16].to_i(16) % 4]
    hex = hex.join
    "urn:uuid:#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
  end

  def build(specs = Gem::Specification.to_a)
    specs = specs.sort_by { |s| [s.name, s.version.to_s] }
    installed = specs.map(&:name)
    root = specs.find { |s| s.name == ROOT_NAME }
    others = specs.reject { |s| s.name == ROOT_NAME }
    dependencies = []
    if root
      direct = root.runtime_dependencies.map(&:name).select { |n| installed.include?(n) }.sort
      dependencies << { "ref" => purl(root), "dependsOn" => direct.map { |n| purl(specs.find { |s| s.name == n }) } }
    end
    others.each do |spec|
      deps = spec.runtime_dependencies.map(&:name).select { |n| installed.include?(n) }.sort
      target = specs.select { |s| deps.include?(s.name) }
      dependencies << { "ref" => purl(spec), "dependsOn" => target.map { |s| purl(s) } }
    end
    components = others.map { |s| component_for(s) }
    metadata = {
      "tools" => {
        "components" => [
          { "type" => "application", "name" => "kotoshu-server-sbom", "version" => "0.1.0" }
        ]
      },
      "properties" => [
        { "name" => "kotoshu:spec", "value" => "CycloneDX 1.6" },
        { "name" => "kotoshu:scope", "value" => "installed gem set of the image" }
      ]
    }
    if root
      metadata["component"] = {
        "type" => "application",
        "bom-ref" => purl(root),
        "name" => ROOT_NAME,
        "version" => root.version.to_s,
        "purl" => purl(root)
      }
    end
    body = {
      "bomFormat" => "CycloneDX",
      "specVersion" => "1.6",
      "version" => 1,
      "metadata" => metadata,
      "components" => components,
      "dependencies" => dependencies
    }
    body["serialNumber"] = uuid_from(Digest::SHA256.hexdigest(JSON.generate(body)))
    body
  end
end

puts JSON.pretty_generate(ImageSbom.build) if $PROGRAM_NAME == __FILE__
