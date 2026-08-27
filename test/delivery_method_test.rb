# frozen_string_literal: true

require 'test_helper'

# Everything here goes through ActionMailer's OWN API — a mailer class, real
# templates, `deliver_now` — and asserts on what reached the transport.
#
# Calling MessageMapper directly would prove the mapper works and prove nothing
# at all about whether the delivery-method contract is met: registration,
# `wrap_delivery_behavior`, `perform_deliveries`, `raise_delivery_errors` and the
# shape of the Mail::Message ActionMailer actually composes are all only
# exercised from this side.
class DeliveryMethodTest < Minitest::Test
  include Posthaste::TestSupport

  def setup
    @transport = Posthaste::TestSupport.install
  end

  def test_registers_itself_as_a_delivery_method
    assert ActionMailer::Base.respond_to?(:posthaste_settings),
           'add_delivery_method should have defined posthaste_settings'
    assert_kind_of Posthaste::DeliveryMethod,
                   NotifierMailer.welcome.message.delivery_method
  end

  def test_deliver_now_posts_the_message
    NotifierMailer.welcome.deliver_now

    assert_equal 1, @transport.requests.length
    request = @transport.requests.first
    assert_equal 'post', request.http_method
    assert_equal 'https://api.posthastemail.dev/v1/emails', request.url

    payload = request.payload
    assert_equal 'Acme Billing <billing@example.com>', payload['from']
    assert_equal ['customer@example.com'], payload['to']
    assert_equal 'Welcome to Acme', payload['subject']
    assert_equal "Welcome to Acme. Your account is ready.\n", payload['text']
    assert_equal "<p>Welcome to Acme. Your account is ready.</p>\n", payload['html']
  end

  def test_sends_both_parts_of_a_multipart_alternative
    NotifierMailer.welcome.deliver_now
    payload = @transport.last_payload

    refute_nil payload['text']
    refute_nil payload['html']
  end

  def test_a_single_template_message_is_not_multipart_and_still_maps
    NotifierMailer.text_only.deliver_now
    payload = @transport.last_payload

    assert_equal "Welcome to Acme. Your account is ready.\n", payload['text']
    refute payload.key?('html'), 'a text-only mailer should not invent an html part'
  end

  def test_cc_bcc_reply_to_attachments_and_custom_headers
    NotifierMailer.invoice.deliver_now
    payload = @transport.last_payload

    assert_equal %w[ada@example.com bob@example.com], payload['to']
    assert_equal ['carol@example.org'], payload['cc']
    assert_equal ['audit@example.net'], payload['bcc']
    assert_equal 'Acme Support <support@example.com>', payload['replyTo']
    assert_equal({ 'X-Invoice-Id' => '2026-114' }, payload['headers'])

    attachments = payload['attachments']
    assert_equal 2, attachments.length

    pdf = attachments.find { |a| a['filename'] == 'invoice.pdf' }
    assert_equal 'application/pdf', pdf['contentType']
    assert_equal 'PDF-BYTES', Base64.strict_decode64(pdf['content'])
    assert_equal 'attachment', pdf['disposition']
    refute pdf.key?('cid'), 'an ordinary attachment should not carry a manufactured Content-ID'

    logo = attachments.find { |a| a['filename'] == 'logo.png' }
    assert_equal 'inline', logo['disposition']
    refute_nil logo['cid'], 'an inline attachment must keep its cid or the <img> breaks'
  end

  def test_bcc_survives_the_mapping
    # The regression this exists for: a migration where Bcc silently stopped
    # arriving would look like nothing at all from the application's side.
    NotifierMailer.invoice.deliver_now

    assert_includes @transport.last_payload['bcc'], 'audit@example.net'
  end

  def test_the_result_is_attached_to_the_message
    mail = NotifierMailer.welcome.deliver_now

    result = mail.posthaste_result
    assert_kind_of Posthaste::Result, result
    assert_equal 'msg_AZLm3kQ8T2Sf9pXbNc7HrQ', result.id
    assert_equal 'queued', result.status
    refute result.duplicate?
  end

  def test_an_idempotency_replay_is_distinguishable_from_a_new_send
    Posthaste::TestSupport.install(
      StubTransport.new(Posthaste::TestSupport.accepted(status: 'duplicate'))
    )
    mail = NotifierMailer.welcome.deliver_now

    assert mail.posthaste_result.duplicate?,
           'a caller that bills or counts per send has to be able to tell these apart'
  end

  def test_suppressed_recipients_are_reported_on_a_partial_success
    Posthaste::TestSupport.install(
      StubTransport.new(
        Posthaste::TestSupport.accepted(
          suppressed: [{ to: 'bob@example.com', reason: 'complaint' }]
        )
      )
    )
    mail = NotifierMailer.invoice.deliver_now

    assert_equal [{ 'to' => 'bob@example.com', 'reason' => 'complaint' }],
                 mail.posthaste_result.suppressed
  end

  def test_authorization_and_user_agent
    NotifierMailer.welcome.deliver_now
    request = @transport.requests.first

    assert_equal "Bearer #{API_KEY}", request.header('authorization')
    assert_equal 'application/json', request.header('content-type')
    assert_match(%r{\Aposthaste-rails/\d+\.\d+\.\d+ ruby/}, request.header('user-agent'))
    assert_match(/actionmailer\/\d/, request.header('user-agent'))
  end

  def test_a_self_hosted_base_url_is_honoured
    transport = Posthaste::TestSupport.install(
      StubTransport.new(Posthaste::TestSupport.accepted),
      base_url: 'https://mail.internal.example.com/'
    )
    NotifierMailer.welcome.deliver_now

    assert_equal 'https://mail.internal.example.com/v1/emails', transport.requests.first.url
  end

  def test_perform_deliveries_false_sends_nothing
    # Mail::Message#do_delivery checks this before reaching deliver!, and it
    # only keeps working because this is a real delivery method rather than a
    # hand-rolled sender bolted onto the mailer.
    ActionMailer::Base.perform_deliveries = false
    NotifierMailer.welcome.deliver_now

    assert_empty @transport.requests
  ensure
    ActionMailer::Base.perform_deliveries = true
  end

  def test_the_test_delivery_method_still_works
    # Proof that installing this gem does not disturb an existing mailer test
    # suite: `assert_emails`, `ActionMailer::Base.deliveries` and the `:test`
    # delivery method are untouched.
    ActionMailer::Base.delivery_method = :test
    ActionMailer::Base.deliveries.clear
    NotifierMailer.welcome.deliver_now

    assert_equal 1, ActionMailer::Base.deliveries.length
    assert_empty @transport.requests
  ensure
    ActionMailer::Base.delivery_method = :posthaste
  end

  def test_a_missing_api_key_is_a_configuration_error
    ActionMailer::Base.posthaste_settings = { transport: @transport }
    original = ENV.delete('POSTHASTE_API_KEY')

    error = assert_raises(Posthaste::ConfigurationError) { NotifierMailer.welcome.deliver_now }
    assert_match(/POSTHASTE_API_KEY/, error.message)
  ensure
    ENV['POSTHASTE_API_KEY'] = original if original
  end

  def test_an_unknown_setting_is_refused_rather_than_ignored
    ActionMailer::Base.posthaste_settings = {
      api_key: API_KEY, transport: @transport, api_kye: 'typo'
    }

    error = assert_raises(Posthaste::ConfigurationError) { NotifierMailer.welcome.deliver_now }
    assert_match(/api_kye/, error.message)
  end
end
