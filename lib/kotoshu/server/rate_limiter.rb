# frozen_string_literal: true

module Kotoshu
  module Server
    # Token-bucket rate limiter keyed by a client identity (an API-key
    # digest or the client address). Each key owns one bucket that
    # refills at +rate+ tokens per second up to +burst+ tokens; every
    # request takes one token. Disabled when +rate+ is not positive.
    class RateLimiter
      # Upper bound on the bucket map; idle buckets are evicted first.
      DEFAULT_MAX_KEYS = 1024
      IDLE_TTL = 600.0

      Entry = Struct.new(:tokens, :updated_at)

      attr_reader :rate, :burst

      # @param rate [Float] tokens added per second
      # @param burst [Float, nil] bucket capacity; the rate ceiling when
      #   nil or not positive
      # @param max_keys [Integer] bucket map bound
      def initialize(rate:, burst: nil, max_keys: DEFAULT_MAX_KEYS)
        @rate = rate.to_f
        @burst = burst.to_f
        @burst = @rate.ceil if @burst <= 0
        @burst = 1.0 if @burst < 1.0
        @max_keys = max_keys
        @entries = {}
        @mutex = Mutex.new
      end

      # @return [Boolean] whether limiting is active
      def enabled?
        @rate.positive?
      end

      # Try to take one token for +key+.
      #
      # @param key [String] client identity
      # @param now [Float] monotonic clock reading
      # @return [Array(Boolean, Float)] allowed, and the seconds until the
      #   next token when not allowed (0.0 when allowed)
      def acquire(key, now: Process.clock_gettime(Process::CLOCK_MONOTONIC))
        return [true, 0.0] unless enabled?

        @mutex.synchronize do
          entry = (@entries[key.to_s] ||= Entry.new(@burst, now))
          elapsed = [now - entry.updated_at, 0.0].max
          entry.tokens = [entry.tokens + elapsed * @rate, @burst].min
          entry.updated_at = now
          evict!(now) if @entries.size > @max_keys
          if entry.tokens >= 1.0
            entry.tokens -= 1.0
            [true, 0.0]
          else
            retry_after = @rate.positive? ? (1.0 - entry.tokens) / @rate : 0.0
            [false, retry_after]
          end
        end
      end

      # @return [void]
      def reset!
        @mutex.synchronize { @entries.clear }
      end

      # @return [Integer] number of tracked clients
      def size
        @mutex.synchronize { @entries.size }
      end

      private

      def evict!(now)
        @entries.delete_if { |_key, entry| now - entry.updated_at > IDLE_TTL }
        return if @entries.size <= @max_keys

        oldest = @entries.min_by { |_key, entry| entry.updated_at }
        @entries.delete(oldest[0]) if oldest
      end
    end
  end
end
