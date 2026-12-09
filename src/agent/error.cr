require "http/headers"
require "http/common"

class Agent
  # Base error for all Agent-related failures.
  class Error < Exception
    def self.retryable_status?(code : Int32) : Bool
      code.in?(408, 409, 429) || code >= 500
    end
  end

  # Raised when a network or connection error occurs during an API request.
  class ConnectionError < Error
    def initialize(message : String, cause : Exception? = nil)
      super(message, cause: cause)
    end
  end

  # Raised when the API returns a non-2xx status code.
  class ApiError < Error
    getter status_code : Int32
    # At most BODY_LIMIT bytes.
    getter body : String?
    getter headers : HTTP::Headers?

    BODY_LIMIT = 8192

    def initialize(@status_code : Int32, message : String, @body : String? = nil, @headers : HTTP::Headers? = nil)
      super(message)
    end

    def request_id : String?
      @headers.try { |h| h["x-request-id"]? || h["request-id"]? }
    end

    MAX_RETRY_AFTER = 365.days

    # `retry-after-ms`, else `Retry-After` (seconds or an HTTP date). Garbage is
    # ignored and huge values clamped: a provider's header must not crash a turn.
    def retry_after : Time::Span?
      headers = @headers || return
      if ms = plain_number(headers["retry-after-ms"]?)
        return clamp_wait(ms / 1000)
      end
      value = headers["Retry-After"]? || return
      if seconds = plain_number(value)
        return clamp_wait(seconds)
      end
      HTTP.parse_time(value).try { |at| clamp_wait((at - Time.utc).total_seconds) }
    end

    private def plain_number(value : String?) : Float64?
      value = value.try(&.strip) || return
      return unless value.matches?(/\A\d+(\.\d+)?\z/)
      value.to_f? || Float64::INFINITY # too many digits for a Float64
    end

    private def clamp_wait(seconds : Float64) : Time::Span
      return Time::Span.zero unless seconds > 0
      seconds >= MAX_RETRY_AFTER.total_seconds ? MAX_RETRY_AFTER : seconds.seconds
    end

    # `x-should-retry`, when sent, overrides the status.
    def retryable? : Bool
      case @headers.try(&.["x-should-retry"]?)
      when "true"  then true
      when "false" then false
      else              Error.retryable_status?(@status_code)
      end
    end
  end

  # Any failure after the provider accepted the request (HTTP 200).
  class StreamError < Error
    getter code : String?

    # OpenAI and Anthropic spellings.
    TRANSIENT_CODES = %w[server_error rate_limit_exceeded overloaded_error api_error timeout]

    getter? retryable : Bool

    def initialize(message : String, @code : String? = nil, cause : Exception? = nil, retryable : Bool? = nil)
      super(message, cause: cause)
      @retryable = retryable.nil? ? transient_code? : retryable
    end

    private def transient_code? : Bool
      code = @code || return false
      code.to_i?.try { |status| Error.retryable_status?(status) } || code.in?(TRANSIENT_CODES)
    end
  end

  # Raised when the automatic tool-resolution loop exceeds the iteration limit.
  class ToolLoopError < Error
    getter max_iterations : Int32

    def initialize(@max_iterations : Int32, message : String)
      super(message)
    end
  end

  # An expected tool failure: its message reaches the model like any
  # exception's, but it isn't logged.
  class ToolError < Error
  end

  # Raised when the caller cancels an in-flight response.
  class CancelledError < Error
    def initialize
      super("Response was cancelled by caller")
    end
  end

  # Raised when an SSE stream stalls — no bytes arrive on `body_io` within
  # the configured first-byte or idle read timeout. The HTTP fiber catches
  # `IO::TimeoutError` from the underlying socket and re-raises it as this so
  # callers can pattern-match on `Agent::Error` types.
  #
  # `phase` is `:first_byte` (no data between POST-send and the first SSE
  # line) or `:idle` (gap between two consecutive lines mid-stream).
  class IdleTimeoutError < Error
    getter phase : Symbol
    getter timeout : Time::Span?

    def initialize(@phase : Symbol, @timeout : Time::Span? = nil, cause : Exception? = nil)
      budget = timeout.try(&.total_seconds.try(&.round(2)))
      msg = case @phase
            when :first_byte then "provider did not emit the first byte within #{budget}s of sending the request"
            else                  "provider stream stalled — no bytes received within the #{budget}s idle timeout"
            end
      super(msg, cause: cause)
    end
  end

  # Raised when loading a session from serialised data fails due to
  # missing fields, type mismatches, or invalid message format.
  class SessionLoadError < Error
    getter reason : String

    def initialize(@reason : String, cause : Exception? = nil)
      super("Failed to load session: #{reason}", cause: cause)
    end
  end
end
