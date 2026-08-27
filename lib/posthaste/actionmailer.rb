# frozen_string_literal: true

# posthaste-rails — send ActionMailer mail through the Posthaste transactional
# email API.
#
#   # config/environments/production.rb
#   config.action_mailer.delivery_method = :posthaste
#   config.action_mailer.posthaste_settings = { api_key: ENV['POSTHASTE_API_KEY'] }
#
# That is the whole migration. Every `mail()` call, every view, every
# `deliver_later`, every `assert_emails` in your test suite stays as it is,
# because this registers a delivery method through ActionMailer's own
# `add_delivery_method` rather than replacing anything.
#
# The fields the send API has and ActionMailer has no word for — streams, tags,
# metadata, idempotency keys, stored templates, scheduled sending — are set with
# `X-Posthaste-…` headers on the message, which `mail()` already passes through
# untouched. See the README.

require 'active_support/lazy_load_hooks'

require_relative 'delivery_method'
require_relative 'errors'
require_relative 'http_client'
require_relative 'message_mapper'
require_relative 'redaction'
require_relative 'result'
require_relative 'version'

module Posthaste
  # Register `:posthaste` with ActionMailer.
  #
  # Idempotent, and it has to be: `add_delivery_method` resets
  # `posthaste_settings` to the default options, so calling it a second time
  # after the application has configured its key would silently blank the key.
  # The guard is `respond_to?`, because that accessor is exactly what
  # `add_delivery_method` defines.
  #
  # @return [Boolean] true if this call did the registering
  def self.register_delivery_method!(base = ::ActionMailer::Base)
    return false if base.respond_to?(:posthaste_settings)

    base.add_delivery_method(:posthaste, DeliveryMethod)
    true
  end

  # Add `Mail::Message#posthaste_result`, once Mail is loaded.
  def self.extend_mail_message!(klass = ::Mail::Message)
    return false if klass.include?(MessageExtensions)

    klass.include(MessageExtensions)
    true
  end
end

# The lazy hook, not an eager `require 'action_mailer'`.
#
# `on_load(:action_mailer)` fires when ActionMailer::Base is actually loaded —
# in a Rails app that is during `action_mailer.set_configs`, and in a plain
# script it is the moment somebody requires action_mailer. Requiring
# ActionMailer here instead would drag the whole of ActionPack into the boot of
# an application that has not asked for it yet.
ActiveSupport.on_load(:action_mailer) do
  Posthaste.register_delivery_method!(self)
  Posthaste.extend_mail_message!
end

require_relative 'railtie' if defined?(::Rails::Railtie)
