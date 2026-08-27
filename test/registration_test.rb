# frozen_string_literal: true

require 'test_helper'

# How the delivery method gets registered, which is the part that decides
# whether `config.action_mailer.delivery_method = :posthaste` works at all.
class RegistrationTest < Minitest::Test
  def test_registration_is_idempotent
    # `add_delivery_method` RESETS `posthaste_settings` to its default options,
    # so a second call after the application has configured its key would
    # silently blank the key. The guard is `respond_to?`, because that accessor
    # is exactly what `add_delivery_method` defines.
    ActionMailer::Base.posthaste_settings = { api_key: Posthaste::TestSupport::API_KEY }

    refute Posthaste.register_delivery_method!,
           'a second registration must be a no-op, not a re-registration'
    assert_equal Posthaste::TestSupport::API_KEY,
                 ActionMailer::Base.posthaste_settings[:api_key]
  end

  def test_registering_on_a_fresh_base_defines_the_settings_accessor
    fresh = Class.new(ActionMailer::Base) do
      # A stand-in for an ActionMailer::Base that has not seen this gem yet.
      singleton_class.undef_method(:posthaste_settings) if respond_to?(:posthaste_settings)
      singleton_class.undef_method(:posthaste_settings=) if respond_to?(:posthaste_settings=)
    end

    assert Posthaste.register_delivery_method!(fresh)
    assert fresh.respond_to?(:posthaste_settings)
    assert_includes fresh.delivery_methods.keys, :posthaste
  end

  def test_it_registers_without_a_rails_application
    # `ActiveSupport.on_load(:action_mailer)` is what does this, and it fires in
    # a plain script exactly as it does under Rails. There is no Rails app in
    # this process at all.
    refute defined?(::Rails::Application),
           'this suite must prove registration works outside a Rails application'
    assert_includes ActionMailer::Base.delivery_methods.keys, :posthaste
  end

  def test_the_railtie_is_only_loaded_under_rails
    refute defined?(Posthaste::Railtie),
           'requiring rails/railtie in a non-Rails process would be a needless dependency'
  end

  def test_mail_message_gained_exactly_one_method
    added = Posthaste::MessageExtensions.instance_methods

    assert_equal [:posthaste_result], added
    assert Mail::Message.include?(Posthaste::MessageExtensions)
    assert_nil Mail.new.posthaste_result,
               'a message delivered any other way must be unaffected'
  end
end
