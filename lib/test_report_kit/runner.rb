# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require_relative "data_loader"
require_relative "diff_coverage"
require_relative "metrics_calculator"
require_relative "generator"
require_relative "summary_exporter"
require_relative "markdown_exporter"

module TestReportKit
  class Runner
    # Runs in the child INSTEAD of the `rspec` executable when the gem generated its
    # own SimpleCov init (see #rspec_invocation). It loads the init — and with it
    # SimpleCov — before RSpec exists, i.e. before RSpec reads the project's `.rspec`
    # and requires `rails_helper`, then hands over to the real RSpec executable:
    #
    # - `Gem.bin_path` resolves rspec-core's own Ruby executable inside the bundle
    #   (`bundle exec` has already activated bundler/setup through RUBYOPT). An `rspec`
    #   found on PATH is avoided on purpose: with rbenv/asdf shims it is a shell script.
    # - `$PROGRAM_NAME` is set first so the process still looks like `rspec` to
    #   SimpleCov's command-name guesser and to host code that inspects `$0`.
    # - ARGV is [init path, *rspec arguments]; the shift leaves RSpec its own arguments.
    # - The process title is then set to the executable plus those arguments, as
    #   `bundle exec rspec` does, so `ps` / `pgrep -f` still show which spec paths a
    #   (hung, memory-hungry) shard is running. Assigning `$PROGRAM_NAME` alone leaves
    #   a title without arguments.
    # - Because RSpec is `load`ed from this script, every backtrace ends with the
    #   script's own two frames (`-e:1:in 'load'`, `-e:1:in '<main>'`). RSpec's default
    #   exclusion patterns do not cover them, so they would trail every failure in the
    #   console, in rspec_results.json and in the dashboard — and, worse, would be the
    #   only frames left of a failure raised wholly inside gems, where RSpec otherwise
    #   falls back to printing the full backtrace. Hence the extra exclusion pattern;
    #   requiring rspec/core here is what the executable does first anyway. The
    #   pattern is added again from a before(:suite) hook: a host that assigns its
    #   own list (`config.backtrace_exclusion_patterns = [...]`) would otherwise
    #   drop it while its helpers load.
    RSPEC_BOOTSTRAP = [
      'rspec = Gem.bin_path("rspec-core", "rspec")',
      "$PROGRAM_NAME = rspec",
      "require ARGV.shift",
      'Process.setproctitle([rspec, *ARGV].join(" "))',
      'require "rspec/core"',
      'own_frames = /\A-e:\d+:in /',
      "hide_own_frames = proc { RSpec.configuration.backtrace_exclusion_patterns.push(own_frames).uniq! }",
      "hide_own_frames.call",
      "RSpec.configuration.before(:suite, &hide_own_frames)",
      "load rspec"
    ].join("; ").freeze

    EXAMPLE_COUNT_PROBE = File.expand_path("rspec_example_count.rb", __dir__).freeze

    def initialize(config, mode: :full)
      @config = config
      @mode = mode
    end

    # Always returns an Integer: the rake tasks pass the result straight to
    # Kernel#exit, which raises a TypeError for nil.
    def run!
      exit_code =
        case @mode
        when :full     then run_full
        when :coverage then run_coverage
        when :profile  then run_profile
        when :generate then run_generate
        else raise Error, "Unknown mode: #{@mode}"
        end
      return exit_code if exit_code.is_a?(Integer)

      warn "TestReportKit: the #{@mode} run produced no exit code — treating it as failed"
      1
    end

    private

    def run_full     = run_pipeline(coverage: true, profiling: true)
    def run_coverage = run_pipeline(coverage: true, profiling: false)
    def run_profile  = run_pipeline(coverage: false, profiling: true)

    # No test run here (this is also what `rake test_report:merge` ends with), but the
    # coverage gates apply to the generated report exactly as they do after a run.
    def run_generate
      generate_report
      check_thresholds(0)
    end

    def run_pipeline(coverage:, profiling:)
      validate_dependencies(require_simplecov: coverage, require_test_prof: profiling)
      setup_simplecov if coverage
      rspec_exit = run_rspec(profiling: profiling, coverage: coverage)
      compute_git_churn
      generate_report
      check_thresholds(incomplete_run_exit(rspec_exit))
    end

    # RSpec exits 0 when the process leaves from inside an example (`exit` reached
    # from code under test): it writes its summary and the later examples never
    # run. The report says so; the exit code has to say so too, or the CI step is
    # green over a report that reads "run did not finish".
    def incomplete_run_exit(rspec_exit)
      return rspec_exit unless rspec_exit == 0 && @test_run.is_a?(Hash) && @test_run[:status] == :errored

      warn "TestReportKit: RSpec exited with code 0 but the test run is not complete " \
           "(#{@test_run[:detail]}) — failing the run"
      1
    end

    # Applies the `fail_on_coverage` / `fail_on_diff_coverage` gates to the report
    # that was just generated and returns the exit code for the whole run.
    #
    # A gate that is enabled but cannot be evaluated (no coverage data, a diff that
    # could not be computed, an unreadable summary) FAILS: passing silently would
    # turn the gate off exactly when something went wrong upstream.
    def check_thresholds(rspec_exit)
      # Gates never mask a failing (or killed) test run: its exit code always wins.
      return rspec_exit unless rspec_exit == 0
      # A :profile run does not collect coverage on purpose; whatever coverage is on
      # disk is left over from an earlier run and must not be gated on.
      return rspec_exit if @mode == :profile
      return rspec_exit unless @config.fail_on_coverage || @config.fail_on_diff_coverage

      failures = gate_failures
      failures.each { |message| warn "TestReportKit: #{message}" }
      failures.empty? ? rspec_exit : 1
    end

    def gate_failures
      summary_path = File.join(@config.output_dir, "summary.json")
      summary = read_summary(summary_path)
      unless summary
        return ["Coverage gates are enabled but #{summary_path} could not be read — " \
                "failing the run rather than passing it unverified"]
      end

      failures = []
      failures << coverage_gate_failure(summary) if @config.fail_on_coverage
      failures << diff_coverage_gate_failure(summary) if @config.fail_on_diff_coverage
      failures.compact
    end

    def coverage_gate_failure(summary)
      coverage_pct = summary["coverage_pct"]
      unless coverage_pct.is_a?(Numeric)
        return "Coverage gate failed: no coverage data was found, so coverage cannot be checked against the " \
               "#{@config.coverage_threshold}% threshold (fail_on_coverage is enabled). " \
               "Check that SimpleCov ran and wrote coverage/.resultset.json"
      end
      return nil unless coverage_pct < @config.coverage_threshold

      "Coverage #{coverage_pct}% is below threshold #{@config.coverage_threshold}%"
    end

    def diff_coverage_gate_failure(summary)
      if @diff_coverage_unavailable_reason
        return "Diff coverage gate failed: diff coverage could not be computed " \
               "(#{@diff_coverage_unavailable_reason}) and fail_on_diff_coverage is enabled"
      end
      # nil means there was nothing to gate (on the base branch itself, or no changed
      # application code) — only an explicit `false` is a failure.
      return nil unless summary["diff_coverage_passed"] == false

      "Diff coverage #{summary['diff_coverage_pct']}% is below threshold #{summary['diff_coverage_threshold']}%"
    end

    def read_summary(path)
      return nil unless File.exist?(path)

      summary = JSON.parse(File.read(path, encoding: "UTF-8").scrub)
      summary.is_a?(Hash) ? summary : nil
    rescue JSON::ParserError, SystemCallError
      nil
    end

    # ── Pipeline steps ──

    def validate_dependencies(require_simplecov: true, require_test_prof: true)
      if require_simplecov
        begin
          Gem::Specification.find_by_name("simplecov")
        rescue Gem::MissingSpecError
          warn "TestReportKit: simplecov gem not found. Add it to your Gemfile's :test group."
        end
      end

      if require_test_prof
        begin
          Gem::Specification.find_by_name("test-prof")
        rescue Gem::MissingSpecError
          warn "TestReportKit: test-prof gem not found. Add it to your Gemfile's :test group."
        end
      end
    end

    def setup_simplecov
      # Only treat the host's SimpleCov as authoritative when it lives in a file that's
      # loaded unconditionally on every RSpec run: `.simplecov` (loaded by SimpleCov gem
      # itself on require) or `spec/spec_helper.rb` (loaded by `--require rails_helper`
      # which always loads spec_helper). `spec/rails_helper.rb` is intentionally NOT
      # checked here — Rails apps frequently gate SimpleCov on `ENV['CI']` there, in
      # which case detection would skip our generated init and no coverage would be
      # collected during local runs.
      %w[.simplecov spec/spec_helper.rb].each do |relative|
        path = File.join(@config.project_root, relative)
        next unless File.exist?(path) && read_text(path).include?("SimpleCov.start")

        puts "TestReportKit: Using existing SimpleCov configuration from #{relative}"
        return
      end

      # Generate SimpleCov init file. The path is absolute because the child `require`s
      # it (see RSPEC_BOOTSTRAP), and a relative path would be searched on $LOAD_PATH.
      init_path = File.expand_path(File.join(@config.project_root, "tmp", "test_report_kit_simplecov_init.rb"))
      FileUtils.mkdir_p(File.dirname(init_path))
      File.write(init_path, simplecov_init_content, encoding: "UTF-8")
      @simplecov_init_path = init_path
      puts "TestReportKit: Generated SimpleCov configuration at #{init_path}"
    end

    def run_rspec(profiling:, coverage:)
      FileUtils.mkdir_p(@config.output_dir)

      output_log = File.join(@config.output_dir, "test_output.log")
      # A run that dies before RSpec opens its output must not be reported with
      # the previous run's results.
      FileUtils.rm_f(File.join(@config.output_dir, "rspec_results.json"))
      FileUtils.rm_f(example_count_file)
      env, cmd_parts = rspec_invocation(profiling: profiling, coverage: coverage)

      puts "TestReportKit: Running RSpec..."
      start_cpu = Process.times
      status, peak_memory_mb = stream_rspec(env, cmd_parts, output_log)
      end_cpu = Process.times

      rspec_exit = rspec_exit_code(status)
      save_resource_usage(start_cpu, end_cpu, peak_memory_mb, rspec_exit, status)

      if profiling
        split_profiler_output(output_log)
        locate_and_copy_factory_prof
        parse_event_prof_text(File.join(@config.output_dir, "event_prof_output.txt"))
        parse_rspec_dissect_text(File.join(@config.output_dir, "rspec_dissect_output.txt"))
      end

      outcome = status&.signaled? ? "was killed; reporting" : "finished with"
      puts "TestReportKit: RSpec #{outcome} exit code #{rspec_exit}"
      rspec_exit
    end

    # Returns [env, argv] for the RSpec child process.
    def rspec_invocation(profiling:, coverage:)
      env = {}
      if profiling && @config.profilers.include?(:factory_prof)
        env["FPROF"] = "json"
      end
      if profiling && @config.profilers.include?(:event_prof)
        env["EVENT_PROF"] = @config.event_prof_event
      end
      if profiling && @config.profilers.include?(:rspec_dissect)
        env["RD_PROF"] = "1"
      end

      # Options before paths: with POSIXLY_CORRECT set, RSpec's option parser stops
      # at the first path and would take "--format" for a spec file.
      rspec_args = ["--format", "json", "--out", File.join(@config.output_dir, "rspec_results.json")]
      # How many examples RSpec sets out to run: see rspec_example_count.rb. The
      # command line's `--require`s come after the ones in `.rspec`, so this
      # loads once the host's helpers have.
      if @config.verify_example_count
        env["TEST_REPORT_KIT_EXAMPLE_COUNT_FILE"] = example_count_file
        rspec_args += ["--require", EXAMPLE_COUNT_PROBE]
      end
      rspec_args += ENV["TEST_REPORT_SPECS"].split if ENV["TEST_REPORT_SPECS"]
      # That JSON formatter is the only one RSpec gets from here, and it writes to a file.
      # RSpec adds its default `progress` formatter only when no formatter at all was
      # given, and a `--format` line in the project's `.rspec` is replaced by the
      # command-line one, not added to it. So the console and `test_output.log` show
      # example progress and failures only if the host brings a formatter another way:
      # one added in `RSpec.configure`, which RSpec keeps next to this one, or a
      # `--format` in `SPEC_OPTS`. RSpec reads `SPEC_OPTS` after the command line, so a
      # formatter there replaces this one and `rspec_results.json` is not written.
      # `--format progress` is not added here all the same: it would stack on a formatter
      # from `RSpec.configure` (Fuubar, documentation). The two then write to the console
      # at once and RSpec's closing summary is printed twice, which duplicates the
      # `Finished in` / `N examples` lines #split_profiler_output cuts the profiler
      # sections at.

      if coverage && @simplecov_init_path
        # Our generated init must run before ANYTHING of the host's is loaded. RSpec
        # requires what the project's `.rspec` lists (`--require rails_helper`) before
        # command-line `--require`s, so passing the init via `--require` lets a
        # `rails_helper` that starts SimpleCov itself win: Coverage is then already
        # running without branch coverage and our `SimpleCov.start` cannot switch it on.
        # Exporting TEST_REPORT_KIT_SIMPLECOV alone is not enough either — the host
        # would skip its own start, but ours would still only run after `rails_helper`
        # had loaded the application, losing every file loaded at boot.
        # So the init is loaded by a tiny bootstrap that then becomes RSpec, and the
        # variable is exported as well so the host's guard holds from the very first line.
        # RbConfig.ruby is the interpreter running this rake task — same Ruby, no PATH lookup.
        env["TEST_REPORT_KIT_SIMPLECOV"] = "1"
        cmd_parts = ["bundle", "exec", RbConfig.ruby, "-e", RSPEC_BOOTSTRAP, "--",
                     File.expand_path(@simplecov_init_path), *rspec_args]
      else
        # Profile-only run, or the host's own SimpleCov configuration is authoritative
        # (see #setup_simplecov): nothing of ours has to be loaded first.
        cmd_parts = ["bundle", "exec", "rspec", *rspec_args]
      end

      [env, cmd_parts]
    end

    # Runs the child and returns [Process::Status, peak memory of the child in MB or nil].
    def stream_rspec(env, cmd_parts, output_log)
      status = nil
      peak_memory_mb = nil

      # Tee the child's combined stdout/stderr to both $stdout (so CI step logs
      # show progress and failures in real time) and `output_log` (the raw bytes;
      # the profiler parsers downstream read it back as UTF-8). `readpartial`
      # forwards each chunk as soon as the OS makes it available; the explicit
      # $stdout.flush keeps GH Actions from buffering line-bursts at job end.
      File.open(output_log, "wb") do |log|
        IO.popen([env, *cmd_parts, err: [:child, :out]], "rb") do |io|
          # `bundle exec` exec()s its command, so io.pid IS the RSpec process. The
          # sampler runs in its own thread and never touches this loop.
          sampler = PeakMemorySampler.new(io.pid).start
          begin
            until io.eof?
              chunk = io.readpartial(4096)
              $stdout.write(chunk)
              $stdout.flush
              log.write(chunk)
            end
          ensure
            # Stopped before the block reaps the child, so the pid cannot have been
            # recycled for an unrelated process while it was still being sampled.
            peak_memory_mb = sampler.stop
          end
        end
        status = $?
      end

      [status, peak_memory_mb]
    end

    # Maps the child's Process::Status to an exit code. A child killed by a signal has
    # no exit status (`exitstatus` is nil); it is reported the way a shell would,
    # as 128 + signal number, so the run fails with a recognisable code.
    def rspec_exit_code(status)
      if status&.signaled?
        signal_number = status.termsig
        signal_name = Signal.signame(signal_number)
        label = signal_name ? "SIG#{signal_name}" : "an unknown signal"
        warn "TestReportKit: RSpec was terminated by #{label} (signal #{signal_number}) before it finished — " \
             "test results, coverage and profiler data may be missing or incomplete"
        if signal_name == "KILL"
          warn "TestReportKit: SIGKILL is most often the kernel's out-of-memory killer: check the memory limit " \
               "of the CI runner, run fewer specs per shard, or set `config.branch_coverage = false`"
        end
        return 128 + signal_number
      end

      exit_status = status&.exitstatus
      return exit_status if exit_status.is_a?(Integer)

      warn "TestReportKit: RSpec's exit status could not be determined — treating the run as failed"
      1
    end

    def compute_git_churn
      # Coerced, not interpolated: `churn_days` is config-supplied and previously
      # reached a shell verbatim. Integer() rejects anything non-numeric outright,
      # and argv form keeps the value away from a shell regardless.
      #
      # The rescue is scoped to the coercion alone — wrapping the whole method would
      # report an unrelated TypeError from File.join/File.write as a bad churn_days.
      days = begin
        raw = @config.churn_days
        # Base 10 is explicit for strings so a zero-padded "08" parses as 8 rather
        # than raising as invalid octal. The base cannot be passed for non-strings,
        # which is why this branches rather than always calling Integer(raw, 10).
        raw.is_a?(String) ? Integer(raw, 10) : Integer(raw)
      rescue ArgumentError, TypeError
        # Churn is a nice-to-have panel, not a gate, so a bad value skips it
        # rather than aborting the run (see "graceful degradation").
        warn "TestReportKit: churn_days must be an integer, got #{@config.churn_days.inspect} — skipping churn"
        return
      end
      # core.quotePath=false: by default git lists a path that has non-ASCII bytes as a
      # quoted, octal-escaped string (`"app/models/caff\303\250.rb"`, quotes included).
      # Churn is looked up by the path coverage reports, so such a file would always
      # show a churn of 0. `-c` on the command line overrides every configuration file.
      output, _stderr, status = Open3.capture3(
        "git", "-c", "core.quotePath=false",
        "log", "--since=#{days} days", "--name-only", "--pretty=format:"
      )
      return unless status.success?

      # git then prints the path's own bytes. Without a UTF-8 locale Ruby tags them
      # US-ASCII, and a non-ASCII file name would abort JSON generation.
      output = output.to_s.dup.force_encoding(Encoding::UTF_8).scrub

      churn = Hash.new(0)
      output.each_line do |line|
        file = line.strip
        next if file.empty?
        churn[file] += 1
      end

      churn_path = File.join(@config.output_dir, "git_churn.json")
      FileUtils.mkdir_p(@config.output_dir)
      write_json(churn_path, { days: days, files: churn })
    rescue Errno::ENOENT
      warn "TestReportKit: git not found — skipping churn"
    end

    def generate_report
      loader = DataLoader.new(config: @config).load_all

      diff_coverage = nil
      @diff_coverage_unavailable_reason = nil
      if loader.simplecov_data
        dc = DiffCoverage.new(coverage_data: loader.simplecov_data, config: @config)
        diff_coverage = dc.call
        # A nil diff is ambiguous on its own. `unavailable_reason` tells "nothing to
        # gate" (nil: on the base branch itself, no changed application code) apart from
        # "the diff could not be computed" (a String: unresolvable base ref, failing
        # git) — #check_thresholds fails the diff gate on the latter. Guarded so the
        # runner also works with a DiffCoverage that does not expose the method.
        @diff_coverage_unavailable_reason = presence(dc.unavailable_reason) if dc.respond_to?(:unavailable_reason)
      else
        @diff_coverage_unavailable_reason = "no coverage data was found"
      end

      metrics = MetricsCalculator.new(
        simplecov_data: loader.simplecov_data,
        rspec_data: loader.rspec_data,
        factory_prof_data: loader.factory_prof_data,
        event_prof_data: loader.event_prof_data,
        rspec_dissect_data: loader.rspec_dissect_data,
        git_churn_data: loader.git_churn_data,
        diff_coverage: diff_coverage,
        config: @config,
        resource_usage_data: loader.resource_usage_data
      ).call
      @test_run = metrics[:test_run]

      md_exporter = MarkdownExporter.new(
        metrics: metrics,
        diff_coverage: diff_coverage,
        config: @config,
        diff_unavailable_reason: reported_diff_unavailable_reason
      )
      markdown_content = md_exporter.build
      md_path = md_exporter.export

      report_path = Generator.new(
        metrics: metrics,
        diff_coverage: diff_coverage,
        data_loader: loader,
        config: @config,
        markdown_content: markdown_content,
        diff_unavailable_reason: reported_diff_unavailable_reason
      ).generate

      summary_path = SummaryExporter.new(
        metrics: metrics,
        diff_coverage: diff_coverage,
        config: @config,
        diff_unavailable_reason: reported_diff_unavailable_reason
      ).export

      puts "TestReportKit: Dashboard → #{report_path}"
      puts "TestReportKit: Summary  → #{summary_path}"
      puts "TestReportKit: Markdown → #{md_path}"
    end

    # What the report says about a missing diff coverage: the reason the gate uses,
    # except after a :profile run. Coverage is not collected there on purpose, so
    # "no coverage data was found" — or a remark about coverage left over from an
    # earlier run — would only be noise in a profiling report.
    def reported_diff_unavailable_reason
      @mode == :profile ? nil : @diff_coverage_unavailable_reason
    end

    # ── Resource usage ──

    # `peak_memory_mb` is the RSpec child's peak RSS as sampled by PeakMemorySampler,
    # or nil (JSON null) when no sample could be taken. It is deliberately never the
    # RSS of this process: the runner's own memory says nothing about the test run.
    # Besides memory and CPU this records how the RSpec process ended. The
    # report needs it: a run killed before RSpec wrote its results leaves nothing
    # else behind to tell "no tests failed" from "the tests never finished".
    def save_resource_usage(start_cpu, end_cpu, peak_memory_mb, rspec_exit = nil, status = nil)
      usage = {
        peak_memory_mb: peak_memory_mb,
        cpu_user_seconds: (end_cpu.cutime - start_cpu.cutime + end_cpu.utime - start_cpu.utime).round(1),
        cpu_system_seconds: (end_cpu.cstime - start_cpu.cstime + end_cpu.stime - start_cpu.stime).round(1),
        rspec_exit_code: rspec_exit,
        rspec_signal: status&.signaled? ? Signal.signame(status.termsig) : nil,
        rspec_expected_examples: expected_example_count
      }

      write_json(File.join(@config.output_dir, "resource_usage.json"), usage)
    rescue StandardError => e
      warn "TestReportKit: #{e.message}"
      nil
    end

    def example_count_file
      File.expand_path(File.join(@config.output_dir, "rspec_expected_examples.txt"))
    end

    # The number the child left in #example_count_file, nil when it left none
    # (it died while loading, or `SPEC_OPTS` took our options away): unknown.
    def expected_example_count
      path = example_count_file
      return nil unless File.exist?(path)

      text = File.read(path, encoding: "UTF-8").strip
      text.match?(/\A\d+\z/) ? text.to_i : nil
    rescue StandardError
      nil
    ensure
      FileUtils.rm_f(path) if path
    end

    # ── Helpers ──

    # Everything this class reads is UTF-8 (or meant to be). The encoding is explicit
    # because CI containers often run without a UTF-8 locale, in which case Ruby's
    # default external encoding is US-ASCII and the first non-ASCII byte — test-prof
    # prints an en dash — makes regexes raise. Captured test output can contain
    # anything a spec printed, so invalid bytes are replaced rather than trusted.
    def read_text(path)
      File.read(path, encoding: "UTF-8").scrub
    end

    def write_text(path, content)
      File.write(path, content, encoding: "UTF-8")
    end

    def write_json(path, data)
      write_text(path, JSON.pretty_generate(data))
    end

    def presence(value)
      text = value.to_s.strip
      text.empty? ? nil : text
    end

    def split_profiler_output(log_path)
      return unless File.exist?(log_path)

      content = read_text(log_path)

      # test-prof prefixes its own output with "[TEST PROF INFO] " — match optionally so
      # both raw RSpec stdout and test-prof-tagged stdout split into the same sections.
      tp_prefix = '(?:\[TEST PROF INFO\] )?'

      if (match = content.match(/#{tp_prefix}EventProf results for .+?(?=\n\n#{tp_prefix}RSpecDissect|\n\nFinished in|\n\n\d+ examples|\z)/m))
        write_text(File.join(@config.output_dir, "event_prof_output.txt"), match[0])
      end

      if (match = content.match(/#{tp_prefix}RSpecDissect report.+?(?=\n\n#{tp_prefix}EventProf|\n\nFinished in|\n\n\d+ examples|\z)/m))
        write_text(File.join(@config.output_dir, "rspec_dissect_output.txt"), match[0])
      end
    end

    def locate_and_copy_factory_prof
      glob = File.join(@config.project_root, "tmp", "test_prof", "test-prof.result*.json")
      source = Dir.glob(glob).max_by { |f| File.mtime(f) }
      return unless source

      dest = File.join(@config.output_dir, "factory_prof.json")
      FileUtils.cp(source, dest)
      puts "TestReportKit: Copied FactoryProf → #{dest}"
    end

    def parse_event_prof_text(text_path)
      return unless text_path && File.exist?(text_path)

      content = strip_ansi(read_text(text_path))
      event_match = content.match(/EventProf results for (.+)/)
      total_match = content.match(/Total time: ([\d:.]+) of ([\d:.]+) \(([\d.]+)%\)/)
      events_match = content.match(/Total events: (\d+)/)
      return unless event_match

      suites = []
      # Handle both en-dash and hyphen: description (location) – time (count / examples) of run_time (pct%)
      # The description is whatever precedes the last parenthesised group before the
      # dash: `RSpec.describe "Orders (admin)"` has parentheses of its own.
      content.scan(/^(.+?) \(([^\n()]+?)\) [\u2013\-] ([\d:.]+) \((\d+) \/ (\d+)\) of ([\d:.]+) \(([\d.]+)%\)/) do
        suites << {
          "description" => $1.strip, "location" => $2, "time" => $3,
          "event_count" => $4.to_i, "example_count" => $5.to_i,
          "run_time" => $6, "percentage" => $7.to_f
        }
      end

      result = {
        "event" => event_match[1].strip,
        "total_time" => total_match&.[](1), "total_run_time" => total_match&.[](2),
        "total_percentage" => total_match&.[](3)&.to_f, "total_events" => events_match&.[](1)&.to_i || 0,
        "suites" => suites
      }

      json_path = File.join(@config.output_dir, "event_prof.json")
      write_json(json_path, result)
      puts "TestReportKit: Parsed EventProf → #{json_path}"
    end

    # test-prof 1.5+ prints one line per suite with the setup time already split:
    #   Desc (location) – SETUP of TOTAL / COUNT (before: B, before let: BL, lazy let: LL)
    # SETUP = B + LL, and BL is the part of B spent evaluating `let`s inside hooks.
    DISSECT_SPLIT_RE = %r{
      ^(.+?)\s\(([^\n()]+?)\)\s[\u2013\-]\s([\d:.]+)\sof\s([\d:.]+)\s/\s(\d+)
      \s\(before:\s([\d:.]+),\sbefore\slet:\s([\d:.]+),\slazy\slet:\s([\d:.]+)\)
    }x

    # Older test-prof prints the same suite in two lists ("by `let` time" and "by
    # `before(:each)` time"), one figure per line:
    #   Desc (location) – TIME of TOTAL (COUNT)
    # with a `(pct%)` between TIME and "of" in still older versions.
    DISSECT_SECTION_RE = /^(.+?) \(([^\n()]+?)\) [\u2013\-] ([\d:.]+)(?: \(([\d.]+)%\))? of ([\d:.]+) \((\d+)\)/

    def parse_rspec_dissect_text(text_path)
      return unless text_path && File.exist?(text_path)

      content = strip_ansi(read_text(text_path))
      total_match = content.match(/Total time: ([\d:.]+)/)

      suites = dissect_split_suites(content)
      suites = dissect_section_suites(content) if suites.empty?

      result = { "total_time" => total_match&.[](1), "suites" => suites }
      json_path = File.join(@config.output_dir, "rspec_dissect.json")
      write_json(json_path, result)
      puts "TestReportKit: Parsed RSpecDissect → #{json_path}"
    end

    # Hook time is reported without the `let`s evaluated inside hooks, and all `let`
    # time together, so that before + let + example adds up to the suite's total.
    def dissect_split_suites(content)
      content.scan(DISSECT_SPLIT_RE).map do |description, location, _setup, total, count, before, before_let, lazy_let|
        total_secs = parse_duration(total)
        let_secs = parse_duration(before_let) + parse_duration(lazy_let)
        before_secs = [parse_duration(before) - parse_duration(before_let), 0.0].max
        example_secs = [total_secs - before_secs - let_secs, 0.0].max

        {
          "description" => description.strip, "location" => location,
          "total_time" => total, "example_count" => count.to_i,
          "before_time" => format_duration_short(before_secs),
          "let_time" => format_duration_short(let_secs),
          "example_time" => format_duration_short(example_secs),
          "before_pct" => dissect_pct(before_secs, total_secs),
          "let_pct" => dissect_pct(let_secs, total_secs),
          "example_pct" => dissect_pct(example_secs, total_secs)
        }
      end.uniq { |suite| suite["location"] }
    end

    # One figure per suite and list: the larger reading per location is kept and
    # shown as hook time, since the two lists cannot be told apart reliably.
    def dissect_section_suites(content)
      suites = []
      content.scan(DISSECT_SECTION_RE) do
        total_secs = parse_duration($5)
        section_secs = parse_duration($3)
        section_pct = $4 ? $4.to_f : (total_secs.zero? ? 0.0 : (section_secs / total_secs * 100))

        existing = suites.find { |s| s["location"] == $2 }
        next if existing && existing[:_section_secs] >= section_secs
        suites.delete(existing) if existing

        example_secs = [total_secs - section_secs, 0.0].max

        suites << {
          "description" => $1.strip, "location" => $2,
          "total_time" => $5, "example_count" => $6.to_i,
          "before_time" => format_duration_short(section_secs),
          "let_time" => "00:00.000",
          "example_time" => format_duration_short(example_secs),
          "before_pct" => section_pct.round(1),
          "let_pct" => 0.0,
          "example_pct" => (100 - section_pct).round(1),
          :_section_secs => section_secs
        }
      end
      suites.each { |s| s.delete(:_section_secs) }
    end

    def dissect_pct(part_secs, total_secs)
      total_secs.zero? ? 0.0 : (part_secs / total_secs * 100).round(1)
    end

    def strip_ansi(text)
      text.gsub(/\e\[\d+(?:;\d+)*m/, "")
    end

    def parse_duration(str)
      return 0.0 unless str
      parts = str.split(":")
      parts[-2].to_f * 60 + parts[-1].to_f
    end

    def format_duration_short(seconds)
      mins = (seconds / 60).floor
      secs = seconds % 60
      format("%02d:%06.3f", mins, secs)
    end

    def simplecov_init_content
      # TEST_REPORT_KIT_SIMPLECOV signals to host code (e.g. spec/rails_helper.rb) that
      # TestReportKit is driving SimpleCov; the host reads it to skip its own
      # SimpleCov.start and avoid resetting our formatters / command_name. The runner
      # also exports it to the RSpec child (see #rspec_invocation), which loads this
      # file before RSpec starts; it is set here too so the init still works if it is
      # required some other way.
      #
      # Branch coverage is what `config.branch_coverage` controls: Ruby's Coverage
      # cannot have it switched on once it is running, and it costs memory, so it is
      # decided here, at the single place where coverage is started.
      branch_coverage =
        if @config.branch_coverage
          "enable_coverage :branch"
        else
          "# Branch coverage is off (TestReportKit `config.branch_coverage = false`)"
        end

      <<~RUBY
        # Auto-generated by TestReportKit — do not edit
        ENV['TEST_REPORT_KIT_SIMPLECOV'] = '1'

        require 'simplecov'

        SimpleCov.command_name "RSpec-\#{ENV['TEST_ENV_NUMBER'] || 0}" if ENV['TEST_ENV_NUMBER']

        # SimpleCov 1.0 renamed `add_filter` / `add_group` to `skip` / `group` and prints
        # a deprecation warning for every call of an old name; SimpleCov 0.x has the old
        # names only. SimpleCov itself is asked which names it has, and receives the
        # calls, because inside the `start` block of 0.x `self` is a DSL proxy.
        skip_files   = SimpleCov.method(SimpleCov.respond_to?(:skip) ? :skip : :add_filter)
        define_group = SimpleCov.method(SimpleCov.respond_to?(:group) ? :group : :add_group)

        SimpleCov.start 'rails' do
          #{branch_coverage}

          # Top-level directories only. A string filter matches anywhere in the
          # path, which also dropped app/vendor/payout.rb or app/services/db/x.rb
          # and left them at 0% in diff coverage. SimpleCov 0.x matches against
          # "/spec/a.rb", 1.x against "spec/a.rb": hence the optional slash.
          skip_files.call %r{\\A/?(?:spec|config|db|vendor)/}

          define_group.call 'Models', 'app/models'
          define_group.call 'Controllers', 'app/controllers'
          define_group.call 'Services', 'app/services'
          define_group.call 'Jobs', 'app/jobs'
          define_group.call 'Mailers', 'app/mailers'
          define_group.call 'Serializers', 'app/serializers'

          # SimpleCov stores the run's result in coverage/.resultset.json itself (its
          # result merging, on by default), whichever formatter is set. DataLoader and
          # ParallelMerger read that file, so no JSON formatter is needed.
          formatter SimpleCov::Formatter::HTMLFormatter

          # Threshold gating is handled by TestReportKit (`fail_on_coverage` config) so the
          # rake task's exit code reflects the gem's gate, not SimpleCov's own check.
        end
      RUBY
    end

    # Tracks the peak resident memory (RSS) of ANOTHER process — the RSpec child —
    # from a background thread, because nothing Ruby exposes reports a child's peak
    # memory after it has exited.
    #
    # On Linux each sample reads `VmHWM` from /proc/<pid>/status: the kernel's own
    # high-water mark, so a spike between two samples is still caught by the next
    # one (`VmRSS` is the fallback). Elsewhere it asks `ps` for the current RSS, which
    # can miss a spike shorter than the interval. Either way only what happens after
    # the last sample of a dying process is lost.
    #
    # Sampling is best effort and must never disturb the run: every failure is
    # swallowed and simply means "no sample"; #stop returns nil if none was taken.
    class PeakMemorySampler
      PROCFS_INTERVAL = 0.2 # seconds; a /proc read costs microseconds
      PS_INTERVAL     = 0.5 # seconds; each sample spawns a `ps`
      STOP_TIMEOUT    = 2   # seconds to wait for the thread before giving up on it

      def initialize(pid, interval: nil)
        @pid = pid
        @procfs = File.exist?("/proc/self/status")
        @interval = interval || (@procfs ? PROCFS_INTERVAL : PS_INTERVAL)
        @peak_kb = nil
        @stopped = false
        @unavailable = false
        @mutex = Mutex.new
        @wakeup = ConditionVariable.new
        @thread = nil
      end

      def start
        @thread ||= Thread.new { sample_until_stopped }
        @thread.report_on_exception = false
        self
      rescue StandardError
        self
      end

      # Stops sampling and returns the peak in megabytes (Integer), or nil when the
      # process could not be sampled even once. Safe to call more than once.
      def stop
        @mutex.synchronize do
          @stopped = true
          @wakeup.broadcast
        end
        thread = @thread
        thread.kill if thread && !thread.join(STOP_TIMEOUT)
        peak_mb
      rescue StandardError
        nil
      end

      def peak_mb
        peak_kb = @mutex.synchronize { @peak_kb }
        peak_kb && (peak_kb / 1024.0).round
      end

      private

      def sample_until_stopped
        loop do
          record(take_sample)
          break if wait_for_stop
        end
        record(take_sample) # one last look, in case the process outlived its output
      rescue StandardError
        nil
      end

      # Sleeps for the interval, waking up at once when #stop is called.
      def wait_for_stop
        @mutex.synchronize do
          @wakeup.wait(@mutex, @interval) unless @stopped
          @stopped
        end
      end

      def record(sample)
        return unless sample.is_a?(Integer) && sample.positive?

        @mutex.synchronize { @peak_kb = sample if @peak_kb.nil? || sample > @peak_kb }
      end

      def take_sample
        return nil if @unavailable

        sample_kb
      rescue StandardError
        nil
      end

      def sample_kb
        @procfs ? procfs_peak_kb : ps_rss_kb
      end

      # Read as bytes: the file also carries the process name, which need not be
      # valid in any encoding. A zombie (exited, not yet reaped) has no Vm* lines.
      def procfs_peak_kb
        status = File.binread("/proc/#{@pid}/status")
        (status[/^VmHWM:\s+(\d+)/, 1] || status[/^VmRSS:\s+(\d+)/, 1])&.to_i
      rescue SystemCallError
        nil # the process is gone
      end

      def ps_rss_kb
        output, status = Open3.capture2("ps", "-o", "rss=", "-p", @pid.to_s, err: File::NULL)
        status.success? ? output[/\d+/]&.to_i : nil
      rescue Errno::ENOENT
        @unavailable = true # no `ps` here: stop spawning attempts for the rest of the run
        nil
      end
    end
  end
end
