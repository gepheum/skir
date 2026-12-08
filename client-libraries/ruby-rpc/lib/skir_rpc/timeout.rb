# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module SkirRpc
  # Accepted deadline forms: Ruby `Time` (which is also Skir's timestamp type)
  # or Unix epoch seconds `Numeric`.
  DeadlineInput = T.type_alias { T.any(Time, Numeric) }

  module WireTimeout
    extend T::Sig

    TIMEOUT_HEADER_RE = T.let(/\A([0-9]{1,8})([HMSmun])\z/, Regexp)

    # Converts a {DeadlineInput} (`Time` or Unix epoch seconds) to Unix epoch milliseconds.
    sig { params(deadline: DeadlineInput).returns(Float) }
    def self.deadline_to_epoch_millis(deadline)
      deadline.to_f * 1000.0
    end

    # Formats a duration in milliseconds into the compact `skir-timeout` wire
    # grammar (`<1..8 digits><unit>`).
    sig { params(timeout_ms: Numeric).returns(String) }
    def self.format_timeout_header(timeout_ms)
      clamped_ms = [1, timeout_ms.to_f.ceil].max
      return "#{clamped_ms}m" if clamped_ms < 100_000_000

      seconds = (clamped_ms / 1000.0).ceil
      return "#{seconds}S" if seconds < 100_000_000

      minutes = (seconds / 60.0).ceil
      return "#{minutes}M" if minutes < 100_000_000

      hours = [99_999_999, (minutes / 60.0).ceil].min
      "#{hours}H"
    end

    # Parses a `skir-timeout` (or `grpc-timeout`) wire header into milliseconds,
    # or `nil` if absent/invalid.
    sig { params(raw: T.nilable(String)).returns(T.nilable(Float)) }
    def self.parse_timeout_header(raw)
      return nil if raw.nil? || raw.empty?

      m = TIMEOUT_HEADER_RE.match(raw.strip)
      return nil if m.nil?

      val = T.must(m[1]).to_i
      unit = T.must(m[2])
      case unit
      when "H" then (val * 3_600_000).to_f
      when "M" then (val * 60_000).to_f
      when "S" then (val * 1_000).to_f
      when "m" then val.to_f
      when "u" then [1, (val / 1_000.0).ceil].max.to_f
      when "n" then [1, (val / 1_000_000.0).ceil].max.to_f
      else nil
      end
    end

    # Resolves the effective deadline in Unix epoch milliseconds across explicit
    # `timeout_secs`, `deadline`, `parent_deadline_epoch_ms`, and `default_timeout_secs`.
    sig do
      params(
        timeout_secs: T.nilable(Numeric),
        deadline: T.nilable(DeadlineInput),
        parent_deadline_epoch_ms: T.nilable(Float),
        default_timeout_secs: T.nilable(Numeric)
      ).returns(T.nilable(Float))
    end
    def self.resolve_effective_deadline_ms(
      timeout_secs: nil,
      deadline: nil,
      parent_deadline_epoch_ms: nil,
      default_timeout_secs: nil
    )
      result = parent_deadline_epoch_ms
      unless deadline.nil?
        d_ms = deadline_to_epoch_millis(deadline)
        result = result.nil? ? d_ms : [result, d_ms].min
      end

      effective_timeout = timeout_secs
      if effective_timeout.nil? && deadline.nil? && parent_deadline_epoch_ms.nil?
        effective_timeout = default_timeout_secs
      end

      unless effective_timeout.nil?
        d_ms = (Time.now.to_f * 1000.0) + (effective_timeout.to_f * 1000.0)
        result = result.nil? ? d_ms : [result, d_ms].min
      end

      result
    end
  end
end
