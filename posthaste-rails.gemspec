# frozen_string_literal: true

require_relative 'lib/posthaste/version'

Gem::Specification.new do |spec|
  spec.name = 'posthaste-rails'
  spec.version = Posthaste::VERSION
  spec.authors = ['Posthaste']
  spec.email = ['support@posthastemail.dev']

  spec.summary = 'ActionMailer delivery method for the Posthaste transactional email API.'
  spec.description = <<~TEXT.strip
    Send Rails mail through Posthaste by setting one delivery method. Every
    mail() call, view, deliver_later and mailer test stays exactly as it is.
    Maps the whole Mail::Message — HTML and text parts, Cc, Bcc, Reply-To,
    attachments and custom headers — and turns each API refusal into its own
    exception, so a suppressed recipient, an unverified domain and an exhausted
    quota are three different things to rescue.
  TEXT
  spec.homepage = 'https://posthastemail.dev'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.1.0'

  # The source of truth is a private monorepo, so none of these may point at it:
  # a metadata URL that 404s for everybody except its owner is worse than no
  # link. They point at the public mirror instead.
  spec.metadata = {
    'homepage_uri' => 'https://posthastemail.dev',
    'documentation_uri' => 'https://posthastemail.dev/docs',
    'source_code_uri' => 'https://github.com/posthastemail/posthaste-rails',
    'bug_tracker_uri' => 'https://github.com/posthastemail/posthaste-rails/issues',
    'rubygems_mfa_required' => 'true'
  }

  # `Dir[…]` globs relative to the CURRENT WORKING DIRECTORY, not to the
  # gemspec, and a gemspec is very often evaluated from somewhere else —
  # `gemspec path: '…'` in another application's Gemfile does exactly that, and
  # silently produced a gem containing no files at all. `Dir.chdir(__dir__)`
  # pins the globs to this directory wherever the load happens from.
  spec.files = Dir.chdir(__dir__) { Dir['lib/**/*.rb', 'README.md', 'LICENSE'] }
  spec.require_paths = ['lib']

  # ActionMailer is the whole point, and `mail` comes with it. Nothing else:
  # the HTTP is Net::HTTP and the JSON is the stdlib, so this adds no
  # transitive dependency to an application's lockfile.
  #
  # The floor is `add_delivery_method`, which has not changed since Rails 3.
  # The suite is RUN against 7.1 and 8.1; the range is wider than that on the
  # strength of the API being stable, not on the strength of having tested it.
  spec.add_dependency 'actionmailer', '>= 6.1'
end
