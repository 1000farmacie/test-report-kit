# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/runner"
require "tmpdir"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "stringio"

RSpec.describe TestReportKit::Runner do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) do
    TestReportKit.configure do |c|
      c.project_root = tmpdir
      c.output_dir = File.join(tmpdir, "tmp/test_report")
    end
    TestReportKit.configuration
  end

  after { FileUtils.rm_rf(tmpdir) }

  describe "#run! with :generate mode" do
    let(:runner) { described_class.new(config, mode: :generate) }

    before do
      # Set up fixture data in the expected locations
      output_dir = config.output_dir
      FileUtils.mkdir_p(output_dir)
      FileUtils.mkdir_p(File.join(tmpdir, "coverage"))

      FileUtils.cp(File.join(FIXTURES_PATH, "simplecov_resultset.json"),
                    File.join(tmpdir, "coverage/.resultset.json"))
      FileUtils.cp(File.join(FIXTURES_PATH, "rspec_results.json"),
                    File.join(output_dir, "rspec_results.json"))
      FileUtils.cp(File.join(FIXTURES_PATH, "factory_prof.json"),
                    File.join(output_dir, "factory_prof.json"))
      FileUtils.cp(File.join(FIXTURES_PATH, "event_prof.json"),
                    File.join(output_dir, "event_prof.json"))
      FileUtils.cp(File.join(FIXTURES_PATH, "rspec_dissect.json"),
                    File.join(output_dir, "rspec_dissect.json"))
      FileUtils.cp(File.join(FIXTURES_PATH, "git_churn.json"),
                    File.join(output_dir, "git_churn.json"))
    end

    it "generates report from existing files" do
      exit_code = runner.run!
      expect(exit_code).to eq(0)
      expect(File.exist?(File.join(config.output_dir, "index.html"))).to be true
      expect(File.exist?(File.join(config.output_dir, "summary.json"))).to be true
    end

    it "produces valid HTML" do
      runner.run!
      html = File.read(File.join(config.output_dir, "index.html"))
      expect(html).to include("<!DOCTYPE html>")
      expect(html).to include("Diff Coverage")
      expect(html).to include("Coverage")
    end

    it "produces valid summary JSON" do
      runner.run!
      summary = JSON.parse(File.read(File.join(config.output_dir, "summary.json")))
      expect(summary).to have_key("coverage_pct")
      expect(summary).to have_key("diff_coverage_pct")
      expect(summary).to have_key("generated_at")
    end
  end

  describe "#run! with unknown mode" do
    it "raises an error" do
      runner = described_class.new(config, mode: :unknown)
      expect { runner.run! }.to raise_error(TestReportKit::Error, /Unknown mode/)
    end
  end

  describe "split_profiler_output" do
    let(:runner) { described_class.new(config, mode: :generate) }

    it "extracts EventProf section from log" do
      log_path = File.join(tmpdir, "test_output.log")
      FileUtils.mkdir_p(config.output_dir)
      File.write(log_path, <<~LOG)
        Running tests...
        ..........

        EventProf results for sql.active_record

        Total time: 00:15.234 of 01:30.000 (16.93%)
        Total events: 4567

        Finished in 90 seconds
      LOG

      runner.send(:split_profiler_output, log_path)
      output = File.join(config.output_dir, "event_prof_output.txt")
      expect(File.exist?(output)).to be true
      expect(File.read(output)).to include("EventProf results")
    end

    it "splits sections when test-prof prefixes them with [TEST PROF INFO]" do
      log_path = File.join(tmpdir, "test_output.log")
      FileUtils.mkdir_p(config.output_dir)
      File.write(log_path, <<~LOG)
        Running tests...
        ..........

        [TEST PROF INFO] RSpecDissect report

        Total time: 00:19.899

        Total `let` time: 00:15.935
        Total `before(:each)` time: 00:06.058

        Top 5 slowest suites (by `let` time):

        CartSerializer (./spec/serializers/cart_serializer_spec.rb:3) - 00:09.380 of 00:09.640 (55)

        [TEST PROF INFO] EventProf results for factory.create

        Total time: 00:10.744 of 00:21.617 (49.71%)
        Total events: 861

        Top 5 slowest suites (by time):

        CartSerializer (./spec/serializers/cart_serializer_spec.rb:3) - 00:05.319 (495 / 55) of 00:09.946 (53.49%)

        Finished in 21.86 seconds
      LOG

      runner.send(:split_profiler_output, log_path)
      dissect = File.read(File.join(config.output_dir, "rspec_dissect_output.txt"))
      event_prof = File.read(File.join(config.output_dir, "event_prof_output.txt"))

      expect(dissect).to include("RSpecDissect report")
      expect(dissect).not_to include("EventProf results")
      expect(event_prof).to include("EventProf results for factory.create")
      expect(event_prof).not_to include("Finished in 21.86")
    end
  end

  describe "parse_event_prof_text" do
    let(:runner) { described_class.new(config, mode: :generate) }

    it "parses suites without bleeding the header into the first capture" do
      FileUtils.mkdir_p(config.output_dir)
      text_path = File.join(config.output_dir, "event_prof_output.txt")
      File.write(text_path, <<~TEXT)
        EventProf results for factory.create

        Total time: 00:10.744 of 00:21.617 (49.71%)
        Total events: 861

        Top 5 slowest suites (by time):

        CartSerializer (./spec/serializers/cart_serializer_spec.rb:3) - 00:05.319 (495 / 55) of 00:09.946 (53.49%)
        OrderSerializer (./spec/serializers/order_serializer_spec.rb:3) - 00:00.599 (53 / 18) of 00:01.243 (48.20%)
      TEXT

      runner.send(:parse_event_prof_text, text_path)
      result = JSON.parse(File.read(File.join(config.output_dir, "event_prof.json")))

      expect(result["event"]).to eq("factory.create")
      expect(result["total_events"]).to eq(861)
      expect(result["suites"].size).to eq(2)
      expect(result["suites"].first).to include(
        "description" => "CartSerializer",
        "location" => "./spec/serializers/cart_serializer_spec.rb:3",
        "event_count" => 495,
        "example_count" => 55
      )
      expect(result["suites"].first["description"]).not_to include("EventProf results")
    end
  end

  # `RSpec.describe "Orders (admin)"`: the description has parentheses of its own,
  # before the ones test-prof puts around the location.
  describe "a suite whose description contains parentheses" do
    let(:runner) { described_class.new(config, mode: :generate) }
    let(:location) { "./spec/requests/orders_spec.rb:3" }

    def parsed(parser, input_name, output_name, text)
      FileUtils.mkdir_p(config.output_dir)
      text_path = File.join(config.output_dir, input_name)
      File.write(text_path, text, encoding: "UTF-8")
      capture_io { runner.send(parser, text_path) }
      read_json(File.join(config.output_dir, output_name))["suites"].map { |suite| suite.slice("description", "location") }
    end

    it "is kept by all three parsers", :aggregate_failures do
      expected = [{ "description" => "Orders (admin)", "location" => location }]

      expect(parsed(:parse_event_prof_text, "event_prof_output.txt", "event_prof.json", <<~TEXT)).to eq(expected)
        EventProf results for factory.create

        Total time: 00:10.744 of 00:21.617 (49.71%)
        Total events: 861

        Orders (admin) (#{location}) - 00:05.319 (495 / 55) of 00:09.946 (53.49%)
      TEXT
      expect(parsed(:parse_rspec_dissect_text, "rspec_dissect_output.txt", "rspec_dissect.json", <<~TEXT)).to eq(expected)
        Total time: 00:03.000

        Orders (admin) (#{location}) \u2013 00:02.500 of 00:03.000 / 5 (before: 00:02.000, before let: 00:01.000, lazy let: 00:00.500)
      TEXT
      expect(parsed(:parse_rspec_dissect_text, "rspec_dissect_output.txt", "rspec_dissect.json", <<~TEXT)).to eq(expected)
        Total time: 00:19.899

        Top 5 slowest suites (by `let` time):

        Orders (admin) (#{location}) - 00:09.380 of 00:09.640 (55)
      TEXT
    end
  end

  describe "parse_rspec_dissect_text" do
    let(:runner) { described_class.new(config, mode: :generate) }

    # Captured from a real run with test-prof 1.6.3 (bold codes and `let` lines included).
    it "parses the split layout of test-prof 1.5+ (setup of total / count, with the parts)", :aggregate_failures do
      FileUtils.mkdir_p(config.output_dir)
      text_path = File.join(config.output_dir, "rspec_dissect_output.txt")
      File.write(text_path, <<~TEXT, encoding: "UTF-8")
        [TEST PROF INFO] RSpecDissect report

        Total time: 00:00.052
        Total setup time: 00:00.029


        Top 5 slowest suites by setup time:

        service (./spec/services/svc_spec.rb:1) \u2013 \e[1m00:00.019\e[22m of 00:00.041 / 2 (before: 00:00.019, before let: 00:00.019, lazy let: 00:00.000)
         \u21B3 users \u2013 00:00.019 (2)

        Price (./spec/models/price_spec.rb:3) \u2013 \e[1m00:00.090\e[22m of 00:00.122 / 2 (before: 00:00.040, before let: 00:00.000, lazy let: 00:00.050)
         \u21B3 price \u2013 00:00.050 (1)
      TEXT

      runner.send(:parse_rspec_dissect_text, text_path)
      result = JSON.parse(File.read(File.join(config.output_dir, "rspec_dissect.json"), encoding: "UTF-8"))

      expect(result["total_time"]).to eq("00:00.052")
      expect(result["suites"].map { |suite| suite["description"] }).to eq(%w[service Price])

      # Hook time excludes the lets evaluated inside hooks; let time is all let time.
      expect(result["suites"].last).to eq(
        "description" => "Price", "location" => "./spec/models/price_spec.rb:3",
        "total_time" => "00:00.122", "example_count" => 2,
        "before_time" => "00:00.040", "let_time" => "00:00.050", "example_time" => "00:00.032",
        "before_pct" => 32.8, "let_pct" => 41.0, "example_pct" => 26.2
      )
      expect(result["suites"].first).to include(
        "before_time" => "00:00.000", "let_time" => "00:00.019", "example_time" => "00:00.022"
      )
    end

    it "parses the older two-list layout (one figure per line, count in brackets)" do
      FileUtils.mkdir_p(config.output_dir)
      text_path = File.join(config.output_dir, "rspec_dissect_output.txt")
      File.write(text_path, <<~TEXT)
        RSpecDissect report

        Total time: 00:19.899

        Total `let` time: 00:15.935
        Total `before(:each)` time: 00:06.058

        Top 5 slowest suites (by `let` time):

        CartSerializer (./spec/serializers/cart_serializer_spec.rb:3) - 00:09.380 of 00:09.640 (55)
        OrderSerializer (./spec/serializers/order_serializer_spec.rb:3) - 00:01.069 of 00:01.147 (18)

        Top 5 slowest suites (by `before(:each)` time):

        CategoryPageSerializer (./spec/serializers/category_page_serializer_spec.rb:3) - 00:01.887 of 00:02.045 (4)
        CartSerializer (./spec/serializers/cart_serializer_spec.rb:3) - 00:01.437 of 00:09.640 (55)
      TEXT

      runner.send(:parse_rspec_dissect_text, text_path)
      result = JSON.parse(File.read(File.join(config.output_dir, "rspec_dissect.json")))

      expect(result["total_time"]).to eq("00:19.899")
      expect(result["suites"].size).to eq(3)

      cart = result["suites"].find { |s| s["description"] == "CartSerializer" }
      expect(cart).to include(
        "location" => "./spec/serializers/cart_serializer_spec.rb:3",
        "total_time" => "00:09.640",
        "example_count" => 55
      )
      # Same suite appears under both "by `let`" (00:09.380) and "by `before(:each)`" (00:01.437);
      # we keep the larger reading.
      expect(cart["before_time"]).to eq("00:09.380")
    end
  end

  describe "setup_simplecov detection" do
    let(:runner) { described_class.new(config, mode: :coverage) }

    it "uses host SimpleCov when spec/spec_helper.rb starts SimpleCov unconditionally" do
      FileUtils.mkdir_p(File.join(tmpdir, "spec"))
      File.write(File.join(tmpdir, "spec/spec_helper.rb"), "SimpleCov.start 'rails'\n")

      expect { runner.send(:setup_simplecov) }
        .to output(/Using existing SimpleCov configuration from spec\/spec_helper\.rb/).to_stdout

      expect(runner.instance_variable_get(:@simplecov_init_path)).to be_nil
    end

    it "ignores SimpleCov in spec/rails_helper.rb (commonly gated on ENV['CI'])" do
      FileUtils.mkdir_p(File.join(tmpdir, "spec"))
      File.write(
        File.join(tmpdir, "spec/rails_helper.rb"),
        "if ENV['CI']\n  require 'simplecov'\n  SimpleCov.start 'rails'\nend\n"
      )

      expect { runner.send(:setup_simplecov) }
        .to output(/Generated SimpleCov configuration/).to_stdout

      expect(runner.instance_variable_get(:@simplecov_init_path)).not_to be_nil
    end

    it "generates an init file when no host SimpleCov is configured" do
      expect { runner.send(:setup_simplecov) }
        .to output(/Generated SimpleCov configuration/).to_stdout

      init_path = runner.instance_variable_get(:@simplecov_init_path)
      expect(init_path).not_to be_nil
      content = File.read(init_path)
      expect(content).to include("SimpleCov.start 'rails'")
      expect(content).not_to include("minimum_coverage ")
    end
  end

  describe "#compute_git_churn argument safety" do
    let(:runner) { described_class.new(config, mode: :full) }
    let(:churn_path) { File.join(config.output_dir, "git_churn.json") }
    let(:ok_status) { instance_double(Process::Status, success?: true) }

    it "passes churn_days as a coerced integer in argv form" do
      expect(Open3).to receive(:capture3)
        .with("git", "-c", "core.quotePath=false", "log", "--since=90 days", "--name-only", "--pretty=format:")
        .and_return(["app/models/order.rb\napp/models/order.rb\n", "", ok_status])

      runner.send(:compute_git_churn)

      expect(JSON.parse(File.read(churn_path))).to eq(
        "days" => 90, "files" => { "app/models/order.rb" => 2 }
      )
    end

    it "coerces a numeric string rather than interpolating it" do
      config.churn_days = "30"
      expect(Open3).to receive(:capture3)
        .with("git", "-c", "core.quotePath=false", "log", "--since=30 days", "--name-only", "--pretty=format:")
        .and_return(["", "", ok_status])

      runner.send(:compute_git_churn)
    end

    it "parses a zero-padded string as base 10 rather than rejecting it as octal" do
      config.churn_days = "08"
      expect(Open3).to receive(:capture3)
        .with("git", "-c", "core.quotePath=false", "log", "--since=8 days", "--name-only", "--pretty=format:")
        .and_return(["", "", ok_status])

      runner.send(:compute_git_churn)
    end

    it "skips churn without spawning a process when churn_days is not numeric" do
      # The payload breaks out of the single quotes the old command used
      # (`--since='#{days} days'`); a plain `90 days; ...` was inert there.
      # Verified: against the previous implementation this spec created the marker.
      marker = File.join(tmpdir, "pwned")
      config.churn_days = "90' ; touch #{marker} ; echo '"
      expect(Open3).not_to receive(:capture3)

      expect { runner.send(:compute_git_churn) }
        .to output(/churn_days must be an integer/).to_stderr

      expect(File).not_to exist(marker)
      expect(File).not_to exist(churn_path)
    end

    it "does not abort the pipeline when git is missing" do
      allow(Open3).to receive(:capture3).and_raise(Errno::ENOENT)

      expect { runner.send(:compute_git_churn) }
        .to output(/git not found/).to_stderr
    end
  end

  describe "#compute_git_churn against a real git repository" do
    let(:runner) { described_class.new(config, mode: :full) }
    let(:repo) { Dir.mktmpdir("trk-churn-") }
    let(:hermetic_env) do
      { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1" }
    end
    let(:churn) do
      Dir.chdir(repo) { runner.send(:compute_git_churn) }
      read_json(File.join(config.output_dir, "git_churn.json"))["files"]
    end

    def git!(*args)
      output, status = Open3.capture2e(
        hermetic_env, "git", "-c", "user.name=Spec", "-c", "user.email=spec@example.com",
        "-c", "commit.gpgsign=false", *args, chdir: repo
      )
      raise "git #{args.join(' ')} failed: #{output}" unless status.success?

      output
    end

    def commit_file(relative_path, content)
      path = File.join(repo, relative_path)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content, encoding: "UTF-8")
      git!("add", "-A")
      git!("commit", "--quiet", "-m", "change #{File.basename(relative_path, '.rb')}")
    end

    before do
      skip "git is not available" unless system("git", "--version", out: File::NULL, err: File::NULL)

      git!("init", "--quiet")
      # By default (core.quotePath) git lists a path that has non-ASCII bytes as a
      # quoted, octal-escaped string: "app/models/caff\303\250.rb", quotes included.
      # Set in the repository so the examples mean the same on every machine.
      git!("config", "core.quotePath", "true")
      commit_file("app/models/caffè.rb", "class Caffe\nend\n")
      commit_file("app/models/caffè.rb", "class Caffe\n  RISTRETTO = true\nend\n")
      commit_file("app/models/orario apertura.rb", "class OrarioApertura\nend\n")
    end

    after { FileUtils.rm_rf(repo) }

    it "counts a file whose name has non-ASCII characters under the path coverage knows it by" do
      expect(churn).to eq("app/models/caffè.rb" => 2, "app/models/orario apertura.rb" => 1)
    end

    it "does so when the locale is not UTF-8 too" do
      expect(with_ascii_default_external { churn }).to eq("app/models/caffè.rb" => 2, "app/models/orario apertura.rb" => 1)
    end
  end

  # ── Helpers for the examples below ──

  # Runs the block with $stdout/$stderr swapped for StringIOs so the runner's
  # progress output (and the child's tee'd output) can be asserted on instead of
  # leaking into the suite's own output. Returns [block result, stdout, stderr].
  def capture_io
    original_stdout = $stdout
    original_stderr = $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    result = yield
    [result, $stdout.string, $stderr.string]
  ensure
    $stdout = original_stdout
    $stderr = original_stderr
  end

  # HTML rendering is covered by generator_spec. The examples that use this are
  # about the runner's exit code, so the dashboard step is replaced by a double
  # (summary.json and report.md are still produced by the real exporters).
  def stub_html_generator
    generator = instance_double(TestReportKit::Generator, generate: File.join(config.output_dir, "index.html"))
    allow(TestReportKit::Generator).to receive(:new).and_return(generator)
    generator
  end

  # Stands in for TestReportKit::DiffCoverage so gate examples do not depend on
  # the git state of whatever checkout the suite happens to run in.
  def stub_diff_coverage(result: nil, **methods)
    diff_coverage = double("DiffCoverage", call: result, **methods)
    allow(TestReportKit::DiffCoverage).to receive(:new).and_return(diff_coverage)
    diff_coverage
  end

  def read_json(path)
    JSON.parse(File.read(path, encoding: "UTF-8"))
  end

  def copy_fixture(name, destination)
    FileUtils.mkdir_p(File.dirname(destination))
    FileUtils.cp(File.join(FIXTURES_PATH, name), destination)
  end

  def write_project_file(relative_path, content)
    path = File.join(tmpdir, relative_path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content, encoding: "UTF-8")
    path
  end

  # Runs the example with no UTF-8 locale in effect, like a CI container where
  # LANG/LC_ALL are unset: Ruby's default external encoding is then US-ASCII.
  def with_ascii_default_external
    original_encoding = Encoding.default_external
    change_default_external(Encoding::US_ASCII)
    yield
  ensure
    change_default_external(original_encoding)
  end

  # Ruby warns when the default external encoding is reassigned; $VERBOSE is nil
  # only for the assignment itself, because Kernel#warn is a no-op while it is nil.
  def change_default_external(encoding)
    original_verbose = $VERBOSE
    $VERBOSE = nil
    Encoding.default_external = encoding
  ensure
    $VERBOSE = original_verbose
  end

  describe "Configuration#branch_coverage" do
    it "defaults to true and can be switched off" do
      expect(TestReportKit::Configuration.new.branch_coverage).to be true

      config.branch_coverage = false
      expect(config.branch_coverage).to be false
    end
  end

  describe "generated SimpleCov init" do
    let(:runner) { described_class.new(config, mode: :coverage) }

    def generated_init
      capture_io { runner.send(:setup_simplecov) }
      File.read(runner.instance_variable_get(:@simplecov_init_path), encoding: "UTF-8")
    end

    it "enables branch coverage by default" do
      expect(generated_init).to match(/^\s*enable_coverage :branch$/)
    end

    it "does not enable branch coverage when config.branch_coverage is false" do
      config.branch_coverage = false

      content = generated_init
      expect(content).to include("SimpleCov.start 'rails'")
      expect(content).not_to include("enable_coverage")
    end

    # The gem's own bundle has no simplecov, so the init is run in a child Ruby
    # against a stand-in that has one SimpleCov generation's method names and
    # records the calls it receives.
    context "when it is loaded" do
      let(:skipped_directories) { %r{\A/?(?:spec|config|db|vendor)/} }
      # A Regexp reaches the stand-in's JSON as its #to_s.
      let(:expected_filters) { [skipped_directories.to_s] }
      let(:expected_groups) do
        [%w[Models app/models], %w[Controllers app/controllers], %w[Services app/services],
         %w[Jobs app/jobs], %w[Mailers app/mailers], %w[Serializers app/serializers]]
      end

      # `start` runs its block the way that generation does: 1.x with SimpleCov as
      # `self`, 0.x (through Docile) with a proxy that forwards to SimpleCov.
      def stand_in_simplecov(generation_methods)
        <<~RUBY
          require "json"

          module SimpleCov
            CALLS = []

            module Formatter
              class HTMLFormatter; end
            end

            class DslProxy < BasicObject
              def initialize(receiver) = @receiver = receiver
              def method_missing(name, *args, &block) = @receiver.__send__(name, *args, &block)
            end

            class << self
              def command_name(name) = CALLS << ["command_name", name]
              def enable_coverage(criterion) = CALLS << ["enable_coverage", criterion.to_s]
              def formatter(formatter) = CALLS << ["formatter", formatter.name]

          #{generation_methods}
            end
          end

          at_exit { File.write(ENV.fetch("CALLS_PATH"), JSON.generate(SimpleCov::CALLS)) }
        RUBY
      end

      let(:simplecov_with_old_names_only) do
        stand_in_simplecov(<<~RUBY)
          def start(profile, &block) = (CALLS << ["start", profile]; DslProxy.new(self).instance_exec(&block))
          def add_filter(filter) = CALLS << ["add_filter", filter]
          def add_group(name, filter) = CALLS << ["add_group", name, filter]
        RUBY
      end

      let(:simplecov_with_renamed_methods) do
        stand_in_simplecov(<<~RUBY)
          def start(profile, &block) = (CALLS << ["start", profile]; instance_exec(&block))
          def skip(filter) = CALLS << ["skip", filter]
          def group(name, filter) = CALLS << ["group", name, filter]
          def add_filter(filter) = (warn "[DEPRECATION] `SimpleCov.add_filter` is deprecated."; skip(filter))
          def add_group(name, filter) = (warn "[DEPRECATION] `SimpleCov.add_group` is deprecated."; group(name, filter))
        RUBY
      end

      # Returns [calls the stand-in recorded, the child's stderr].
      def load_generated_init(stand_in)
        generated_init
        write_project_file("stand_in/simplecov.rb", stand_in)
        calls_path = File.join(tmpdir, "simplecov_calls.json")

        _stdout, stderr, status = Open3.capture3(
          { "CALLS_PATH" => calls_path, "TEST_ENV_NUMBER" => "3" },
          RbConfig.ruby, "-I", File.join(tmpdir, "stand_in"), runner.instance_variable_get(:@simplecov_init_path)
        )
        raise "the generated init failed to load: #{stderr}" unless status.success?

        [read_json(calls_path), stderr]
      end

      it "uses skip / group where SimpleCov has them, so SimpleCov 1.x prints no deprecation warnings", :aggregate_failures do
        calls, stderr = load_generated_init(simplecov_with_renamed_methods)

        expect(stderr).not_to include("DEPRECATION")
        expect(calls.select { |name, *| name == "skip" }).to eq(expected_filters.map { |filter| ["skip", filter] })
        expect(calls.select { |name, *| name == "group" }).to eq(expected_groups.map { |group| ["group", *group] })
      end

      # SimpleCov matches a Regexp filter against the path below the project root:
      # "/spec/a.rb" in 0.x, "spec/a.rb" in 1.x.
      it "skips the top-level spec, config, db and vendor directories and nothing below app/ or lib/", :aggregate_failures do
        calls, = load_generated_init(simplecov_with_renamed_methods)
        filter = Regexp.new(calls.find { |name, *| name == "skip" }.last)

        %w[/spec/models/a_spec.rb spec/models/a_spec.rb /config/routes.rb db/schema.rb /vendor/bundle/gems/x/lib/x.rb].each do |path|
          expect(path).to match(filter)
        end
        %w[/app/vendor/payout.rb app/services/db/import.rb lib/foo/config/loader.rb /app/models/spec/sheet.rb /lib/specification.rb].each do |path|
          expect(path).not_to match(filter)
        end
      end

      it "uses add_filter / add_group on a SimpleCov that only has those (0.x)", :aggregate_failures do
        calls, = load_generated_init(simplecov_with_old_names_only)

        expect(calls.select { |name, *| name == "add_filter" }).to eq(expected_filters.map { |filter| ["add_filter", filter] })
        expect(calls.select { |name, *| name == "add_group" }).to eq(expected_groups.map { |group| ["add_group", *group] })
      end

      it "keeps starting the rails profile with branch coverage, the HTML formatter and the shard's command name" do
        calls, = load_generated_init(simplecov_with_old_names_only)

        expect(calls).to include(
          ["command_name", "RSpec-3"], %w[start rails], %w[enable_coverage branch],
          ["formatter", "SimpleCov::Formatter::HTMLFormatter"]
        )
      end
    end
  end

  describe "rspec_invocation" do
    let(:runner) { described_class.new(config, mode: :coverage) }
    let(:results_path) { File.join(config.output_dir, "rspec_results.json") }
    # The only `--require` RSpec gets from the runner: the example counter.
    let(:count_probe) { ["--require", described_class::EXAMPLE_COUNT_PROBE] }

    around do |example|
      saved_specs = ENV.delete("TEST_REPORT_SPECS")
      example.run
    ensure
      saved_specs ? ENV["TEST_REPORT_SPECS"] = saved_specs : ENV.delete("TEST_REPORT_SPECS")
    end

    context "when the gem generated its own SimpleCov init" do
      before { capture_io { runner.send(:setup_simplecov) } }

      it "boots the init inside the bundle before RSpec starts, instead of passing --require", :aggregate_failures do
        ENV["TEST_REPORT_SPECS"] = "spec/models spec/jobs"
        init_path = runner.instance_variable_get(:@simplecov_init_path)

        env, argv = runner.send(:rspec_invocation, profiling: false, coverage: true)

        expect(argv.first(2)).to eq(%w[bundle exec])
        expect(argv[2]).to eq(RbConfig.ruby)
        expect(argv[3]).to eq("-e")
        expect(argv[4]).to include("require ARGV.shift").and include('Gem.bin_path("rspec-core", "rspec")')
        expect(argv.drop(5)).to eq(
          ["--", File.expand_path(init_path), "--format", "json", "--out", results_path, *count_probe, "spec/models", "spec/jobs"]
        )
        expect(argv.each_cons(2).select { |flag, _file| flag == "--require" }).to eq([count_probe])
        expect(env).to include("TEST_REPORT_KIT_SIMPLECOV" => "1")
      end

      it "passes the init as an absolute path even when project_root is relative" do
        Dir.chdir(tmpdir) do
          config.project_root = "."
          capture_io { runner.send(:setup_simplecov) }

          _env, argv = runner.send(:rspec_invocation, profiling: false, coverage: true)
          init_argument = argv[argv.index("--") + 1]

          expect(init_argument).to eq(File.join(Dir.pwd, "tmp", "test_report_kit_simplecov_init.rb"))
        end
      end

      it "uses plain `bundle exec rspec` when coverage is not being collected" do
        env, argv = runner.send(:rspec_invocation, profiling: true, coverage: false)

        expect(argv).to eq(["bundle", "exec", "rspec", "--format", "json", "--out", results_path, *count_probe])
        expect(env).not_to have_key("TEST_REPORT_KIT_SIMPLECOV")
      end

      it "tells the child where to leave the number of examples it is about to run", :aggregate_failures do
        env, _argv = runner.send(:rspec_invocation, profiling: false, coverage: true)

        expect(env["TEST_REPORT_KIT_EXAMPLE_COUNT_FILE"]).to eq(File.expand_path(File.join(config.output_dir, "rspec_expected_examples.txt")))
        expect(File).to exist(described_class::EXAMPLE_COUNT_PROBE)
      end
    end

    context "when the host's SimpleCov configuration is authoritative" do
      before do
        write_project_file("spec/spec_helper.rb", "require 'simplecov'\nSimpleCov.start 'rails'\n")
        capture_io { runner.send(:setup_simplecov) }
      end

      it "keeps plain `bundle exec rspec` and does not claim to drive SimpleCov", :aggregate_failures do
        env, argv = runner.send(:rspec_invocation, profiling: false, coverage: true)

        expect(argv).to eq(["bundle", "exec", "rspec", "--format", "json", "--out", results_path, *count_probe])
        expect(env).not_to have_key("TEST_REPORT_KIT_SIMPLECOV")
      end
    end

    it "exports the profiler switches only when profiling" do
      env, _argv = runner.send(:rspec_invocation, profiling: true, coverage: false)
      expect(env).to include("FPROF" => "json", "EVENT_PROF" => "factory.create", "RD_PROF" => "1")

      env, _argv = runner.send(:rspec_invocation, profiling: false, coverage: false)
      expect(env.keys & %w[FPROF EVENT_PROF RD_PROF]).to be_empty
    end
  end

  # These examples launch a real `bundle exec` child against a throwaway project
  # (using this gem's own bundle, which provides rspec) — the launch order, the
  # exit status and the child's memory cannot be proven with stubs.
  describe "running RSpec in a child process" do
    let(:results_path) { File.join(config.output_dir, "rspec_results.json") }
    let(:log_path) { File.join(config.output_dir, "test_output.log") }
    let(:resource_usage) { read_json(File.join(config.output_dir, "resource_usage.json")) }

    # The backtrace RSpec's JSON formatter recorded for a failed example — the same
    # frames the dashboard's Failures tab renders.
    def failure_backtrace(full_description)
      example = read_json(results_path).fetch("examples").find { |entry| entry["full_description"] == full_description }
      example.dig("exception", "backtrace")
    end

    around do |example|
      overrides = {
        "BUNDLE_GEMFILE" => File.expand_path("../../Gemfile", __dir__),
        "TEST_REPORT_SPECS" => nil,
        "TEST_REPORT_KIT_SIMPLECOV" => nil,
        "SPEC_OPTS" => nil
      }
      saved = overrides.keys.to_h { |key| [key, ENV[key]] }
      overrides.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
      Dir.chdir(tmpdir) { example.run }
    ensure
      saved.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
    end

    before do
      config.profilers = []
      write_project_file(".rspec", "--require rails_helper\n")
    end

    context "with a generated SimpleCov init (host gates its own SimpleCov in rails_helper)" do
      let(:runner) { described_class.new(config, mode: :coverage) }
      let(:boot_order) { File.readlines(File.join(tmpdir, "boot_order.log"), chomp: true) }

      # The runner only asks RSpec for the JSON formatter. Failure backtraces reach the
      # console (and test_output.log) through a formatter the host adds in its own
      # configuration, as this does.
      def add_console_formatter
        File.write(File.join(tmpdir, "spec/rails_helper.rb"), "RSpec.configure { |c| c.add_formatter(:progress) }\n", mode: "a")
      end

      before do
        # The gem's own bundle has no simplecov, so the init's content is replaced by a
        # probe that records WHEN it was loaded; everything else is the real launch path.
        allow(runner).to receive(:simplecov_init_content).and_return(<<~RUBY)
          File.write("boot_order.log", "init rspec_loaded=\#{defined?(RSpec::Core) ? true : false} program=\#{File.basename($PROGRAM_NAME)}\\n", mode: "a")
        RUBY
        write_project_file("spec/rails_helper.rb", <<~RUBY)
          File.write("boot_order.log", "rails_helper driven_by_kit=\#{ENV['TEST_REPORT_KIT_SIMPLECOV'].inspect}\\n", mode: "a")
        RUBY
        write_project_file("spec/first_spec.rb", <<~RUBY)
          RSpec.describe "first" do
            it("passes") { puts "marker-from-first-spec"; warn "marker-on-stderr"; expect(1).to eq(1) }
          end
        RUBY
        write_project_file("spec/second_spec.rb", <<~RUBY)
          RSpec.describe "second" do
            it("fails on demand") { expect(ENV["FAIL_SECOND_SPEC"]).to be_nil }
          end
        RUBY
        capture_io { runner.send(:setup_simplecov) }
      end

      it "loads the init before RSpec reads .rspec, and tells the host it drives SimpleCov", :aggregate_failures do
        exit_code, stdout, = capture_io { runner.send(:run_rspec, profiling: false, coverage: true) }

        expect(boot_order).to eq(["init rspec_loaded=false program=rspec", 'rails_helper driven_by_kit="1"'])
        expect(exit_code).to eq(0)
        expect(read_json(results_path).dig("summary", "example_count")).to eq(2)

        log = File.read(log_path, encoding: "UTF-8")
        expect(log).to include("marker-from-first-spec").and include("marker-on-stderr")
        expect(stdout).to include(log)
      end

      it "counts the examples on this launch path too" do
        capture_io { runner.send(:run_rspec, profiling: false, coverage: true) }

        expect(resource_usage).to include("rspec_exit_code" => 0, "rspec_expected_examples" => 2)
      end

      it "still honours TEST_REPORT_SPECS" do
        ENV["TEST_REPORT_SPECS"] = "spec/first_spec.rb"

        exit_code, = capture_io { runner.send(:run_rspec, profiling: false, coverage: true) }

        expect(exit_code).to eq(0)
        expect(read_json(results_path).dig("summary", "example_count")).to eq(1)
      end

      it "propagates RSpec's failure exit code" do
        ENV["FAIL_SECOND_SPEC"] = "1"

        exit_code, = capture_io { runner.send(:run_rspec, profiling: false, coverage: true) }

        expect(exit_code).to eq(1)
        expect(read_json(results_path).dig("summary", "failure_count")).to eq(1)
      ensure
        ENV.delete("FAIL_SECOND_SPEC")
      end

      # RSpec is `load`ed from a `ruby -e` bootstrap on this path, which puts two frames
      # of the bootstrap itself (`-e:1:in 'load'`, `-e:1:in '<main>'`) at the bottom of
      # every backtrace. They must not reach the console, rspec_results.json or the
      # dashboard's Failures tab.
      it "keeps the bootstrap's own frames out of failure backtraces", :aggregate_failures do
        ENV["FAIL_SECOND_SPEC"] = "1"
        add_console_formatter

        capture_io { runner.send(:run_rspec, profiling: false, coverage: true) }
        log = File.read(log_path, encoding: "UTF-8")

        expect(failure_backtrace("second fails on demand")).to contain_exactly(a_string_matching(%r{\A\./spec/second_spec\.rb:2:in }))
        expect(log).to match(%r{^\s*# \./spec/second_spec\.rb:2:in })
        expect(log).not_to match(/^\s*# -e:\d+/)
      ensure
        ENV.delete("FAIL_SECOND_SPEC")
      end

      # `config.backtrace_exclusion_patterns = [...]` in a host helper replaces the
      # list the bootstrap added its pattern to before the helper was loaded.
      it "keeps them out when the host replaces RSpec's exclusion patterns", :aggregate_failures do
        ENV["FAIL_SECOND_SPEC"] = "1"
        File.write(File.join(tmpdir, "spec/rails_helper.rb"), <<~RUBY, mode: "a")
          RSpec.configure { |c| c.backtrace_exclusion_patterns = [%r{/lib/rspec/}, %r{/bin/rspec}, %r{/exe/rspec}] }
        RUBY

        capture_io { runner.send(:run_rspec, profiling: false, coverage: true) }

        expect(failure_backtrace("second fails on demand")).to contain_exactly(a_string_matching(%r{\A\./spec/second_spec\.rb:2:in }))
      ensure
        ENV.delete("FAIL_SECOND_SPEC")
      end

      # When every frame of a failure is filtered out (an error raised wholly inside
      # gems — a lost database connection in a `before` hook, say) RSpec prints the
      # full backtrace instead of none. Bootstrap frames that survive the filter would
      # switch that fallback off and leave nothing but themselves.
      it "keeps RSpec's full-backtrace fallback for failures raised wholly inside gems", :aggregate_failures do
        write_project_file("vendor/lib/ruby/fake_gem/hooks.rb", <<~RUBY)
          module FakeGem
            def self.connect! = raise("could not connect to the database")
          end
          RSpec.configure { |c| c.before(:each) { FakeGem.connect! } }
        RUBY
        write_project_file("spec/gem_failure_spec.rb", <<~RUBY)
          require_relative "../vendor/lib/ruby/fake_gem/hooks"
          RSpec.describe "gem failure" do
            it("never gets to run") { expect(1).to eq(1) }
          end
        RUBY
        add_console_formatter
        ENV["TEST_REPORT_SPECS"] = "spec/gem_failure_spec.rb"

        exit_code, = capture_io { runner.send(:run_rspec, profiling: false, coverage: true) }
        backtrace = failure_backtrace("gem failure never gets to run")

        expect(exit_code).to eq(1)
        expect(backtrace.first).to match(%r{vendor/lib/ruby/fake_gem/hooks\.rb:2:in })
        expect(backtrace.size).to be > 2
        expect(File.read(log_path, encoding: "UTF-8")).to match(%r{# .*vendor/lib/ruby/fake_gem/hooks\.rb:2:in })
      end

      # `bundle exec rspec` leaves the arguments in the process title, which is how a
      # hung or memory-hungry shard is identified with `ps` / `pgrep -f`.
      it "shows the RSpec arguments in the child's process title, like `bundle exec rspec` does" do
        write_project_file("spec/title_spec.rb", <<~RUBY)
          RSpec.describe "process title" do
            it "is recorded" do
              title =
                if File.exist?("/proc/self/cmdline")
                  File.binread("/proc/self/cmdline").tr("\\0", " ")
                else
                  IO.popen(["ps", "-o", "args=", "-p", Process.pid.to_s], &:read)
                end
              File.binwrite("process_title.log", title.strip)
            end
          end
        RUBY
        ENV["TEST_REPORT_SPECS"] = "spec/title_spec.rb"

        capture_io { runner.send(:run_rspec, profiling: false, coverage: true) }
        title = File.read(File.join(tmpdir, "process_title.log"), encoding: "UTF-8").scrub

        probe = Regexp.escape(described_class::EXAMPLE_COUNT_PROBE)
        expect(title).to match(%r{/rspec --format json --out #{Regexp.escape(results_path)} --require #{probe} spec/title_spec\.rb\z})
      end
    end

    context "measuring the child's memory" do
      let(:runner) { described_class.new(config, mode: :profile) }
      let(:allocated_mb) { 200 }

      before do
        write_project_file("spec/rails_helper.rb", "")
        write_project_file("spec/memory_spec.rb", <<~RUBY)
          RSpec.describe "memory" do
            it "holds #{allocated_mb} MB for a moment" do
              blob = "x" * (#{allocated_mb} * 1024 * 1024)
              sleep 0.8
              expect(blob.bytesize).to be > 0
            end
          end
        RUBY
      end

      it "reports the RSpec process's peak memory, not the runner's own", :aggregate_failures do
        threads_before = Thread.list
        exit_code, = capture_io { runner.send(:run_rspec, profiling: false, coverage: false) }

        expect(exit_code).to eq(0)
        expect(resource_usage).to include("rspec_exit_code" => 0, "rspec_signal" => nil)
        expect(resource_usage["peak_memory_mb"]).to be_an(Integer).and be >= allocated_mb
        # The sampler's thread is stopped with the run, not left polling a dead pid.
        expect((Thread.list - threads_before).select(&:alive?)).to be_empty
      end
    end

    context "when RSpec is killed by a signal" do
      let(:runner) { described_class.new(config, mode: :profile) }
      let!(:html_generator) { stub_html_generator }

      before do
        write_project_file("spec/rails_helper.rb", "")
        write_project_file("spec/killed_spec.rb", <<~RUBY)
          RSpec.describe "out of memory" do
            it("is killed by the kernel") { Process.kill("KILL", Process.pid); sleep 5 }
          end
        RUBY
      end

      it "warns, still generates the report and returns 128 + the signal number", :aggregate_failures do
        exit_code, _stdout, stderr = capture_io { runner.run! }

        expect(exit_code).to eq(128 + Signal.list.fetch("KILL"))
        expect(stderr).to match(/terminated by SIGKILL/).and match(/out[- ]of[- ]memory/i)
        expect(html_generator).to have_received(:generate)
        expect(File).to exist(File.join(config.output_dir, "summary.json"))
        expect(File).to exist(File.join(config.output_dir, "report.md"))
      end

      # RSpec wrote no results, so "0 failures" is all the report would have to go on.
      it "says in the report that the run did not finish", :aggregate_failures do
        capture_io { runner.run! }

        expect(resource_usage).to include("rspec_exit_code" => 137, "rspec_signal" => "KILL")
        expect(read_json(File.join(config.output_dir, "summary.json")))
          .to include("test_run_status" => "errored", "rspec_exit_code" => 137)
        expect(File.read(File.join(config.output_dir, "report.md"), encoding: "UTF-8"))
          .to include("**Test run did not finish** — `RSpec was killed by SIGKILL before it finished (exit code 137)`")
          .and include("| Tests | no results |")
      end
    end

    # RSpec's results list the examples that started. Only the number it set out
    # to run tells a short suite from one that was cut short.
    context "counting the examples RSpec sets out to run" do
      let(:runner) { described_class.new(config, mode: :profile) }
      let!(:html_generator) { stub_html_generator }
      let(:report) { File.read(File.join(config.output_dir, "report.md"), encoding: "UTF-8") }
      let(:summary) { read_json(File.join(config.output_dir, "summary.json")) }

      before do
        write_project_file("spec/rails_helper.rb", "")
        write_project_file("spec/a_spec.rb", "RSpec.describe('a') { it('passes') {} }\n")
        write_project_file("spec/b_spec.rb", "RSpec.describe('b') { it('passes') {}; it('passes again') {} }\n")
      end

      it "records the number and leaves the console output alone", :aggregate_failures do
        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(0)
        expect(resource_usage).to include("rspec_exit_code" => 0, "rspec_expected_examples" => 3)
        expect(summary).to include("test_run_status" => "passed", "total_examples" => 3)
        expect(File).not_to exist(File.join(config.output_dir, "rspec_expected_examples.txt"))
        # No formatter of RSpec's own was switched on by asking for the reporter early.
        expect(File.read(log_path, encoding: "UTF-8")).not_to match(/examples?, 0 failures|^\.+$/)
      end

      it "fails a run that an `exit 0` in a before(:all) hook cut short", :aggregate_failures do
        write_project_file("spec/b_spec.rb", "RSpec.describe('b') { before(:all) { exit 0 }; it('never runs') {}; it('neither') {} }\n")

        exit_code, _stdout, stderr = capture_io { runner.run! }

        expect(resource_usage).to include("rspec_exit_code" => 0, "rspec_expected_examples" => 3)
        expect(exit_code).to eq(1)
        expect(stderr).to include("RSpec exited with code 0 but the test run is not complete")
        expect(summary).to include("test_run_status" => "errored", "total_examples" => 1)
        expect(report).to include("**Test run did not finish** — `RSpec stopped after 1 of 3 examples without reporting a failure")
      end

      it "still has the number when a before(:suite) hook exits", :aggregate_failures do
        write_project_file("spec/rails_helper.rb", "RSpec.configure { |config| config.before(:suite) { exit 0 } }\n")

        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(1)
        expect(resource_usage).to include("rspec_exit_code" => 0, "rspec_expected_examples" => 3)
        expect(report).to include("RSpec stopped after 0 of 3 examples")
      end

      # test-prof's SAMPLE narrows the run from a before(:suite) hook.
      it "takes the number after the before(:suite) hooks, which may narrow the run", :aggregate_failures do
        write_project_file("spec/rails_helper.rb", <<~RUBY)
          RSpec.configure do |config|
            config.before(:suite) do
              RSpec.world.example_groups.each do |group|
                RSpec.world.filtered_examples[group] = RSpec.world.filtered_examples[group].first(1)
              end
            end
          end
        RUBY

        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(0)
        expect(resource_usage).to include("rspec_expected_examples" => 2)
        expect(summary).to include("test_run_status" => "passed", "total_examples" => 2)
      end

      # RSpec has settled on its list of groups before the suite hooks run. With
      # a random order it does not run a group that one of them defines.
      it "does not count a group that a before(:suite) hook defines", :aggregate_failures do
        write_project_file(".rspec", "--require rails_helper\n--order random\n")
        write_project_file("spec/rails_helper.rb", <<~RUBY)
          RSpec.configure do |config|
            config.before(:suite) { RSpec.describe("late") { it("is defined late") {} } }
          end
        RUBY

        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(0)
        expect(resource_usage).to include("rspec_expected_examples" => 3)
        expect(summary).to include("test_run_status" => "passed")
      end

      it "can be switched off", :aggregate_failures do
        config.verify_example_count = false
        write_project_file("spec/b_spec.rb", "RSpec.describe('b') { before(:all) { exit 0 }; it('never runs') {}; it('neither') {} }\n")

        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(0)
        expect(resource_usage).to include("rspec_expected_examples" => nil)
        expect(summary).to include("test_run_status" => "passed")
      end

      it "leaves a run with a failure to `--fail-fast`, which stops early on purpose", :aggregate_failures do
        write_project_file(".rspec", "--require rails_helper\n--fail-fast\n")
        write_project_file("spec/a_spec.rb", "RSpec.describe('a') { it('fails') { raise 'no' } }\n")

        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(1)
        expect(resource_usage).to include("rspec_expected_examples" => 3)
        expect(summary).to include("test_run_status" => "failed", "total_examples" => 1)
      end
    end

    context "when a spec file fails to load" do
      let(:runner) { described_class.new(config, mode: :profile) }
      let!(:html_generator) { stub_html_generator }
      let(:report) { File.read(File.join(config.output_dir, "report.md"), encoding: "UTF-8") }

      before do
        write_project_file("spec/rails_helper.rb", "")
        write_project_file("spec/broken_spec.rb", "RSpec.describe(MissingConstantOfBrokenSpec) { it('never runs') {} }\n")
        write_project_file("spec/fine_spec.rb", "RSpec.describe('fine') { it('would pass') {} }\n")
      end

      # RSpec runs no example at all and reports "0 failures, 1 error occurred
      # outside of examples". The report used to show a green "all passing".
      it "reports the run as errored, with what RSpec said", :aggregate_failures do
        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(1)
        expect(read_json(File.join(config.output_dir, "summary.json")))
          .to include("test_run_status" => "errored", "errors_outside_of_examples" => 1, "failed_examples" => 0)
        expect(report).to include("**Test run did not finish** — `1 error occurred outside of examples`")
        expect(report).to include("1 error outside of examples) |")
        expect(report).to include("MissingConstantOfBrokenSpec")
      end
    end
  end

  # A run that dies before RSpec opens its output file (a LoadError in a
  # helper, an out-of-memory kill at boot) must not be reported with the
  # results the previous run left in the output directory.
  describe "results left by a previous run" do
    let(:runner) { described_class.new(config, mode: :coverage) }
    let(:results_path) { File.join(config.output_dir, "rspec_results.json") }

    it "are removed before RSpec starts" do
      FileUtils.mkdir_p(config.output_dir)
      File.write(results_path, JSON.generate("summary" => { "example_count" => 3, "failure_count" => 0 }))
      died_at_boot = instance_double(Process::Status, signaled?: false, exitstatus: 1)
      allow(runner).to receive(:stream_rspec).and_return([died_at_boot, nil])

      capture_io { runner.send(:run_rspec, profiling: false, coverage: false) }

      expect(File).not_to exist(results_path)
    end
  end

  describe "rspec_exit_code" do
    let(:runner) { described_class.new(config, mode: :full) }

    def process_status(**attributes)
      instance_double(Process::Status, { signaled?: false, termsig: nil, exitstatus: nil }.merge(attributes))
    end

    it "returns the child's exit status when it exited normally" do
      expect(runner.send(:rspec_exit_code, process_status(exitstatus: 0))).to eq(0)
      expect(runner.send(:rspec_exit_code, process_status(exitstatus: 3))).to eq(3)
    end

    it "maps a signal to 128 + signal number and names the signal" do
      status = process_status(signaled?: true, termsig: Signal.list.fetch("SEGV"))

      expect { expect(runner.send(:rspec_exit_code, status)).to eq(128 + Signal.list.fetch("SEGV")) }
        .to output(/terminated by SIGSEGV/).to_stderr
    end

    it "mentions out-of-memory only for SIGKILL" do
      segv = process_status(signaled?: true, termsig: Signal.list.fetch("SEGV"))
      kill = process_status(signaled?: true, termsig: Signal.list.fetch("KILL"))

      expect { runner.send(:rspec_exit_code, segv) }.not_to output(/memory/i).to_stderr
      expect { runner.send(:rspec_exit_code, kill) }.to output(/out-of-memory/i).to_stderr
    end

    it "never returns nil when no status is available" do
      expect { expect(runner.send(:rspec_exit_code, nil)).to eq(1) }.to output(/exit status/).to_stderr
      expect { expect(runner.send(:rspec_exit_code, process_status)).to eq(1) }.to output(/exit status/).to_stderr
    end
  end

  describe "#run! return value" do
    it "is always an Integer, even if the pipeline produced none" do
      runner = described_class.new(config, mode: :full)
      allow(runner).to receive(:run_pipeline).and_return(nil)

      expect { expect(runner.run!).to eq(1) }.to output(/no exit code/).to_stderr
    end
  end

  describe "PeakMemorySampler" do
    let(:sampler_class) { TestReportKit::Runner::PeakMemorySampler }
    let(:child_pid) { Process.spawn(RbConfig.ruby, "-e", "sleep 30", out: File::NULL, err: File::NULL) }

    after do
      Process.kill("KILL", child_pid)
      Process.wait(child_pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    it "samples another process's memory in megabytes" do
      sampler = sampler_class.new(child_pid, interval: 0.05).start
      sleep 0.3

      expect(sampler.stop).to be_an(Integer).and be > 0
    end

    it "stops promptly even with a long interval, and can be stopped twice" do
      sampler = sampler_class.new(child_pid, interval: 60).start
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      first = sampler.stop
      second = sampler.stop

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 5
      expect(second).to eq(first)
    end

    it "returns nil when the process cannot be sampled" do
      Process.kill("KILL", child_pid)
      Process.wait(child_pid)

      sampler = sampler_class.new(child_pid, interval: 0.05).start
      sleep 0.15

      expect(sampler.stop).to be_nil
    end

    # VmHWM is the kernel's own high-water mark: it holds a peak that came and
    # went between two samples, which the current RSS cannot.
    context "reading /proc/<pid>/status" do
      let(:sampler) { sampler_class.new(4242) }

      def stub_status(content)
        allow(File).to receive(:binread).with("/proc/4242/status").and_return(content.b)
      end

      it "prefers the high-water mark over the current RSS" do
        stub_status("Name:\truby\nVmHWM:\t  512000 kB\nVmRSS:\t  102400 kB\n")

        expect(sampler.send(:procfs_peak_kb)).to eq(512_000)
      end

      it "falls back to the current RSS on a kernel without VmHWM" do
        stub_status("Name:\truby\nVmRSS:\t  102400 kB\n")

        expect(sampler.send(:procfs_peak_kb)).to eq(102_400)
      end

      it "reads a process name that is not valid in any encoding" do
        stub_status("Name:\tcaf\xE9\xFF\nVmHWM:\t  2048 kB\n")

        expect(sampler.send(:procfs_peak_kb)).to eq(2048)
      end

      it "has nothing for a zombie (no Vm* lines) or a process that is gone", :aggregate_failures do
        stub_status("Name:\truby\nState:\tZ (zombie)\n")
        expect(sampler.send(:procfs_peak_kb)).to be_nil

        allow(File).to receive(:binread).with("/proc/4242/status").and_raise(Errno::ENOENT)
        expect(sampler.send(:procfs_peak_kb)).to be_nil
      end
    end

    context "where /proc is not available (macOS, BSD)" do
      let(:ok_status) { instance_double(Process::Status, success?: true) }

      before do
        allow(File).to receive(:exist?).and_call_original
        allow(File).to receive(:exist?).with("/proc/self/status").and_return(false)
      end

      it "asks `ps` for the process's RSS, in argv form" do
        allow(Open3).to receive(:capture2)
          .with("ps", "-o", "rss=", "-p", child_pid.to_s, err: File::NULL)
          .and_return([" 204800\n", ok_status])

        sampler = sampler_class.new(child_pid, interval: 0.05).start
        sleep 0.15

        expect(sampler.stop).to eq(200)
      end

      it "gives up quietly, after one attempt, when `ps` is missing" do
        allow(Open3).to receive(:capture2).and_raise(Errno::ENOENT)

        sampler = sampler_class.new(child_pid, interval: 0.05).start
        sleep 0.2

        expect(sampler.stop).to be_nil
        expect(Open3).to have_received(:capture2).once
      end
    end

    it "never raises into the run when sampling blows up" do
      sampler = sampler_class.new(child_pid, interval: 0.05)
      allow(sampler).to receive(:sample_kb).and_raise(IOError, "boom")

      sampler.start
      sleep 0.15

      expect(sampler.stop).to be_nil
    end
  end

  describe "save_resource_usage" do
    let(:runner) { described_class.new(config, mode: :full) }
    let(:cpu_times) { Process.times }
    let(:usage_path) { File.join(config.output_dir, "resource_usage.json") }

    before { FileUtils.mkdir_p(config.output_dir) }

    it "writes null rather than the runner's own memory when the child could not be sampled", :aggregate_failures do
      allow(File).to receive(:read).and_call_original
      expect(File).not_to receive(:read).with("/proc/self/status", any_args)

      runner.send(:save_resource_usage, cpu_times, cpu_times, nil)

      usage = read_json(usage_path)
      expect(usage.keys).to eq(%w[peak_memory_mb cpu_user_seconds cpu_system_seconds rspec_exit_code rspec_signal rspec_expected_examples])
      expect(usage["rspec_expected_examples"]).to be_nil
      expect(usage["peak_memory_mb"]).to be_nil
    end

    # The report reads these to tell "no example failed" from "RSpec never finished".
    it "records how the RSpec process ended", :aggregate_failures do
      killed = instance_double(Process::Status, signaled?: true, termsig: Signal.list.fetch("KILL"))
      exited = instance_double(Process::Status, signaled?: false)

      runner.send(:save_resource_usage, cpu_times, cpu_times, 100, 137, killed)
      expect(read_json(usage_path)).to include("rspec_exit_code" => 137, "rspec_signal" => "KILL")

      runner.send(:save_resource_usage, cpu_times, cpu_times, 100, 1, exited)
      expect(read_json(usage_path)).to include("rspec_exit_code" => 1, "rspec_signal" => nil)
    end

    it "writes the sampled peak" do
      runner.send(:save_resource_usage, cpu_times, cpu_times, 512)

      expect(read_json(usage_path)).to include("peak_memory_mb" => 512, "cpu_user_seconds" => 0.0)
    end
  end

  describe "coverage gates" do
    let!(:html_generator) { stub_html_generator }
    let(:summary_path) { File.join(config.output_dir, "summary.json") }
    let(:fixture_coverage_pct) do
      capture_io { described_class.new(config, mode: :generate).run! }
      read_json(summary_path).fetch("coverage_pct")
    end

    def install_coverage_fixture
      copy_fixture("simplecov_resultset.json", File.join(tmpdir, "coverage/.resultset.json"))
    end

    def write_summary(summary)
      FileUtils.mkdir_p(config.output_dir)
      File.write(summary_path, JSON.generate(summary), encoding: "UTF-8")
    end

    context "in :generate mode (also the `rake test_report:merge` path)" do
      let(:runner) { described_class.new(config, mode: :generate) }

      before do
        install_coverage_fixture
        copy_fixture("rspec_results.json", File.join(config.output_dir, "rspec_results.json"))
        stub_diff_coverage(unavailable_reason: nil)
      end

      it "returns 0 when no gate is enabled" do
        exit_code, _stdout, stderr = capture_io { runner.run! }

        expect(exit_code).to eq(0)
        expect(stderr).to be_empty
      end

      it "fails when coverage is below the threshold and fail_on_coverage is set", :aggregate_failures do
        config.fail_on_coverage = true
        config.coverage_threshold = fixture_coverage_pct + 1

        exit_code, _stdout, stderr = capture_io { runner.run! }

        expect(exit_code).to eq(1)
        expect(stderr).to match(/Coverage #{Regexp.escape(fixture_coverage_pct.to_s)}% is below threshold/)
      end

      it "passes when coverage meets the threshold" do
        config.fail_on_coverage = true
        config.coverage_threshold = fixture_coverage_pct

        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(0)
      end

      it "fails when diff coverage is below its threshold and fail_on_diff_coverage is set", :aggregate_failures do
        config.fail_on_diff_coverage = true
        failing_diff = TestReportKit::DiffCoverage::Result.new(
          base_branch: "main", base_sha: "abc1234", head_sha: "def5678",
          total_changed_lines: 10, executable_changed_lines: 10,
          covered_changed_lines: 4, uncovered_changed_lines: 6,
          diff_coverage_pct: 40.0, threshold: 90, passed: false, files: []
        )
        stub_diff_coverage(result: failing_diff, unavailable_reason: nil)

        exit_code, _stdout, stderr = capture_io { runner.run! }

        expect(exit_code).to eq(1)
        expect(stderr).to match(/Diff coverage 40.0% is below threshold 90%/)
      end

      it "reports every failing gate, not just the first", :aggregate_failures do
        config.fail_on_coverage = true
        config.coverage_threshold = fixture_coverage_pct + 1
        config.fail_on_diff_coverage = true
        stub_diff_coverage(unavailable_reason: "base branch 'main' could not be resolved")

        exit_code, _stdout, stderr = capture_io { runner.run! }

        expect(exit_code).to eq(1)
        expect(stderr).to match(/is below threshold/).and match(/could not be resolved/)
      end
    end

    context "when there is no coverage data at all" do
      before { copy_fixture("rspec_results.json", File.join(config.output_dir, "rspec_results.json")) }

      it "fails the coverage gate with a clear message instead of passing silently", :aggregate_failures do
        config.fail_on_coverage = true

        exit_code, _stdout, stderr = capture_io { described_class.new(config, mode: :generate).run! }

        expect(read_json(summary_path)["coverage_pct"]).to be_nil
        expect(exit_code).to eq(1)
        expect(stderr).to match(/no coverage data/i)
      end

      it "fails the diff coverage gate too, since it cannot be evaluated", :aggregate_failures do
        config.fail_on_diff_coverage = true

        exit_code, _stdout, stderr = capture_io { described_class.new(config, mode: :generate).run! }

        expect(exit_code).to eq(1)
        expect(stderr).to match(/Diff coverage gate failed.*no coverage data/i)
      end

      it "stays green when no gate is enabled" do
        exit_code, = capture_io { described_class.new(config, mode: :generate).run! }

        expect(exit_code).to eq(0)
      end

      it "does not apply coverage gates in :profile mode, where coverage is not collected", :aggregate_failures do
        config.fail_on_coverage = true
        config.fail_on_diff_coverage = true
        runner = described_class.new(config, mode: :profile)
        capture_io { runner.send(:generate_report) }

        exit_code, _stdout, stderr = capture_io { runner.send(:check_thresholds, 0) }

        expect(exit_code).to eq(0)
        expect(stderr).to be_empty
      end

      it "ignores stale coverage numbers in :profile mode" do
        config.fail_on_coverage = true
        write_summary("coverage_pct" => 1.0)

        exit_code, = capture_io { described_class.new(config, mode: :profile).send(:check_thresholds, 0) }

        expect(exit_code).to eq(0)
      end
    end

    context "when diff coverage could not be computed" do
      let(:runner) { described_class.new(config, mode: :generate) }

      before do
        install_coverage_fixture
        config.fail_on_diff_coverage = true
      end

      it "fails with the reason when the base branch cannot be resolved / git diff failed", :aggregate_failures do
        stub_diff_coverage(unavailable_reason: "base branch 'main' could not be resolved")

        exit_code, _stdout, stderr = capture_io { runner.run! }

        expect(exit_code).to eq(1)
        expect(stderr).to match(/Diff coverage gate failed.*base branch 'main' could not be resolved/)
      end

      it "does not fail for an unavailable diff when fail_on_diff_coverage is off" do
        config.fail_on_diff_coverage = false
        stub_diff_coverage(unavailable_reason: "git diff failed")

        exit_code, _stdout, stderr = capture_io { runner.run! }

        expect(exit_code).to eq(0)
        expect(stderr).to be_empty
      end

      it "keeps passing for a nil diff with no reason (base branch itself / no changed app code)" do
        stub_diff_coverage(unavailable_reason: nil)

        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(0)
      end

      it "keeps passing with a DiffCoverage that does not expose unavailable_reason" do
        stub_diff_coverage

        exit_code, = capture_io { runner.run! }

        expect(exit_code).to eq(0)
      end
    end

    context "when the summary cannot be read" do
      let(:runner) { described_class.new(config, mode: :full) }

      it "fails an enabled gate instead of passing silently", :aggregate_failures do
        config.fail_on_coverage = true
        FileUtils.mkdir_p(config.output_dir)
        File.write(summary_path, "{ not json")

        exit_code, _stdout, stderr = capture_io { runner.send(:check_thresholds, 0) }

        expect(exit_code).to eq(1)
        expect(stderr).to match(/could not be read/)
      end

      it "does not fail when no gate is enabled" do
        exit_code, = capture_io { runner.send(:check_thresholds, 0) }

        expect(exit_code).to eq(0)
      end
    end

    it "never masks a non-zero RSpec exit code", :aggregate_failures do
      config.fail_on_coverage = true
      config.fail_on_diff_coverage = true
      write_summary("coverage_pct" => 1.0, "diff_coverage_passed" => false)
      runner = described_class.new(config, mode: :full)

      exit_code, _stdout, stderr = capture_io { runner.send(:check_thresholds, 137) }

      expect(exit_code).to eq(137)
      expect(stderr).to be_empty
    end

    # `exit` reached from inside an example: RSpec writes its summary and exits 0.
    # The report says the run did not finish; a green CI step over it would not do.
    it "fails a run that RSpec exited 0 from but that its own report calls incomplete", :aggregate_failures do
      runner = described_class.new(config, mode: :profile)
      results = { "summary" => { "example_count" => 2, "failure_count" => 0 },
                  "examples" => [{ "status" => "passed" }, { "status" => "" }] }
      allow(runner).to receive(:validate_dependencies)
      allow(runner).to receive(:compute_git_churn)
      allow(runner).to receive(:run_rspec) do
        FileUtils.mkdir_p(config.output_dir)
        File.write(File.join(config.output_dir, "rspec_results.json"), JSON.generate(results), encoding: "UTF-8")
        0
      end

      exit_code, _stdout, stderr = capture_io { runner.run! }

      expect(exit_code).to eq(1)
      expect(stderr).to include("RSpec exited with code 0 but the test run is not complete (1 example did not complete")

      results["examples"][1]["status"] = "passed"
      exit_code, _stdout, stderr = capture_io { runner.run! }

      expect(exit_code).to eq(0)
      expect(stderr).not_to include("not complete")
    end
  end

  describe "telling the report writers why diff coverage is unavailable" do
    let(:received) { {} }
    let(:missing_base_reason) do
      'base branch "main" was not found locally or as origin/main (shallow or single-branch clone?)'
    end

    # Stands in for MarkdownExporter, Generator or SummaryExporter. Its constructor is
    # as strict about keywords as theirs and records what it got for
    # `diff_unavailable_reason:`, so "passed nil" and "not passed" can be told apart.
    def report_writer(role)
      received = self.received
      Class.new do
        define_method(:initialize) do |metrics:, diff_coverage:, config:, data_loader: nil, markdown_content: nil,
                                       diff_unavailable_reason: :not_passed|
          received[role] = diff_unavailable_reason
        end

        def build = "# report"
        def export = "exported"
        def generate = "generated"
      end
    end

    def stub_report_writers
      stub_const("TestReportKit::MarkdownExporter", report_writer(:markdown))
      stub_const("TestReportKit::Generator", report_writer(:dashboard))
      stub_const("TestReportKit::SummaryExporter", report_writer(:summary))
    end

    def install_coverage_fixture
      copy_fixture("simplecov_resultset.json", File.join(tmpdir, "coverage/.resultset.json"))
    end

    def generate_report(mode)
      capture_io { described_class.new(config, mode: mode).send(:generate_report) }
    end

    it "passes the reason to the Markdown exporter, the dashboard generator and the summary exporter" do
      stub_report_writers
      install_coverage_fixture
      stub_diff_coverage(unavailable_reason: missing_base_reason)

      generate_report(:generate)

      expect(received).to eq(markdown: missing_base_reason, dashboard: missing_base_reason, summary: missing_base_reason)
    end

    it "passes nil when the diff was computed or there was nothing to diff" do
      stub_report_writers
      install_coverage_fixture
      stub_diff_coverage(unavailable_reason: nil)

      generate_report(:full)

      expect(received).to eq(markdown: nil, dashboard: nil, summary: nil)
    end

    it "says so when there is no coverage data to compute it from" do
      stub_report_writers

      generate_report(:coverage)

      expect(received.values.uniq).to eq(["no coverage data was found"])
    end

    it "passes nil in :profile mode, where coverage is not collected on purpose", :aggregate_failures do
      stub_report_writers

      generate_report(:profile)

      expect(received).to eq(markdown: nil, dashboard: nil, summary: nil)

      # Coverage left over from an earlier run is not this run's either.
      install_coverage_fixture
      stub_diff_coverage(unavailable_reason: missing_base_reason)

      generate_report(:profile)

      expect(received).to eq(markdown: nil, dashboard: nil, summary: nil)
    end

    it "reaches summary.json through the real writers" do
      install_coverage_fixture
      stub_diff_coverage(unavailable_reason: missing_base_reason)

      generate_report(:generate)
      summary = read_json(File.join(config.output_dir, "summary.json"))

      expect(summary["diff_coverage_unavailable_reason"]).to eq(missing_base_reason)
    end

    it "still fails the diff coverage gate with the reason" do
      stub_report_writers
      install_coverage_fixture
      stub_diff_coverage(unavailable_reason: missing_base_reason)
      config.fail_on_diff_coverage = true
      File.write(File.join(FileUtils.mkdir_p(config.output_dir).first, "summary.json"), "{}", encoding: "UTF-8")

      exit_code, _stdout, stderr = capture_io { described_class.new(config, mode: :generate).run! }

      expect(exit_code).to eq(1)
      expect(stderr).to include("Diff coverage gate failed").and include(missing_base_reason)
    end
  end

  describe "without a UTF-8 locale (default external encoding US-ASCII)" do
    let(:runner) { described_class.new(config, mode: :full) }
    let(:en_dash) { "–" }

    around { |example| with_ascii_default_external { example.run } }

    before { FileUtils.mkdir_p(config.output_dir) }

    it "splits and parses EventProf output that uses an en dash", :aggregate_failures do
      log_path = File.join(config.output_dir, "test_output.log")
      File.binwrite(log_path, <<~LOG)
        ..........

        [TEST PROF INFO] EventProf results for factory.create

        Total time: 00:10.744 of 00:21.617 (49.71%)
        Total events: 861

        Top 5 slowest suites (by time):

        CartSerializer (./spec/serializers/cart_serializer_spec.rb:3) #{en_dash} 00:05.319 (495 / 55) of 00:09.946 (53.49%)

        Finished in 21.86 seconds
      LOG

      capture_io do
        runner.send(:split_profiler_output, log_path)
        runner.send(:parse_event_prof_text, File.join(config.output_dir, "event_prof_output.txt"))
      end

      result = read_json(File.join(config.output_dir, "event_prof.json"))
      expect(result["event"]).to eq("factory.create")
      expect(result["suites"].map { |suite| suite["description"] }).to eq(["CartSerializer"])
    end

    it "parses RSpecDissect output that uses an en dash" do
      text_path = File.join(config.output_dir, "rspec_dissect_output.txt")
      File.binwrite(text_path, <<~TEXT)
        RSpecDissect report

        Total time: 00:19.899

        Top 5 slowest suites (by `let` time):

        CartSerializer (./spec/serializers/cart_serializer_spec.rb:3) #{en_dash} 00:09.380 of 00:09.640 (55)
      TEXT

      capture_io { runner.send(:parse_rspec_dissect_text, text_path) }

      result = read_json(File.join(config.output_dir, "rspec_dissect.json"))
      expect(result["suites"].map { |suite| suite["location"] }).to eq(["./spec/serializers/cart_serializer_spec.rb:3"])
    end

    it "survives invalid bytes in the captured test output", :aggregate_failures do
      log_path = File.join(config.output_dir, "test_output.log")
      File.binwrite(log_path, "garbage \xFF\xFE from a spec\n\nEventProf results for factory.create\n\n" \
                              "Total time: 00:01.000 of 00:02.000 (50.00%)\nTotal events: 3\n\n" \
                              "Caf\xC3\xA9 \xFF suite (./spec/cafe_spec.rb:1) - 00:01.000 (3 / 1) of 00:02.000 (50.00%)\n\n" \
                              "Finished in 2 seconds\n")

      capture_io do
        runner.send(:split_profiler_output, log_path)
        runner.send(:parse_event_prof_text, File.join(config.output_dir, "event_prof_output.txt"))
      end

      result = read_json(File.join(config.output_dir, "event_prof.json"))
      expect(result["total_events"]).to eq(3)
      expect(result["suites"].first["description"]).to start_with("Café")
    end

    it "detects an authoritative host SimpleCov config in a file with non-ASCII content" do
      write_project_file("spec/spec_helper.rb", "# Configurazione – copertura\nSimpleCov.start 'rails'\n")

      expect { runner.send(:setup_simplecov) }.to output(/Using existing SimpleCov configuration/).to_stdout
    end

    it "evaluates gates from a summary that contains non-ASCII text" do
      config.fail_on_coverage = true
      File.binwrite(File.join(config.output_dir, "summary.json"),
                    %({"coverage_pct": 10.0, "slowest_test_name": "crea un caffè #{en_dash} veloce"}))

      expect { expect(runner.send(:check_thresholds, 0)).to eq(1) }
        .to output(/Coverage 10.0% is below threshold 80%/).to_stderr
    end

    it "writes git churn for non-ASCII file names" do
      ok_status = instance_double(Process::Status, success?: true)
      git_output = "app/models/caffè.rb\napp/models/caffè.rb\n".dup.force_encoding(Encoding::US_ASCII)
      allow(Open3).to receive(:capture3).and_return([git_output, "", ok_status])

      runner.send(:compute_git_churn)

      expect(read_json(File.join(config.output_dir, "git_churn.json"))["files"]).to eq("app/models/caffè.rb" => 2)
    end
  end
end
