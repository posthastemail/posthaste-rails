# frozen_string_literal: true

module Posthaste
  # What the API said about one send.
  #
  # Reachable as `mail.posthaste_result` after `deliver_now`, because
  # ActionMailer's own return value is the `Mail::Message` and there is nowhere
  # else to put a message id that a caller needs in order to look the delivery
  # up later.
  class Result
    attr_reader :id, :status, :group_id, :scheduled_at, :emails, :suppressed,
                :warnings, :mapping_warnings, :raw

    def initialize(body, mapping_warnings: [])
      @raw = body
      @id = body['id']
      @status = body['status']
      @group_id = body['groupId']
      @scheduled_at = body['scheduledAt']
      # Per-recipient outcome, present only when there was more than one.
      @emails = body['emails'] || []
      # Recipients skipped because they are on the suppression list. Repeated
      # here as well as inside `emails` deliberately: a recipient we did not
      # send to is the one outcome that must be impossible to miss.
      @suppressed = body['suppressed'] || []
      # The platform's pre-send lint findings, warnings included.
      @warnings = body['warnings'] || []
      # What this gem had to change to express the message.
      @mapping_warnings = mapping_warnings
    end

    # An idempotency replay: no new message was created and `id` is the
    # original's.
    #
    # Read off the BODY, not off a 200-versus-202, because the body is the
    # authoritative answer and survives a proxy that normalises the status.
    def duplicate?
      status == 'duplicate'
    end

    def scheduled?
      status == 'scheduled'
    end

    def inspect
      "#<Posthaste::Result id=#{id.inspect} status=#{status.inspect} " \
        "suppressed=#{suppressed.length} warnings=#{warnings.length}>"
    end
  end

  # `Mail::Message#posthaste_result`.
  #
  # The only method this gem adds to somebody else's class, and it is additive:
  # it reads an instance variable this gem set and returns nil otherwise, so a
  # message delivered by any other delivery method is unaffected.
  module MessageExtensions
    def posthaste_result
      defined?(@posthaste_result) ? @posthaste_result : nil
    end
  end
end
