# frozen_string_literal: true

require "digest"
require "json"
require "logger"
require "sinatra/base"
require "time"
require "uri"
require "kotoshu"
require_relative "metrics"
require_relative "rate_limiter"
require_relative "request_pipeline"

module Kotoshu
  module Server
    # Raised at boot when KOTOSHU_SERVER_MODEL_LANGS / _TIER are set
    # but cannot be honored (kotoshu gem too old, unknown tier).
    class ModelConfigError < StandardError; end

    # Raised when a KOTOSHU_SERVER_* security or limit variable cannot
    # be parsed (validated at boot; a malformed value fails startup).
    class ConfigError < StandardError; end

    # A request-level error serialized as JSON: HTTP status + payload
    # hash. Raised from helpers so /v1/check renders it as a response
    # and /v1/check/batch records it per item without failing the batch.
    class ApiError < StandardError
      attr_reader :status, :payload

      def initialize(status, payload)
        @status = status
        @payload = payload
        super(payload[:message] || payload["message"] || "request error")
      end
    end

    class App < Sinatra::Base
      # The release version, from lib/kotoshu/server/version.rb —
      # the only source of truth (the release workflow bumps it).
      VERSION = Kotoshu::Server::VERSION

      # Route labels for the Prometheus endpoint label: exact routes only,
      # so arbitrary request paths cannot explode label cardinality.
      ENDPOINT_LABELS = {
        ["GET", "/"] => "/",
        ["GET", "/metrics"] => "/metrics",
        ["GET", "/v1/health"] => "/v1/health",
        ["GET", "/v1/version"] => "/v1/version",
        ["GET", "/v1/languages"] => "/v1/languages",
        ["POST", "/v1/check"] => "/v1/check",
        ["POST", "/v1/check/batch"] => "/v1/check/batch",
        ["POST", "/v1/suggest"] => "/v1/suggest",
        ["POST", "/v1/detect"] => "/v1/detect",
        ["POST", "/v1/postcorrect"] => "/v1/postcorrect",
        ["GET", "/v2/languages"] => "/v2/languages",
        ["POST", "/v2/check"] => "/v2/check"
      }.freeze

      # Paths reachable without an API key even when auth is enabled
      # (Kubernetes probes and service metadata).
      PUBLIC_PATHS = ["/", "/v1/health", "/v1/version"].freeze

      # Operational paths outside the rate limiter.
      RATE_LIMIT_EXEMPT_PATHS = ["/", "/v1/health", "/v1/version", "/metrics"].freeze

      # Logger formatter: structured JSON messages written by
      # RequestPipeline pass through as-is (one JSON object per line);
      # plain messages keep a readable prefix.
      LOG_FORMATTER = proc do |severity, datetime, progname, msg|
        text = msg.to_s
        if text.start_with?("{")
          "#{text}\n"
        else
          prefix = [datetime.utc.iso8601(3), severity, progname].compact.join(" ")
          "#{prefix}: #{text}\n"
        end
      end

      # Semantic models (tiers, registry, confidence cascade) ship in
      # kotoshu 0.7.0. Dependency floors are the owner's call; the
      # server validates the *installed* gem at boot and per request
      # so an older install keeps its documented fallback.
      MODEL_MIN_KOTOSHU = Gem::Version.new("0.7.0")

      # Native language identification (plan 106) ships in kotoshu
      # 0.10.0: Kotoshu.detect_language returning a
      # Language::Detection backed by the lid-176 model through the
      # native extension. Same policy as MODEL_MIN_KOTOSHU — the
      # gemspec floor stays `kotoshu ~> 0.6` (older gems keep the
      # heuristic), so the installed gem is checked per request.
      DETECT_MIN_KOTOSHU = Gem::Version.new("0.10.0")

      # Languages to set up at boot, from KOTOSHU_SERVER_LANGUAGES
      # (space separated). Single source of truth for the env var: the
      # boot pre-warm and /v1/health both read it here.
      #
      # @return [Array<String>] Language codes to pre-warm
      def self.configured_languages
        ENV.fetch("KOTOSHU_SERVER_LANGUAGES", "en").split
      end

      # Languages to set up with spelling + semantic model at boot,
      # from KOTOSHU_SERVER_MODEL_LANGS (space separated, e.g. "en de").
      # Empty when unset — boot-time opt-in only, never an implicit
      # download (the gem's two-stage promise).
      #
      # @return [Array<String>] Language codes to set up with a model
      def self.model_languages
        ENV.fetch("KOTOSHU_SERVER_MODEL_LANGS", "").split
      end

      # Languages whose neural grammar model pre-warms at boot, from
      # KOTOSHU_SERVER_GRAMMAR_LANGS (space separated, e.g. "en de").
      # Empty when unset — boot-time opt-in only.
      #
      # @return [Array<String>] Language codes with a grammar model
      def self.grammar_languages
        ENV.fetch("KOTOSHU_SERVER_GRAMMAR_LANGS", "").split
      end

      # ---- Security and request-limit configuration ----

      # Prometheus metrics registry for the process.
      #
      # @return [Kotoshu::Server::Metrics]
      def self.metrics
        @metrics ||= Metrics.new
      end

      # Metric route label for a request.
      #
      # @param method [String] HTTP method
      # @param path [String] request path
      # @return [String] a known route label, or "unmatched"
      def self.endpoint_label(method, path)
        verb = method.to_s.upcase
        verb = "GET" if verb == "HEAD"
        ENDPOINT_LABELS.fetch([verb, path.to_s], "unmatched")
      end

      # Accepted API keys from KOTOSHU_SERVER_API_KEYS (comma or space
      # separated). Empty means authentication is disabled.
      #
      # @return [Array<String>]
      def self.api_keys
        ENV.fetch("KOTOSHU_SERVER_API_KEYS", "").split(/[\s,]+/).reject(&:empty?)
      end

      # @return [Boolean] whether API-key authentication is enabled
      def self.auth_enabled?
        !api_keys.empty?
      end

      # Whether GET /metrics requires an API key when auth is enabled,
      # from KOTOSHU_SERVER_METRICS_REQUIRE_AUTH (default off, so a
      # Prometheus scrape works from the pod network).
      #
      # @return [Boolean]
      def self.metrics_require_auth?
        truthy_env?("KOTOSHU_SERVER_METRICS_REQUIRE_AUTH")
      end

      # Whether +path+ may be requested without an API key.
      #
      # @param path [String]
      # @return [Boolean]
      def self.auth_exempt?(path)
        return true if PUBLIC_PATHS.include?(path)
        return !metrics_require_auth? if path == "/metrics"

        false
      end

      # Constant-time check of a presented key against the configured
      # keys (compared as SHA-256 digests so lengths do not leak).
      #
      # @param presented [String, nil]
      # @return [Boolean]
      def self.valid_api_key?(presented)
        return false if presented.nil? || presented.empty?

        candidate = Digest::SHA256.digest(presented)
        api_keys.any? { |key| Rack::Utils.secure_compare(Digest::SHA256.digest(key), candidate) }
      end

      # Token-bucket refill rate in requests per second, from
      # KOTOSHU_SERVER_RATE_LIMIT. 0 (the default) disables limiting.
      #
      # @return [Float]
      def self.rate_limit_per_second
        parse_float_env("KOTOSHU_SERVER_RATE_LIMIT", 0.0)
      end

      # Token-bucket capacity, from KOTOSHU_SERVER_RATE_BURST. Defaults
      # to the ceiling of the rate.
      #
      # @return [Float]
      def self.rate_limit_burst
        value = parse_float_env("KOTOSHU_SERVER_RATE_BURST", 0.0)
        value.positive? ? value : rate_limit_per_second.ceil
      end

      @rate_limiter_mutex = Mutex.new
      @rate_limiter = nil
      @rate_limiter_key = nil

      # The process-wide rate limiter for the current environment
      # configuration (rebuilt when the env values change).
      #
      # @return [Kotoshu::Server::RateLimiter]
      def self.rate_limiter
        rate = rate_limit_per_second
        burst = rate_limit_burst
        @rate_limiter_mutex.synchronize do
          key = [rate, burst]
          unless @rate_limiter_key == key
            @rate_limiter_key = key
            @rate_limiter = RateLimiter.new(rate: rate, burst: burst)
          end
          @rate_limiter
        end
      end

      # Drop the current rate limiter (the next request rebuilds it from
      # the environment). Used by the specs.
      #
      # @return [void]
      def self.reset_rate_limiter!
        @rate_limiter_mutex.synchronize do
          @rate_limiter = nil
          @rate_limiter_key = nil
        end
      end

      # Maximum request body size in bytes, from
      # KOTOSHU_SERVER_MAX_BODY_BYTES (default 1 MiB).
      #
      # @return [Integer]
      def self.max_body_bytes
        parse_integer_env("KOTOSHU_SERVER_MAX_BODY_BYTES", 1_048_576)
      end

      # Maximum number of items in POST /v1/check/batch, from
      # KOTOSHU_SERVER_BATCH_MAX_ITEMS (default 100).
      #
      # @return [Integer]
      def self.batch_max_items
        parse_integer_env("KOTOSHU_SERVER_BATCH_MAX_ITEMS", 100)
      end

      # Validate the security and request-limit env vars before binding,
      # so a malformed value fails startup with a clear message.
      #
      # @return [void]
      def self.validate_security_config!
        api_keys
        metrics_require_auth?
        rate_limit_per_second
        rate_limit_burst
        max_body_bytes
        batch_max_items
        nil
      end

      def self.parse_integer_env(name, default)
        raw = ENV.fetch(name, nil)
        return default if raw.nil? || raw.strip.empty?

        value = Integer(raw.strip, 10)
        raise ConfigError, "#{name} must be a positive integer (got #{raw.inspect})" unless value.positive?

        value
      rescue ArgumentError
        raise ConfigError, "#{name} must be a positive integer (got #{raw.inspect})"
      end

      def self.parse_float_env(name, default)
        raw = ENV.fetch(name, nil)
        return default if raw.nil? || raw.strip.empty?

        value = Float(raw.strip)
        raise ConfigError, "#{name} must be a non-negative number (got #{raw.inspect})" if value.negative?

        value
      rescue ArgumentError
        raise ConfigError, "#{name} must be a non-negative number (got #{raw.inspect})"
      end

      def self.truthy_env?(name)
        %w[1 true yes on].include?(ENV.fetch(name, "0").to_s.strip.downcase)
      end

      # Record one request in Prometheus and write one structured JSON
      # log line (ts, event, request_id, method, path, endpoint, status,
      # duration_ms, client, auth, items). Called by RequestPipeline for
      # every response, including 4xx answered by halt/raise.
      #
      # @param env [Hash] Rack env
      # @param status [Integer] response status
      # @param elapsed [Float] wall time in seconds
      # @return [void]
      def self.record_request(env, status, elapsed)
        method = env["REQUEST_METHOD"].to_s.upcase
        path = env["PATH_INFO"].to_s
        endpoint = endpoint_label(method, path)
        metrics.observe_request(method: method, endpoint: endpoint,
                                status: status.to_i, duration: elapsed)
        logger = settings.app_logger
        return unless logger

        entry = {
          ts: Time.now.utc.iso8601(3),
          event: "request",
          request_id: env["kotoshu.request_id"],
          method: method,
          path: path[0, 256],
          endpoint: endpoint,
          status: status.to_i,
          duration_ms: (elapsed * 1000).round(2)
        }
        entry[:client] = env["kotoshu.client"] if env["kotoshu.client"]
        entry[:auth] = env["kotoshu.auth"] if env["kotoshu.auth"]
        entry[:items] = env["kotoshu.batch_items"] if env["kotoshu.batch_items"]
        logger.info(JSON.generate(entry))
      rescue StandardError => e
        @fallback_logger ||= Logger.new($stderr)
        @fallback_logger.warn("request logging failed: #{e.class}: #{e.message}")
      end

      # Whether the installed kotoshu gem carries the neural grammar
      # correction surface (Kotoshu.grammar_correct).
      #
      # @return [Boolean]
      def self.neural_grammar_supported?
        Kotoshu.respond_to?(:grammar_correct)
      end

      # Post-correction for ASR transcripts and OCR text (issue #529)
      # ships in kotoshu 1.0.25 as Kotoshu.postcorrect. The gemspec
      # floors kotoshu at that release; the installed gem is still
      # checked per request so a server running against an older gem
      # answers 422 instead of a NoMethodError.
      POSTCORRECT_MIN_KOTOSHU = Gem::Version.new("1.0.25")

      # Whether the installed kotoshu gem carries the post-correction
      # surface (Kotoshu.postcorrect).
      #
      # @return [Boolean]
      def self.postcorrect_supported?
        Kotoshu.respond_to?(:postcorrect)
      end

      # Whether the installed kotoshu gem carries the rule-pack surface
      # (Kotoshu.grammar_result / Kotoshu.rule_packs, issues #524/#530):
      # named profiles/finding sets with rationale and advisory WCAG
      # relations.
      #
      # @return [Boolean]
      def self.rule_profiles_supported?
        Kotoshu.respond_to?(:grammar_result) && Kotoshu.respond_to?(:rule_packs)
      end

      # Build the keyword options for a rule-pack selection from a
      # request's profile / rules parameters. Returns nil when neither
      # is given.
      #
      # @param profile [String, nil] named pack (plain, iso, oiml, legal)
      # @param rules [String, Array<String>, nil] pack name or rule ids
      # @return [Hash, nil]
      def self.rule_check_options(profile, rules)
        return nil if profile.nil? && rules.nil?

        opts = {}
        opts[:profile] = profile.to_s unless profile.nil?
        unless rules.nil?
          list = rules.is_a?(Array) ? rules.map(&:to_s) : rules.to_s.split(",").map(&:strip)
          list.reject!(&:empty?)
          opts[:rules] = list.length == 1 ? list.first : list
        end
        opts
      end

      # Serialize one rule finding for the HTTP payload.
      #
      # @param finding [Hash] Kotoshu.grammar_result finding
      # @return [Hash]
      def self.serialize_rule_finding(finding)
        {
          "rule_id" => finding[:rule_id],
          "category" => finding[:type] || finding[:category],
          "severity" => finding[:severity] || "warning",
          "start_offset" => finding[:start_offset],
          "end_offset" => finding[:end_offset],
          "line" => finding[:line],
          "column" => finding[:column],
          "target_word" => finding[:target_word],
          "message" => finding[:message],
          "suggestions" => finding[:suggestions],
          "rationale" => finding[:rationale],
          "wcag" => finding[:wcag]
        }.compact
      end

      # Whether a neural grammar model is present in the gem cache for
      # a language (cache-only lookup; false on gems without the neural
      # grammar surface).
      #
      # @param language [String] Language code
      # @return [Boolean]
      def self.grammar_model_available?(language)
        return false unless neural_grammar_supported?

        dir = Kotoshu::Grammar::Corrector.default_model_dir(language)
        File.file?(File.join(dir, "gec-tagger.int8.onnx")) &&
          File.file?(File.join(dir, "labels.json"))
      rescue StandardError
        false
      end

      # Validate the neural grammar environment before anything is set
      # up: KOTOSHU_SERVER_GRAMMAR_LANGS needs a kotoshu gem carrying
      # Kotoshu.grammar_correct. A no-op when the var is unset.
      #
      # @raise [ModelConfigError] on an unsatisfiable configuration
      # @return [void]
      def self.validate_grammar_config!
        return if grammar_languages.empty?

        return if neural_grammar_supported?

        raise ModelConfigError,
              "KOTOSHU_SERVER_GRAMMAR_LANGS requires a kotoshu gem with " \
              "Kotoshu.grammar_correct (installed: #{Kotoshu::VERSION}). " \
              "Unset KOTOSHU_SERVER_GRAMMAR_LANGS or upgrade the kotoshu gem."
      end

      # Model tier used for setup and resolution, from
      # KOTOSHU_SERVER_MODEL_TIER. Defaults to "fluency", the
      # ecosystem default (owner decision 2026-09-04).
      #
      # @return [String] "full", "fluency", or "mini"
      def self.model_tier
        ENV.fetch("KOTOSHU_SERVER_MODEL_TIER", "fluency")
      end

      # Whether the installed kotoshu gem carries the semantic-model
      # surface the server wires against (0.7.0+).
      #
      # @return [Boolean]
      def self.semantic_models_supported?
        Gem::Version.new(Kotoshu::VERSION) >= MODEL_MIN_KOTOSHU
      end

      # Whether a semantic model is actually set up server-side for a
      # language (cache-only lookup; false on gems without model
      # support, so the /v1/check default flag never turns models on
      # underneath an old install).
      #
      # @param language [String] Language code
      # @return [Boolean]
      def self.model_available?(language)
        return false unless semantic_models_supported?

        Kotoshu.setup?(language.to_sym, :model)
      rescue StandardError
        false
      end

      # Validate the semantic-model environment before anything is
      # set up. Raises {ModelConfigError} with an actionable message
      # when KOTOSHU_SERVER_MODEL_LANGS is set but the installed
      # kotoshu gem predates model support, or the configured tier is
      # unknown. A no-op when the vars are unset — boot behavior is
      # then exactly today's.
      #
      # @raise [ModelConfigError] on an unsatisfiable configuration
      # @return [void]
      def self.validate_model_config!
        return if model_languages.empty?

        unless semantic_models_supported?
          raise ModelConfigError,
                "KOTOSHU_SERVER_MODEL_LANGS requires kotoshu >= 0.7.0 " \
                "(installed: #{Kotoshu::VERSION}). Semantic models ship in " \
                "kotoshu 0.7.0; unset KOTOSHU_SERVER_MODEL_LANGS or upgrade " \
                "the kotoshu gem."
        end

        begin
          Kotoshu::Cache::ModelCache.normalize_tier(model_tier)
        rescue ArgumentError => e
          raise ModelConfigError, "KOTOSHU_SERVER_MODEL_TIER: #{e.message}"
        end
      end

      # Synchronously set up the given languages (downloads on a cold
      # or expired cache). Runs on the pre-warm thread; also usable
      # directly by embedders that want a blocking warm-up.
      #
      # Languages listed in KOTOSHU_SERVER_MODEL_LANGS are set up with
      # spelling + model (at KOTOSHU_SERVER_MODEL_TIER) in one setup
      # call; the rest get spelling only, as before. Both lists are
      # unioned, and setup is idempotent, so a language in both is
      # set up once with the model.
      #
      # @param languages [Array<String>] Language codes
      # @return [void]
      def self.prewarm!(languages)
        logger = Logger.new($stderr)
        model_langs = model_languages
        grammar_langs = grammar_languages
        tier = model_tier
        (languages | model_langs | grammar_langs).each do |lang|
          with_model = model_langs.include?(lang)
          logger.info("pre-warming #{lang}#{with_model ? " (spelling + model, #{tier} tier)" : ""}")
          begin
            if with_model
              Kotoshu.setup(lang.to_sym, want: %i[spelling model], tier: tier)
            else
              Kotoshu.setup(lang.to_sym)
            end
            logger.info("pre-warm #{lang} complete")
          rescue StandardError => e
            logger.warn("pre-warm #{lang} failed: #{e.message}")
          end
          next unless grammar_langs.include?(lang)

          begin
            logger.info("pre-warming grammar model #{lang}")
            Kotoshu::Grammar::ModelStore.fetch(lang)
            logger.info("grammar model #{lang} ready")
          rescue StandardError => e
            logger.warn("grammar model pre-warm #{lang} failed: #{e.message}")
          end
        end
      end

      # Start pre-warming in a detached background thread and return
      # immediately. The server must bind and serve within seconds of
      # boot, while resource setup can block on the network
      # (download retries, and DNS resolution that no Net::HTTP
      # timeout bounds) — so setup never runs on the boot path.
      # Progress and completion are logged; /v1/health reports
      # per-language readiness while it runs.
      #
      # @param languages [Array<String>] Language codes
      # @return [Thread] the detached pre-warm thread
      def self.prewarm_async!(languages)
        validate_model_config! # fail fast, on the caller's thread
        validate_grammar_config!
        Thread.new do
          Thread.current.name = "kotoshu-server-prewarm"
          prewarm!(languages)
        end
      end

      # ---- Language detection (/v1/detect) ----

      @lid_setup_mutex = Mutex.new
      @lid_setup_attempted = false

      # Whether the installed kotoshu gem carries the lid-176
      # detection surface (0.10.0+): Kotoshu.detect_language returning
      # a Language::Detection, plus setup_lid / LidDetector.available?.
      #
      # @return [Boolean]
      def self.lid_supported?
        Gem::Version.new(Kotoshu::VERSION) >= DETECT_MIN_KOTOSHU
      end

      # Whether KOTOSHU_DETECT=heuristic pins /v1/detect to the
      # 7-language heuristic, bypassing the gem engine selection (the
      # 0.1.1 behavior, e.g. to reproduce earlier results).
      #
      # @return [Boolean]
      def self.heuristic_detect?
        ENV.fetch("KOTOSHU_DETECT", nil) == "heuristic"
      end

      # Detect for /v1/detect: the language code, its score, and the
      # engine that served — "lid-176" or "heuristic".
      #
      # Engine selection, in order:
      # 1. KOTOSHU_DETECT=heuristic — the heuristic, pinned.
      # 2. kotoshu < 0.10.0 — the heuristic, as in 0.1.1; the server
      #    keeps working on old gems.
      # 3. Otherwise the gem's own selection: lid-176 through the
      #    native extension when it is built, the backend is not
      #    explicitly ruby, and the artifact pair is cached; the
      #    heuristic otherwise (KOTOSHU_BACKEND=ruby, pure-Ruby
      #    install, missing model).
      #
      # The lid model is set up lazily on the first detect reaching
      # case 3 — one download, off the boot path, honoring
      # KOTOSHU_OFFLINE through the gem; a failed setup (offline with
      # no cache, no registry entry, checksum mismatch) logs once and
      # detection answers from whatever the gem can serve.
      #
      # @param text [String] the text to analyze
      # @return [Array(String, Float, String)] code (nil when the
      #   heuristic is uncertain), score in [0, 1], engine name
      def self.detect_language_with_engine(text)
        return heuristic_detection(text) if heuristic_detect? || !lid_supported?

        ensure_lid_setup!
        detection = Kotoshu.detect_language(text)
        [detection.code, detection.score, lid_engine]
      end

      # The heuristic detection (Language::Detector, the same engine
      # /v1/detect served in 0.1.1, unchanged across gem versions).
      #
      # @param text [String]
      # @return [Array(String, Float, String)]
      def self.heuristic_detection(text)
        code, confidence = Kotoshu::Language::Detector.detect_with_confidence(text)
        [code, confidence, "heuristic"]
      end

      # Which engine the gem serves detect from: lid-176 when the
      # native model is loadable, the heuristic otherwise. Asked
      # after a detect, so it always names the engine behind the
      # returned code.
      #
      # @return [String]
      def self.lid_engine
        Kotoshu::Language::LidDetector.available? ? "lid-176" : "heuristic"
      end

      # Run Kotoshu.setup_lid once per process, on the first detect.
      # Idempotent in the gem; the once-guard keeps concurrent
      # requests from racing the download. Any failure is logged and
      # swallowed — detect then falls back inside the gem to whatever
      # is cached (typically the heuristic).
      #
      # @return [void]
      def self.ensure_lid_setup!
        @lid_setup_mutex.synchronize do
          return if @lid_setup_attempted

          @lid_setup_attempted = true
          Kotoshu.setup_lid
        end
      rescue StandardError => e
        Logger.new($stderr).warn(
          "lid model setup failed, falling back to the heuristic: #{e.class}: #{e.message}"
        )
      end

      # ---- Semantic analyzers (memoized per language + model file) ----

      @semantic_analyzers = {}
      @semantic_analyzers_mutex = Mutex.new

      # A memoized {Kotoshu::Analyzers::SemanticAnalyzer} for the model
      # file the ResourceManager resolved for `language`. Loading a
      # model (vocab + ONNX session) is expensive; one analyzer per
      # language is kept for the process lifetime. A changed model
      # file (different path) loads a fresh analyzer. The load time is
      # recorded in the model load histogram (model="semantic").
      #
      # @param language [String] Language code
      # @param model_info [Hash] bundle.model from ResourceManager
      #   (needs :model_path)
      # @return [Kotoshu::Analyzers::SemanticAnalyzer]
      def self.semantic_analyzer_for(language, model_info)
        path = model_info[:model_path]
        @semantic_analyzers_mutex.synchronize do
          @semantic_analyzers[[language.to_s, path]] ||= begin
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            model = Kotoshu::Models::OnnxModel.from_file(path, language_code: language.to_s)
            analyzer = Kotoshu::Analyzers::SemanticAnalyzer.new(model)
            elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
            metrics.observe_model_load(model: "semantic", seconds: elapsed)
            analyzer
          end
        end
      end

      # ---- Neural grammar timing ----

      @grammar_load_seen = {}
      @grammar_load_mutex = Mutex.new

      # Run Kotoshu.grammar_correct. The gem constructs the ONNX tagger
      # on each call; the first call per language is recorded in the
      # model load histogram (model="grammar").
      #
      # @param text [String]
      # @param language [String]
      # @return [Hash] { text:, corrected:, edits: }
      def self.grammar_correct_timed(text, language)
        key = language.to_s
        first = @grammar_load_mutex.synchronize do
          if @grammar_load_seen[key]
            false
          else
            @grammar_load_seen[key] = true
            true
          end
        end
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC) if first
        begin
          result = Kotoshu.grammar_correct(text, language: language)
        rescue StandardError
          @grammar_load_mutex.synchronize { @grammar_load_seen.delete(key) } if first
          raise
        end
        if first
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          metrics.observe_model_load(model: "grammar", seconds: elapsed)
        end
        result
      end

      # Reset the per-language first-call tracking. Used by the specs.
      #
      # @return [void]
      def self.reset_model_load_tracking!
        @grammar_load_mutex.synchronize { @grammar_load_seen.clear }
      end

      configure do
        set :logging, false
        set :show_exceptions, false

        app_logger = Logger.new($stderr)
        app_logger.level = ENV.fetch("KOTOSHU_SERVER_LOG_LEVEL", Logger::INFO)
        app_logger.formatter = LOG_FORMATTER
        set :app_logger, app_logger
      end

      use Kotoshu::Server::RequestPipeline

      # ---- Endpoints ----

      get "/" do
        content_type :json
        {
          name: "kotoshu-server",
          version: VERSION,
          kotoshu_version: Kotoshu::VERSION,
          docs: "/v1/health, /v1/version, /v1/languages, /v1/check, /v1/check/batch, " \
                "/v1/suggest, /v1/detect, /v1/postcorrect, /v2/check, /v2/languages, /metrics"
        }.to_json
      end

      get "/v1/health" do
        content_type :json
        ready = self.class.configured_languages.map { |l| [l, Kotoshu.setup?(l.to_sym, :spelling)] }.to_h
        { status: "ok", ready: ready, timestamp: Time.now.utc.iso8601 }.to_json
      end

      get "/v1/version" do
        content_type :json
        { server: VERSION, kotoshu: Kotoshu::VERSION, ruby: RUBY_VERSION }.to_json
      end

      get "/v1/languages" do
        content_type :json
        cached = Kotoshu.languages_setup
        model = cached.to_h { |lang| [lang, self.class.model_available?(lang)] }
        { cached: cached, supported: cached, model: model }.to_json
      end

      # Prometheus text exposition: request counts, latency histograms by
      # endpoint, model load time and process RSS.
      get "/metrics" do
        content_type "text/plain; version=0.0.4; charset=utf-8"
        self.class.metrics.render(
          info: { version: VERSION, kotoshu_version: Kotoshu::VERSION }
        )
      end

      post "/v1/check" do
        body = parse_json_body(read_request_body)
        content_type :json
        run_check(body).to_json
      end

      # Batch check: many texts in one request, bounded by
      # KOTOSHU_SERVER_BATCH_MAX_ITEMS and the body size limit. Each item
      # is checked like /v1/check; a failing item carries its own status
      # and error object and does not fail the batch.
      post "/v1/check/batch" do
        body = parse_json_body(read_request_body)
        unless body.is_a?(Hash) && body["texts"].is_a?(Array)
          raise ApiError.new(400, { error: "invalid_request", message: "'texts' must be an array" })
        end

        texts = body["texts"]
        max_items = self.class.batch_max_items
        if texts.length > max_items
          raise ApiError.new(400, {
                               error: "batch_too_large",
                               message: "batch has #{texts.length} items; the limit is #{max_items}",
                               limit: max_items
                             })
        end

        env["kotoshu.batch_items"] = texts.length
        defaults = %w[language format model grammar grammar_model profile rules].each_with_object({}) do |key, acc|
          acc[key] = body[key] if body.key?(key)
        end
        allowed = %w[text language format model grammar grammar_model profile rules]
        results = texts.each_with_index.map do |item, index|
          batch_item_result(item, index, defaults, allowed)
        end

        content_type :json
        {
          results: results,
          count: results.length,
          failed: results.count { |r| r[:status] != 200 }
        }.to_json
      end

      post "/v1/suggest" do
        body = parse_json_body(read_request_body)
        word = body["word"]
        language = body["language"] || ENV.fetch("KOTOSHU_SERVER_DEFAULT_LANG", "en")
        max = body["max"]&.to_i

        halt_with_error(400, "missing 'word'") unless word.is_a?(String)

        result = with_resource(language) do |checker|
          checker.suggest(word, max_suggestions: max)
        end

        content_type :json
        { word: word, suggestions: serialize_suggestions(result) }.to_json
      end

      post "/v1/detect" do
        body = parse_json_body(read_request_body)
        text = body["text"]
        halt_with_error(400, "missing 'text'") unless text.is_a?(String)

        language, confidence, engine = self.class.detect_language_with_engine(text)
        content_type :json
        { language: language, confidence: confidence, engine: engine }.to_json
      end

      # Post-correction for ASR transcripts and OCR text (issue #529):
      # script-aware tokenisation, the original OCR confusion table,
      # cross-script look-alikes, dictionary-gated diacritic restoration,
      # the dictionary edit sweep and dictionary-gated joins/splits.
      # Only non-word tokens are changed: real-word corrections are
      # disabled and no punctuation is restored (the result carries the
      # gem's limits list). The response is the same JSON shape as
      # `kotoshu postcorrect --format json`.
      post "/v1/postcorrect" do
        body = parse_json_body(read_request_body)
        content_type :json
        run_postcorrect(body).to_json
      end

      # ---- LanguageTool-compatible surface (issue #496, #533) ----
      #
      # POST /v2/check and GET /v2/languages implement the subset of the
      # LanguageTool JSON API that editor plugins (the VS Code
      # LanguageTool extension, LTeX and other clients) speak, over the
      # same engine the /v1 routes use. Spelling findings map to matches
      # with replacements; grammar matches (rule-based) are included when
      # the request sets kotoshuGrammar=true. The LanguageTool rule and
      # category filters (enabledRules, disabledRules, enabledCategories,
      # disabledCategories, enabledOnly), level and preferredVariants are
      # handled as documented in docs/LANGUAGETOOL-COMPATIBILITY.md; the
      # /v2/words personal dictionary endpoints are not implemented.
      get "/v2/languages" do
        content_type :json
        Kotoshu.supported_languages.map { |c| lt_language_entry(c) }.to_json
      end

      post "/v2/check" do
        params = parse_lt_params(request)
        text = params["text"]
        halt_with_error(400, "missing 'text'") unless text.is_a?(String)

        code, detected = resolve_lt_language(params["language"], text,
                                             preferred_variants: params["preferredVariants"])
        language = code.split(/[-_]/).first

        result = with_resource(language) { |checker| checker.check(text) }
        matches = lt_spelling_matches(text, result.errors || [])

        profile = params["kotoshuProfile"] || params["profile"]
        rules = params["kotoshuRules"] || params["rules"]
        rule_opts = self.class.rule_check_options(profile, rules)
        if (truthy?(params["kotoshuGrammar"]) || rule_opts) && Kotoshu.respond_to?(:grammar_check)
          if rule_opts
            unless self.class.rule_profiles_supported?
              halt 422, { "Content-Type" => "application/json" },
                   {
                     error: "rule_profiles_not_available",
                     message: "rule profiles are not available in this kotoshu gem",
                     hint: "upgrade the kotoshu gem to a release with Kotoshu.grammar_result"
                   }.to_json
            end
            begin
              rule_result = Kotoshu.grammar_result(text, language: language,
                                                         format: :auto, **rule_opts)
              matches.concat(lt_grammar_matches(text, language, rule_result[:findings]))
            rescue Kotoshu::Grammar::UnknownProfileError, Kotoshu::Grammar::UnknownRuleError => e
              halt 422, { "Content-Type" => "application/json" },
                   { error: "unknown_rule_profile", message: e.message }.to_json
            end
          else
            matches.concat(lt_grammar_matches(text, language))
          end
        end
        matches = lt_filter_matches(matches, params)
        matches.sort_by! { |m| [m["offset"].to_i, m["length"].to_i] }

        content_type :json
        lang = { name: lt_language_name(code), code: code }
        lang[:detectedLanguage] = { name: lt_language_name(code), code: code } if detected
        {
          software: lt_software,
          language: lang,
          matches: matches,
          warnings: { "incompleteResults" => false }
        }.to_json
      end

      # Every request passes the optional API-key check and the token
      # bucket before reaching a route. Operational routes (probes,
      # version, metrics) are exempt; see PUBLIC_PATHS and
      # RATE_LIMIT_EXEMPT_PATHS.
      before do
        enforce_authentication!
        enforce_rate_limit!
      end

      # ---- Error handling ----

      error ConfigError do
        status 500
        content_type :json
        { error: "config", message: env["sinatra.error"].message }.to_json
      end

      error Kotoshu::Server::ModelConfigError do
        status 500
        content_type :json
        { error: "model_config", message: env["sinatra.error"].message }.to_json
      end

      error ApiError do
        e = env["sinatra.error"]
        status e.status
        content_type :json
        e.payload.to_json
      end

      error Kotoshu::Models::OnnxModel::OnnxUnavailable do
        status 503
        content_type :json
        { error: "onnx_unavailable", message: env["sinatra.error"].message,
          hint: "install the onnxruntime gem, or stop setting model langs" }.to_json
      end

      error Kotoshu::ResourceNotSetupError do
        e = env["sinatra.error"]
        status 422
        content_type :json
        { error: "resource_not_setup", message: e.message,
          hint: "POST /v1/admin/setup with {language: \"...\"} (admin only)" }.to_json
      end

      error JSON::ParserError do
        status 400
        content_type :json
        { error: "invalid_json", message: env["sinatra.error"].message }.to_json
      end

      error StandardError do
        e = env["sinatra.error"]
        settings.app_logger&.error("unhandled: #{e.class}: #{e.message}")
        status 500
        content_type :json
        { error: "internal", message: e.message }.to_json
      end

      # ---- Helpers ----

      helpers do
        def parse_json_body(body)
          return {} if body.nil? || body.empty?

          JSON.parse(body)
        end

        # Read the request body bounded by KOTOSHU_SERVER_MAX_BODY_BYTES.
        # RequestPipeline enforces the limit before Sinatra parses form
        # parameters; this is the in-route guard for the JSON endpoints.
        def read_request_body
          limit = self.class.max_body_bytes
          declared = request.env["CONTENT_LENGTH"]
          if declared && !declared.to_s.empty? && declared.to_i > limit
            raise payload_too_large_error(limit)
          end

          body = request.body.read(limit + 1)
          body = body.nil? ? +"" : body
          raise payload_too_large_error(limit) if body.bytesize > limit

          body
        end

        def payload_too_large_error(limit)
          ApiError.new(413, {
                         error: "payload_too_large",
                         message: "request body exceeds #{limit} bytes",
                         limit: limit
                       })
        end

        def halt_with_error(code, message)
          raise ApiError.new(code, { error: "invalid_request", message: message })
        end

        # ---- Optional API-key auth and rate limiting ----

        # Authenticate the request when KOTOSHU_SERVER_API_KEYS is set.
        # Public paths and (unless KOTOSHU_SERVER_METRICS_REQUIRE_AUTH is
        # set) /metrics stay open. Keys come from Authorization: Bearer
        # or X-API-Key; invalid keys answer 401 without echoing them.
        def enforce_authentication!
          presented = presented_api_key
          if presented && self.class.valid_api_key?(presented)
            @api_key = presented
            env["kotoshu.auth"] = "api_key"
            env["kotoshu.client"] = api_key_client_id(presented)
            return
          end
          env["kotoshu.client"] ||= client_address
          return unless self.class.auth_enabled?
          return if self.class.auth_exempt?(request.path_info)

          headers "WWW-Authenticate" => 'Bearer realm="kotoshu-server"'
          raise ApiError.new(401, { error: "unauthorized", message: "missing or invalid API key" })
        end

        def enforce_rate_limit!
          env["kotoshu.client"] ||= client_address
          limiter = self.class.rate_limiter
          return unless limiter.enabled?
          return if self.class::RATE_LIMIT_EXEMPT_PATHS.include?(request.path_info)

          allowed, retry_after = limiter.acquire(env["kotoshu.client"])
          return if allowed

          retry_after = [retry_after.ceil, 1].max
          headers "Retry-After" => retry_after.to_s
          raise ApiError.new(429, {
                               error: "rate_limited",
                               message: "rate limit exceeded",
                               retry_after: retry_after
                             })
        end

        def presented_api_key
          auth = request.env["HTTP_AUTHORIZATION"].to_s
          if auth =~ /\ABearer\s+(.+)\z/i
            key = Regexp.last_match(1).strip
            return key.empty? ? nil : key
          end
          key = request.env["HTTP_X_API_KEY"].to_s.strip
          key.empty? ? nil : key
        end

        def client_address
          request.ip.to_s
        end

        # Rate-limit/log identity for an API key: a short digest, so the
        # key itself is never logged or stored in the bucket map.
        def api_key_client_id(key)
          "key:#{Digest::SHA256.hexdigest(key)[0, 12]}"
        end

        # ---- /v1/check engine (shared with /v1/check/batch) ----

        # Run one check request and return the JSON payload hash. Raises
        # ApiError (and the gem's resource errors) so /v1/check renders
        # them as a response and /v1/check/batch records them per item
        # without failing the batch.
        #
        # @param body [Hash] { "text", "language"?, "format"?, "model"?,
        #   "grammar"?, "grammar_model"? }
        # @return [Hash] the /v1/check payload
        def run_check(body, default_language: ENV.fetch("KOTOSHU_SERVER_DEFAULT_LANG", "en"))
          text = body["text"]
          language = body["language"] || default_language
          format_hint = body["format"] || "full"
          want_model = model_request_flag(body["model"], language)

          halt_with_error(400, "missing 'text'") unless text.is_a?(String)

          want = want_model ? %i[spelling model] : %i[spelling]
          # Grammar checks are rule-only and bundled with the gem — no
          # setup step. Soft-gated: kotoshu >= the grammar release; on
          # older gems the flag is simply ignored. A named rule pack
          # (profile / rules, issues #524/#530) selects the tier; gems
          # without the rule-pack surface answer 422 rather than
          # silently degrading.
          profile = body["profile"]
          rules = body["rules"]
          rule_opts = self.class.rule_check_options(profile, rules)
          want_grammar = body["grammar"] || !rule_opts.nil?
          grammar_errors = nil
          readability = nil
          if want_grammar && Kotoshu.respond_to?(:grammar_check)
            if rule_opts
              unless self.class.rule_profiles_supported?
                raise ApiError.new(422, {
                                     error: "rule_profiles_not_available",
                                     message: "rule profiles are not available in this kotoshu gem",
                                     hint: "upgrade the kotoshu gem to a release with Kotoshu.grammar_result"
                                   })
              end
              begin
                rule_result = Kotoshu.grammar_result(text, language: language,
                                                           format: :auto, **rule_opts)
                grammar_errors = rule_result[:findings]
                readability = rule_result[:readability]
              rescue Kotoshu::Grammar::UnknownProfileError, Kotoshu::Grammar::UnknownRuleError => e
                raise ApiError.new(422, { error: "unknown_rule_profile", message: e.message })
              end
            else
              grammar_errors = Kotoshu.grammar_check(text, language: language)
            end
          end
          # Neural grammar correction (issue #499): on by default when a
          # grammar model is present for the language, or explicitly
          # requested with "grammar_model": true. The model is read from
          # the gem cache (KOTOSHU_SERVER_GRAMMAR_LANGS pre-warms it).
          want_neural = if body.key?("grammar_model")
                          truthy?(body["grammar_model"])
                        else
                          self.class.grammar_model_available?(language)
                        end
          grammar_result = nil
          if want_neural
            unless self.class.neural_grammar_supported?
              raise ApiError.new(422, {
                                   error: "resource_not_setup",
                                   message: "neural grammar correction is not available in this kotoshu gem",
                                   hint: "upgrade the kotoshu gem to a release with Kotoshu.grammar_correct"
                                 })
            end
            unless self.class.grammar_model_available?(language)
              raise ApiError.new(422, {
                                   error: "resource_not_setup",
                                   message: "no grammar model set up for language '#{language}'",
                                   hint: "list it in KOTOSHU_SERVER_GRAMMAR_LANGS and restart"
                                 })
            end
            grammar_result = begin
              self.class.grammar_correct_timed(text, language)
            rescue LoadError => e
              # onnxruntime is an optional gem; the neural tagger raises
              # LoadError from inside its constructor when it is absent.
              raise ApiError.new(503, {
                                   error: "onnx_unavailable",
                                   message: e.message,
                                   hint: "install the onnxruntime gem to run the neural grammar model"
                                 })
            end
          end
          result = with_resource(language, want: want) do |checker, bundle|
            if want_model && bundle.model.nil?
              # The gem resolves a nil model for languages that cannot
              # have one; an explicit request must not silently degrade.
              raise ApiError.new(422, {
                                   error: "resource_not_setup",
                                   message: "no semantic model set up for language '#{language}'",
                                   hint: "list it in KOTOSHU_SERVER_MODEL_LANGS and restart"
                                 })
            end
            check_result = checker.check(text)
            want_model ? rerank_semantic(language, check_result, text, bundle.model) : check_result
          end

          payload =
            case format_hint
            when "errors" then serialize_errors(result)
            else serialize_full(result)
            end
          if grammar_errors
            payload = payload.merge("grammar_errors" => grammar_errors.map do |e|
              self.class.serialize_rule_finding(e)
            end)
          end
          if rule_opts
            payload = payload.merge("profile" => profile || rules.to_s)
            payload = payload.merge("readability" => readability) if readability
          end
          if grammar_result
            payload = payload.merge(
              "grammar_corrected" => grammar_result[:corrected],
              "grammar_edits" => grammar_result[:edits].map do |e|
                {
                  "start_offset" => e[:start_offset],
                  "end_offset" => e[:end_offset],
                  "before" => e[:before],
                  "after" => e[:after],
                  "label" => e[:label],
                  "confidence" => e[:confidence]
                }
              end
            )
          end
          payload
        end

        # One /v1/check/batch result row: { index, status, result } on
        # success, { index, status, error } on failure.
        def batch_item_result(item, index, defaults, allowed)
          params =
            case item
            when String then defaults.merge("text" => item)
            when Hash then defaults.merge(item.compact)
            end
          unless params.is_a?(Hash)
            return {
              index: index,
              status: 400,
              error: {
                error: "invalid_request",
                message: "item must be a string or an object with a 'text' field"
              }
            }
          end

          clean = params.each_with_object({}) do |(key, value), acc|
            acc[key.to_s] = value if allowed.include?(key.to_s)
          end
          { index: index, status: 200, result: run_check(clean) }
        rescue ApiError => e
          { index: index, status: e.status, error: e.payload }
        rescue Kotoshu::ResourceNotSetupError => e
          {
            index: index,
            status: 422,
            error: {
              error: "resource_not_setup",
              message: e.message,
              hint: "POST /v1/admin/setup with {language: \"...\"} (admin only)"
            }
          }
        rescue Kotoshu::Models::OnnxModel::OnnxUnavailable => e
          {
            index: index,
            status: 503,
            error: {
              error: "onnx_unavailable",
              message: e.message,
              hint: "install the onnxruntime gem, or stop setting model langs"
            }
          }
        rescue StandardError => e
          settings.app_logger&.error("batch item #{index} failed: #{e.class}: #{e.message}")
          { index: index, status: 500, error: { error: "internal", message: e.message } }
        end

        def with_resource(language, want: %i[spelling])
          Kotoshu.reset_spellchecker if Kotoshu.instance_variable_get(:@spellcheckers).nil?
          bundle = Kotoshu::ResourceManager.resolve(language: language, want: want)
          checker = Kotoshu::Spellchecker.new(resource_bundle: bundle)
          yield checker, bundle
        end

        # ---- Post-correction (/v1/postcorrect, issue #529) ----

        # Run one post-correction request and return the JSON payload.
        # The shape matches `kotoshu postcorrect --format json`.
        #
        # @param body [Hash] { "text", "language"?, "source", "vocabulary"? }
        # @return [Hash] the post-correct result payload
        def run_postcorrect(body)
          unless body.is_a?(Hash)
            raise ApiError.new(400, {
                                 error: "invalid_request",
                                 message: "request body must be a JSON object"
                               })
          end

          text = body["text"]
          raise ApiError.new(400, { error: "invalid_request", message: "missing 'text'" }) unless text.is_a?(String)

          source = body["source"]
          source = source.strip.downcase if source.is_a?(String)
          unless %w[asr ocr].include?(source)
            raise ApiError.new(400, {
                                 error: "invalid_request",
                                 message: "'source' must be 'asr' or 'ocr'"
                               })
          end

          language = body["language"] || ENV.fetch("KOTOSHU_SERVER_DEFAULT_LANG", "en")
          unless language.is_a?(String) && !language.strip.empty?
            raise ApiError.new(400, {
                                 error: "invalid_request",
                                 message: "'language' must be a non-empty string"
                               })
          end

          vocabulary = postcorrect_vocabulary(body["vocabulary"])
          unless self.class.postcorrect_supported?
            raise ApiError.new(422, {
                                 error: "postcorrect_not_available",
                                 message: "post-correction is not available in this kotoshu gem",
                                 hint: "upgrade the kotoshu gem to 1.0.25 or later (Kotoshu.postcorrect)"
                               })
          end

          result = with_resource(language) do |checker, _bundle|
            Kotoshu.postcorrect(
              text, source: source, language: language,
                    dictionary: checker.dictionary, vocabulary: vocabulary
            )
          end
          serialize_postcorrect(result)
        end

        # Normalize the optional "vocabulary" field: a list of protected
        # terms (strings). The CLI option takes a file path; over HTTP the
        # terms are sent inline, so a bare string is treated as one term.
        #
        # @param value [Array<String>, String, nil]
        # @return [Array<String>]
        def postcorrect_vocabulary(value)
          return [] if value.nil?

          terms = case value
                  when Array then value
                  when String then [value]
                  else
                    raise ApiError.new(400, {
                                         error: "invalid_request",
                                         message: "'vocabulary' must be an array of strings"
                                       })
                  end
          unless terms.all? { |term| term.is_a?(String) }
            raise ApiError.new(400, {
                                 error: "invalid_request",
                                 message: "'vocabulary' must be an array of strings"
                               })
          end
          terms.map(&:strip).reject(&:empty?)
        end

        # Serialize a Kotoshu::Postcorrect::Result in the CLI JSON shape.
        #
        # @param result [Kotoshu::Postcorrect::Result]
        # @return [Hash]
        def serialize_postcorrect(result)
          {
            "source" => result.source.to_s,
            "language" => result.language,
            "input" => result.text,
            "corrected" => result.corrected,
            "changed" => result.changed?,
            "editCount" => result.edits.length,
            "tokenCount" => result.token_count,
            "realWordCorrections" => result.real_word_corrections,
            "limits" => result.limits,
            "edits" => result.edits.map { |edit| serialize_postcorrect_edit(edit) }
          }
        end

        # Serialize one per-token edit with its character and byte offsets,
        # 1-based line/column, heuristic confidence and alternatives.
        #
        # @param edit [Kotoshu::Postcorrect::Edit]
        # @return [Hash]
        def serialize_postcorrect_edit(edit)
          {
            "start" => edit.char_start,
            "end" => edit.char_end,
            "byteStart" => edit.byte_start,
            "byteEnd" => edit.byte_end,
            "line" => edit.line,
            "column" => edit.column,
            "before" => edit.before,
            "after" => edit.after,
            "kind" => edit.kind.to_s,
            "rule" => edit.rule,
            "confidence" => edit.confidence,
            "distance" => edit.distance,
            "alternatives" => edit.alternatives
          }
        end

        # Resolve the effective "model" flag for /v1/check: an explicit
        # request value wins; otherwise the default is whether the
        # language has a model set up server-side (cache-only). An
        # explicit true on a kotoshu install without model support is
        # a 503 naming the requirement, not a silent dictionary-only
        # answer.
        #
        # @param value [Boolean, nil] the request's "model" field
        # @param language [String] resolved request language
        # @return [Boolean]
        def model_request_flag(value, language)
          case value
          when nil then self.class.model_available?(language)
          when true
            unless self.class.semantic_models_supported?
              raise ApiError.new(503, {
                                   error: "model_unsupported",
                                   message: "semantic models require kotoshu >= 0.7.0 " \
                                            "(installed: #{Kotoshu::VERSION})"
                                 })
            end
            true
          when false then false
          else
            raise ApiError.new(400, { error: "invalid_request",
                                      message: "'model' must be true or false" })
          end
        end

        # Rerank a traditional check result with the gem's semantic
        # analyzer (dictionary verdict first, neural rerank for
        # uncertain candidates — the gem's confidence cascade decides
        # per word whether the ONNX rerank runs at all). Semantic
        # candidates lead the merged suggestion list; traditional
        # candidates follow, deduplicated by word. Any per-word
        # analyzer failure keeps the traditional suggestions for that
        # word — one bad word never fails the request.
        #
        # @param language [String] Language code
        # @param result [Kotoshu::Models::Result::DocumentResult]
        # @param text [String] the checked text (context source)
        # @param model_info [Hash, nil] bundle.model from the resolve
        # @return [Kotoshu::Models::Result::DocumentResult]
        def rerank_semantic(language, result, text, model_info)
          return result if model_info.nil? || model_info[:model_path].nil?
          errors = Array(result.errors)
          return result if errors.empty?

          analyzer = self.class.semantic_analyzer_for(language, model_info)
          cascade = Kotoshu::Suggestions::SemanticCascade.from_configuration(Kotoshu.configuration)

          reranked = errors.map { |error| rerank_error(analyzer, cascade, text, error) }

          Kotoshu::Models::Result::DocumentResult.new(
            file: result.file,
            errors: reranked,
            suppressed_errors: result.suppressed_errors,
            word_count: result.word_count
          )
        end

        # Rerank one error's suggestions, or return the error unchanged
        # when the cascade skips it or the analyzer has nothing better
        # (including an analyzer failure on this word — traditional
        # suggestions survive).
        #
        # @param analyzer [Kotoshu::Analyzers::SemanticAnalyzer]
        # @param cascade [Kotoshu::Suggestions::SemanticCascade]
        # @param text [String] the checked text
        # @param error [Kotoshu::Models::Result::WordResult]
        # @return [Kotoshu::Models::Result::WordResult]
        def rerank_error(analyzer, cascade, text, error)
          traditional = error.suggestions.to_a
          return error if traditional.empty? || cascade.skip?(traditional)

          semantic = begin
            analyzer.suggest_corrections(error.word, context: semantic_context(text, error))
          rescue StandardError
            []
          end
          return error if semantic.empty?

          Kotoshu::Models::Result::WordResult.new(
            word: error.word,
            correct: false,
            position: error.position,
            suggestions: merge_suggestions(semantic, traditional),
            suppressed: error.suppressed,
            suppressed_by: error.suppressed_by
          )
        end

        # Merge analyzer suggestions (semantic, context-ranked) ahead
        # of the traditional ones, deduplicated by word, mapped to the
        # wire Suggestion shape /v1/check already serializes.
        #
        # @param semantic [Array<Kotoshu::Models::Suggestion>]
        # @param traditional [Array<Kotoshu::Suggestions::Suggestion>]
        # @return [Array<Kotoshu::Suggestions::Suggestion>]
        def merge_suggestions(semantic, traditional)
          merged = []
          seen = {}
          semantic.each do |s|
            next if seen[s.word]

            seen[s.word] = true
            merged << Kotoshu::Suggestions::Suggestion.new(
              word: s.word,
              distance: s.metadata[:distance].to_i,
              confidence: s.confidence,
              source: :semantic
            )
          end
          traditional.each do |s|
            next if seen[s.word]

            seen[s.word] = true
            merged << s
          end
          merged
        end

        # The text window around an error, in the shape the analyzer's
        # own context ranking expects ({Models::Context} before /
        # current / after slices; nil when the error has no position).
        #
        # @param text [String] the checked text
        # @param error [Kotoshu::Models::Result::WordResult]
        # @return [Kotoshu::Models::Context, nil]
        def semantic_context(text, error)
          pos = error.position
          return nil unless pos.is_a?(Integer)

          window = 32
          word_end = pos + error.word.length
          Kotoshu::Models::Context.new(
            before: text[[pos - window, 0].max...pos] || "",
            current: text[pos...word_end] || "",
            after: text[word_end...(word_end + window)] || "",
            location: nil
          )
        end

        def serialize_full(result)
          {
            file: result.file,
            word_count: result.word_count,
            errors: serialize_errors(result)
          }
        end

        def serialize_errors(result)
          (result.errors || []).map do |err|
            {
              word: err.word,
              position: err.position,
              suggestions: err.suggestions.map { |s| serialize_suggestion(s) }
            }
          end
        end

        def serialize_suggestions(set)
          return [] unless set.respond_to?(:suggestions)

          set.suggestions.map { |s| serialize_suggestion(s) }
        end

        def serialize_suggestion(s)
          {
            word: s.word,
            distance: s.distance,
            confidence: s.confidence,
            source: s.source
          }
        end

        # ---- LanguageTool-compatible helpers (issue #496) ----

        # Read a /v2 request body: form-encoded (the LanguageTool
        # clients' encoding) or JSON.
        def parse_lt_params(request)
          body = read_request_body
          return {} if body.nil? || body.empty?
          if request.media_type.to_s.include?("json")
            JSON.parse(body)
          else
            URI.decode_www_form(body).to_h
          end
        end

        def truthy?(value)
          %w[1 true yes on].include?(value.to_s.strip.downcase)
        end

        # Resolve the requested LanguageTool language code ("en-US",
        # "en", "auto") to [code, detected]. For auto-detection,
        # preferredVariants ("en-US,de-DE") picks the matching variant
        # of the detected language when one is listed. Unknown codes
        # pass through so the resource layer raises its normal 422.
        def resolve_lt_language(requested, text, preferred_variants: nil)
          req = requested.to_s.strip
          if req.empty? || req.casecmp("auto").zero?
            detected = begin
              Kotoshu.detect_language(text)
            rescue StandardError
              nil
            end
            code = detected.respond_to?(:code) ? detected.code.to_s : ENV.fetch("KOTOSHU_SERVER_DEFAULT_LANG", "en")
            code = lt_preferred_variant(code, preferred_variants)
            return [code, true]
          end
          return [req, false] if Kotoshu.language_registered?(req)
          base = req.split(/[-_]/).first
          return [base, false] if base && Kotoshu.language_registered?(base)
          [req, false]
        end

        # Pick the variant from a LanguageTool preferredVariants list
        # (e.g. "en-US,de-DE") whose base matches the detected code.
        def lt_preferred_variant(detected_code, preferred_variants)
          list = lt_list(preferred_variants)
          return detected_code if list.empty?

          base = detected_code.to_s.split(/[-_]/).first.to_s.downcase
          match = list.find { |variant| variant.split(/[-_]/).first.to_s.downcase == base }
          match || detected_code
        end

        # Comma- or whitespace-separated LanguageTool list parameter.
        def lt_list(value)
          value.to_s.split(/[,\s]+/).map(&:strip).reject(&:empty?)
        end

        # Apply the LanguageTool rule and category filters. disabledRules
        # and disabledCategories always remove matching matches;
        # enabledRules and enabledCategories act as a whitelist only when
        # enabledOnly=true (the LanguageTool default is to check every
        # rule). Disabled wins over enabled.
        def lt_filter_matches(matches, params)
          enabled_rules = lt_list(params["enabledRules"])
          disabled_rules = lt_list(params["disabledRules"])
          enabled_categories = lt_list(params["enabledCategories"]).map(&:upcase)
          disabled_categories = lt_list(params["disabledCategories"]).map(&:upcase)
          enabled_only = truthy?(params["enabledOnly"])

          matches.reject do |match|
            rule = match["rule"] || {}
            rule_id = rule["id"].to_s
            category_id = (rule["category"] || {})["id"].to_s.upcase
            next true if disabled_rules.include?(rule_id) || disabled_categories.include?(category_id)

            if enabled_only
              enabled = enabled_rules.include?(rule_id) || enabled_categories.include?(category_id)
              next true unless enabled
            end
            false
          end
        end

        def lt_language_entry(code)
          { name: lt_language_name(code), code: code, longCode: code,
            isVariant: code.include?("-") || code.include?("_") }
        end

        def lt_language_name(code)
          klass = Kotoshu.get_language(code) || Kotoshu.get_language(code.to_s.split(/[-_]/).first)
          name = klass&.new&.description.to_s
          name.empty? ? code.to_s : name
        rescue StandardError
          code.to_s
        end

        def lt_software
          { name: "Kotoshu", version: VERSION, apiVersion: 1, premium: false }
        end

        # The sentence span around offset: from the last .!? or newline
        # before it (leading whitespace skipped) to the next .!? or
        # newline (the period included).
        def lt_sentence_bounds(text, offset)
          start = offset
          start -= 1 while start.positive? && !".!?\n".include?(text[start - 1])
          fin = offset
          fin += 1 while fin < text.length && !".!?\n".include?(text[fin])
          fin += 1 if fin < text.length && text[fin] == "."
          start += 1 while start < fin && start < offset && text[start] =~ /\s/
          [start, fin]
        end

        def lt_sentence(text, offset)
          s, e = lt_sentence_bounds(text, offset)
          text[s...e].to_s.rstrip
        end

        # The LanguageTool offsets count UTF-16 code units (Java string
        # semantics): convert a Ruby character offset on text.
        def lt_utf16_len(str)
          str.to_s.encode("UTF-16LE").bytesize / 2
        end

        def lt_utf16_offset(text, char_offset)
          off = char_offset.to_i
          off = 0 if off.negative?
          off = text.length if off > text.length
          lt_utf16_len(text[0, off].to_s)
        end

        # Context window = the sentence (leading whitespace skipped),
        # with the character offset of the match inside the sentence.
        def lt_context(text, offset)
          s, e = lt_sentence_bounds(text, offset)
          seg = text[s...e].to_s.rstrip
          [seg, [offset - s, 0].max]
        end

        def lt_spelling_matches(text, errors)
          errors.map do |err|
            offset = err.position.to_i
            word = err.word.to_s
            len = lt_utf16_len(word)
            ctx_text, ctx_rel = lt_context(text, offset)
            ctx_offset = lt_utf16_offset(ctx_text, ctx_rel)
            {
              "message" => "Possible spelling mistake found.",
              "shortMessage" => "Spelling",
              "replacements" => err.suggestions.to_a.first(5).map { |s| { "value" => s.word.to_s } },
              "offset" => lt_utf16_offset(text, offset),
              "length" => len,
              "context" => { "text" => ctx_text, "offset" => ctx_offset, "length" => len },
              "sentence" => lt_sentence(text, offset),
              "type" => { "typeName" => "Other" },
              "rule" => {
                "id" => "KOTOSHU_SPELLING",
                "description" => "Possible spelling mistake",
                "issueType" => "misspelling",
                "category" => { "id" => "TYPOS", "name" => "Possible Typo" }
              },
              "ignoreForIncompleteSentence" => false
            }
          end
        end

        def lt_grammar_matches(text, language, findings = nil)
          return [] unless findings || Kotoshu.respond_to?(:grammar_check)
          list = findings || Kotoshu.grammar_check(text, language: language)
          list.map do |e|
            start_ch = (e[:start_offset] || 0).to_i
            end_ch = (e[:end_offset] || start_ch).to_i
            end_ch = start_ch if end_ch < start_ch
            len = lt_utf16_len(text[start_ch...end_ch].to_s)
            ctx_text, ctx_rel = lt_context(text, start_ch)
            ctx_offset = lt_utf16_offset(ctx_text, ctx_rel)
            message = e[:message].to_s
            {
              "message" => message.empty? ? "Possible grammar mistake found." : message,
              "shortMessage" => "Grammar",
              "replacements" => Array(e[:suggestions]).map { |s| { "value" => s.to_s } },
              "offset" => lt_utf16_offset(text, start_ch),
              "length" => len,
              "context" => { "text" => ctx_text, "offset" => ctx_offset, "length" => len },
              "sentence" => lt_sentence(text, start_ch),
              "type" => { "typeName" => "Other" },
              "rule" => {
                "id" => e[:rule_id].to_s,
                "description" => message.empty? ? "Grammar rule" : message,
                "issueType" => "grammar",
                "category" => { "id" => "GRAMMAR", "name" => "Grammar" }
              },
              "ignoreForIncompleteSentence" => false
            }
          end
        rescue StandardError
          []
        end
      end
    end
  end
end
