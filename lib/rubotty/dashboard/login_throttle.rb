# frozen_string_literal: true

module Rubotty
  module Dashboard
    # Counts failed password logins per client address, in memory, so a wrong
    # guess costs the guesser something. It is keyed on the address only: a
    # deployment wide lockout would let an outsider lock the administrator out.
    # One instance lives on each assembled app, so a restart clears it.
    class LoginThrottle
      MAX_FAILURES = 10
      WINDOW_SECONDS = 300
      # How many addresses are remembered at once. Past this, entries whose
      # window has passed go first, then the oldest.
      MAX_KEYS = 10_000

      # @param clock [#call] seconds as a number, injectable for tests
      def initialize(clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @clock = clock
        @mutex = Mutex.new
        @entries = {}
      end

      # Whether this address has used up its failures inside the current window.
      def blocked?(key)
        @mutex.synchronize { live_count(key) >= MAX_FAILURES }
      end

      # Records one wrong guess. A window that has aged out counts as empty, so
      # this starts a new one.
      def failure!(key)
        @mutex.synchronize do
          now = @clock.call
          count = live_count(key)
          started = count.zero? ? now : @entries.fetch(key).last
          @entries.delete(key)
          @entries[key] = [count + 1, started]
          prune(now)
        end
        nil
      end

      def reset!(key)
        @mutex.synchronize { @entries.delete(key) }
        nil
      end

      # Whole seconds until a blocked address is let in again, or zero.
      def retry_after(key)
        @mutex.synchronize do
          return 0 if live_count(key) < MAX_FAILURES

          (@entries.fetch(key).last + WINDOW_SECONDS - @clock.call).ceil.clamp(1, WINDOW_SECONDS)
        end
      end

      def size = @mutex.synchronize { @entries.size }

      private

      # Failures recorded for the key inside its window, zero once it has passed.
      def live_count(key)
        entry = @entries[key]
        return 0 if entry.nil? || aged_out?(entry, @clock.call)

        entry.first
      end

      def aged_out?(entry, now) = now - entry.last >= WINDOW_SECONDS

      def prune(now)
        return if @entries.size <= MAX_KEYS

        @entries.delete_if { |_key, entry| aged_out?(entry, now) }
        # Insertion order is window start order, since a restarted window is
        # re-inserted, so the first keys are the oldest.
        @entries.shift while @entries.size > MAX_KEYS
      end
    end
  end
end
