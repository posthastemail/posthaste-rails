# frozen_string_literal: true

require 'test_helper'
require 'rubygems'
require 'tmpdir'

# The gemspec is only exercised at publish time, which is the worst moment to
# find out it is wrong.
class PackagingTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def spec
    @spec ||= Gem::Specification.load(File.join(ROOT, 'posthaste-rails.gemspec'))
  end

  def test_the_gemspec_loads_and_is_valid
    refute_nil spec
    assert spec.validate(false)
  end

  def test_the_file_list_does_not_depend_on_the_working_directory
    # `Dir[…]` globs relative to the CWD, not to the gemspec. A gemspec is very
    # often evaluated from somewhere else — `gemspec path: '…'` in another
    # application's Gemfile does exactly that — and the first version of this
    # file silently produced a gem containing NO FILES when loaded that way.
    files = Dir.chdir(Dir.tmpdir) do
      Gem::Specification.load(File.join(ROOT, 'posthaste-rails.gemspec')).files
    end

    assert_includes files, 'lib/posthaste-rails.rb'
    assert_includes files, 'README.md'
  end

  def test_the_gem_is_named_for_what_it_is
    assert_equal 'posthaste-rails', spec.name
    assert_equal Posthaste::VERSION, spec.version.to_s
  end

  def test_bundler_can_require_the_gem_by_name
    # `gem 'posthaste-rails'` requires `posthaste-rails`, so that file has to
    # exist in lib/ or the gem does nothing at all when added to a Gemfile.
    assert_includes spec.files, 'lib/posthaste-rails.rb'
    assert_path_exists File.join(ROOT, 'lib/posthaste-rails.rb')
  end

  def test_no_metadata_url_points_at_the_private_monorepo
    # A metadata URL that 404s for everybody except its owner is worse than no
    # link at all. The source of truth is a private repo; these point at the
    # public mirror.
    urls = spec.metadata.values.grep(%r{\Ahttps?://}) + [spec.homepage]

    urls.each do |url|
      refute_match(/hardil-bitdecentro/, url, "#{url} points at the private monorepo")
    end
    assert_equal 'https://github.com/posthastemail/posthaste-rails',
                 spec.metadata['source_code_uri']
    assert_equal 'https://posthastemail.dev', spec.homepage
  end

  def test_it_depends_on_actionmailer_and_nothing_else
    # The HTTP is Net::HTTP and the JSON is the stdlib, deliberately: a mail
    # adapter that drags in an HTTP client is a version conflict waiting to
    # happen in somebody else's application.
    assert_equal %w[actionmailer], spec.runtime_dependencies.map(&:name)
  end

  def test_every_lib_file_is_packaged
    on_disk = Dir[File.join(ROOT, 'lib/**/*.rb')].map { |p| p.delete_prefix("#{ROOT}/") }.sort

    assert_equal on_disk, spec.files.grep(%r{\Alib/}).sort
  end

  def test_the_readme_ships_with_the_gem
    assert_includes spec.files, 'README.md'
    assert_path_exists File.join(ROOT, 'README.md')
  end

  def test_no_test_or_fixture_is_packaged
    # Test fixtures include mailers and addresses; none of it belongs in a
    # published artifact.
    assert_empty spec.files.grep(%r{\Atest/})
  end

  def test_the_version_is_stated_once
    # The gemspec reads it from lib/posthaste/version.rb rather than restating
    # it. A version stated twice disagrees with itself the first time somebody
    # bumps one of them.
    source = File.read(File.join(ROOT, 'posthaste-rails.gemspec'))
    assert_match(/spec\.version\s*=\s*Posthaste::VERSION/, source)
  end
end
