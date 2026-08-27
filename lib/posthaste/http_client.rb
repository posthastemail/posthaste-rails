# frozen_string_literal: true

require 'json'
require 'net/http'
require 'uri'

require_relative 'errors'
require_relative 'redaction'
require_relative 'version'

module Posthaste
  # The default host. Override it with `base_url:` when self-hosting.
  DEFAULT_BASE_URL = 'https://api.posthastemail.dev'

  # One HTTP response, in the shape the retry loop wants.
  Response = Struct.new(:status, :body, :headers, keyword_init: true) do
    # HTTP header names are not case-sensitive and the sources these come from
    # disagree about casing: Net::HTTP preserves what the server sent, a
    # hand-written test double does whatever its author typed.
    def header(name)
      wanted = name.to_s.downcase
      pair = (headers || {}).find { |k, _| k.to_s.downcase == wanted }
      pair && pair[1]
    end
  end

  # The seam every test stubs.
  #
  # A transport takes a fully-built request and returns a Response. It knows
  # nothing about retries, authentication or error typing — all of which live in
  # HttpClient — so a test double is four lines and still exercises the whole
  # policy above it.
  class NetHttpTransport
    def initialize(open_timeout: 10, read_timeout: 30)
      @open_timeout = open_timeout
      @read_timeout = read_timeout
    end

    def call(method, url, headers, body)
      uri = URI.parse(url)
      request = Net::HTTP.const_get(method.to_s.capitalize).new(uri)
      headers.each { |name, value| request[name] = value }
      request.body = body if body

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = @open_timeout
      http.read_timeout = @read_timeout
      # Redirects are NOT followed. A 3xx would send the bearer token to
      # whatever host the Location names, so it arrives at the caller as an
      # unhandled answer instead.
      response = http.request(request)

      Response.new(
        status: response.code.to_i,
        body: response.body.to_s,
        headers: response.each_header.to_h
      )
    end

    # No key here, but the timeouts are the only state and printing them is
    # useful. Defined anyway so the class never inherits a default `#inspect`
    # if somebody adds an ivar later.
    def inspect
      "#<Posthaste::NetHttpTransport open_timeout=#{@open_timeout} read_timeout=#{@read_timeout}>"
    end
  end

  # Authentication, the retry policy, and turning a refusal into an exception.
  #
  # The retry rules are ported from the Python and TypeScript SDKs rather than
  # reinvented, so a Rails app and a Python worker hitting the same API behave
  # the same way under the same throttle.
  class HttpClient
    DEFAULT_MAX_RETRIES = 2
    DEFAULT_MAX_RETRY_DELAY = 60.0

    # First backoff step, in seconds. Doubles per attempt, capped at 8s, with
    # full jitter applied on top.
    BASE_BACKOFF = 0.5
    MAX_BACKOFF = 8.0

    def initialize(api_key:, base_url: DEFAULT_BASE_URL, transport: nil,
                   max_retries: DEFAULT_MAX_RETRIES, max_retry_delay: DEFAULT_MAX_RETRY_DELAY,
                   open_timeout: 10, read_timeout: 30, user_agent: nil,
                   sleeper: nil, randomizer: nil)
      @api_key = api_key.to_s
      @base_url = base_url.to_s.sub(%r{/+\z}, '')
      @transport = transport || NetHttpTransport.new(open_timeout: open_timeout,
                                                     read_timeout: read_timeout)
      @max_retries = max_retries
      @max_retry_delay = max_retry_delay
      @user_agent = user_agent || self.class.default_user_agent
      # Injected so the retry tests do not actually wait, and so the jitter is
      # deterministic under test without the policy itself knowing it is a test.
      @sleeper = sleeper || ->(seconds) { sleep(seconds) }
      @randomizer = randomizer || -> { Kernel.rand }
    end

    def self.default_user_agent
      mailer = defined?(::ActionMailer::VERSION::STRING) ? ::ActionMailer::VERSION::STRING : 'none'
      "posthaste-rails/#{Posthaste::VERSION} ruby/#{RUBY_VERSION} actionmailer/#{mailer}"
    end

    # `POST /v1/emails`.
    #
    # Two success statuses, and they mean different things:
    #   202 {"status":"queued"}    — accepted, a new message exists.
    #   200 {"status":"duplicate"} — an idempotency replay. No new message was
    #                                created; the id is the original's.
    #
    # `idempotent:` is the whole retry rule. Without an idempotency key a retry
    # after a lost response sends the email TWICE, so a send is only repeated
    # automatically when the caller supplied one.
    def send_email(payload, idempotent:)
      decode(perform('post', '/v1/emails', payload, idempotent: idempotent))
    end

    # Never prints the key. See Posthaste::Redaction for why this matters.
    def inspect
      "#<Posthaste::HttpClient base_url=#{@base_url.inspect} " \
        "api_key=#{Redaction.describe_key(@api_key).inspect} max_retries=#{@max_retries}>"
    end
    alias to_s inspect

    private

    def decode(response)
      return {} if response.body.to_s.empty?

      parsed = JSON.parse(response.body)
      parsed.is_a?(Hash) ? parsed : {}
    rescue JSON::ParserError => e
      raise ServerError.new(
        "the API answered #{response.status} with a body that is not JSON: #{e.message}",
        type: 'internal', status: response.status, api_key: @api_key
      )
    end

    def perform(method, path, payload, idempotent:)
      url = "#{@base_url}#{path}"
      headers = build_headers(body: !payload.nil?)
      body = payload.nil? ? nil : JSON.generate(payload)

      attempt = 0
      loop do
        begin
          response = @transport.call(method, url, headers, body)
        rescue StandardError => e
          error = transport_error(e)
          # A connection that never produced a response is safe to repeat only
          # under the same rule as everything else: the request has to be one
          # that repeating cannot duplicate.
          if idempotent && attempt < @max_retries
            @sleeper.call(jittered_backoff(attempt))
            attempt += 1
            next
          end
          raise error
        end

        # `< 300`, not `< 400`. The transport refuses to follow redirects, so a
        # 3xx arrives here as an unhandled answer rather than as a success —
        # reporting it beats handing back an empty body as though it worked.
        return response if response.status < 300

        error = ErrorMapping.from_response(
          response.status,
          response.body,
          response.header('retry-after'),
          request_id: response.header('x-request-id'),
          api_key: @api_key
        )

        wait = retry_delay_for(error, idempotent: idempotent, attempt: attempt)
        raise error if wait.nil?

        @sleeper.call(wait)
        attempt += 1
      end
    end

    # How long to wait before repeating, or nil for "do not".
    #
    # The decision branches on `error.type` and NOT on the status, which is the
    # whole point. All FOUR of these are 429 and they mean four different
    # things:
    #
    #   rate_limited          the per-key request limiter. Transient, measured
    #                         in seconds — exactly what a retry is for.
    #   platform_paused       the platform-wide daily send ceiling. Also
    #                         transient, and NOT a statement about this account.
    #   daily_limit_reached   the account's warmup cap. `Retry-After` is the
    #                         seconds until midnight UTC.
    #   monthly_limit_reached the plan allowance. `Retry-After` can be weeks.
    #
    # A retry loop written against the status treats the last two as a hiccup
    # and hammers a wall it cannot get through until the calendar moves.
    def retry_delay_for(error, idempotent:, attempt:)
      return nil if attempt >= @max_retries
      return nil unless idempotent
      # Quota exhaustion. Never in process, whatever Retry-After says.
      return nil if error.quota_exhausted?
      return nil unless error.transient?

      requested = error.retry_after_seconds
      unless requested.nil?
        # Honour it — unless honouring it would mean blocking for longer than a
        # caller could reasonably want, in which case hand the error back and
        # let them schedule.
        return nil if requested > @max_retry_delay

        return [requested, 0.0].max
      end

      jittered_backoff(attempt)
    end

    # Exponential with FULL jitter.
    #
    # Without jitter every client that failed on the same upstream blip retries
    # in the same millisecond, and the recovery attempt is itself a thundering
    # herd against a service that has only just come back.
    def jittered_backoff(attempt)
      ceiling = [MAX_BACKOFF, BASE_BACKOFF * (2.0**attempt)].min
      @randomizer.call * ceiling
    end

    def build_headers(body:)
      headers = {
        'accept' => 'application/json',
        'user-agent' => @user_agent
      }
      headers['content-type'] = 'application/json' if body
      # Last, so nothing above can replace it.
      headers['authorization'] = "Bearer #{@api_key}"
      headers
    end

    def transport_error(cause)
      timeout = cause.is_a?(Timeout::Error) ||
                cause.class.name.include?('Timeout') ||
                cause.is_a?(Net::OpenTimeout) ||
                cause.is_a?(Net::ReadTimeout)
      klass = timeout ? Posthaste::TimeoutError : Posthaste::ConnectionError
      # The cause's message can quote the request line, which can quote the
      # Authorization header, so it goes through `redact` like everything else.
      klass.new(
        "#{cause.class}: #{cause.message}",
        type: timeout ? 'timeout' : 'connection_error',
        status: 0,
        api_key: @api_key
      )
    end
  end
end
