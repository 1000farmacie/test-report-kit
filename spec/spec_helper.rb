# frozen_string_literal: true

require "test_report_kit"

RSpec.configure do |config|
  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end

  config.shared_context_metadata_behavior = :apply_to_host_groups
  config.order = :random
  Kernel.srand config.seed

  config.before(:each) do
    TestReportKit.reset_configuration!
  end

  # The gem reads these from the environment. A CI job that runs this suite may
  # well have them set (the README tells users to), and no example should pass
  # or fail because of it; examples that need one set it themselves.
  config.around(:each) do |example|
    saved = ENV.to_h.select { |name, _value| name.start_with?("TEST_REPORT_") }
    saved.each_key { |name| ENV.delete(name) }
    example.run
  ensure
    ENV.keys.select { |name| name.start_with?("TEST_REPORT_") }.each { |name| ENV.delete(name) }
    saved.each { |name, value| ENV[name] = value }
  end
end

FIXTURES_PATH = File.expand_path("fixtures", __dir__)
