# frozen_string_literal: true

require "etc"

module Kotoshu
  module Server
    # Thread-safe Prometheus metrics for kotoshu-server: request counts,
    # request latency histograms by route, model load time and process
    # resident memory. Rendered in the Prometheus text exposition format
    # 0.0.4 at GET /metrics.
    class Metrics
      # Latency buckets in seconds (the Prometheus client defaults).
      DEFAULT_LATENCY_BUCKETS = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0].freeze

      # Model loads (ONNX session construction, tokenizer load) are
      # slower than requests; seconds to tens of seconds.
      MODEL_LOAD_BUCKETS = [0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0, 60.0].freeze

      MODEL_LABELS = %w[semantic grammar].freeze

      def initialize(latency_buckets: DEFAULT_LATENCY_BUCKETS, rss_reader: nil)
        @latency_buckets = latency_buckets
        @rss_reader = rss_reader || method(:resident_memory_bytes)
        @mutex = Mutex.new
        @request_counts = Hash.new(0)
        @request_durations = {}
        @model_loads = {}
        MODEL_LABELS.each { |model| @model_loads[model] = new_histogram(MODEL_LOAD_BUCKETS) }
      end

      # Record one handled HTTP request.
      #
      # @param method [String] HTTP method
      # @param endpoint [String] normalized route label
      # @param status [Integer] response status code
      # @param duration [Float] wall time in seconds
      # @return [void]
      def observe_request(method:, endpoint:, status:, duration:)
        count_key = [method.to_s, endpoint.to_s, status.to_i.to_s]
        duration_key = [method.to_s, endpoint.to_s]
        @mutex.synchronize do
          @request_counts[count_key] += 1
          histogram = (@request_durations[duration_key] ||= new_histogram(@latency_buckets))
          observe(histogram, duration.to_f)
        end
      end

      # Record one model load.
      #
      # @param model [String] "semantic" or "grammar"
      # @param seconds [Float] load duration in seconds
      # @return [void]
      def observe_model_load(model:, seconds:)
        @mutex.synchronize do
          histogram = (@model_loads[model.to_s] ||= new_histogram(MODEL_LOAD_BUCKETS))
          observe(histogram, seconds.to_f)
        end
      end

      # Clear all observations (the model load series are re-seeded at
      # zero). Used by the specs.
      #
      # @return [void]
      def reset!
        @mutex.synchronize do
          @request_counts.clear
          @request_durations.clear
          @model_loads.clear
          MODEL_LABELS.each { |model| @model_loads[model] = new_histogram(MODEL_LOAD_BUCKETS) }
        end
      end

      # Render the Prometheus text exposition.
      #
      # @param info [Hash] optional build info labels ({version:, kotoshu_version:})
      # @return [String] exposition text, newline-terminated
      def render(info: {})
        rss = @rss_reader.call
        @mutex.synchronize do
          lines = []
          lines.concat(request_counter_lines)
          lines.concat(
            histogram_lines(
              "kotoshu_server_request_duration_seconds",
              "HTTP request latency in seconds, by method and route.",
              @request_durations,
              %w[method endpoint]
            )
          )
          lines.concat(
            histogram_lines(
              "kotoshu_server_model_load_seconds",
              "Time to load a model, in seconds: semantic analyzer construction, " \
              "or the first grammar-correct call on a language (which loads the ONNX tagger).",
              @model_loads,
              %w[model]
            )
          )
          lines << "# HELP kotoshu_server_resident_memory_bytes Resident set size of the server process in bytes."
          lines << "# TYPE kotoshu_server_resident_memory_bytes gauge"
          lines << "kotoshu_server_resident_memory_bytes #{rss}"
          unless info.empty?
            lines << "# HELP kotoshu_server_info Build information."
            lines << "# TYPE kotoshu_server_info gauge"
            lines << "kotoshu_server_info{#{labels_text(info)}} 1"
          end
          "#{lines.join("\n")}\n"
        end
      end

      private

      def new_histogram(bounds)
        { bounds: bounds.dup, counts: Array.new(bounds.size, 0), sum: 0.0, count: 0 }
      end

      def observe(histogram, value)
        value = 0.0 if value.nil? || value.negative?
        histogram[:count] += 1
        histogram[:sum] += value
        index = histogram[:bounds].index { |bound| value <= bound }
        histogram[:counts][index] += 1 if index
      end

      def request_counter_lines
        lines = [
          "# HELP kotoshu_server_requests_total Total HTTP requests handled, by method, route and status.",
          "# TYPE kotoshu_server_requests_total counter"
        ]
        @request_counts.keys.sort.each do |key|
          method, endpoint, status = key
          labels = labels_text("method" => method, "endpoint" => endpoint, "status" => status)
          lines << "kotoshu_server_requests_total{#{labels}} #{@request_counts[key]}"
        end
        lines
      end

      def histogram_lines(name, help, histograms, label_names)
        lines = ["# HELP #{name} #{help}", "# TYPE #{name} histogram"]
        histograms.keys.sort_by { |key| Array(key).join("\u0000") }.each do |key|
          histogram = histograms[key]
          label_pairs = Array(key).each_with_index.map { |value, index| [label_names[index], value] }
          base = labels_text(label_pairs.to_h)
          cumulative = 0
          histogram[:bounds].each_with_index do |bound, index|
            cumulative += histogram[:counts][index]
            lines << "#{name}_bucket{#{base},le=\"#{format("%g", bound)}\"} #{cumulative}"
          end
          lines << "#{name}_bucket{#{base},le=\"+Inf\"} #{histogram[:count]}"
          lines << "#{name}_sum{#{base}} #{format_number(histogram[:sum])}"
          lines << "#{name}_count{#{base}} #{histogram[:count]}"
        end
        lines
      end

      def labels_text(pairs)
        pairs.map { |key, value| "#{key}=\"#{escape_label(value)}\"" }.join(",")
      end

      def escape_label(value)
        value.to_s.gsub(/[\\"\n]/) do |char|
          case char
          when "\n" then "\\n"
          else "\\#{char}"
          end
        end
      end

      def format_number(value)
        rounded = value.round(9)
        rounded == rounded.to_i ? rounded.to_i.to_s : rounded.to_s
      end

      # Resident set size of this process in bytes. Linux reads
      # /proc/<pid>/statm; other platforms fall back to ps.
      #
      # @return [Integer]
      def resident_memory_bytes(pid: Process.pid)
        statm = "/proc/#{pid}/statm"
        if File.readable?(statm)
          pages = File.read(statm).split[1].to_i
          page_size = begin
            Etc.sysconf(Etc::SC_PAGESIZE)
          rescue StandardError, NotImplementedError
            4096
          end
          pages * page_size
        else
          output = IO.popen(["ps", "-o", "rss=", "-p", pid.to_i.to_s], &:read)
          output.to_i * 1024
        end
      rescue StandardError
        0
      end
    end
  end
end
