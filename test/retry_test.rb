# frozen_string_literal: true

require 'test_helper'

# The retry policy, which is ported from the Python and TypeScript SDKs rather
# than reinvented, so a Rails app and a Python worker behave the same way under
# the same throttle.
#
# The governing rule: a send is only repeated automatically when it carries an
# idempotency key, because without one a retry after a lost response sends the
# email TWICE. For a mail API that is not a performance detail, it is the
# difference between one invoice and two.
class RetryTest < Minitest::Test
  include Posthaste::TestSupport

  # Builds a client directly rather than going through ActionMailer, so the
  # sleeps and the jitter can be made deterministic. The mapping side is covered
  # end to end elsewhere; what is under test here is the loop.
  def client(transport, **options)
    @slept = []
    Posthaste::HttpClient.new(
      api_key: API_KEY,
      transport: transport,
      sleeper: ->(seconds) { @slept << seconds },
      # Full jitter times a fixed random draw, so the arithmetic is checkable.
      randomizer: -> { 1.0 },
      **options
    )
  end

  def payload(idempotency_key: nil)
    body = { from: SENDER, to: [RECIPIENT], subject: 'x', text: 'x' }
    body[:idempotencyKey] = idempotency_key if idempotency_key
    body
  end

  def test_a_send_without_an_idempotency_key_is_never_repeated
    transport = StubTransport.new(
      Posthaste::TestSupport.refusal(500, 'internal', 'x'),
      Posthaste::TestSupport.accepted
    )

    assert_raises(Posthaste::ServerError) do
      client(transport).send_email(payload, idempotent: false)
    end
    assert_equal 1, transport.requests.length, 'a repeat here would send the email twice'
    assert_empty @slept
  end

  def test_a_send_with_an_idempotency_key_is_retried
    transport = StubTransport.new(
      Posthaste::TestSupport.refusal(500, 'internal', 'x'),
      Posthaste::TestSupport.accepted
    )

    result = client(transport).send_email(payload(idempotency_key: 'k'), idempotent: true)

    assert_equal 'msg_AZLm3kQ8T2Sf9pXbNc7HrQ', result['id']
    assert_equal 2, transport.requests.length
  end

  def test_it_gives_up_after_max_retries
    responses = Array.new(3) { Posthaste::TestSupport.refusal(503, 'internal', 'x') }
    transport = StubTransport.new(*responses)

    assert_raises(Posthaste::ServerError) do
      client(transport, max_retries: 2).send_email(payload(idempotency_key: 'k'), idempotent: true)
    end
    assert_equal 3, transport.requests.length, 'the first attempt plus two retries'
  end

  def test_backoff_is_exponential_with_full_jitter
    transport = StubTransport.new(
      Posthaste::TestSupport.refusal(500, 'internal', 'x'),
      Posthaste::TestSupport.refusal(500, 'internal', 'x'),
      Posthaste::TestSupport.accepted
    )
    client(transport).send_email(payload(idempotency_key: 'k'), idempotent: true)

    # 0.5 * 2**0 and 0.5 * 2**1, each multiplied by the (here fixed) jitter draw.
    assert_equal [0.5, 1.0], @slept
  end

  def test_retry_after_is_honoured_over_the_backoff
    transport = StubTransport.new(
      Posthaste::TestSupport.refusal(429, 'rate_limited', 'x', headers: { 'retry-after' => '3' }),
      Posthaste::TestSupport.accepted
    )
    client(transport).send_email(payload(idempotency_key: 'k'), idempotent: true)

    assert_equal [3.0], @slept
  end

  def test_a_retry_after_longer_than_the_caller_would_want_comes_back_instead
    transport = StubTransport.new(
      Posthaste::TestSupport.refusal(429, 'platform_paused', 'the platform is paused',
                                     headers: { 'retry-after' => '900' })
    )

    error = assert_raises(Posthaste::RateLimited) do
      client(transport, max_retry_delay: 60.0)
        .send_email(payload(idempotency_key: 'k'), idempotent: true)
    end

    assert_equal 900.0, error.retry_after_seconds
    assert_empty @slept, 'blocking a web request for fifteen minutes is not a retry'
    assert_equal 1, transport.requests.length
  end

  def test_quota_exhaustion_is_never_retried_in_process
    # All four 429s look identical at the status level. Retrying this one burns
    # the caller's own request budget on calls that are all going to be refused
    # until the calendar moves.
    transport = StubTransport.new(
      Posthaste::TestSupport.refusal(429, 'daily_limit_reached', 'the daily cap is reached',
                                     headers: { 'retry-after' => '10' })
    )

    assert_raises(Posthaste::QuotaExhausted) do
      client(transport).send_email(payload(idempotency_key: 'k'), idempotent: true)
    end
    assert_equal 1, transport.requests.length
    assert_empty @slept
  end

  def test_a_permanent_refusal_is_never_retried_even_with_an_idempotency_key
    transport = StubTransport.new(Posthaste::TestSupport.refusal(422, 'suppressed', 'x'))

    assert_raises(Posthaste::SuppressedError) do
      client(transport).send_email(payload(idempotency_key: 'k'), idempotent: true)
    end
    assert_equal 1, transport.requests.length
  end

  def test_a_connection_failure_is_retried_only_when_idempotent
    transport = StubTransport.new(Errno::ECONNRESET.new, Posthaste::TestSupport.accepted)
    client(transport).send_email(payload(idempotency_key: 'k'), idempotent: true)
    assert_equal 2, transport.requests.length

    bare = StubTransport.new(Errno::ECONNRESET.new, Posthaste::TestSupport.accepted)
    assert_raises(Posthaste::ConnectionError) { client(bare).send_email(payload, idempotent: false) }
    assert_equal 1, bare.requests.length
  end

  def test_the_idempotency_key_is_a_body_field_not_a_header
    # The `Idempotency-Key` HTTP header is in the API's CORS allowlist but no
    # handler reads it, so a client that sends the header and not the field gets
    # no idempotency at all and no warning that it has none.
    transport = Posthaste::TestSupport.install(StubTransport.new(Posthaste::TestSupport.accepted))
    NotifierMailer.welcome('X-Posthaste-Idempotency-Key' => 'welcome-42').deliver_now

    request = transport.requests.first
    assert_equal 'welcome-42', request.payload['idempotencyKey']
    assert_nil request.header('idempotency-key')
  end

  def test_an_idempotency_key_set_on_the_mailer_makes_the_send_retryable
    transport = Posthaste::TestSupport.install(
      StubTransport.new(
        Posthaste::TestSupport.refusal(500, 'internal', 'x'),
        Posthaste::TestSupport.accepted(status: 'duplicate')
      ),
      max_retry_delay: 0.0
    )
    # A real sleep would make this test slow; a Retry-After of nothing means the
    # jittered backoff runs, which is at most 0.5s on the first attempt.
    mail = NotifierMailer.welcome('X-Posthaste-Idempotency-Key' => 'welcome-42').deliver_now

    assert_equal 2, transport.requests.length
    assert mail.posthaste_result.duplicate?
  end
end
