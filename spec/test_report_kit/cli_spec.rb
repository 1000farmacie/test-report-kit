# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/cli"
require "test_report_kit/parallel_merger"
require "fileutils"
require "json"
require "open3"
require "rake"
require "rbconfig"
require "stringio"
require "tmpdir"

RSpec.describe TestReportKit::CLI do
  cli_result = Struct.new(:status, :stdout, :stderr)

  let(:gem_root) { File.expand_path("../..", __dir__) }
  let(:executable_path) { File.join(gem_root, "exe", "test_report_kit") }
  let(:project_dir) { Dir.mktmpdir("test-report-kit-cli") }

  # Config lookup and the merge glob are both relative to the current directory,
  # so every example runs inside a throwaway project directory.
  around do |example|
    Dir.chdir(project_dir) { example.run }
  ensure
    FileUtils.rm_rf(project_dir)
  end

  define_method(:run_cli) do |*argv|
    original_stdout = $stdout
    original_stderr = $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    status = described_class.start(argv)
    cli_result.new(status, $stdout.string, $stderr.string)
  ensure
    $stdout = original_stdout
    $stderr = original_stderr
  end

  def write_project_file(relative_path, content)
    path = File.join(project_dir, relative_path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def write_config(relative_path, project_name)
    write_project_file(relative_path, <<~RUBY)
      TestReportKit.configure { |config| config.project_name = #{project_name.inspect} }
    RUBY
  end

  def copy_fixture(fixture_name, destination)
    FileUtils.mkdir_p(File.dirname(destination))
    FileUtils.cp(File.join(FIXTURES_PATH, fixture_name), destination)
  end

  describe "run commands" do
    { "full" => :full, "coverage" => :coverage, "profile" => :profile, "generate" => :generate }.each do |command, mode|
      it "dispatches `#{command}` to TestReportKit.run!(mode: #{mode.inspect})" do
        expect(TestReportKit).to receive(:run!).with(mode: mode).and_return(0)

        expect(run_cli(command).status).to eq(0)
      end
    end

    it "propagates a non-zero exit code from run!" do
      allow(TestReportKit).to receive(:run!).and_return(3)

      expect(run_cli("full").status).to eq(3)
    end

    [nil, true, false, "0", 0.0].each do |non_integer|
      it "treats a #{non_integer.inspect} return value from run! as failure" do
        allow(TestReportKit).to receive(:run!).and_return(non_integer)

        expect(run_cli("generate").status).to eq(1)
      end
    end

    it "reports a TestReportKit::Error on stderr and exits 1", :aggregate_failures do
      allow(TestReportKit).to receive(:run!).and_raise(TestReportKit::Error, "Unknown mode: nope")

      result = run_cli("full")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("TestReportKit: Unknown mode: nope")
    end

    it "rejects extra arguments instead of silently ignoring them", :aggregate_failures do
      expect(TestReportKit).not_to receive(:run!)

      result = run_cli("full", "spec/models")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("unexpected argument")
    end
  end

  describe "merge" do
    let(:merger) { instance_double(TestReportKit::ParallelMerger, merge!: nil) }

    it "merges directories matching the default pattern, then generates", :aggregate_failures do
      FileUtils.mkdir_p(%w[test-results-0 test-results-1 unrelated-dir])
      File.write("test-results-readme.txt", "a plain file that matches the pattern")

      expect(TestReportKit::ParallelMerger).to receive(:new)
        .with(artifact_dirs: %w[test-results-0 test-results-1], config: TestReportKit.configuration)
        .and_return(merger).ordered
      expect(merger).to receive(:merge!).ordered
      expect(TestReportKit).to receive(:run!).with(mode: :generate).and_return(0).ordered

      result = run_cli("merge")

      expect(result.status).to eq(0)
      expect(result.stdout).to include("Merging 2 parallel nodes: test-results-0, test-results-1")
    end

    it "uses the pattern given on the command line" do
      FileUtils.mkdir_p(%w[artifacts/test-report-shard-0 artifacts/test-report-shard-1 test-results-0])

      expect(TestReportKit::ParallelMerger).to receive(:new)
        .with(artifact_dirs: %w[artifacts/test-report-shard-0 artifacts/test-report-shard-1],
              config: TestReportKit.configuration)
        .and_return(merger)
      allow(TestReportKit).to receive(:run!).and_return(0)

      expect(run_cli("merge", "artifacts/test-report-shard-*").status).to eq(0)
    end

    it "accepts several patterns, as when the shell expands an unquoted glob" do
      FileUtils.mkdir_p(%w[artifacts/shard-0 artifacts/shard-1])

      expect(TestReportKit::ParallelMerger).to receive(:new)
        .with(artifact_dirs: %w[artifacts/shard-0 artifacts/shard-1], config: TestReportKit.configuration)
        .and_return(merger)
      allow(TestReportKit).to receive(:run!).and_return(0)

      expect(run_cli("merge", "artifacts/shard-0", "artifacts/shard-1", "artifacts/shard-*").status).to eq(0)
    end

    it "propagates the exit code of the generate step" do
      FileUtils.mkdir_p("test-results-0")
      allow(TestReportKit::ParallelMerger).to receive(:new).and_return(merger)
      allow(TestReportKit).to receive(:run!).with(mode: :generate).and_return(1)

      expect(run_cli("merge").status).to eq(1)
    end

    it "treats a non-Integer result of the generate step as failure" do
      FileUtils.mkdir_p("test-results-0")
      allow(TestReportKit::ParallelMerger).to receive(:new).and_return(merger)
      allow(TestReportKit).to receive(:run!).and_return(nil)

      expect(run_cli("merge").status).to eq(1)
    end

    it "fails on stderr without merging when no directory matches", :aggregate_failures do
      File.write("test-results-0", "a file, not a directory")
      expect(TestReportKit::ParallelMerger).not_to receive(:new)
      expect(TestReportKit).not_to receive(:run!)

      result = run_cli("merge")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("TestReportKit: No artifact directories found matching 'test-results-*'")
      expect(result.stdout).to be_empty
    end

    it "names the pattern that matched nothing" do
      result = run_cli("merge", "artifacts/test-report-shard-*")

      expect(result.stderr).to include("No artifact directories found matching 'artifacts/test-report-shard-*'")
    end

    it "takes an argument naming an existing directory literally, glob characters and all", :aggregate_failures do
      FileUtils.mkdir_p(["odd/shard[1]", "odd/shard{2}", "odd/shard1", "odd/shard2"])

      expect(TestReportKit::ParallelMerger).to receive(:new)
        .with(artifact_dirs: ["odd/shard[1]", "odd/shard{2}"], config: TestReportKit.configuration)
        .and_return(merger)
      allow(TestReportKit).to receive(:run!).and_return(0)

      result = run_cli("merge", "odd/shard[1]", "odd/shard{2}")

      expect(result.status).to eq(0)
      expect(result.stdout).to include("Merging 2 parallel nodes: odd/shard[1], odd/shard{2}")
    end

    it "still expands glob characters when no directory has that literal name" do
      FileUtils.mkdir_p(%w[odd/shard1 odd/shard2 odd/shard3])

      expect(TestReportKit::ParallelMerger).to receive(:new)
        .with(artifact_dirs: %w[odd/shard1 odd/shard2], config: TestReportKit.configuration)
        .and_return(merger)
      allow(TestReportKit).to receive(:run!).and_return(0)

      expect(run_cli("merge", "odd/shard[12]").status).to eq(0)
    end

    it "does not swap an empty argument for the default pattern", :aggregate_failures do
      FileUtils.mkdir_p("test-results-0")
      expect(TestReportKit::ParallelMerger).not_to receive(:new)
      expect(TestReportKit).not_to receive(:run!)

      result = run_cli("merge", "")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("TestReportKit: No artifact directories found matching ''")
      expect(result.stderr).not_to include("test-results-*")
    end

    it "ignores an empty argument next to one that matches" do
      FileUtils.mkdir_p(%w[artifacts/shard-0 test-results-0])

      expect(TestReportKit::ParallelMerger).to receive(:new)
        .with(artifact_dirs: %w[artifacts/shard-0], config: TestReportKit.configuration)
        .and_return(merger)
      allow(TestReportKit).to receive(:run!).and_return(0)

      expect(run_cli("merge", "", "artifacts/shard-*").status).to eq(0)
    end

    it "loads the config file before merging" do
      write_config("config/test_report_kit.rb", "configured_before_merge")
      FileUtils.mkdir_p("test-results-0")
      project_name_at_merge = nil
      allow(TestReportKit::ParallelMerger).to receive(:new) do |config:, **|
        project_name_at_merge = config.project_name
        merger
      end
      allow(TestReportKit).to receive(:run!).and_return(0)

      run_cli("merge")

      expect(project_name_at_merge).to eq("configured_before_merge")
    end
  end

  # `bundle exec` works from any subdirectory; the command takes the current
  # directory as the project and would report a green run of nothing.
  describe "running outside the directory of the Gemfile" do
    let(:subdirectory) { File.join(project_dir, "spec") }

    around do |example|
      saved = ENV.fetch("BUNDLE_GEMFILE", nil)
      ENV["BUNDLE_GEMFILE"] = write_project_file("Gemfile", "")
      FileUtils.mkdir_p(subdirectory)
      example.run
    ensure
      saved ? ENV["BUNDLE_GEMFILE"] = saved : ENV.delete("BUNDLE_GEMFILE")
    end

    before { allow(TestReportKit).to receive(:run!).and_return(0) }

    it "prints a non-ASCII directory name as it is", :aggregate_failures do
      nested = File.join(project_dir, "caffè", "app")
      FileUtils.mkdir_p(nested)
      ENV["BUNDLE_GEMFILE"] = write_project_file(File.join("caffè", "Gemfile"), "")

      result = Dir.chdir(nested) { run_cli("generate") }

      expect(result.stderr).to include("caffè")
      expect(result.stderr).not_to include("\uFFFD")
    end

    it "says which directory it takes as the project", :aggregate_failures do
      result = Dir.chdir(subdirectory) { run_cli("generate") }

      expect(result.status).to eq(0)
      expect(result.stderr).to match(/no config file here, and the bundle's Gemfile is in .*The current directory \(.*spec\)/)
    end

    it "says nothing from the Gemfile's directory, or when a config file was found", :aggregate_failures do
      expect(run_cli("generate").stderr).to eq("")

      write_config(File.join("spec", ".test_report_kit.rb"), "nested")
      expect(Dir.chdir(subdirectory) { run_cli("generate") }.stderr).to eq("")
    end
  end

  describe "the rake tasks" do
    around do |example|
      previous_application = Rake.application
      Rake.application = Rake::Application.new
      Rake::Task.define_task(:environment)
      load File.join(gem_root, "lib", "tasks", "test_report_kit.rake")
      example.run
    ensure
      Rake.application = previous_application
    end

    # `rake test_report:full` is what every CI shard runs, and its exit status is
    # what turns the job red.
    { "full" => :full, "coverage" => :coverage, "profile" => :profile, "generate" => :generate }.each do |task, mode|
      it "test_report:#{task} boots the app, runs mode #{mode.inspect} and exits with its status", :aggregate_failures do
        expect(TestReportKit).to receive(:run!).with(mode: mode).and_return(3)

        expect { Rake::Task["test_report:#{task}"].invoke }
          .to raise_error(SystemExit) { |error| expect(error.status).to eq(3) }
        expect(Rake::Task["test_report:#{task}"].prerequisites).to eq(["environment"])
      end
    end
  end

  describe "TestReportKit.merge!" do
    it "is the implementation the rake task uses, so rake and the command cannot drift", :aggregate_failures do
      previous_application = Rake.application
      Rake.application = Rake::Application.new
      Rake::Task.define_task(:environment)
      load File.join(gem_root, "lib", "tasks", "test_report_kit.rake")

      expect(TestReportKit).to receive(:merge!).with("artifacts/shard-*").and_return(7)
      expect { Rake::Task["test_report:merge"].invoke("artifacts/shard-*") }
        .to raise_error(SystemExit) { |error| expect(error.status).to eq(7) }
      expect(Rake::Task["test_report:merge"].prerequisites).to eq(["environment"])
    ensure
      Rake.application = previous_application
    end

    it "falls back to the default pattern when rake passes no argument", :aggregate_failures do
      status = nil

      expect { status = TestReportKit.merge!(nil) }
        .to output(/No artifact directories found matching 'test-results-\*'/).to_stderr
      expect(status).to eq(1)
    end

    it "falls back to the default pattern for an empty list", :aggregate_failures do
      status = nil

      expect { status = TestReportKit.merge!([]) }
        .to output(/No artifact directories found matching 'test-results-\*'/).to_stderr
      expect(status).to eq(1)
    end

    it "keeps an empty pattern from rake as given, as the rake task always did", :aggregate_failures do
      FileUtils.mkdir_p("test-results-0")
      status = nil

      expect { status = TestReportKit.merge!("") }
        .to output(/No artifact directories found matching ''/).to_stderr
      expect(status).to eq(1)
    end
  end

  describe "--help and --version" do
    it "prints the version and exits 0", :aggregate_failures do
      expect(TestReportKit).not_to receive(:run!)

      result = run_cli("--version")

      expect(result.status).to eq(0)
      expect(result.stdout).to eq("test_report_kit #{TestReportKit::VERSION}\n")
    end

    it "prints usage listing every command and exits 0", :aggregate_failures do
      expect(TestReportKit).not_to receive(:run!)

      result = run_cli("--help")

      expect(result.status).to eq(0)
      expect(result.stdout).to include("Usage: test_report_kit")
      %w[full coverage profile generate merge --config --version].each do |word|
        expect(result.stdout).to include(word)
      end
      expect(result.stderr).to be_empty
    end

    it "does not evaluate the config file for --help or --version", :aggregate_failures do
      write_project_file("config/test_report_kit.rb", "raise 'config must not be loaded'\n")

      expect(run_cli("--help").status).to eq(0)
      expect(run_cli("--version").status).to eq(0)
    end
  end

  describe "usage errors" do
    before { allow(TestReportKit).to receive(:run!).and_return(0) }

    it "fails with usage on stderr when no command is given", :aggregate_failures do
      result = run_cli

      expect(result.status).to eq(1)
      expect(result.stderr).to include("Usage: test_report_kit")
      expect(result.stdout).to be_empty
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "fails on an unknown command", :aggregate_failures do
      result = run_cli("explode")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("unknown command 'explode'")
      expect(result.stdout).to be_empty
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "fails on an unknown option", :aggregate_failures do
      result = run_cli("full", "--frobnicate")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("invalid option: --frobnicate")
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "fails when --config is given without a path", :aggregate_failures do
      result = run_cli("full", "--config")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("missing argument: --config")
      expect(TestReportKit).not_to have_received(:run!)
    end
  end

  describe "configuration lookup" do
    before { allow(TestReportKit).to receive(:run!).and_return(0) }

    def configured_project_name(*argv)
      run_cli(*argv)
      TestReportKit.configuration.project_name
    end

    it "uses defaults when no config file exists", :aggregate_failures do
      result = run_cli("generate")

      expect(result.status).to eq(0)
      expect(TestReportKit.configuration.project_name).to be_nil
      expect(TestReportKit.configuration.output_dir).to eq("tmp/test_report")
    end

    it "loads config/test_report_kit.rb" do
      write_config("config/test_report_kit.rb", "from_config_dir")

      expect(configured_project_name("generate")).to eq("from_config_dir")
    end

    it "loads .test_report_kit.rb when config/test_report_kit.rb is absent" do
      write_config(".test_report_kit.rb", "from_dotfile")

      expect(configured_project_name("generate")).to eq("from_dotfile")
    end

    it "prefers config/test_report_kit.rb over .test_report_kit.rb" do
      write_config("config/test_report_kit.rb", "from_config_dir")
      write_config(".test_report_kit.rb", "from_dotfile")

      expect(configured_project_name("generate")).to eq("from_config_dir")
    end

    it "prefers an explicit --config over both default locations" do
      write_config("config/test_report_kit.rb", "from_config_dir")
      write_config(".test_report_kit.rb", "from_dotfile")
      write_config("ci/report_settings.rb", "from_explicit_path")

      expect(configured_project_name("generate", "--config", "ci/report_settings.rb")).to eq("from_explicit_path")
    end

    it "accepts the option before the command, as -c, and as --config=PATH", :aggregate_failures do
      explicit_path = write_config("ci/report_settings.rb", "from_explicit_path")

      expect(configured_project_name("--config", explicit_path, "generate")).to eq("from_explicit_path")
      TestReportKit.reset_configuration!
      expect(configured_project_name("-c", "ci/report_settings.rb", "generate")).to eq("from_explicit_path")
      TestReportKit.reset_configuration!
      expect(configured_project_name("generate", "--config=ci/report_settings.rb")).to eq("from_explicit_path")
    end

    it "applies the config file before the run starts" do
      write_config("config/test_report_kit.rb", "configured_before_run")
      project_name_at_run = nil
      allow(TestReportKit).to receive(:run!) do
        project_name_at_run = TestReportKit.configuration.project_name
        0
      end

      run_cli("full")

      expect(project_name_at_run).to eq("configured_before_run")
    end

    it "says which config file it loaded" do
      write_config(".test_report_kit.rb", "from_dotfile")

      expect(run_cli("generate").stdout).to include("Loaded configuration from .test_report_kit.rb")
    end

    it "fails when the explicit --config path does not exist, without falling back", :aggregate_failures do
      write_config("config/test_report_kit.rb", "from_config_dir")

      result = run_cli("generate", "--config", "missing/settings.rb")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("config file not found: missing/settings.rb")
      expect(TestReportKit.configuration.project_name).to be_nil
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "fails when the explicit --config path is a directory", :aggregate_failures do
      FileUtils.mkdir_p("config")

      result = run_cli("generate", "--config", "config")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("config file not found: config")
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "names the file and line when the config file raises, without a backtrace", :aggregate_failures do
      write_project_file("config/test_report_kit.rb", <<~RUBY)
        TestReportKit.configure do |config|
          config.no_such_setting = true
        end
      RUBY

      result = run_cli("generate")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("TestReportKit: could not load config file config/test_report_kit.rb")
      expect(result.stderr).to include("config/test_report_kit.rb:2")
      expect(result.stderr).to include("NoMethodError")
      expect(result.stderr).to include("no_such_setting")
      expect(result.stderr).not_to match(/^\s+from /)
      expect(result.stderr).not_to include("cli.rb")
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "names the file when the config file has a syntax error", :aggregate_failures do
      write_project_file(".test_report_kit.rb", "TestReportKit.configure do |config|\n")

      result = run_cli("generate")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("TestReportKit: could not load config file .test_report_kit.rb")
      expect(result.stderr).to include("SyntaxError")
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "names the file when the config file requires something unavailable", :aggregate_failures do
      write_project_file("config/test_report_kit.rb", "require 'a_library_that_is_not_installed'\n")

      result = run_cli("generate")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("could not load config file config/test_report_kit.rb")
      expect(result.stderr).to include("LoadError")
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "reports an exception that is not a StandardError in the same one-line form", :aggregate_failures do
      write_project_file("config/test_report_kit.rb", "\nraise Exception, 'not a standard error'\n")

      result = run_cli("generate")

      expect(result.status).to eq(1)
      expect(result.stderr).to include(
        "TestReportKit: could not load config file config/test_report_kit.rb " \
        "(at config/test_report_kit.rb:2): Exception: not a standard error"
      )
      expect(result.stderr).not_to match(/^\s+from /)
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "reports runaway recursion in the config file in the same one-line form", :aggregate_failures do
      write_project_file("config/test_report_kit.rb", <<~RUBY)
        def test_report_kit_spec_runaway = test_report_kit_spec_runaway

        test_report_kit_spec_runaway
      RUBY

      result = run_cli("generate")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("TestReportKit: could not load config file config/test_report_kit.rb")
      expect(result.stderr).to include("SystemStackError")
      expect(result.stderr.lines.size).to eq(1)
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "lets a deliberate `exit` in the config file through" do
      write_project_file("config/test_report_kit.rb", "exit 3\n")

      expect { run_cli("generate") }.to raise_error(SystemExit) { |error| expect(error.status).to eq(3) }
    end

    it "lets an interrupt during config loading through" do
      write_project_file("config/test_report_kit.rb", "raise Interrupt\n")

      expect { run_cli("generate") }.to raise_error(Interrupt)
    end

    # Without a locale Ruby hands non-ASCII arguments over tagged as binary, and
    # mixing those with a UTF-8 error message used to raise inside the reporter.
    it "reports a failing config under a non-ASCII path given as a binary argument", :aggregate_failures do
      write_project_file("cfgé/settings.rb", "raise 'errore di configurazione: é'\n")

      result = run_cli("generate", "--config", "cfgé/settings.rb".b)

      expect(result.status).to eq(1)
      expect(result.stderr.dup.force_encoding("UTF-8")).to include(
        "TestReportKit: could not load config file cfgé/settings.rb " \
        "(at cfgé/settings.rb:1): RuntimeError: errore di configurazione: é"
      )
      expect(TestReportKit).not_to have_received(:run!)
    end

    it "loads a config file under a non-ASCII path given as a binary argument", :aggregate_failures do
      write_config("cfgé/settings.rb", "from_non_ascii_path")

      result = run_cli("generate", "--config", "cfgé/settings.rb".b)

      expect(result.status).to eq(0)
      expect(TestReportKit.configuration.project_name).to eq("from_non_ascii_path")
      expect(result.stdout.dup.force_encoding("UTF-8")).to include("Loaded configuration from cfgé/settings.rb")
    end

    # With a UTF-8 locale the same argument arrives tagged UTF-8 (and invalid),
    # which OptionParser's regexps refuse with an ArgumentError.
    it "takes a path that is tagged UTF-8 but is not", :aggregate_failures do
      latin1_directory = "cfg\xE9".b
      begin
        FileUtils.mkdir_p(latin1_directory)
      rescue SystemCallError
        skip "this filesystem only accepts UTF-8 file names"
      end
      File.write(File.join(latin1_directory, "settings.rb"), "TestReportKit.configure { |c| c.project_name = 'latin' }\n")
      allow(TestReportKit).to receive(:run!).and_return(0)

      result = run_cli("generate", "--config", "#{latin1_directory}/settings.rb".dup.force_encoding(Encoding::UTF_8))

      expect(result.status).to eq(0)
      expect(TestReportKit.configuration.project_name).to eq("latin")
    end

    # Quoted on the command line, "~" reaches the command unexpanded. The file
    # that is checked has to be the file that is loaded.
    it "expands ~ in --config the same way for the check and for the load", :aggregate_failures do
      allow(TestReportKit).to receive(:run!).and_return(0)
      saved_home = ENV.fetch("HOME", nil)
      ENV["HOME"] = project_dir
      write_config("home_settings.rb", "from home")

      expect(run_cli("generate", "--config", "~/home_settings.rb").status).to eq(0)
      expect(TestReportKit.configuration.project_name).to eq("from home")
      expect(run_cli("generate", "--config", "~/missing.rb").stderr).to include("config file not found: ~/missing.rb")
    ensure
      saved_home ? ENV["HOME"] = saved_home : ENV.delete("HOME")
    end

    it "does not raise when neither the path nor the error message is valid UTF-8", :aggregate_failures do
      latin1_directory = "cfg\xE9".b
      begin
        FileUtils.mkdir_p(latin1_directory)
      rescue SystemCallError
        skip "this filesystem only accepts UTF-8 file names"
      end
      File.write(File.join(latin1_directory, "settings.rb"), "raise 'errore: é'\n")

      result = run_cli("generate", "--config", "#{latin1_directory}/settings.rb".b)

      expect(result.status).to eq(1)
      expect(result.stderr.encoding).to eq(Encoding::UTF_8)
      expect(result.stderr).to be_valid_encoding
      expect(result.stderr).to include(
        "could not load config file cfg\uFFFD/settings.rb (at cfg\uFFFD/settings.rb:1): RuntimeError: errore: é"
      )
    end

    it "points at the failing line when the config path goes through a symlink", :aggregate_failures do
      write_project_file("real/settings.rb", "\n\nraise 'broken setting'\n")
      File.symlink("real", "linked")

      result = run_cli("generate", "--config", "linked/settings.rb")

      expect(result.status).to eq(1)
      expect(result.stderr).to include(
        "could not load config file linked/settings.rb (at linked/settings.rb:3): RuntimeError: broken setting"
      )
    end

    it "explains that Rails is not loaded when the config file needs it", :aggregate_failures do
      write_project_file("ci/initializer.rb", <<~RUBY)
        return unless Rails.env.test?

        TestReportKit.configure { |config| config.project_name = "rails_only" }
      RUBY

      result = run_cli("generate", "--config", "ci/initializer.rb")

      expect(result.status).to eq(1)
      expect(result.stderr).to include("could not load config file ci/initializer.rb")
      expect(result.stderr).to include("does not load Rails")
      expect(TestReportKit).not_to have_received(:run!)
    end
  end

  describe "the executable" do
    # A minimal environment: no Bundler, no locale. The command must not need either.
    let(:subprocess_env) { { "PATH" => ENV.fetch("PATH"), "HOME" => project_dir, "LC_ALL" => "C" } }
    let(:output_dir) { File.join(project_dir, "tmp", "test_report") }
    let(:shard_fixtures) do
      {
        "simplecov_resultset.json" => "coverage/.resultset.json",
        "rspec_results.json" => "tmp/test_report/rspec_results.json",
        "factory_prof.json" => "tmp/test_report/factory_prof.json",
        "event_prof.json" => "tmp/test_report/event_prof.json",
        "rspec_dissect.json" => "tmp/test_report/rspec_dissect.json",
        "git_churn.json" => "tmp/test_report/git_churn.json"
      }
    end

    # The command prints UTF-8 whatever the locale; read its output as bytes and
    # tag it, so these examples do not depend on the locale of the spec run either.
    def run_executable(*argv)
      stdout, stderr, status = Open3.capture3(subprocess_env, RbConfig.ruby, executable_path, *argv,
                                              chdir: project_dir, unsetenv_others: true, binmode: true)
      [stdout.force_encoding("UTF-8"), stderr.force_encoding("UTF-8"), status]
    end

    def read_output(filename)
      File.read(File.join(output_dir, filename), encoding: "UTF-8")
    end

    it "is an executable Ruby script that the gemspec ships", :aggregate_failures do
      expect(File.executable?(executable_path)).to be true
      expect(File.read(executable_path, encoding: "UTF-8").lines.first).to eq("#!/usr/bin/env ruby\n")

      executables = Dir.chdir(gem_root) { Gem::Specification.load("test_report_kit.gemspec").executables }
      expect(executables).to eq(["test_report_kit"])
    end

    it "generates the report from existing JSON files without Rails", :aggregate_failures do
      shard_fixtures.each { |fixture, destination| copy_fixture(fixture, File.join(project_dir, destination)) }
      write_project_file("config/test_report_kit.rb", <<~RUBY)
        raise "Rails must not be loaded by the standalone command" if defined?(Rails)

        TestReportKit.configure { |config| config.project_name = "standalone_app" }
      RUBY

      stdout, stderr, status = run_executable("generate")

      expect(status.exitstatus).to eq(0), "stdout:\n#{stdout}\nstderr:\n#{stderr}"
      expect(stdout).to include("Loaded configuration from config/test_report_kit.rb")
      expect(read_output("index.html")).to include("<!DOCTYPE html>").and include("standalone_app")
      expect(JSON.parse(read_output("summary.json"))).to include("coverage_pct", "generated_at")
      expect(read_output("report.md").strip).not_to be_empty
    end

    it "merges shard artifacts and generates the report without Rails", :aggregate_failures do
      %w[0 1].each do |shard|
        shard_fixtures.each do |fixture, destination|
          copy_fixture(fixture, File.join(project_dir, "artifacts", "test-report-shard-#{shard}", destination))
        end
      end
      write_project_file(".test_report_kit.rb", <<~RUBY)
        raise "Rails must not be loaded by the standalone command" if defined?(Rails)

        TestReportKit.configure { |config| config.project_name = "merged_app" }
      RUBY

      stdout, stderr, status = run_executable("merge", "artifacts/test-report-shard-*")

      expect(status.exitstatus).to eq(0), "stdout:\n#{stdout}\nstderr:\n#{stderr}"
      expect(stdout).to include("Merging 2 parallel nodes")
      expect(read_output("index.html")).to include("<!DOCTYPE html>").and include("merged_app")
      expect(JSON.parse(read_output("summary.json"))).to include("coverage_pct")
      expect(read_output("report.md").strip).not_to be_empty
      expect(JSON.parse(read_output("parallel_info.json"))).to include("node_count" => 2)
      merged_resultset = File.read(File.join(project_dir, "coverage", ".resultset.json"), encoding: "UTF-8")
      expect(JSON.parse(merged_resultset).size).to eq(2)
    end

    it "exits 1 with the message on stderr when no shard directory matches", :aggregate_failures do
      stdout, stderr, status = run_executable("merge", "artifacts/test-report-shard-*")

      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("No artifact directories found matching 'artifacts/test-report-shard-*'")
      expect(stdout).to be_empty
    end

    it "exits 1 with a one-line error when the config file is broken", :aggregate_failures do
      write_project_file("config/test_report_kit.rb", "return unless Rails.env.test?\n")

      _stdout, stderr, status = run_executable("generate")

      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("could not load config file config/test_report_kit.rb")
      expect(stderr).not_to match(/^\s+from /)
    end

    it "reports a broken config under a non-ASCII path in one line, with no locale", :aggregate_failures do
      write_project_file("cfgé/settings.rb", "raise 'errore di configurazione: é'\n")

      _stdout, stderr, status = run_executable("generate", "--config", "cfgé/settings.rb")

      expect(status.exitstatus).to eq(1)
      expect(stderr).to eq(
        "TestReportKit: could not load config file cfgé/settings.rb " \
        "(at cfgé/settings.rb:1): RuntimeError: errore di configurazione: é\n"
      )
    end

    it "reports runaway recursion in the config file in one line", :aggregate_failures do
      write_project_file("config/test_report_kit.rb", "def runaway = runaway\nrunaway\n")

      _stdout, stderr, status = run_executable("generate")

      expect(status.exitstatus).to eq(1)
      expect(stderr).to start_with("TestReportKit: could not load config file config/test_report_kit.rb")
      expect(stderr).to include("SystemStackError")
      expect(stderr.lines.size).to eq(1)
    end

    it "merges directories whose names contain glob characters", :aggregate_failures do
      ["shard[1]", "shard{2}"].each do |shard|
        shard_fixtures.each do |fixture, destination|
          copy_fixture(fixture, File.join(project_dir, "odd", shard, destination))
        end
      end

      stdout, stderr, status = run_executable("merge", "odd/shard[1]", "odd/shard{2}")

      expect(status.exitstatus).to eq(0), "stdout:\n#{stdout}\nstderr:\n#{stderr}"
      expect(JSON.parse(read_output("parallel_info.json"))).to include("node_count" => 2)
    end

    it "does not fall back to the default pattern for an empty merge argument", :aggregate_failures do
      FileUtils.mkdir_p(File.join(project_dir, "test-results-0"))

      stdout, stderr, status = run_executable("merge", "")

      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("No artifact directories found matching ''")
      expect(stdout).to be_empty
    end

    it "prints its version", :aggregate_failures do
      stdout, _stderr, status = run_executable("--version")

      expect(status.exitstatus).to eq(0)
      expect(stdout).to eq("test_report_kit #{TestReportKit::VERSION}\n")
    end
  end
end
