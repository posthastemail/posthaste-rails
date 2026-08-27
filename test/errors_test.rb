# frozen_string_literal: true

require 'test_helper'

# A suppressed recipient, an unverified domain and an exhausted quota are three
# different problems with three different fixes. One generic error is what makes
# an integration miserable to debug, so each of them is its own class and each
# of them arrives out of `deliver_now`.
class ErrorsTest < Minitest::Test
  include Posthaste::TestSupport

  def deliver_expecting(klass, status, type, message, headers: {}, **extra)
    Posthaste::TestSupport.install(
      StubTransport.new(
        Posthaste::TestSupport.refusal(status, type, message, headers: headers, **extra)
      )
    )
    assert_raises(klass) { NotifierMailer.welcome.deliver_now }
  end

  # -- the ones the brief names ------------------------------------------

  def test_a_suppressed_recipient_carries_the_address_and_the_reason
    error = deliver_expecting(
      Posthaste::SuppressedError, 422, 'suppressed',
      'customer@example.com is on the suppression list',
      address: 'customer@example.com', reason: 'complaint'
    )

    assert_equal 'suppressed', error.type
    assert_equal 'customer@example.com', error.suppression.address
    assert_equal 'complaint', error.suppression.reason
    refute error.transient?, 'a suppression is permanent; retrying it is how an IP gets blocked'
  end

  def test_an_unverified_domain_is_its_own_class
    error = deliver_expecting(
      Posthaste::DomainNotVerifiedError, 422, 'domain_not_verified',
      'example.com has not been verified'
    )

    assert_kind_of Posthaste::UnprocessableError, error
    refute error.transient?
  end

  def test_quota_exhaustion_is_not_a_rate_limit
    error = deliver_expecting(
      Posthaste::QuotaExhausted, 429, 'monthly_limit_reached',
      'the plan allowance for this month is spent',
      headers: { 'retry-after' => '604800' }
    )

    refute_kind_of Posthaste::RateLimited, error,
                   'QuotaExhausted must be a SIBLING of RateLimited — a caller that rescues ' \
                   'RateLimited and sleeps would sleep for a week'
    assert error.quota_exhausted?
    refute error.rate_limited?
    assert_equal 604_800.0, error.retry_after_seconds
  end

  def test_a_rate_limit_is_transient_and_says_how_long
    error = deliver_expecting(
      Posthaste::RateLimited, 429, 'rate_limited', 'too many requests',
      headers: { 'Retry-After' => '2' }
    )

    assert error.rate_limited?
    assert error.transient?
    assert_equal 2.0, error.retry_after_seconds
  end

  # -- the rest of the taxonomy -------------------------------------------

  def test_a_bad_key_is_an_authentication_error
    deliver_expecting(Posthaste::AuthenticationError, 401, 'unauthorized', 'no such key')
  end

  def test_a_key_without_the_scope_is_a_permission_error
    error = deliver_expecting(Posthaste::PermissionDeniedError, 403, 'forbidden',
                              'this key does not hold emails:send')
    refute_kind_of Posthaste::AuthenticationError, error,
                   'a real key missing a scope is a different fix from a bad key'
  end

  def test_content_blocked_exposes_the_whole_lint_report
    error = deliver_expecting(
      Posthaste::ContentBlockedError, 422, 'content_blocked', 'the content was refused',
      check: 'dangerous_link',
      findings: [{ 'check' => 'dangerous_link', 'severity' => 'error' },
                 { 'check' => 'no_unsubscribe', 'severity' => 'warning' }]
    )

    assert_equal 'dangerous_link', error.check
    assert_equal 2, error.findings.length,
                 'the warnings come too, so one fix pass covers everything'
  end

  def test_attachment_schedule_template_and_stream_refusals_each_have_a_class
    assert_kind_of Posthaste::AttachmentError,
                   deliver_expecting(Posthaste::AttachmentError, 422, 'attachments_too_large', 'x')
    assert_kind_of Posthaste::ScheduleError,
                   deliver_expecting(Posthaste::ScheduleError, 422, 'schedule_too_far', 'x')
    assert_kind_of Posthaste::TemplateError,
                   deliver_expecting(Posthaste::TemplateError, 422, 'unknown_template', 'x')
    assert_kind_of Posthaste::StreamError,
                   deliver_expecting(Posthaste::StreamError, 422, 'unknown_stream', 'x')
  end

  def test_an_unrecognised_refusal_type_falls_back_to_its_status
    # The API is allowed to add refusal reasons. One that arrives unknown must
    # NOT be mistaken for a documented one.
    error = deliver_expecting(Posthaste::UnprocessableError, 422, 'some_future_reason', 'x')

    assert_equal 'some_future_reason', error.type
    assert_instance_of Posthaste::UnprocessableError, error
  end

  def test_an_unrecognised_429_is_treated_as_transient
    # The safe direction: a wrongly-retried throttle costs seconds, a wrongly
    # abandoned one drops mail that would have gone.
    error = deliver_expecting(Posthaste::RateLimited, 429, 'some_future_throttle', 'x')
    assert error.transient?
  end

  def test_a_500_is_a_server_error
    error = deliver_expecting(Posthaste::ServerError, 500, 'internal', 'something broke')
    assert error.transient?
  end

  def test_a_connection_failure_never_reached_the_server
    Posthaste::TestSupport.install(StubTransport.new(Errno::ECONNREFUSED.new('api')))

    error = assert_raises(Posthaste::ConnectionError) { NotifierMailer.welcome.deliver_now }
    assert_equal 0, error.status
    assert_equal 'connection_error', error.type
  end

  def test_a_timeout_is_distinguishable_from_a_refused_connection
    Posthaste::TestSupport.install(StubTransport.new(Net::ReadTimeout.new))

    error = assert_raises(Posthaste::TimeoutError) { NotifierMailer.welcome.deliver_now }
    assert_kind_of Posthaste::ConnectionError, error
    assert_equal 'timeout', error.type
  end

  def test_a_redirect_is_not_treated_as_success
    # Following it would send the bearer token to whatever host the Location
    # names. It arrives as an unhandled answer instead.
    Posthaste::TestSupport.install(
      StubTransport.new(
        Posthaste::Response.new(status: 302, body: '', headers: { 'location' => 'https://elsewhere.example' })
      )
    )

    error = assert_raises(Posthaste::Error) { NotifierMailer.welcome.deliver_now }
    assert_equal 302, error.status
  end

  def test_every_refusal_class_descends_from_one_rescuable_root
    [Posthaste::SuppressedError, Posthaste::DomainNotVerifiedError, Posthaste::QuotaExhausted,
     Posthaste::RateLimited, Posthaste::ServerError, Posthaste::ConnectionError,
     Posthaste::MappingError, Posthaste::ConfigurationError].each do |klass|
      assert_operator klass, :<, Posthaste::Error
      assert_operator klass, :<, StandardError
    end
  end

  def test_raise_delivery_errors_false_still_swallows_them
    # ActionMailer's own switch, and it keeps working because this is a real
    # delivery method: Mail::Message#do_delivery is what rescues.
    Posthaste::TestSupport.install(
      StubTransport.new(Posthaste::TestSupport.refusal(422, 'suppressed', 'x'))
    )
    ActionMailer::Base.raise_delivery_errors = false

    NotifierMailer.welcome.deliver_now # must not raise
  ensure
    ActionMailer::Base.raise_delivery_errors = true
  end

  def test_all_known_error_types_are_listed
    # A caller can ask whether a type is one this version knows about, and an
    # unknown one is not a bug.
    assert_includes Posthaste::KNOWN_ERROR_TYPES, 'suppressed'
    assert_includes Posthaste::KNOWN_ERROR_TYPES, 'monthly_limit_reached'
    refute_includes Posthaste::KNOWN_ERROR_TYPES, 'some_future_reason'
  end
end
