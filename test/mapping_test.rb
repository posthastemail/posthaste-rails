# frozen_string_literal: true

require 'test_helper'

# What the mapping does with the parts of a Mail::Message the API cannot take
# verbatim. Every case is driven through a real mailer and `deliver_now`.
class MappingTest < Minitest::Test
  include Posthaste::TestSupport

  def setup
    @warnings = []
    @transport = Posthaste::TestSupport.install(
      StubTransport.new(*Array.new(4) { Posthaste::TestSupport.accepted }),
      on_warning: ->(w) { @warnings << w }
    )
  end

  def codes
    @warnings.map(&:code)
  end

  # -- recipients ----------------------------------------------------------

  def test_recipient_display_names_are_dropped_but_never_in_silence
    NotifierMailer.invoice.deliver_now

    assert_equal %w[ada@example.com bob@example.com], @transport.last_payload['to']
    assert_includes codes, 'display_name_dropped'
    assert(@warnings.any? { |w| w.field == 'to' })
  end

  def test_the_sender_keeps_its_display_name
    NotifierMailer.welcome.deliver_now

    assert_equal 'Acme Billing <billing@example.com>', @transport.last_payload['from']
    refute_includes codes, 'display_name_dropped'
  end

  def test_an_unquoted_comma_in_the_sender_name_is_refused_by_name
    # `from: "Acme, Inc. <billing@example.com>"` is TWO addresses to any RFC
    # 5322 parser. Taking the first would send from a domain-less `Acme` and
    # fail somewhere far from the cause.
    error = assert_raises(Posthaste::MappingError) do
      NotifierMailer.welcome(from: 'Acme, Inc. <billing@example.com>').deliver_now
    end

    assert_match(/2 addresses/, error.message)
    assert_match(/must be quoted/, error.message)
    assert_empty @transport.requests
  end

  def test_several_reply_to_addresses_are_all_kept
    NotifierMailer.welcome(
      reply_to: ['Support <support@example.com>', 'sales@example.com']
    ).deliver_now

    assert_equal 'Support <support@example.com>, sales@example.com',
                 @transport.last_payload['replyTo']
  end

  # -- headers -------------------------------------------------------------

  def test_list_unsubscribe_becomes_the_first_class_field
    NotifierMailer.welcome('List-Unsubscribe' => '<mailto:unsub@example.com>').deliver_now
    payload = @transport.last_payload

    assert_equal '<mailto:unsub@example.com>', payload['listUnsubscribe']
    refute payload.fetch('headers', {}).key?('List-Unsubscribe'),
           'the reserved header must not also be forwarded, or the API 400s'
  end

  def test_a_header_the_platform_signs_is_refused_and_names_the_alternative
    error = assert_raises(Posthaste::UnsupportedHeaderError) do
      NotifierMailer.welcome('Sender' => 'someone@example.com').deliver_now
    end

    assert_match(/Sender/, error.message)
    assert_match(/`from:`/, error.message)
    assert_empty @transport.requests
  end

  def test_an_arc_header_is_refused_too
    assert_raises(Posthaste::UnsupportedHeaderError) do
      NotifierMailer.welcome('ARC-Seal' => 'i=1; a=rsa-sha256;').deliver_now
    end
  end

  def test_a_repeated_custom_header_is_refused_rather_than_half_kept
    mail = NotifierMailer.welcome
    mail.message.header['X-Batch'] = 'one'
    mail.message.header.fields << Mail::Field.new('X-Batch', 'two')

    error = assert_raises(Posthaste::MappingError) { mail.deliver_now }
    assert_match(/set more than once/, error.message)
  end

  def test_headers_the_platform_composes_never_reach_the_wire
    # Date, Message-ID, MIME-Version and Content-Type are on EVERY message Mail
    # hands the delivery method — verified here rather than assumed, because
    # the first draft of this mapper warned about them and would therefore have
    # warned on every send an application ever made.
    mail = NotifierMailer.welcome(date: Time.utc(2026, 8, 27, 9, 0, 0))
    mail.deliver_now

    # Message-ID appears part-way through delivery: ActionMailer's own
    # `deliver.action_mailer` instrumentation calls `mail.encoded`, which runs
    # `ready_to_send!`, which stamps it. So it IS on the message the delivery
    # method is handed, even though it is not there a line earlier.
    present = mail.message.header.fields.map { |f| f.name.downcase }
    assert_includes present, 'date'
    assert_includes present, 'message-id'

    assert_empty @transport.last_payload.fetch('headers', {})
    assert_empty @warnings, 'a warning on every single send is how the ones that matter get missed'
  end

  # -- the X-Posthaste-… control headers -----------------------------------

  def test_control_headers_become_api_fields_and_are_not_forwarded
    NotifierMailer.welcome(
      'X-Posthaste-Stream' => 'transactional',
      'X-Posthaste-Tags' => 'invoice, billing',
      'X-Posthaste-Metadata' => '{"invoiceId":"2026-114"}',
      'X-Posthaste-Idempotency-Key' => 'invoice-2026-114',
      'X-Posthaste-Scheduled-At' => '2026-09-01T09:00:00Z'
    ).deliver_now
    payload = @transport.last_payload

    assert_equal 'transactional', payload['stream']
    assert_equal %w[invoice billing], payload['tags']
    assert_equal({ 'invoiceId' => '2026-114' }, payload['metadata'])
    assert_equal 'invoice-2026-114', payload['idempotencyKey']
    assert_equal '2026-09-01T09:00:00Z', payload['scheduledAt']
    assert_empty payload.fetch('headers', {})
  end

  def test_a_template_send_omits_the_rendered_body
    NotifierMailer.welcome(
      'X-Posthaste-Template' => 'invoice-issued',
      'X-Posthaste-Template-Version' => '3',
      'X-Posthaste-Variables' => '{"name":"Ada"}'
    ).deliver_now
    payload = @transport.last_payload

    assert_equal 'invoice-issued', payload['template']
    assert_equal 3, payload['templateVersion']
    assert_equal({ 'name' => 'Ada' }, payload['variables'])
    refute payload.key?('text')
    refute payload.key?('html')
    assert_includes codes, 'template_supersedes_body'
  end

  def test_a_mistyped_control_header_is_refused_rather_than_silently_inert
    error = assert_raises(Posthaste::MappingError) do
      NotifierMailer.welcome('X-Posthaste-Steam' => 'transactional').deliver_now
    end

    assert_match(/not a Posthaste control header/, error.message)
    assert_match(/x-posthaste-stream/, error.message)
  end

  def test_malformed_control_json_names_the_header
    error = assert_raises(Posthaste::MappingError) do
      NotifierMailer.welcome('X-Posthaste-Metadata' => 'not json').deliver_now
    end

    assert_match(/X-Posthaste-Metadata/, error.message)
  end

  def test_settings_level_defaults_apply_to_every_message
    transport = Posthaste::TestSupport.install(
      StubTransport.new(Posthaste::TestSupport.accepted, Posthaste::TestSupport.accepted),
      stream: 'transactional', tags: %w[rails], metadata: { app: 'acme' }
    )

    NotifierMailer.welcome.deliver_now
    assert_equal 'transactional', transport.last_payload['stream']
    assert_equal %w[rails], transport.last_payload['tags']
    assert_equal({ 'app' => 'acme' }, transport.last_payload['metadata'])

    # And a control header on one message overrides them.
    NotifierMailer.welcome('X-Posthaste-Stream' => 'broadcast').deliver_now
    assert_equal 'broadcast', transport.last_payload['stream']
  end

  # -- bodies and attachments ---------------------------------------------

  def test_a_non_utf8_body_is_transcoded_rather_than_mislabelled
    mail = NotifierMailer.text_only
    # Latin-1 bytes, declared as Latin-1. force_encoding('UTF-8') alone would
    # mislabel these and JSON.generate would raise on invalid UTF-8.
    mail.message.body = "caf\xE9".dup.force_encoding('ISO-8859-1')
    mail.message.charset = 'ISO-8859-1'
    mail.deliver_now

    assert_equal 'café', @transport.last_payload['text']
    assert_equal Encoding::UTF_8, @transport.last_payload['text'].encoding
  end

  def test_an_attachment_part_without_a_filename_is_refused
    # Mail identifies an attachment BY its filename, so a part like this is not
    # in `mail.attachments` at all. Without an explicit sweep of every leaf part
    # it would vanish between the mapper and the wire, and the send would
    # succeed with the part simply missing.
    mail = NotifierMailer.welcome
    part = Mail::Part.new
    part.content_type = 'application/pdf'
    part.content_disposition = 'attachment'
    part.body = 'BYTES'
    mail.message.add_part(part)

    error = assert_raises(Posthaste::MappingError) { mail.deliver_now }
    assert_match(/neither the text body/, error.message)
    assert_empty @transport.requests
  end

  def test_a_calendar_invitation_part_is_refused_and_points_at_the_relay
    # The standard way a Rails app sends a meeting invitation. It is not the
    # text part, not the html part and not an attachment — so it is exactly the
    # thing "fields, not a MIME document" cannot carry, and the honest answer is
    # to say so before sending half a message.
    mail = NotifierMailer.welcome
    part = Mail::Part.new
    part.content_type = 'text/calendar; method=REQUEST; charset=UTF-8'
    part.body = "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n"
    mail.message.add_part(part)

    error = assert_raises(Posthaste::MappingError) { mail.deliver_now }
    assert_match(%r{text/calendar}, error.message)
    assert_match(/SMTP relay/, error.message)
  end

  def test_a_named_attachment_is_of_course_still_fine
    NotifierMailer.invoice.deliver_now

    assert_equal 2, @transport.last_payload['attachments'].length
  end

  def test_a_message_with_no_recipient_is_refused_before_the_request
    error = assert_raises(Posthaste::MappingError) { NotifierMailer.welcome(to: nil).deliver_now }

    assert_match(/no `to` recipient/, error.message)
    assert_empty @transport.requests
  end
end
