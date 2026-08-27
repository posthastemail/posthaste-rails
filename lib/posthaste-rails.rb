# frozen_string_literal: true

# Bundler requires the file named after the gem. This is that file; the code
# lives in `posthaste/actionmailer.rb`, because what it registers is an
# ActionMailer delivery method and the path should say so.
require_relative 'posthaste/actionmailer'
