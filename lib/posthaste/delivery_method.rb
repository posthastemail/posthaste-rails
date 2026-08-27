# frozen_string_literal: true

require_relative 'errors'
require_relative 'http_client'
require_relative 'message_mapper'
require_relative 'redaction'
require_relative 'result'

module Posthaste
  # An ActionMailer delivery method.
  #
  # This is ActionMailer's own contract and nothing more: `add_delivery_method`
  # registers a class, `wrap_delivery_behavior` instantiates it with the
  # settings hash, and `Mail::Message#do_delivery` calls `deliver!(mail)`. That
  # is why `perform_deliveries`, `raise_delivery_errors`, `deliver_later`, the
  # `:test` delivery method, `assert_emails` and every interceptor and observer
  # keep working untouched — none of them are our business, and a hand-rolled
  # sender that bypassed `deliver!` would break all of them.
  class DeliveryMethod
    SETTING_KEYS = %i[
      api_key base_url stream tags metadata open_timeout read_timeout
      max_retries max_retry_delay transport logger on_warning
    ].freeze

    def initialize(settings = {})
      settings = normalize(settings)
      unknown = settings.keys - SETTING_KEYS
      unless unknown.empty?
        raise ConfigurationError.new(
          "unknown posthaste_settings: #{unknown.map(&:inspect).join(', ')}. " \
          "Known settings are: #{SETTING_KEYS.map(&:inspect).join(', ')}.",
          type: 'configuration_error'
        )
      end

      # Held in one place, and never in a hash that some other object's
      # `#inspect` might print.
      @api_key = (settings[:api_key] || ENV['POSTHASTE_API_KEY']).to_s
      if @api_key.empty?
        raise ConfigurationError.new(
          'no Posthaste API key. Set `config.action_mailer.posthaste_settings = ' \
          '{ api_key: … }` or the POSTHASTE_API_KEY environment variable.',
          type: 'configuration_error'
        )
      end

      @logger = settings[:logger]
      @on_warning = settings[:on_warning]
      @defaults = {
        stream: settings[:stream],
        tags: settings[:tags],
        metadata: settings[:metadata]
      }.compact

      @client = HttpClient.new(
        api_key: @api_key,
        base_url: settings[:base_url] || DEFAULT_BASE_URL,
        transport: settings[:transport],
        max_retries: settings.fetch(:max_retries, HttpClient::DEFAULT_MAX_RETRIES),
        max_retry_delay: settings.fetch(:max_retry_delay, HttpClient::DEFAULT_MAX_RETRY_DELAY),
        open_timeout: settings.fetch(:open_timeout, 10),
        read_timeout: settings.fetch(:read_timeout, 30)
      )
    end

    # ActionMailer's delivery-method contract. Returns the Result, and attaches
    # it to the message, because `deliver_now` hands the caller back the
    # `Mail::Message` and not this return value.
    def deliver!(mail)
      payload, warnings = MessageMapper.new(@defaults).call(mail)
      warnings.each { |warning| report(warning) }

      body = @client.send_email(payload, idempotent: payload.key?(:idempotencyKey))
      result = Result.new(body, mapping_warnings: warnings)
      mail.instance_variable_set(:@posthaste_result, result)
      result
    end

    # `settings` is exposed by ActionMailer as `posthaste_settings`, which means
    # the key is reachable from `Rails.application.config` whatever this gem
    # does. What this gem can control is that IT never prints it — and the
    # default `#inspect` prints every instance variable, which is how a key
    # reaches an error reporter without anybody having logged it.
    def inspect
      "#<Posthaste::DeliveryMethod api_key=#{Redaction.describe_key(@api_key).inspect} " \
        "client=#{@client.inspect}>"
    end
    alias to_s inspect

    private

    def report(warning)
      @on_warning&.call(warning)
      # `warn` on a Logger is deprecated in neither Rails nor Ruby; a warning
      # here is a mapping change the application should know about but that
      # does not stop the send.
      @logger&.warn("[posthaste] #{warning}")
    end

    def normalize(settings)
      return {} if settings.nil?

      settings.to_h.each_with_object({}) { |(k, v), out| out[k.to_sym] = v }
    end
  end
end
