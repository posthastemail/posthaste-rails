# frozen_string_literal: true

require 'test_helper'

# A test that sends to an address you do not control is a spam-trap risk, and
# this suite's whole job is composing and posting email. Two guards:
#
#   1. Net::HTTP is poisoned in test_helper.rb, so nothing can leave the process.
#   2. Every address written anywhere in this package is under an RFC 2606
#      reserved domain, so even a guard that failed could not reach a real
#      mailbox.
#
# This file is the second one, and it is enforced across every file rather than
# left to whoever writes the next test remembering.
class NoRealRecipientsTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  # RFC 2606 / RFC 6761 reserved for documentation and testing. `posthastemail.dev`
  # is ours and appears only as a base URL, never as a mailbox.
  RESERVED = /\A(?:[a-z0-9-]+\.)*(?:example\.(?:com|org|net)|test|invalid|localhost)\z/i

  ADDRESS = /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/

  # The one real mailbox in the package: the gemspec's contact address, which is
  # a published support address and never a recipient of a test send.
  ALLOWED_EXACT = %w[support@posthastemail.dev].freeze

  def files
    Dir[File.join(ROOT, '{lib,test}/**/*.{rb,erb}')] +
      Dir[File.join(ROOT, '*.{gemspec,md}')]
  end

  def test_the_scan_finds_addresses_at_all
    # Otherwise a broken regex would make this pass vacuously.
    found = files.sum { |path| File.read(path).scan(ADDRESS).length }

    assert_operator found, :>, 20, 'the address scan matched almost nothing — check the regex'
  end

  def test_every_address_is_reserved_for_documentation
    offenders = []

    files.each do |path|
      File.read(path).scan(ADDRESS).uniq.each do |address|
        next if ALLOWED_EXACT.include?(address.downcase)

        domain = address.split('@').last
        next if RESERVED.match?(domain)

        offenders << "#{path.delete_prefix("#{ROOT}/")}: #{address}"
      end
    end

    assert_empty offenders,
                 'these addresses are not under an RFC 2606 reserved domain — a test that ' \
                 'sends to an address you do not control is a spam-trap risk'
  end

  def test_the_suite_cannot_reach_the_network
    # The guard itself, asserted rather than assumed.
    error = assert_raises(NetworkIsClosed::AttemptedRealRequest) do
      Net::HTTP.new('api.posthastemail.dev', 443).request(Net::HTTP::Get.new('/v1/me'))
    end

    assert_match(/real HTTP request/, error.message)
  end

  def test_the_default_transport_is_never_reached_from_a_test
    # If a test forgets `transport:`, this is what happens — loudly, and
    # naming the host, instead of a real send.
    client = Posthaste::HttpClient.new(api_key: Posthaste::TestSupport::API_KEY)

    # The client turns every transport failure into a ConnectionError, so the
    # guard arrives wrapped — but the message still names the host it tried to
    # reach, which is what makes the mistake obvious.
    error = assert_raises(Posthaste::ConnectionError) do
      client.send_email({ from: 'a@example.com', to: ['b@example.com'] }, idempotent: false)
    end

    assert_match(/AttemptedRealRequest/, error.message)
    assert_match(/api\.posthastemail\.dev/, error.message)
  end
end
