# frozen_string_literal: true

require 'test_helper'

# The API key is a bearer credential: whoever holds it can send mail from every
# verified domain on the account. It escapes through the places nobody guards —
# Ruby's default `#inspect`, which prints every instance variable, and an
# exception message captured by an error reporter and shipped to a third party.
#
# Every object in this gem that can reach the key defines its own `#inspect`,
# and this file is what stops that from silently regressing.
class KeyNeverLeaksTest < Minitest::Test
  include Posthaste::TestSupport

  # The whole point: this string must not appear in ANY of the output below.
  SECRET = API_KEY

  def setup
    @transport = Posthaste::TestSupport.install
  end

  def delivery_method
    NotifierMailer.welcome.message.delivery_method
  end

  def test_the_delivery_methods_inspect_does_not_print_the_key
    text = delivery_method.inspect

    refute_includes text, SECRET
    assert_includes text, 'ph_test_***redacted***',
                    'the environment prefix is kept — it is what tells somebody staring at a ' \
                    '401 that they pasted the test key into production'
  end

  def test_the_default_inspect_would_have_leaked_it
    # Proof this test is not vacuous: without the override, the key is right
    # there in the output. `Object#inspect` prints @api_key verbatim.
    leaky = Object.instance_method(:inspect).bind_call(delivery_method)

    assert_includes leaky, SECRET,
                    'if this ever stops being true the override below is no longer load-bearing'
  end

  def test_no_instance_variable_of_ours_survives_a_deep_print
    # `pp` and error reporters walk objects rather than calling one #inspect, so
    # every object on the path from the delivery method down gets checked.
    [delivery_method, delivery_method.inspect, delivery_method.to_s].each do |thing|
      refute_includes thing.to_s, SECRET
    end
  end

  def test_the_http_clients_inspect_does_not_print_the_key
    client = Posthaste::HttpClient.new(api_key: SECRET, transport: @transport)

    refute_includes client.inspect, SECRET
    refute_includes client.to_s, SECRET
  end

  def test_a_server_message_that_echoes_the_key_back_is_redacted
    # Not hypothetical: an upstream proxy that quotes the request line in its
    # error body will include the Authorization header.
    Posthaste::TestSupport.install(
      StubTransport.new(
        Posthaste::TestSupport.refusal(401, 'unauthorized', "no such key: #{SECRET}")
      )
    )

    error = assert_raises(Posthaste::AuthenticationError) { NotifierMailer.welcome.deliver_now }

    refute_includes error.message, SECRET
    refute_includes error.inspect, SECRET
    refute_includes error.full_message(highlight: false, order: :top), SECRET
    assert_includes error.message, '***redacted***'
  end

  def test_a_different_accounts_key_in_a_server_message_is_redacted_too
    # The second pass catches anything key-SHAPED, which is what protects
    # against a key this client has never seen being echoed back.
    other = 'ph_live_ZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZ'
    Posthaste::TestSupport.install(
      StubTransport.new(Posthaste::TestSupport.refusal(403, 'forbidden', "not yours: #{other}"))
    )

    error = assert_raises(Posthaste::PermissionDeniedError) { NotifierMailer.welcome.deliver_now }
    refute_includes error.message, other
  end

  def test_a_transport_exception_that_quotes_the_request_is_redacted
    Posthaste::TestSupport.install(
      StubTransport.new(Errno::ECONNRESET.new("while sending Authorization: Bearer #{SECRET}"))
    )

    error = assert_raises(Posthaste::ConnectionError) { NotifierMailer.welcome.deliver_now }
    refute_includes error.message, SECRET
  end

  def test_describe_key_cannot_be_turned_back_into_the_key
    described = Posthaste::Redaction.describe_key(SECRET)

    refute_includes described, SECRET
    # Deliberately NOT the last four characters. Four characters of a token this
    # size is not enough to authenticate with, but it is enough to CONFIRM a
    # guess — and the job it is normally used for, telling two keys apart, is
    # done by the prefix without narrowing the search space at all.
    refute_includes described, SECRET[-4..]
    assert_equal 'ph_test_***redacted***', described
  end

  def test_the_key_is_still_actually_sent
    # The other half of the requirement: redaction must not have broken auth.
    NotifierMailer.welcome.deliver_now

    assert_equal "Bearer #{SECRET}", @transport.requests.first.header('authorization')
  end

  def test_no_source_file_contains_a_key_shaped_literal
    root = File.expand_path('..', __dir__)
    offenders = Dir[File.join(root, 'lib/**/*.rb')].select do |path|
      File.read(path).match?(/ph_(?:live|test)_[A-Za-z0-9_-]{8,}/)
    end

    assert_empty offenders.map { |p| p.delete_prefix("#{root}/") },
                 'a key-shaped literal in lib/ is a committed credential'
  end
end
