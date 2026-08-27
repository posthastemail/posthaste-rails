# frozen_string_literal: true

require 'json'
require 'net/http'

# ---------------------------------------------------------------------------
# The network is closed, before anything else is loaded.
# ---------------------------------------------------------------------------
#
# A stubbed transport is the design; this is the belt to that pair of braces. A
# test that forgot to pass `transport:` would otherwise fall through to
# NetHttpTransport and make a REAL request to the real API with whatever key is
# in the environment — which, for a package whose whole job is sending email, is
# a test suite that sends mail. Poisoning Net::HTTP here turns that mistake into
# a loud failure naming the URL instead.
module NetworkIsClosed
  class AttemptedRealRequest < StandardError; end

  def request(req, *, **, &)
    raise AttemptedRealRequest,
          "the test suite tried to make a real HTTP request to #{address}:#{port}" \
          "#{req.respond_to?(:path) ? req.path : ''} — every test must inject a stub transport"
  end
end
Net::HTTP.prepend(NetworkIsClosed)

require 'minitest/autorun'
require 'action_mailer'
require 'posthaste/actionmailer'

module Posthaste
  module TestSupport
    # A key that is obviously fake, obviously key-SHAPED (so the redaction
    # regexes have something real to bite on), and impossible to mistake for a
    # credential somebody needs to rotate.
    API_KEY = 'ph_test_0000000000000000000000000000'

    # Every address in this suite is under an RFC 2606 reserved domain.
    # `no_real_recipients_test.rb` enforces it across every file rather than
    # trusting this comment.
    SENDER = 'Acme Billing <billing@example.com>'
    RECIPIENT = 'customer@example.com'

    # One recorded request.
    Request = Struct.new(:http_method, :url, :headers, :body, keyword_init: true) do
      def payload
        JSON.parse(body.to_s)
      end

      def header(name)
        wanted = name.to_s.downcase
        pair = headers.find { |k, _| k.to_s.downcase == wanted }
        pair && pair[1]
      end
    end

    # The seam. Returns queued responses in order and records what it was asked
    # for; an entry that is an Exception is raised instead, which is how the
    # connection-failure paths are exercised without a socket.
    class StubTransport
      attr_reader :requests

      def initialize(*responses)
        @responses = responses.flatten
        @requests = []
      end

      def call(http_method, url, headers, body)
        @requests << Request.new(http_method: http_method, url: url, headers: headers, body: body)
        raise "stub transport ran out of responses after #{@requests.length}" if @responses.empty?

        response = @responses.shift
        raise response if response.is_a?(Exception)

        response
      end

      def last_payload
        requests.last.payload
      end
    end

    module_function

    def accepted(id: 'msg_AZLm3kQ8T2Sf9pXbNc7HrQ', status: 'queued', **extra)
      Posthaste::Response.new(
        status: 202,
        body: JSON.generate({ id: id, status: status }.merge(extra)),
        headers: { 'content-type' => 'application/json' }
      )
    end

    def refusal(status, type, message, headers: {}, **extra)
      Posthaste::Response.new(
        status: status,
        body: JSON.generate(error: { type: type, message: message }.merge(extra)),
        headers: { 'content-type' => 'application/json' }.merge(headers)
      )
    end
  end
end

# ---------------------------------------------------------------------------
# A mailer, and real templates, because the point is ActionMailer's own API.
# ---------------------------------------------------------------------------
ActionMailer::Base.view_paths = File.expand_path('fixtures/views', __dir__)
ActionMailer::Base.raise_delivery_errors = true
ActionMailer::Base.perform_deliveries = true
ActionMailer::Base.delivery_method = :posthaste

class NotifierMailer < ActionMailer::Base
  default from: Posthaste::TestSupport::SENDER

  # The ordinary case: two templates, so ActionMailer builds
  # multipart/alternative on its own.
  def welcome(to: Posthaste::TestSupport::RECIPIENT, **headers)
    mail({ to: to, subject: 'Welcome to Acme' }.merge(headers))
  end

  # Everything a real application sends at once.
  def invoice(**headers)
    attachments['invoice.pdf'] = { mime_type: 'application/pdf', content: 'PDF-BYTES' }
    attachments.inline['logo.png'] = { mime_type: 'image/png', content: 'PNG-BYTES' }
    mail({
      to: ['Ada Lovelace <ada@example.com>', 'bob@example.com'],
      cc: 'Carol <carol@example.org>',
      bcc: 'audit@example.net',
      reply_to: 'Acme Support <support@example.com>',
      subject: 'Invoice 2026-114',
      'X-Invoice-Id' => '2026-114'
    }.merge(headers))
  end

  # A single template, so the message is not multipart at all.
  def text_only(**headers)
    mail({ to: Posthaste::TestSupport::RECIPIENT, subject: 'Plain' }
      .merge(headers)) do |format|
      format.text { render 'welcome' }
    end
  end
end

module Posthaste
  module TestSupport
    module_function

    # Point ActionMailer at a stub transport and hand it back.
    def install(transport = StubTransport.new(accepted), **settings)
      ActionMailer::Base.delivery_method = :posthaste
      ActionMailer::Base.posthaste_settings = {
        api_key: API_KEY,
        transport: transport
      }.merge(settings)
      transport
    end
  end
end
