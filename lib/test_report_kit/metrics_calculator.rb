# frozen_string_literal: true

require_relative "text"
require_relative "coverage_pct"

module TestReportKit
  class MetricsCalculator
    include Text

    # FactoryProf's total is a duration in one of three forms, depending on who
    # wrote the file:
    #   "00:45.230"  test-prof 1.3.3-1.6.x, Float#duration: "%02d:%02d.%03d" of
    #                minutes, seconds and milliseconds. Minutes are not capped at
    #                59 and there is no hours field ("125:03.250"); further
    #                base-60 groups are read anyway so "1:02:03" is not zero.
    #   45.23        test-prof 1.7, the raw number of seconds.
    #   "45.23s"     ParallelMerger, the sum over the nodes.
    FACTORY_TIME_CLOCK_RE   = /\A\d+(?::\d+)+(?:\.\d+)?\z/
    FACTORY_TIME_SECONDS_RE = /\A(\d+(?:\.\d+)?(?:e[+-]?\d+)?)\s*s?\z/i

    private_constant :FACTORY_TIME_CLOCK_RE, :FACTORY_TIME_SECONDS_RE

    def initialize(simplecov_data:, rspec_data:, factory_prof_data:,
                   event_prof_data:, rspec_dissect_data:, git_churn_data:,
                   diff_coverage:, config: TestReportKit.configuration, resource_usage_data: nil)
      @simplecov     = simplecov_data
      @rspec         = rspec_data
      @factory_prof  = factory_prof_data
      @event_prof    = event_prof_data
      @rspec_dissect = rspec_dissect_data
      @git_churn     = git_churn_data
      @diff_coverage = diff_coverage
      @config        = config
      @resource_usage = resource_usage_data.is_a?(Hash) ? resource_usage_data : {}
    end

    def call
      {
        overall_coverage: overall_coverage,
        file_coverage: file_coverage_list,
        rspec_summary: rspec_summary,
        test_run: test_run,
        slowest_tests: slowest_tests,
        failed_tests: failed_tests,
        test_time_distribution: test_time_distribution,
        time_by_file: time_by_file,
        factory_health: factory_health,
        risk_scores: risk_scores,
        insights: insights,
        pr_metrics: pr_metrics
      }
    end

    private

    # ── PR scope ──
    #
    # When diff coverage is available we expose a "PR scope" — the set of
    # source files changed in the current branch plus the rspec examples
    # whose spec file maps to one of those source files (Rails convention:
    # `app/X/Y.rb` ↔ `spec/X/Y_spec.rb`, `lib/X.rb` ↔ `spec/X_spec.rb` or
    # `spec/lib/X_spec.rb`). Used by the dashboard's PR-only filter and by
    # the markdown exporter to scope the comment to PR-related metrics.

    def pr_metrics
      return nil unless @diff_coverage

      # Paths are whatever bytes `git diff` printed, in the locale's encoding.
      pr_paths = @diff_coverage.files.map { |f| utf8(f.path) }
      pr_spec_paths = pr_paths.flat_map { |p| candidate_spec_paths(p) }.uniq

      pr_examples = (@rspec&.dig("examples") || []).select do |e|
        pr_spec_paths.include?(normalize_spec_path(e["file_path"]))
      end

      total_time = pr_examples.sum { |e| (e["run_time"] || 0).to_f }
      slowest = pr_examples
        .select { |e| e["run_time"] && e["status"] != "pending" }
        .sort_by { |e| -e["run_time"] }
        .first(5)
        .map { |e| map_test(e) }

      passes = pr_examples.count { |e| e["status"] == "passed" }
      failures = pr_examples.count { |e| e["status"] == "failed" }

      {
        file_count: pr_paths.size,
        diff_coverage_pct: @diff_coverage.diff_coverage_pct,
        diff_coverage_threshold: @diff_coverage.threshold,
        diff_coverage_passed: @diff_coverage.passed,
        files: @diff_coverage.files.map do |f|
          {
            path: utf8(f.path),
            coverage_pct: f.diff_coverage_pct,
            uncovered: f.uncovered_lines.size,
            not_loaded: f.not_loaded
          }
        end,
        related_test_count: pr_examples.size,
        related_passes: passes,
        related_failures: failures,
        related_total_test_time: total_time.round(2),
        related_total_test_time_formatted: format_duration(total_time),
        related_slowest_tests: slowest,
        pr_paths: pr_paths,
        pr_spec_paths: pr_spec_paths
      }
    end

    def candidate_spec_paths(source_path)
      return [] unless source_path.end_with?(".rb")

      paths = []
      if source_path.start_with?("app/")
        inner = source_path.sub(%r{^app/}, "").sub(/\.rb$/, "")
        paths << "spec/#{inner}_spec.rb"
      elsif source_path.start_with?("lib/")
        inner = source_path.sub(%r{^lib/}, "").sub(/\.rb$/, "")
        paths << "spec/#{inner}_spec.rb"
        paths << "spec/lib/#{inner}_spec.rb"
      end
      paths
    end

    # ── Overall coverage ──

    def overall_coverage
      return nil unless @simplecov

      total = covered = branch_total = branch_covered = 0

      @simplecov.each_value do |data|
        t, c = count_coverage(lines_of(data))
        total += t
        covered += c

        bt, bc = count_branches(data)
        branch_total += bt
        branch_covered += bc
      end

      {
        total_lines: total, covered_lines: covered, missed_lines: total - covered,
        coverage_pct: total > 0 ? percentage(covered, total) : 0.0,
        branch_total: branch_total, branch_covered: branch_covered,
        # nil, not 0.0, when no branch data was collected at all (SimpleCov
        # without `enable_coverage :branch`): "0.0%" would read as "no branch
        # is covered". Consumers render nil as "not collected".
        branch_coverage_pct: branch_total > 0 ? percentage(branch_covered, branch_total) : nil
      }
    end

    def lines_of(data)
      data.is_a?(Hash) ? data["lines"] : data
    end

    def count_coverage(lines_array)
      total = covered = 0
      (lines_array || []).each do |count|
        next unless count.is_a?(Numeric) # nil = not executable
        total += 1
        covered += 1 if count > 0
      end
      [total, covered]
    end

    # SimpleCov branch data: { condition => { arm => hit_count } }. Absent for
    # line-only resultsets (a bare array, no "branches" key, or a null value).
    def count_branches(data)
      branches = data.is_a?(Hash) ? data["branches"] : nil
      return [0, 0] unless branches.is_a?(Hash)

      total = covered = 0
      branches.each_value do |arms|
        next unless arms.is_a?(Hash)

        arms.each_value do |count|
          total += 1
          covered += 1 if count.to_i > 0
        end
      end
      [total, covered]
    end

    def percentage(part, whole)
      CoveragePct.of(part, whole)
    end

    # ── Per-file coverage ──

    # Memoised: five consumers (file_coverage, risk_scores, high_risk,
    # over_tested, untested_hot_paths) read this list, and building it walks
    # every line of every tracked file. The entries are shared between those
    # consumers, so treat them as read-only (over_tested uses #merge).
    def file_coverage_list
      @file_coverage_list ||= build_file_coverage_list
    end

    def build_file_coverage_list
      return [] unless @simplecov

      churn_files = @git_churn&.dig("files") || {}

      @simplecov.map do |abs_path, data|
        relative = strip_to_relative(abs_path)

        total, covered = count_coverage(lines_of(data))
        cov_pct = total > 0 ? percentage(covered, total) : 0.0
        churn = churn_files[relative] || 0
        risk = (churn * (100 - cov_pct)).round(0)

        b_total, b_covered = count_branches(data)
        branch_pct = b_total > 0 ? percentage(b_covered, b_total) : nil

        {
          path: relative,
          total_lines: total,
          covered_lines: covered,
          missed_lines: total - covered,
          coverage_pct: cov_pct,
          branch_coverage_pct: branch_pct,
          churn: churn,
          risk_score: risk
        }
      end.sort_by { |f| -f[:risk_score] }
    end

    # ── RSpec summary ──

    def rspec_summary
      return nil unless @rspec

      summary = @rspec["summary"] || {}
      {
        duration_seconds: summary["duration"],
        duration_formatted: format_duration(summary["duration"]),
        example_count: summary["example_count"],
        failure_count: summary["failure_count"],
        pending_count: summary["pending_count"],
        errors_outside_count: summary["errors_outside_of_examples_count"].to_i
      }
    end

    # ── Did the run finish? ──
    #
    # "0 failures" is not "all passing": RSpec counts an error raised while a spec
    # file loads outside of the examples (and runs none of them), and a run that
    # was killed leaves no results at all. Both used to show a green badge.
    #
    #   :passed   every example ran and none failed
    #   :failed   at least one example failed
    #   :errored  RSpec did not finish cleanly, whatever the failure count says
    #   :unknown  there are no test results and nothing says why
    #
    # `detail` is one line for a reader; `messages` is what RSpec printed for the
    # errors outside of examples. Both are untrusted text.
    MAX_RUN_MESSAGES = 5
    MAX_RUN_MESSAGE_BYTES = 4_000
    ANSI_ESCAPE_RE = /\e\[[0-9;]*[A-Za-z]/
    # "[node] " is what ParallelMerger puts before a shard's message.
    RUN_OPTIONS_MESSAGE_RE = /\A(?:\[[^\]\n]*\] )?Run options:/
    # How RSpec opens every error outside of an example: "An error occurred while
    # loading ./spec/a_spec.rb.", "An error occurred in a `before(:suite)` hook."
    NON_EXAMPLE_ERROR_RE = /An error occurred/
    private_constant :MAX_RUN_MESSAGES, :MAX_RUN_MESSAGE_BYTES, :ANSI_ESCAPE_RE,
                     :RUN_OPTIONS_MESSAGE_RE, :NON_EXAMPLE_ERROR_RE

    def test_run
      summary = @rspec.is_a?(Hash) && @rspec["summary"].is_a?(Hash) ? @rspec["summary"] : nil
      facts = {
        summary: summary,
        errors: summary ? summary["errors_outside_of_examples_count"].to_i : 0,
        failures: summary ? summary["failure_count"].to_i : 0,
        examples: summary ? summary["example_count"].to_i : 0,
        after_hook_errors: after_hook_error_count,
        unfinished: unfinished_example_count,
        short_runs: short_runs,
        silent_nodes: node_names(@rspec.is_a?(Hash) ? @rspec["_nodes_without_results"] : nil),
        exit_code: @resource_usage["rspec_exit_code"].is_a?(Integer) ? @resource_usage["rspec_exit_code"] : nil,
        signal: @resource_usage["rspec_signal"].is_a?(String) && !@resource_usage["rspec_signal"].empty? ? utf8(@resource_usage["rspec_signal"]) : nil
      }
      status, detail, finished = test_run_verdict(facts)

      {
        status: status,
        detail: detail,
        # false: the results are incomplete. true with :errored: the examples
        # have their results, and the process failed around them (an after
        # hook, an at_exit hook).
        finished: finished,
        errors_outside_count: facts[:errors],
        exit_code: facts[:exit_code],
        signal: facts[:signal],
        messages: status == :errored ? run_messages : []
      }
    end

    # [status, detail, finished]. Order matters: what makes the results
    # incomplete comes before what the examples themselves say, so a failing
    # example on one node cannot hide a node that never reported.
    def test_run_verdict(facts)
      exit_code = facts[:exit_code]
      failed_exit = exit_code && !exit_code.zero?

      if facts[:signal]
        nodes = node_names(@resource_usage["rspec_killed_nodes"])
        [:errored, with_nodes("RSpec was killed by SIG#{facts[:signal]} before it finished (exit code #{exit_code || '?'})", nodes), false]
      elsif facts[:errors].positive?
        # An after(:context) or after(:suite) hook runs once its examples are
        # done: the error fails the run and takes no result away.
        after_hooks_only = facts[:after_hook_errors] >= facts[:errors] && facts[:unfinished].zero? && facts[:silent_nodes].empty?
        if after_hooks_only && facts[:short_runs].any?
          # The hook error is real, and it is not the news: examples are missing.
          [:errored, short_run_detail(facts[:short_runs], exit_code), false]
        else
          where = after_hooks_only ? "in an after hook, once the examples had run" : "outside of examples"
          [:errored, "#{count_of(facts[:errors], 'error')} occurred #{where}", after_hooks_only]
        end
      elsif facts[:silent_nodes].any?
        [:errored, with_nodes("#{count_of(facts[:silent_nodes].size, 'node')} left no test results", facts[:silent_nodes]), false]
      elsif facts[:unfinished].positive?
        [:errored, "#{count_of(facts[:unfinished], 'example')} did not complete: the process exited inside an example", false]
      elsif facts[:summary].nil?
        failed_exit ? [:errored, "RSpec exited with code #{exit_code} and left no test results", false] : [:unknown, nil, false]
      elsif facts[:short_runs].any?
        [:errored, short_run_detail(facts[:short_runs], exit_code), false]
      elsif facts[:failures].positive?
        [:failed, nil, true]
      elsif failed_exit
        nodes = node_names(@resource_usage["rspec_failed_nodes"])
        if facts[:examples].zero?
          [:errored, with_nodes("RSpec exited with code #{exit_code} without running an example", nodes), false]
        elsif expected_examples_known?
          # Every example it set out to run has a result: what failed came after.
          [:errored, with_nodes("RSpec exited with code #{exit_code} after every example ran without a failure " \
                                "(an at_exit hook can do this: SimpleCov's minimum coverage, for one)", nodes), true]
        else
          # Results written by an older version do not say how many examples
          # RSpec meant to run: the wording does not promise that all of them did.
          [:errored, with_nodes("RSpec exited with code #{exit_code} without reporting a failure " \
                                "(an at_exit hook can do this: SimpleCov's minimum coverage, for one)", nodes), true]
        end
      else
        [:passed, nil, true]
      end
    end

    # Runs that ended with fewer finished examples than they set out to run and
    # without a failure of their own: [[node or nil, finished, expected], ...].
    # An `exit` in a before(:context) or before(:suite) hook does this, and so
    # does an interrupt; RSpec then writes a summary with 0 failures, and may
    # exit 0. A run with a failure is left alone: `--fail-fast` stops early on
    # purpose. The expected number comes from the runner (rspec_example_count.rb);
    # without it nothing is claimed.
    def short_runs
      examples = @rspec.is_a?(Hash) && @rspec["examples"].is_a?(Array) ? @rspec["examples"].grep(Hash) : nil
      return [] unless examples

      by_node = @resource_usage["rspec_expected_examples_by_node"]
      runs =
        if by_node.is_a?(Hash)
          grouped = examples.group_by { |example| example["_node"] }
          by_node.map { |node, expected| [utf8(node.to_s), grouped[node] || [], expected] }
        else
          [[nil, examples, @resource_usage["rspec_expected_examples"]]]
        end

      runs.filter_map do |node, node_examples, expected|
        next unless expected.is_a?(Integer)
        next if node_examples.any? { |example| example["status"] == "failed" }

        finished = node_examples.count { |example| FINAL_EXAMPLE_STATUSES.include?(example["status"]) }
        [node, finished, expected] if finished < expected
      end
    end

    def short_run_detail(runs, exit_code)
      ended = exit_code && !exit_code.zero? ? "RSpec exited with code #{exit_code}" : "RSpec stopped"
      why = "without reporting a failure: a hook that calls exit, or an interrupt, does this"
      node, finished, expected = runs.first
      return "#{ended} after #{finished} of #{count_of(expected, 'example')} #{why}" if runs.size == 1 && node.nil?

      nodes = runs.map { |name, done, total| "#{name} (#{done} of #{count_of(total, 'example')})" }
      with_nodes("#{count_of(runs.size, 'node')} stopped before running every example #{why}", nodes)
    end

    # Whether the runner recorded how many examples RSpec set out to run, for
    # the run or for every node of a merge that reported an exit code.
    def expected_examples_known?
      by_node = @resource_usage["rspec_expected_examples_by_node"]
      return @resource_usage["rspec_expected_examples"].is_a?(Integer) unless by_node.is_a?(Hash)

      failed = node_names(@resource_usage["rspec_failed_nodes"])
      failed.any? && failed.all? { |node| by_node[node].is_a?(Integer) }
    end

    # RSpec gives an example one of three final statuses. One without any is an
    # example the process exited in (`exit` reached from code under test): RSpec
    # still writes its summary and exits 0, with every later example missing.
    FINAL_EXAMPLE_STATUSES = %w[passed failed pending].freeze
    private_constant :FINAL_EXAMPLE_STATUSES

    def unfinished_example_count
      examples = @rspec.is_a?(Hash) ? @rspec["examples"] : nil
      return 0 unless examples.is_a?(Array)

      examples.count { |example| example.is_a?(Hash) && !FINAL_EXAMPLE_STATUSES.include?(example["status"]) }
    end

    # How many of RSpec's errors outside of examples came from an
    # after(:context) or after(:suite) hook, going by how RSpec words them.
    AFTER_HOOK_ERROR_RE = /An error occurred in an? `after\(:(?:context|all|suite)\)` hook/
    private_constant :AFTER_HOOK_ERROR_RE

    def after_hook_error_count
      messages = @rspec.is_a?(Hash) ? Array(@rspec["messages"]).grep(String) : []
      messages.count { |message| utf8(message).match?(AFTER_HOOK_ERROR_RE) }
    end

    def node_names(value)
      Array(value).grep(String).map { |name| utf8(name) }
    end

    def with_nodes(detail, nodes)
      nodes.empty? ? detail : "#{detail} — #{nodes.size == 1 ? 'node' : 'nodes'}: #{nodes.join(', ')}"
    end

    def count_of(number, noun)
      "#{number} #{number == 1 ? noun : "#{noun}s"}"
    end

    # The messages that explain a run that went wrong, the ones about an error
    # first. RSpec files everything it says outside of an example under
    # "messages": the load error, and also "Run options: include {...}" for any
    # suite that filters by tag — once per shard in a merged report, which would
    # fill the few lines shown before the error is reached.
    def run_messages
      messages = @rspec.is_a?(Hash) ? Array(@rspec["messages"]).grep(String) : []
      texts = messages.filter_map do |message|
        text = utf8(message).gsub(ANSI_ESCAPE_RE, "").strip
        text unless text.empty? || text.match?(RUN_OPTIONS_MESSAGE_RE)
      end

      errors, others = texts.partition { |text| text.match?(NON_EXAMPLE_ERROR_RE) }
      (errors + others).first(MAX_RUN_MESSAGES).map do |text|
        text.bytesize > MAX_RUN_MESSAGE_BYTES ? "#{text.byteslice(0, MAX_RUN_MESSAGE_BYTES).scrub('')}…" : text
      end
    end

    # ── Slowest tests ──

    def slowest_tests
      return [] unless @rspec && @rspec["examples"]

      @rspec["examples"]
        .select { |e| e["run_time"] && e["status"] != "pending" }
        .sort_by { |e| -e["run_time"] }
        .first(20)
        .map { |e| map_test(e) }
    end

    def failed_tests
      return [] unless @rspec && @rspec["examples"]

      @rspec["examples"]
        .select { |e| e["status"] == "failed" }
        .map { |e| map_test(e) }
    end

    # With `--force-color` RSpec colours the diff inside a failure message, and
    # the escape codes would be printed as they are in the dashboard and report.md.
    def without_ansi(text)
      text.is_a?(String) ? utf8(text).gsub(ANSI_ESCAPE_RE, "") : text
    end

    def map_test(e)
      exc = e["exception"]
      {
        description: e["full_description"] || e["description"],
        file: "#{e['file_path']}:#{e['line_number']}",
        duration: (e["run_time"] || 0).round(2),
        status: e["status"],
        slow: (e["run_time"] || 0) >= @config.slow_test_threshold,
        exception: exc ? { class: exc["class"], message: without_ansi(exc["message"]), backtrace: (exc["backtrace"] || [])[0..7] } : nil
      }
    end

    # ── Time distribution ──

    def test_time_distribution
      return nil unless @rspec && @rspec["examples"]

      buckets = [
        { label: "<0.01s", min: 0, max: 0.01, count: 0, color: "var(--green)" },
        { label: "0.01–0.05s", min: 0.01, max: 0.05, count: 0, color: "var(--green)" },
        { label: "0.05–0.1s", min: 0.05, max: 0.1, count: 0, color: "var(--yellow)" },
        { label: "0.1–0.5s", min: 0.1, max: 0.5, count: 0, color: "var(--yellow)" },
        { label: "0.5–1s", min: 0.5, max: 1.0, count: 0, color: "var(--orange)" },
        { label: ">1s", min: 1.0, max: Float::INFINITY, count: 0, color: "var(--red)" }
      ]

      @rspec["examples"].each do |e|
        t = e["run_time"] || 0
        bucket = buckets.find { |b| t >= b[:min] && t < b[:max] }
        bucket[:count] += 1 if bucket
      end

      max_count = buckets.map { |b| b[:count] }.max
      buckets.each { |b| b[:pct] = max_count > 0 ? (b[:count].to_f / max_count * 100).round(0) : 0 }
      buckets
    end

    # ── Time by file ──

    def time_by_file
      return [] unless @rspec && @rspec["examples"]

      grouped = @rspec["examples"]
        .select { |e| e["run_time"] && e["status"] != "pending" }
        .group_by { |e| e["file_path"] }

      grouped.map do |file, examples|
        total = examples.sum { |e| e["run_time"] || 0 }
        slowest = examples.max_by { |e| e["run_time"] || 0 }
        {
          file: file,
          total_time: total.round(3),
          count: examples.size,
          avg_time: (total / examples.size).round(3),
          slowest_description: slowest&.dig("full_description"),
          slowest_duration: slowest&.dig("run_time")&.round(3)
        }
      end.sort_by { |f| -f[:total_time] }
    end

    # ── Factory health ──

    def factory_health
      return nil unless @factory_prof

      grand_total = @factory_prof["total_count"].to_f
      grand_time = parse_factory_time(@factory_prof["total_time"])

      stats = (@factory_prof["stats"] || []).map do |s|
        cascade_ratio = s["top_level_count"].to_i > 0 ? (s["total_count"].to_f / s["top_level_count"]).round(1) : 0
        dep_per_call = [(cascade_ratio - 1).round(1), 0].max
        time_val = parse_factory_time(s["total_time"])
        count_pct = grand_total > 0 ? (s["total_count"].to_f / grand_total * 100).round(1) : 0
        time_pct = grand_time > 0 ? (time_val / grand_time * 100).round(1) : 0
        stub_saves = (s["total_count"] * 0.5).round
        stub_time = (time_val * 0.5).round(1)
        {
          name: s["name"],
          total_count: s["total_count"],
          top_level_count: s["top_level_count"],
          cascade_ratio: cascade_ratio,
          dep_per_call: dep_per_call,
          total_time: s["total_time"],
          top_level_time: s["top_level_time"],
          count_pct: count_pct,
          time_pct: time_pct,
          stub_saves: stub_saves,
          stub_time_saved: stub_time
        }
      end

      {
        total_count: @factory_prof["total_count"],
        total_top_level_count: @factory_prof["total_top_level_count"],
        total_time: @factory_prof["total_time"],
        total_uniq_factories: @factory_prof["total_uniq_factories"],
        stats: stats,
        suggestions: factory_suggestions(stats)
      }
    end

    def factory_suggestions(stats)
      suggestions = []
      stats.each do |s|
        if s[:cascade_ratio] >= 3 && s[:total_count] >= 100
          suggestions << {
            severity: s[:cascade_ratio] >= 5 ? "critical" : "high",
            factory: s[:name],
            message: "`:#{s[:name]}` has cascade ratio #{s[:cascade_ratio]}x " \
                     "(#{s[:total_count]} total / #{s[:top_level_count]} top-level). " \
                     "Consider using `build_stubbed` or traits to reduce unnecessary associations."
          }
        end
        if s[:total_count] >= 500 && s[:cascade_ratio] < 2
          suggestions << {
            severity: "medium",
            factory: s[:name],
            message: "`:#{s[:name]}` is created #{s[:total_count]} times. " \
                     "Consider using `let_it_be` from test-prof to share across examples."
          }
        end
      end
      suggestions
    end

    # ── Risk scores ──

    def risk_scores
      file_coverage_list.select { |f| f[:risk_score] > 0 }
    end

    # ── Insights ──

    def insights
      {
        high_risk: high_risk_files,
        over_tested: over_tested_files,
        false_security: false_security_files,
        untested_hot_paths: untested_hot_paths
      }
    end

    def high_risk_files
      file_coverage_list.select { |f| f[:churn] > 5 && f[:coverage_pct] < 70 }
    end

    # Coverage > 90% and more than 10s spent in the file's own specs. "Own
    # specs" is the same mapping the PR scope uses (candidate_spec_paths), so
    # the two features cannot disagree about which spec belongs to a file.
    def over_tested_files
      return [] unless @rspec && @rspec["examples"]

      file_times = Hash.new(0.0)
      @rspec["examples"].each do |e|
        file_times[normalize_spec_path(e["file_path"])] += (e["run_time"] || 0).to_f
      end

      file_coverage_list.filter_map do |f|
        next unless f[:coverage_pct] > 90

        test_time = candidate_spec_paths(f[:path]).sum { |spec_path| file_times.fetch(spec_path, 0.0) }
        next unless test_time > 10

        f.merge(total_test_time: test_time.round(1))
      end
    end

    # RSpec reports "./spec/x_spec.rb"; candidate_spec_paths yields "spec/x_spec.rb".
    def normalize_spec_path(file_path)
      file_path.to_s.sub(%r{\A\./}, "")
    end

    def false_security_files
      return [] unless @rspec_dissect && @rspec_dissect["suites"]

      @rspec_dissect["suites"].filter_map do |suite|
        before_pct = suite["before_pct"] || 0
        let_pct = suite["let_pct"] || 0
        hook_pct = before_pct + let_pct
        next unless hook_pct > 70

        {
          location: suite["location"],
          description: suite["description"],
          total_time: suite["total_time"],
          hook_time: hook_time(suite),
          example_time: suite["example_time"],
          hook_pct: hook_pct.round(1)
        }
      end
    end

    # Hook % is before + let, so the time shown next to it is their sum as well.
    def hook_time(suite)
      seconds = parse_factory_time(suite["before_time"]) + parse_factory_time(suite["let_time"])
      format("%02d:%06.3f", (seconds / 60).floor, seconds % 60)
    end

    def untested_hot_paths
      return [] unless @git_churn

      churn_files = @git_churn["files"] || {}
      coverage_map = file_coverage_list.each_with_object({}) { |f, h| h[f[:path]] = f[:coverage_pct] }
      fnm_flags = File::FNM_PATHNAME | File::FNM_EXTGLOB

      churn_files.filter_map do |path, commits|
        # Only flag files that SimpleCov could have tracked. Without this, churned
        # non-Ruby files (locales, schema.rb, migrations, JSON fixtures) show up
        # as "0% coverage" hot paths even though they're not testable code.
        next unless File.fnmatch?(@config.simplecov_track_files, path, fnm_flags)

        cov = coverage_map[path]
        next unless commits > 10 && (cov.nil? || cov < 40)

        { path: path, churn: commits, coverage_pct: cov || 0.0 }
      end.sort_by { |f| -f[:churn] }
    end

    # ── Helpers ──

    def strip_to_relative(abs_path)
      utf8(abs_path).sub(project_root_prefix, "")
    end

    # project_root defaults to Dir.pwd, which is tagged with the locale's
    # encoding: ASCII-8BIT when no locale is set. A regexp built from that does
    # not match the UTF-8 paths SimpleCov reports as soon as the directory name
    # has a non-ASCII character, so the root is read as UTF-8 first.
    def project_root_prefix
      @project_root_prefix ||= %r{\A#{Regexp.escape(utf8(@config.project_root))}/?}
    end

    # "—" for anything but a finite number: #floor raises FloatDomainError on
    # infinity, which a JSON file can carry (1e999 parses to it).
    def format_duration(seconds)
      return "—" unless seconds.is_a?(Numeric) && seconds.to_f.finite?

      mins = (seconds / 60).floor
      secs = (seconds % 60).floor
      mins > 0 ? "#{mins}m #{secs}s" : "#{secs}s"
    end

    # Seconds as a Float. 0.0 for anything that is not a duration (missing,
    # malformed, negative, not finite), which every caller turns into a 0% share
    # or a 0s saving. String#to_f alone is not enough: it stops at the first ":"
    # and reads "00:45.230" as 0.0.
    def parse_factory_time(value)
      seconds =
        case value
        when Integer, Float then value.to_f
        when String then parse_factory_time_text(utf8(value).strip)
        end
      seconds&.finite? && seconds.positive? ? seconds : 0.0
    end

    def parse_factory_time_text(text)
      if text.match?(FACTORY_TIME_CLOCK_RE)
        text.split(":").inject(0.0) { |seconds, part| (seconds * 60) + part.to_f }
      elsif (match = text.match(FACTORY_TIME_SECONDS_RE))
        match[1].to_f
      end
    end
  end
end
