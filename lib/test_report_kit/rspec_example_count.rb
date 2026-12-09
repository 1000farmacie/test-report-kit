# frozen_string_literal: true

# Loaded by the RSpec child process (`--require`, see Runner#rspec_invocation),
# never by the gem itself: it must not need anything but RSpec.
#
# It writes down how many examples RSpec is about to run. RSpec's own results
# only list the examples that started, so without this number a run that an
# `exit` in a hook (or an interrupt) ended early looks the same as a short suite.
#
# Written twice on purpose. First before any other before(:suite) hook, so a
# hook that exits still leaves a number behind. Then again when the first
# example group starts, because a before(:suite) hook may narrow the run
# (test-prof's SAMPLE does): the second number is the one that counts. It is
# taken over the groups that existed at the first write: RSpec has settled on
# its list by then, and a group a suite hook defines later may not be run.
count_file = ENV["TEST_REPORT_KIT_EXAMPLE_COUNT_FILE"]

if count_file && !count_file.empty? && defined?(RSpec) && RSpec.respond_to?(:configure)
  groups = nil
  write_count = proc do
    begin
      groups ||= RSpec.world.example_groups.dup
      File.write(count_file, RSpec.world.example_count(groups).to_s)
    rescue StandardError
      nil
    end
  end

  listener = Object.new
  listener.define_singleton_method(:example_group_started) do |_notification|
    next if @written

    @written = true
    write_count.call
  end

  # The reporter is only asked for inside the hook, once RSpec has read its
  # options and set up its formatters: nothing here may change what it prints.
  RSpec.configure do |config|
    config.prepend_before(:suite) do
      write_count.call
      begin
        RSpec.configuration.reporter.register_listener(listener, :example_group_started)
      rescue StandardError
        nil
      end
    end
  end
end
