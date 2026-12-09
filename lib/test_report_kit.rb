# frozen_string_literal: true

require_relative "test_report_kit/version"
require_relative "test_report_kit/configuration"

module TestReportKit
  class Error < StandardError; end

  # Artifact directory glob used by `rake test_report:merge` and
  # `test_report_kit merge` when no pattern is given.
  DEFAULT_MERGE_PATTERN = "test-results-*"

  class << self
    attr_writer :configuration

    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield(configuration)
    end

    def reset_configuration!
      @configuration = Configuration.new
    end

    def run!(mode: :full)
      require_relative "test_report_kit/runner"
      Runner.new(configuration, mode: mode).run!
    end

    # Merges the artifact directories of parallel CI nodes into `output_dir`, then
    # generates the report from the merged data. This is the single implementation
    # behind both `rake test_report:merge[pattern]` and `test_report_kit merge`.
    #
    # `patterns` is one glob or a list of globs / directory names (a list is what
    # the command receives when the shell expands an unquoted glob itself). The
    # default pattern applies only when no pattern is given at all: an empty
    # string is a pattern that matches nothing, not a request for the default.
    # Returns the exit status: 1 when nothing matched, else whatever run! returns.
    def merge!(patterns = nil)
      require_relative "test_report_kit/parallel_merger"

      patterns = Array(patterns).map(&:to_s)
      patterns = [DEFAULT_MERGE_PATTERN] if patterns.empty?
      dirs = patterns.flat_map { |pattern| artifact_dirs_matching(pattern) }
                     .uniq { |path| File.expand_path(path) }

      if dirs.empty?
        warn "TestReportKit: No artifact directories found matching '#{patterns.join(' ')}'"
        return 1
      end

      puts "TestReportKit: Merging #{dirs.size} parallel nodes: #{dirs.join(', ')}"
      ParallelMerger.new(artifact_dirs: dirs, config: configuration).merge!

      run!(mode: :generate)
    end

    private

    # A pattern that names an existing directory is that directory, whatever
    # characters its name contains — `shard[1]` handed over by the shell must not
    # be re-read as a glob that matches `shard1`. Anything else is a glob.
    def artifact_dirs_matching(pattern)
      return [pattern] if File.directory?(pattern)

      Dir.glob(pattern).select { |path| File.directory?(path) }
    end
  end
end

require_relative "test_report_kit/railtie" if defined?(Rails::Railtie)
