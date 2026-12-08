# frozen_string_literal: true

require "optparse"
require_relative "../test_report_kit"

module TestReportKit
  # Rails-free entry point behind the `test_report_kit` executable.
  #
  # The rake tasks depend on `:environment`, so they boot the host application
  # (and whatever its initializers connect to) before doing anything. None of
  # that is needed to run RSpec in a subprocess or to merge JSON files, so this
  # class does the same work from a plain Ruby process and takes its settings
  # from a plain Ruby file instead of a Rails initializer.
  class CLI
    # Raised for anything the user can fix from the command line. Reported as a
    # single line on stderr; never shown as a backtrace.
    class UsageError < TestReportKit::Error; end

    RUN_MODES = {
      "full" => :full,
      "coverage" => :coverage,
      "profile" => :profile,
      "generate" => :generate
    }.freeze

    # Looked up relative to the current directory, first match wins.
    CONFIG_CANDIDATES = ["config/test_report_kit.rb", ".test_report_kit.rb"].freeze

    RAILS_HINT = "TestReportKit: the standalone command does not load Rails. Keep this file to a plain " \
                 "`TestReportKit.configure { |config| ... }` block (a Rails initializer can `load` it)."
    private_constant :RAILS_HINT

    # @return [Integer] the process exit status
    def self.start(argv = ARGV)
      new(argv).run
    end

    def initialize(argv)
      @argv = argv.map { |argument| utf8_argument(argument) }
      @config_path = nil
      @action = nil
    end

    def run
      # `permute` rather than `parse`: options may come before or after the command
      # even when POSIXLY_CORRECT is set in the environment.
      arguments = option_parser.permute(@argv)
      return @action.call if @action

      command = arguments.shift
      return usage_failure("no command given") if command.nil?

      if RUN_MODES.key?(command)
        raise UsageError, "unexpected argument for '#{command}': #{arguments.join(' ')}" unless arguments.empty?

        load_configuration
        exit_status(TestReportKit.run!(mode: RUN_MODES.fetch(command)))
      elsif command == "merge"
        load_configuration
        exit_status(TestReportKit.merge!(arguments))
      else
        usage_failure("unknown command '#{command}'")
      end
    rescue OptionParser::ParseError => e
      usage_failure(e.message)
    rescue TestReportKit::Error => e
      warn "TestReportKit: #{e.message}"
      1
    end

    private

    def option_parser
      @option_parser ||= OptionParser.new do |parser|
        parser.banner = <<~BANNER
          Usage: test_report_kit COMMAND [options]

          Commands:
              full              Run RSpec with coverage + profiling, then generate the report
              coverage          Run RSpec with coverage only, then generate the report
              profile           Run RSpec with profiling only, then generate the report
              generate          Re-generate the report from existing JSON files (no test run)
              merge [PATTERN]   Merge parallel CI artifact directories matching PATTERN
                                (default: "#{TestReportKit::DEFAULT_MERGE_PATTERN}"), then generate the report

          Options:
        BANNER

        parser.on("-c", "--config PATH", "Ruby file that calls TestReportKit.configure",
                  "(default: first of #{CONFIG_CANDIDATES.join(', ')})") do |path|
          @config_path = path
        end
        parser.on("-v", "--version", "Print the version and exit") do
          @action ||= -> { print_and_succeed("test_report_kit #{TestReportKit::VERSION}") }
        end
        parser.on("-h", "--help", "Print this help and exit") do
          @action ||= -> { print_and_succeed(parser.help) }
        end
      end
    end

    def print_and_succeed(text)
      puts text
      0
    end

    def usage_failure(message)
      warn "TestReportKit: #{message}"
      warn option_parser.help
      1
    end

    # The gem's contract is "an Integer exit status". Anything else means the run
    # did not report success, so it must not be turned into exit 0 (which is what
    # `exit(true)` would do) or into a TypeError (`exit(nil)`).
    def exit_status(result)
      result.is_a?(Integer) ? result : 1
    end

    def load_configuration
      path = resolve_config_path
      return note_working_directory unless path

      evaluate_config_file(path)
      puts "TestReportKit: Loaded configuration from #{path}"
    end

    # `bundle exec` finds the Gemfile from any subdirectory, and rake changes to
    # the Rakefile's directory -- this command does not move. Started one level
    # too deep it finds no config file and no specs, and reports a green run of
    # nothing. It cannot know the directory is wrong (a Gemfile above the project
    # is a legitimate layout), so it says what it is doing.
    def note_working_directory
      gemfile = ENV["BUNDLE_GEMFILE"].to_s
      return if gemfile.empty?

      bundle_root = File.dirname(absolute_path(gemfile))
      return if !File.directory?(bundle_root) || File.identical?(bundle_root, Dir.pwd)

      warn "TestReportKit: no config file here, and the bundle's Gemfile is in #{printable(bundle_root)}. " \
           "The current directory (#{printable(Dir.pwd)}) is taken as the project: config file, spec paths " \
           "and output are relative to it. Run the command from the project root if that is not what you meant."
    end

    # Whatever the file raises is reported as one line naming the file, never as
    # a raw backtrace. That has to include what is not a StandardError: a
    # SyntaxError or LoadError, a SystemStackError from accidental recursion, a
    # bare `raise Exception`. Only a deliberate `exit` and signals (Ctrl-C) keep
    # their usual meaning.
    def evaluate_config_file(path)
      load absolute_path(path)
    rescue SystemExit, SignalException
      raise
    rescue Exception => e # rubocop:disable Lint/RescueException
      raise UsageError, config_failure_message(path, e)
    end

    def resolve_config_path
      if @config_path
        # Checked under the path that is loaded: a quoted "~/x.rb" is expanded by
        # File.expand_path, not by the shell.
        raise UsageError, "config file not found: #{printable(@config_path)}" unless File.file?(absolute_path(@config_path))

        @config_path
      else
        CONFIG_CANDIDATES.find { |candidate| File.file?(candidate) }
      end
    end

    # Every piece is made printable first: the path comes from the command line
    # and the message from arbitrary code, so neither is guaranteed to be UTF-8,
    # and combining strings of incompatible encodings would raise from here.
    def config_failure_message(path, error)
      shown_path = printable(path)
      detail = printable("#{error.class}: #{printable(error.message).strip}")
      line = config_error_line(path, error)
      location = line && "#{shown_path}:#{line}"
      message = "could not load config file #{shown_path}"
      message += " (at #{location})" if location && !detail.include?(location)
      message += ": #{detail}"
      message += "\n#{RAILS_HINT}" if error.is_a?(NameError) && error.name == :Rails
      message
    end

    # Expanded byte-wise: the path is whatever the command line held and the
    # directory whatever the file system says, and File.expand_path refuses to
    # combine two strings whose encodings differ once either has a non-ASCII byte.
    def absolute_path(path)
      File.expand_path(path.to_s.b, Dir.pwd.b)
    end

    # Line of the config file the error came from, so the message points at the
    # line to fix. Ruby reports the frame under the file's real path (symlinks
    # resolved) and in the filesystem encoding, hence the byte-wise comparison
    # against both spellings.
    def config_error_line(path, error)
      absolute = absolute_path(path)
      candidates = [absolute, File.realpath(absolute)].map(&:b)
      frame = Array(error.backtrace_locations).find do |location|
        candidates.include?(location.absolute_path.to_s.b)
      end
      frame&.lineno
    rescue SystemCallError, EncodingError
      nil # the line is a nicety; a path Ruby cannot expand must not hide the real error
    end

    # Without a locale (`LC_ALL=C`, bare CI containers) Ruby tags non-ASCII
    # command-line arguments as binary, although the bytes are UTF-8 on any
    # current system. Left like that they cannot be combined with other text.
    # Only the tag changes, never the bytes, so file lookups are unaffected.
    #
    # With a UTF-8 locale an argument that is not valid UTF-8 (a Latin-1 file
    # name) arrives tagged UTF-8 all the same, and OptionParser raises on it. It
    # is handed on as binary, the shape the rest of this class already handles.
    def utf8_argument(argument)
      return argument.b unless argument.valid_encoding?
      return argument unless [Encoding::BINARY, Encoding::US_ASCII].include?(argument.encoding)

      retagged = argument.dup.force_encoding(Encoding::UTF_8)
      retagged.valid_encoding? ? retagged : argument
    end

    # Valid UTF-8 for display only; undecodable bytes become U+FFFD.
    def printable(text)
      text = text.to_s
      return text.scrub if text.encoding == Encoding::UTF_8
      # Bytes without an encoding are UTF-8 on any current system; transcoding
      # them would turn every non-ASCII character into U+FFFD.
      return text.dup.force_encoding(Encoding::UTF_8).scrub if [Encoding::BINARY, Encoding::US_ASCII].include?(text.encoding)

      text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    rescue EncodingError
      text.dup.force_encoding(Encoding::UTF_8).scrub
    end
  end
end
