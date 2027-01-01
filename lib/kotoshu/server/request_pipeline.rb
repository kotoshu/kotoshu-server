# frozen_string_literal: true

require "json"
require "securerandom"
require "stringio"

module Kotoshu
  module Server
    # Rack middleware in front of the Sinatra app. It assigns the request
    # id (echoed as X-Request-Id), enforces the request body limit before
    # Sinatra parses form parameters, and records the Prometheus request
    # metrics and one structured JSON log line per request — including
    # 4xx responses answered by halt/raise and 413s answered here.
    class RequestPipeline
      # Incoming X-Request-Id values are echoed only when they are short
      # and log-safe; anything else is replaced by a fresh UUID.
      REQUEST_ID_PATTERN = /\A[A-Za-z0-9._:\-]{1,128}\z/

      # @param app [#call] the wrapped Rack app
      def initialize(app)
        @app = app
      end

      def call(env)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        request_id = normalize_request_id(env["HTTP_X_REQUEST_ID"])
        env["kotoshu.request_id"] = request_id

        status, headers, body = enforce_body_limit(env)
        if status.nil?
          status, headers, body = @app.call(env)
        end
        headers["X-Request-Id"] = request_id
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        App.record_request(env, status, elapsed)
        [status, headers, body]
      end

      private

      def normalize_request_id(value)
        candidate = value.to_s.strip
        REQUEST_ID_PATTERN.match?(candidate) ? candidate : SecureRandom.uuid
      end

      # Returns a 413 Rack response when the body exceeds the limit, or
      # nil after buffering the bounded body back into rack.input.
      def enforce_body_limit(env)
        limit = App.max_body_bytes
        declared = env["CONTENT_LENGTH"]
        return too_large_response(limit) if declared && !declared.to_s.empty? && declared.to_i > limit

        input = env["rack.input"]
        return nil unless input

        data = input.read(limit + 1)
        data = data.nil? ? +"" : data
        return too_large_response(limit) if data.bytesize > limit

        env["rack.input"] = StringIO.new(data)
        env["CONTENT_LENGTH"] = data.bytesize.to_s
        nil
      end

      def too_large_response(limit)
        payload = JSON.generate(
          error: "payload_too_large",
          message: "request body exceeds #{limit} bytes",
          limit: limit
        )
        [
          413,
          {
            "Content-Type" => "application/json",
            "Content-Length" => payload.bytesize.to_s
          },
          [payload]
        ]
      end
    end
  end
end
