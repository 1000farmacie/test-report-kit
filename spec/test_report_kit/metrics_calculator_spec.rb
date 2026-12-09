# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/diff_coverage"
require "test_report_kit/metrics_calculator"
require "json"

RSpec.describe TestReportKit::MetricsCalculator do
  let(:config) do
    TestReportKit.configure do |c|
      c.project_root = "/app"
      c.slow_test_threshold = 5.0
    end
    TestReportKit.configuration
  end

  let(:simplecov_data) do
    {
      "/app/app/services/cart_optimizer.rb" => {
        "lines" => [1, 1, nil, 1, 0, 0, nil, nil, nil, 1],
        "branches" => {}
      },
      "/app/app/models/order.rb" => {
        "lines" => [1, 1, 1, nil, 1, 0, 0, nil, 1, nil],
        "branches" => {}
      },
      "/app/app/models/product.rb" => {
        "lines" => [1, 1, 1, 1, nil, 1, 1, 1, 1, nil],
        "branches" => {}
      }
    }
  end

  let(:rspec_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "rspec_results.json"), encoding: "UTF-8")) }
  let(:factory_prof_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "factory_prof.json"), encoding: "UTF-8")) }
  let(:event_prof_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "event_prof.json"), encoding: "UTF-8")) }
  let(:rspec_dissect_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "rspec_dissect.json"), encoding: "UTF-8")) }
  let(:git_churn_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "git_churn.json"), encoding: "UTF-8")) }
  let(:diff_coverage) { nil }

  let(:calculator) do
    described_class.new(
      simplecov_data: simplecov_data,
      rspec_data: rspec_data,
      factory_prof_data: factory_prof_data,
      event_prof_data: event_prof_data,
      rspec_dissect_data: rspec_dissect_data,
      git_churn_data: git_churn_data,
      diff_coverage: diff_coverage,
      config: config
    )
  end

  let(:result) { calculator.call }

  describe "overall_coverage" do
    it "computes total, covered, missed lines" do
      cov = result[:overall_coverage]
      expect(cov[:total_lines]).to be > 0
      expect(cov[:covered_lines]).to be > 0
      expect(cov[:missed_lines]).to be >= 0
      expect(cov[:total_lines]).to eq(cov[:covered_lines] + cov[:missed_lines])
    end

    it "computes coverage percentage" do
      cov = result[:overall_coverage]
      expect(cov[:coverage_pct]).to be_a(Float)
      expect(cov[:coverage_pct]).to be_between(0, 100)
    end

    it "returns nil when no simplecov data" do
      calc = described_class.new(
        simplecov_data: nil, rspec_data: nil, factory_prof_data: nil,
        event_prof_data: nil, rspec_dissect_data: nil, git_churn_data: nil,
        diff_coverage: nil, config: config
      )
      expect(calc.call[:overall_coverage]).to be_nil
    end

    # "0.0%" reads as "no branch is covered". With no branch data at all (the
    # host runs SimpleCov without `enable_coverage :branch`) there is no figure
    # to report, and consumers render nil as "not collected".
    context "when SimpleCov collected no branch data" do
      it "reports branch coverage as nil instead of 0.0%", :aggregate_failures do
        cov = result[:overall_coverage]

        expect(cov[:branch_total]).to eq(0)
        expect(cov[:branch_coverage_pct]).to be_nil
        expect(cov[:coverage_pct]).to be_a(Float)
      end

      it "treats line-only resultsets (bare arrays, missing or null branches) the same way" do
        calc = described_class.new(
          simplecov_data: {
            "/app/app/models/legacy.rb" => [1, 0, nil],
            "/app/app/models/plain.rb" => { "lines" => [1, 1] },
            "/app/app/models/null_branches.rb" => { "lines" => [1, 0], "branches" => nil }
          },
          rspec_data: nil, factory_prof_data: nil, event_prof_data: nil,
          rspec_dissect_data: nil, git_churn_data: nil, diff_coverage: nil, config: config
        )

        expect(calc.call[:overall_coverage]).to include(branch_total: 0, branch_coverage_pct: nil, total_lines: 6)
      end
    end

    context "when SimpleCov collected branch data" do
      let(:simplecov_data) do
        {
          "/app/app/models/order.rb" => {
            "lines" => [1, 1, 0],
            "branches" => {
              "[:if, 0, 2, 4, 6, 7]" => { "[:then, 1, 3, 6, 3, 10]" => 3, "[:else, 2, 5, 6, 5, 10]" => 0 },
              "[:unless, 3, 8, 4, 8, 20]" => { "[:then, 4, 8, 4, 8, 9]" => 0, "[:else, 5, 8, 4, 8, 20]" => 0 }
            }
          }
        }
      end

      it "computes the percentage, including a genuine 0-covered branch count", :aggregate_failures do
        cov = result[:overall_coverage]

        expect(cov[:branch_total]).to eq(4)
        expect(cov[:branch_covered]).to eq(1)
        expect(cov[:branch_coverage_pct]).to eq(25.0)
      end

      it "keeps a real 0.0% when branches exist and none is covered" do
        simplecov_data["/app/app/models/order.rb"]["branches"].each_value { |arms| arms.each_key { |arm| arms[arm] = 0 } }

        expect(result[:overall_coverage][:branch_coverage_pct]).to eq(0.0)
      end
    end

    it "keeps reporting 0.0% line coverage when there are no executable lines" do
      calc = described_class.new(
        simplecov_data: { "/app/app/models/empty.rb" => { "lines" => [nil, nil], "branches" => {} } },
        rspec_data: nil, factory_prof_data: nil, event_prof_data: nil,
        rspec_dissect_data: nil, git_churn_data: nil, diff_coverage: nil, config: config
      )

      expect(calc.call[:overall_coverage]).to include(total_lines: 0, coverage_pct: 0.0)
    end
  end

  describe "file_coverage" do
    it "returns per-file coverage with risk scores" do
      files = result[:file_coverage]
      expect(files).to be_an(Array)
      expect(files.first).to include(:path, :coverage_pct, :churn, :risk_score)
    end

    it "sorts by risk score descending" do
      files = result[:file_coverage]
      scores = files.map { |f| f[:risk_score] }
      expect(scores).to eq(scores.sort.reverse)
    end

    it "computes risk as churn * (100 - coverage)" do
      files = result[:file_coverage]
      cart = files.find { |f| f[:path] == "app/services/cart_optimizer.rb" }
      expected_risk = (18 * (100 - cart[:coverage_pct])).round(0)
      expect(cart[:risk_score]).to eq(expected_risk)
    end

    # The list feeds five consumers (file_coverage, risk_scores, high_risk,
    # over_tested, untested_hot_paths). On a real resultset that is several
    # thousand files walked line by line, five times over.
    it "walks the SimpleCov resultset once per report, not once per consumer" do
      allow(calculator).to receive(:strip_to_relative).and_call_original

      result

      expect(calculator).to have_received(:strip_to_relative).exactly(simplecov_data.size).times
    end
  end

  describe "rspec_summary" do
    it "returns duration and counts" do
      summary = result[:rspec_summary]
      expect(summary[:duration_seconds]).to eq(342.7)
      expect(summary[:duration_formatted]).to eq("5m 42s")
      expect(summary[:example_count]).to eq(4521)
      expect(summary[:failure_count]).to eq(0)
      expect(summary[:pending_count]).to eq(23)
    end

    # JSON has no NaN, but "1e999" parses to Infinity, and Infinity#floor raises
    # FloatDomainError.
    it "shows a dash for a duration that is not a finite number", :aggregate_failures do
      summary_for = lambda do |duration|
        described_class.new(
          simplecov_data: nil, rspec_data: { "summary" => { "duration" => duration, "example_count" => 1 } },
          factory_prof_data: nil, event_prof_data: nil, rspec_dissect_data: nil, git_churn_data: nil,
          diff_coverage: nil, config: config
        ).call[:rspec_summary]
      end

      [Float::INFINITY, Float::NAN, "342.7", nil].each do |duration|
        expect(summary_for.call(duration)[:duration_formatted]).to eq("—"), "for #{duration.inspect}"
      end
      expect(summary_for.call(342)[:duration_formatted]).to eq("5m 42s")
    end
  end

  describe "a failure message with colour codes (--force-color)" do
    it "keeps the text and drops the escape sequences" do
      rspec = { "summary" => { "example_count" => 1, "failure_count" => 1 },
                "examples" => [{ "full_description" => "a", "file_path" => "./spec/a_spec.rb", "line_number" => 1, "status" => "failed",
                                 "run_time" => 0.1, "exception" => { "class" => "E", "message" => "\e[0m\e[34m@@ -1,2 +1,2 @@\e[0m\n\e[31m-vat: 3\e[0m" } }] }

      failed = described_class.new(
        simplecov_data: nil, rspec_data: rspec, factory_prof_data: nil, event_prof_data: nil,
        rspec_dissect_data: nil, git_churn_data: nil, diff_coverage: nil, config: config
      ).call[:failed_tests]

      expect(failed.first[:exception][:message]).to eq("@@ -1,2 +1,2 @@\n-vat: 3")
    end
  end

  describe "test_run" do
    def test_run(rspec: { "summary" => { "example_count" => 3, "failure_count" => 0 } }, usage: nil)
      described_class.new(
        simplecov_data: nil, rspec_data: rspec, factory_prof_data: nil, event_prof_data: nil,
        rspec_dissect_data: nil, git_churn_data: nil, diff_coverage: nil, config: config,
        resource_usage_data: usage
      ).call[:test_run]
    end

    it "is passed when every example ran and none failed", :aggregate_failures do
      expect(test_run).to include(status: :passed, detail: nil, messages: [])
      expect(test_run(usage: { "rspec_exit_code" => 0 })).to include(status: :passed, exit_code: 0)
    end

    it "is failed when an example failed" do
      rspec = { "summary" => { "example_count" => 3, "failure_count" => 2 } }

      expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 1 })).to include(status: :failed, detail: nil)
    end

    # RSpec runs no example when a spec file raises while loading, and counts it
    # here instead of under failures.
    it "is errored when RSpec reports errors outside of examples", :aggregate_failures do
      rspec = {
        "summary" => { "example_count" => 0, "failure_count" => 0, "errors_outside_of_examples_count" => 2 },
        "messages" => ["\e[31mAn error occurred while loading ./spec/a_spec.rb.\e[0m\nNameError: caf\xC3\xA9".b, "", 7]
      }

      run = test_run(rspec: rspec, usage: { "rspec_exit_code" => 1 })

      expect(run).to include(status: :errored, detail: "2 errors occurred outside of examples", errors_outside_count: 2)
      expect(run[:messages]).to eq(["An error occurred while loading ./spec/a_spec.rb.\nNameError: café"])
    end

    it "is errored when RSpec was killed, whatever results it left", :aggregate_failures do
      usage = { "rspec_exit_code" => 137, "rspec_signal" => "KILL" }

      expect(test_run(rspec: nil, usage: usage))
        .to include(status: :errored, detail: "RSpec was killed by SIGKILL before it finished (exit code 137)", signal: "KILL")
      # A merge names the nodes that were killed, not every node that exited non-zero.
      merged = usage.merge("rspec_failed_nodes" => %w[node-1 node-2 node-4], "rspec_killed_nodes" => %w[node-1 node-4])
      expect(test_run(usage: merged)[:detail])
        .to eq("RSpec was killed by SIGKILL before it finished (exit code 137) — nodes: node-1, node-4")
    end

    it "is errored when RSpec exited non-zero without results or without a failure", :aggregate_failures do
      expect(test_run(rspec: nil, usage: { "rspec_exit_code" => 1 }))
        .to include(status: :errored, detail: "RSpec exited with code 1 and left no test results")
    end

    # SimpleCov's minimum coverage exits 2 from an at_exit hook, after RSpec has
    # run and reported everything. That is an error, but not an unfinished run:
    # the results are complete and must not be called incomplete.
    it "is errored but finished when RSpec exited non-zero after a complete, green run", :aggregate_failures do
      run = test_run(usage: { "rspec_exit_code" => 2 })

      expect(run).to include(status: :errored, finished: true)
      expect(run[:detail]).to start_with("RSpec exited with code 2 without reporting a failure")
      expect(test_run(rspec: nil, usage: { "rspec_exit_code" => 1 })).to include(finished: false)
      expect(test_run).to include(status: :passed, finished: true)
    end

    # `abort` in a before(:suite) hook: a summary, no failure, exit 1, and not one
    # example. "Every example ran" would be the opposite of what happened.
    it "is errored and not finished when RSpec exited non-zero without running an example", :aggregate_failures do
      rspec = { "summary" => { "example_count" => 0, "failure_count" => 0 } }

      expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 1 }))
        .to include(status: :errored, finished: false, detail: "RSpec exited with code 1 without running an example")
      expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 0 })).to include(status: :passed)
      # The wording for a run with results promises nothing about the ones that may be missing.
      expect(test_run(usage: { "rspec_exit_code" => 1 })[:detail]).not_to include("every example")
    end

    # `exit 0` in a before(:all) hook: RSpec writes a summary with 0 failures and
    # exits 0. Only the number of examples it set out to run gives it away.
    context "when the runner recorded how many examples RSpec set out to run" do
      let(:passed) { { "status" => "passed" } }
      let(:rspec) { { "summary" => { "example_count" => 2, "failure_count" => 0 }, "examples" => [passed, passed] } }

      it "is passed when every one of them has a result", :aggregate_failures do
        expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 0, "rspec_expected_examples" => 2 }))
          .to include(status: :passed, finished: true)
        # More results than expected is nothing to raise an alarm about.
        expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 0, "rspec_expected_examples" => 1 })).to include(status: :passed)
        expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 0, "rspec_expected_examples" => "5" })).to include(status: :passed)
      end

      it "is errored and not finished when fewer ran and none failed", :aggregate_failures do
        expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 0, "rspec_expected_examples" => 5 })).to include(
          status: :errored, finished: false,
          detail: "RSpec stopped after 2 of 5 examples without reporting a failure: a hook that calls exit, or an interrupt, does this"
        )
        expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 1, "rspec_expected_examples" => 5 })[:detail])
          .to start_with("RSpec exited with code 1 after 2 of 5 examples without reporting a failure")
      end

      # `--fail-fast` stops at the first failure on purpose.
      it "is failed, not errored, when the run that stopped early has a failure" do
        rspec["examples"] << { "status" => "failed" }
        rspec["summary"].merge!("example_count" => 3, "failure_count" => 1)

        expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 1, "rspec_expected_examples" => 9 }))
          .to include(status: :failed, finished: true)
      end

      it "can say that every example ran when RSpec then exits non-zero", :aggregate_failures do
        run = test_run(rspec: rspec, usage: { "rspec_exit_code" => 2, "rspec_expected_examples" => 2 })

        expect(run).to include(status: :errored, finished: true)
        expect(run[:detail]).to start_with("RSpec exited with code 2 after every example ran without a failure")
      end

      it "names the nodes of a merge that stopped early, even next to a node with a failure", :aggregate_failures do
        merged = {
          "summary" => { "example_count" => 4, "failure_count" => 1 },
          "examples" => [passed.merge("_node" => "node-0"), { "status" => "failed", "_node" => "node-0" },
                         passed.merge("_node" => "node-1"), passed.merge("_node" => "node-2")]
        }
        usage = { "rspec_exit_code" => 1, "rspec_failed_nodes" => ["node-0"],
                  "rspec_expected_examples_by_node" => { "node-0" => 6, "node-1" => 3, "node-2" => 1, "node-3" => 4 } }

        expect(test_run(rspec: merged, usage: usage)).to include(
          status: :errored, finished: false,
          detail: "2 nodes stopped before running every example without reporting a failure: " \
                  "a hook that calls exit, or an interrupt, does this — nodes: node-1 (1 of 3 examples), node-3 (0 of 4 examples)"
        )
        usage["rspec_expected_examples_by_node"] = { "node-0" => 6, "node-1" => 1, "node-2" => 1 }
        expect(test_run(rspec: merged, usage: usage)).to include(status: :failed)
      end
    end

    # One group's after(:context) hook raises, another group's before(:context)
    # hook exits: the hook error must not make the results read as complete.
    it "is not finished when an after hook failed and examples are missing as well", :aggregate_failures do
      rspec = { "summary" => { "example_count" => 1, "failure_count" => 0, "errors_outside_of_examples_count" => 1 },
                "examples" => [{ "status" => "passed" }],
                "messages" => ["An error occurred in an `after(:context)` hook.\nRuntimeError: boom"] }

      expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 0, "rspec_expected_examples" => 4 })).to include(
        status: :errored, finished: false, detail: a_string_starting_with("RSpec stopped after 1 of 4 examples")
      )
      expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 1, "rspec_expected_examples" => 1 })).to include(
        status: :errored, finished: true, detail: "1 error occurred in an after hook, once the examples had run"
      )
    end

    # An after(:context) or after(:suite) hook raises once its examples are done.
    it "is errored but finished when the only errors are in after hooks", :aggregate_failures do
      after_all = "\nAn error occurred in an `after(:context)` hook.\nFailure/Error: raise \"cleanup failed\""
      after_suite = "[node-2] An error occurred in an `after(:suite)` hook.\nRuntimeError: boom"
      summary = { "example_count" => 3, "failure_count" => 0, "errors_outside_of_examples_count" => 2 }

      run = test_run(rspec: { "summary" => summary, "messages" => ["Run options: include {a: 1}", after_all, after_suite] },
                     usage: { "rspec_exit_code" => 1 })

      expect(run).to include(status: :errored, finished: true,
                             detail: "2 errors occurred in an after hook, once the examples had run")
      expect(run[:messages].size).to eq(2)
      # One error that is not from an after hook, and the results may be short.
      loading = "An error occurred while loading ./spec/a_spec.rb."
      expect(test_run(rspec: { "summary" => summary, "messages" => [after_all, loading] }, usage: { "rspec_exit_code" => 1 }))
        .to include(status: :errored, finished: false, detail: "2 errors occurred outside of examples")
      expect(test_run(rspec: { "summary" => summary, "messages" => [after_all, after_suite], "_nodes_without_results" => ["node-3"] }))
        .to include(finished: false)
    end

    # `exit` reached from an example: RSpec writes its summary and exits 0, the
    # example has no status, and every later example is missing.
    it "is errored when an example has no final status", :aggregate_failures do
      rspec = { "summary" => { "example_count" => 2, "failure_count" => 0 },
                "examples" => [{ "status" => "passed" }, { "status" => "" }, "junk"] }

      expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 0 })).to include(
        status: :errored, finished: false, detail: "1 example did not complete: the process exited inside an example"
      )
      rspec["examples"] = [{ "status" => "passed" }, { "status" => "pending" }, { "status" => "failed" }]
      expect(test_run(rspec: rspec)[:status]).to eq(:passed)
    end

    # After a merge: a node whose results are missing takes its examples with it.
    it "is errored when a merged node left no results, even if another node has a failure", :aggregate_failures do
      rspec = { "summary" => { "example_count" => 5, "failure_count" => 1 }, "_nodes_without_results" => ["node-3"] }

      expect(test_run(rspec: rspec, usage: { "rspec_exit_code" => 1, "rspec_failed_nodes" => %w[node-1 node-3] }))
        .to include(status: :errored, finished: false, detail: "1 node left no test results — node: node-3")
    end

    it "puts errors outside of examples before failing examples" do
      rspec = { "summary" => { "example_count" => 5, "failure_count" => 2, "errors_outside_of_examples_count" => 1 } }

      expect(test_run(rspec: rspec)).to include(status: :errored, detail: "1 error occurred outside of examples")
    end

    it "is unknown when there are no results and nothing says why", :aggregate_failures do
      expect(test_run(rspec: nil)).to include(status: :unknown, detail: nil)
      expect(test_run(rspec: nil, usage: { "rspec_exit_code" => 0 })).to include(status: :unknown)
      expect(test_run(rspec: nil, usage: "not a hash")).to include(status: :unknown)
    end

    it "keeps a few short messages, not everything RSpec printed", :aggregate_failures do
      rspec = { "summary" => { "errors_outside_of_examples_count" => 9 },
                "messages" => Array.new(9) { |n| "error #{n} #{'è' * 5_000}" } }

      messages = test_run(rspec: rspec)[:messages]

      expect(messages.size).to eq(5)
      expect(messages).to all(be_valid_encoding.and(end_with("…")))
      expect(messages.map(&:bytesize)).to all(be <= 4_003)
    end

    # What a merged report of the 1000farmacie suite holds: every shard filters by
    # tag, so RSpec opens each one with a "Run options" message.
    it "puts what went wrong before what RSpec merely announced", :aggregate_failures do
      run_options = %w[capybara-1 capybara-2 capybara-3 capybara-4 specs-1 specs-2].map do |node|
        "[#{node}] Run options: include {js: true}"
      end
      load_error = "[specs-2] An error occurred while loading ./spec/a_spec.rb.\nNameError: uninitialized constant Foo"
      rspec = { "summary" => { "errors_outside_of_examples_count" => 1 },
                "messages" => [*run_options, "", "[specs-2] RSpec::Retry: 2nd try ./spec/b_spec.rb:3", load_error] }

      messages = test_run(rspec: rspec)[:messages]

      expect(messages).to eq([load_error, "[specs-2] RSpec::Retry: 2nd try ./spec/b_spec.rb:3"])
      expect(test_run(rspec: { "summary" => { "errors_outside_of_examples_count" => 1 },
                               "messages" => ["Run options: exclude {js: true}", "All examples were filtered out"] })[:messages])
        .to eq(["All examples were filtered out"])
    end
  end

  describe "slowest_tests" do
    it "returns tests sorted by duration descending" do
      tests = result[:slowest_tests]
      expect(tests.first[:duration]).to eq(12.41)
      expect(tests.first[:description]).to include("payment capture timeout")
    end

    it "marks tests above threshold as slow" do
      tests = result[:slowest_tests]
      expect(tests.first[:slow]).to be true
      fast = tests.find { |t| t[:duration] < 5.0 }
      expect(fast[:slow]).to be false if fast
    end

    it "excludes pending tests" do
      tests = result[:slowest_tests]
      statuses = tests.map { |t| t[:status] }
      expect(statuses).not_to include("pending")
    end
  end

  describe "factory_health" do
    it "returns factory stats with cascade ratios" do
      health = result[:factory_health]
      expect(health[:total_count]).to eq(15832)
      expect(health[:stats]).to be_an(Array)

      order = health[:stats].find { |s| s[:name] == "order" }
      expect(order[:cascade_ratio]).to eq(2.4) # 2847/1200

      order_item = health[:stats].find { |s| s[:name] == "order_item" }
      expect(order_item[:cascade_ratio]).to eq(7.4) # 891/120
    end

    it "generates optimization suggestions" do
      health = result[:factory_health]
      expect(health[:suggestions]).to be_an(Array)
      expect(health[:suggestions].any? { |s| s[:factory] == "order_item" }).to be true
    end

    # Each factory's share of the time spent in factories. The grand total is a
    # duration whose form depends on who wrote the file: test-prof 1.3.3-1.6.x
    # prints Float#duration ("%02d:%02d.%03d" -- minutes and seconds, minutes not
    # capped at 59, no hours field), test-prof 1.7 writes the raw number of
    # seconds, and ParallelMerger writes "<seconds>s".
    describe "time share" do
      def health_for(total_time, stats: [{ "name" => "order", "total_count" => 10, "top_level_count" => 10, "total_time" => 9.0 }])
        described_class.new(
          simplecov_data: nil, rspec_data: nil, event_prof_data: nil, rspec_dissect_data: nil,
          git_churn_data: nil, diff_coverage: nil, config: config,
          factory_prof_data: { "total_count" => 10, "total_top_level_count" => 10, "total_time" => total_time, "stats" => stats }
        ).call[:factory_health]
      end

      def time_pct_for(total_time)
        health_for(total_time)[:stats].first[:time_pct]
      end

      it "is computed from test-prof's own MM:SS.mmm total" do
        expect(time_pct_for("00:45.000")).to eq(20.0) # 9s of 45s
      end

      it "reads every form the total can take", :aggregate_failures do
        {
          "00:45.230" => 45.23,       # test-prof <= 1.6
          "01:30.500" => 90.5,
          "125:03.250" => 7503.25,    # minutes are not capped at 59
          "1:02:03.5" => 3723.5,      # hours, should a writer ever split them out
          "45.23s" => 45.23,          # ParallelMerger
          "45.23 s" => 45.23,
          "0.0s" => 0.0,
          "1.0e+16s" => 1.0e16,       # Float#to_s of a very large merged total
          "45.23" => 45.23,
          " 45.23s\n" => 45.23,
          45.23 => 45.23,             # test-prof 1.7
          45 => 45.0
        }.each do |value, seconds|
          parsed = calculator.send(:parse_factory_time, value)

          expect(parsed).to eq(seconds), "#{value.inspect} parsed as #{parsed.inspect}"
          expect(parsed).to be_a(Float), "#{value.inspect} is not a Float"
        end
      end

      it "reads anything else as zero seconds", :aggregate_failures do
        [nil, "", "   ", "s", "fast", "12 apples", "00:45.230s", "1:xx", ":30", "30:", "-5s", "-00:05.000",
         Float::NAN, Float::INFINITY, -1.5, [45], { "seconds" => 45 }, true].each do |value|
          parsed = calculator.send(:parse_factory_time, value)

          expect(parsed).to eq(0.0), "#{value.inspect} parsed as #{parsed.inspect}"
          expect(parsed).to be_a(Float), "#{value.inspect} is not a Float"
        end
      end

      it "reads a total that is not tagged UTF-8" do
        expect(calculator.send(:parse_factory_time, "00:45.230".dup.force_encoding(Encoding::ASCII_8BIT))).to eq(45.23)
      end

      it "is zero, not an error, when the total is missing or unreadable", :aggregate_failures do
        expect(time_pct_for(nil)).to eq(0)
        expect(time_pct_for("n/a")).to eq(0)
        expect(time_pct_for("00:00.000")).to eq(0)
      end

      it "is the same whether the total is test-prof's or a merged one", :aggregate_failures do
        expect(time_pct_for("01:30.000")).to eq(10.0)
        expect(time_pct_for("90.0s")).to eq(10.0)
        expect(time_pct_for(90.0)).to eq(10.0)
      end

      it "reads a per-factory time written as a duration string the same way", :aggregate_failures do
        stats = [
          { "name" => "order", "total_count" => 40, "top_level_count" => 40, "total_time" => "00:09.000" },
          { "name" => "user", "total_count" => 40, "top_level_count" => 40, "total_time" => "4.5s" },
          { "name" => "item", "total_count" => 40, "top_level_count" => 40, "total_time" => nil }
        ]
        order, user, item = health_for("00:45.000", stats: stats)[:stats]

        expect(order).to include(time_pct: 20.0, stub_time_saved: 4.5)
        expect(user).to include(time_pct: 10.0, stub_time_saved: 2.3)
        expect(item).to include(time_pct: 0.0, stub_time_saved: 0.0)
      end

      it "passes the times through for display as they were written", :aggregate_failures do
        health = health_for("00:45.230")

        expect(health[:total_time]).to eq("00:45.230")
        expect(health[:stats].first[:total_time]).to eq(9.0)
      end
    end
  end

  describe "insights" do
    it "identifies high-risk files" do
      high_risk = result[:insights][:high_risk]
      expect(high_risk).to be_an(Array)
      paths = high_risk.map { |f| f[:path] }
      expect(paths).to include("app/services/cart_optimizer.rb")
    end

    it "identifies false security files" do
      false_sec = result[:insights][:false_security]
      expect(false_sec).to be_an(Array)
      # CartOptimizerSpec has 60.88% before + 15.03% let = 75.91% > 70%
      descs = false_sec.map { |f| f[:description] }
      expect(descs).to include("CartOptimizerSpec")
    end

    it "shows hook time as before + let, the same parts that make up the hook percentage" do
      cart = result[:insights][:false_security].find { |f| f[:description] == "CartOptimizerSpec" }

      # 00:23.500 before + 00:05.800 let
      expect(cart).to include(hook_time: "00:29.300", hook_pct: 75.9)
    end

    it "identifies untested hot paths" do
      hot = result[:insights][:untested_hot_paths]
      expect(hot).to be_an(Array)
      # pricing_engine has 22 commits and no coverage data
      paths = hot.map { |f| f[:path] }
      expect(paths).to include("app/services/pricing_engine.rb")
    end

    # over_tested used `sub('app/', '').sub('.rb', '_spec.rb')` -- a first-occurrence
    # string replace -- while PR scoping used candidate_spec_paths. The two
    # disagreed about which spec belongs to a source file.
    describe "over-tested files" do
      let(:simplecov_data) do
        {
          "/app/app/models/product.rb" => { "lines" => [1, 1, 1, 1], "branches" => {} },
          "/app/lib/pricing/engine.rb" => { "lines" => [1, 1, 1, 1], "branches" => {} },
          "/app/lib/app/widget.rb" => { "lines" => [1, 1, 1, 1], "branches" => {} },
          "/app/app/models/order.rb" => { "lines" => [1, 0, 0, 0], "branches" => {} }
        }
      end

      let(:rspec_data) do
        {
          "examples" => [
            { "file_path" => "./spec/models/product_spec.rb", "run_time" => 7.5, "status" => "passed" },
            { "file_path" => "./spec/models/product_spec.rb", "run_time" => 4.25, "status" => "passed" },
            { "file_path" => "./spec/pricing/engine_spec.rb", "run_time" => 6.0, "status" => "passed" },
            { "file_path" => "spec/lib/pricing/engine_spec.rb", "run_time" => 6.5, "status" => "passed" },
            { "file_path" => "./spec/lib/widget_spec.rb", "run_time" => 30.0, "status" => "passed" },
            { "file_path" => "./spec/models/order_spec.rb", "run_time" => 40.0, "status" => "passed" }
          ],
          "summary" => {}
        }
      end

      let(:over_tested) { result[:insights][:over_tested].to_h { |f| [f[:path], f[:total_test_time]] } }

      it "still flags an app/ file with high coverage and a slow spec" do
        expect(over_tested).to include("app/models/product.rb" => 11.8)
      end

      it "finds the specs of a lib/ file under both conventions, with or without a ./ prefix" do
        expect(over_tested).to include("lib/pricing/engine.rb" => 12.5)
      end

      it "does not attribute an unrelated spec through a mid-path 'app/' replacement" do
        # Old mapping: lib/app/widget.rb -> ./spec/lib/widget_spec.rb (30s) -- wrong file.
        expect(over_tested).not_to include("lib/app/widget.rb")
      end

      it "leaves out files below the coverage bar however slow their spec" do
        expect(over_tested).not_to include("app/models/order.rb")
      end

      it "agrees with the PR-scope mapping for every flagged file" do
        spec_files = rspec_data["examples"].map { |e| e["file_path"].sub(%r{\A\./}, "") }

        result[:insights][:over_tested].each do |file|
          expect(calculator.send(:candidate_spec_paths, file[:path]) & spec_files).not_to be_empty
        end
      end
    end

    context "when churn includes non-Ruby files" do
      let(:git_churn_data) do
        {
          "days" => 90,
          "files" => {
            "config/locales/it.yml" => 56,
            "db/schema.rb"          => 53,
            "config/locales/en.yml" => 25,
            "app/services/pricing_engine.rb" => 22
          }
        }
      end

      it "filters out files outside the simplecov_track_files glob" do
        paths = result[:insights][:untested_hot_paths].map { |f| f[:path] }
        expect(paths).to eq(["app/services/pricing_engine.rb"])
      end
    end
  end

  describe "pr_metrics" do
    context "without diff_coverage" do
      it "is nil" do
        expect(result[:pr_metrics]).to be_nil
      end
    end

    context "with diff_coverage" do
      let(:diff_coverage) do
        TestReportKit::DiffCoverage::Result.new(
          base_branch: "main", base_sha: "abc", head_sha: "def",
          total_changed_lines: 5, executable_changed_lines: 4,
          covered_changed_lines: 2, uncovered_changed_lines: 2,
          diff_coverage_pct: 50.0, threshold: 90, passed: false,
          files: [
            TestReportKit::DiffCoverage::FileCoverage.new(
              path: "app/services/cart_optimizer.rb",
              changed_lines: [4, 5], covered_lines: [4], uncovered_lines: [5],
              non_executable_lines: [], diff_coverage_pct: 50.0,
              not_loaded: false, uncovered_content: []
            )
          ]
        )
      end

      it "computes file_count and diff_coverage data" do
        pr = result[:pr_metrics]
        expect(pr[:file_count]).to eq(1)
        expect(pr[:diff_coverage_pct]).to eq(50.0)
        expect(pr[:diff_coverage_threshold]).to eq(90)
        expect(pr[:diff_coverage_passed]).to be(false)
      end

      it "exposes pr_paths and pr_spec_paths via Rails convention" do
        pr = result[:pr_metrics]
        expect(pr[:pr_paths]).to eq(["app/services/cart_optimizer.rb"])
        expect(pr[:pr_spec_paths]).to include("spec/services/cart_optimizer_spec.rb")
      end

      it "scopes related tests by spec file path" do
        pr = result[:pr_metrics]
        # rspec_data fixture contains examples in spec/services/cart_optimizer_spec.rb
        expect(pr[:related_test_count]).to be > 0
        expect(pr[:related_total_test_time]).to be > 0
      end

      context "for files under lib/" do
        let(:diff_coverage) do
          TestReportKit::DiffCoverage::Result.new(
            base_branch: "main", base_sha: "abc", head_sha: "def",
            total_changed_lines: 1, executable_changed_lines: 1,
            covered_changed_lines: 0, uncovered_changed_lines: 1,
            diff_coverage_pct: 0.0, threshold: 90, passed: false,
            files: [
              TestReportKit::DiffCoverage::FileCoverage.new(
                path: "lib/foo/bar.rb",
                changed_lines: [10], covered_lines: [], uncovered_lines: [10],
                non_executable_lines: [], diff_coverage_pct: 0.0,
                not_loaded: true, uncovered_content: []
              )
            ]
          )
        end

        it "considers both spec/X_spec.rb and spec/lib/X_spec.rb candidates" do
          pr = result[:pr_metrics]
          expect(pr[:pr_spec_paths]).to include("spec/foo/bar_spec.rb")
          expect(pr[:pr_spec_paths]).to include("spec/lib/foo/bar_spec.rb")
        end
      end

      # Paths come straight from `git diff`, tagged with the locale's encoding
      # (ASCII-8BIT or US-ASCII when no locale is set) and are not necessarily
      # valid UTF-8. A regexp on such a string raises.
      context "when a changed path is not valid UTF-8 text" do
        def diff_for(path)
          TestReportKit::DiffCoverage::Result.new(
            base_branch: "main", base_sha: "abc", head_sha: "def",
            total_changed_lines: 1, executable_changed_lines: 1,
            covered_changed_lines: 0, uncovered_changed_lines: 1,
            diff_coverage_pct: 0.0, threshold: 90, passed: false,
            files: [
              TestReportKit::DiffCoverage::FileCoverage.new(
                path: path, changed_lines: [1], covered_lines: [], uncovered_lines: [1],
                non_executable_lines: [], diff_coverage_pct: 0.0, not_loaded: false, uncovered_content: []
              )
            ]
          )
        end

        def pr_metrics_for(path)
          described_class.new(
            simplecov_data: simplecov_data, rspec_data: rspec_data, factory_prof_data: nil,
            event_prof_data: nil, rspec_dissect_data: nil, git_churn_data: nil,
            diff_coverage: diff_for(path), config: config
          ).call[:pr_metrics]
        end

        it "reads binary and US-ASCII-tagged paths as UTF-8", :aggregate_failures do
          ["app/models/caffè.rb".b, "app/models/caffè.rb".dup.force_encoding(Encoding::US_ASCII)].each do |path|
            pr = pr_metrics_for(path)

            expect(pr[:pr_paths]).to eq(["app/models/caffè.rb"])
            expect(pr[:pr_spec_paths]).to eq(["spec/models/caffè_spec.rb"])
            expect(pr[:files].first[:path]).to eq("app/models/caffè.rb")
            expect(pr[:files].first[:path].encoding).to eq(Encoding::UTF_8)
          end
        end

        it "replaces invalid bytes instead of raising", :aggregate_failures do
          ["app/models/caf\xE9.rb".b, "app/models/caf\xE9.rb".dup.force_encoding(Encoding::UTF_8),
           "app/models/caf\xE9.rb".dup.force_encoding(Encoding::US_ASCII)].each do |path|
            pr = nil
            expect { pr = pr_metrics_for(path) }.not_to raise_error

            expect(pr[:pr_paths]).to eq(["app/models/caf\uFFFD.rb"])
            expect(pr[:pr_spec_paths]).to eq(["spec/models/caf\uFFFD_spec.rb"])
          end
        end
      end
    end
  end

  # With no locale, Dir.pwd -- the default project_root -- is tagged ASCII-8BIT.
  # SimpleCov's paths come out of JSON.parse as UTF-8, so in a checkout whose
  # path has a non-ASCII character the two did not mix: "incompatible encoding
  # regexp match (ASCII-8BIT regexp with UTF-8 string)".
  describe "a project root that is not tagged UTF-8" do
    let(:simplecov_data) do
      {
        "/srv/caffè/app/models/order.rb" => { "lines" => [1, 0, nil], "branches" => {} },
        "/srv/caffè/app/models/città.rb" => { "lines" => [1, 1], "branches" => {} }
      }
    end

    [
      ["ASCII-8BIT", ->(root) { root.b }],
      ["US-ASCII", ->(root) { root.dup.force_encoding(Encoding::US_ASCII) }],
      ["UTF-8", ->(root) { root }]
    ].each do |label, tag|
      it "makes paths relative when the root is tagged #{label}", :aggregate_failures do
        config.project_root = tag.call("/srv/caffè")

        paths = nil
        expect { paths = calculator.call[:file_coverage].map { |f| f[:path] } }.not_to raise_error

        expect(paths).to contain_exactly("app/models/order.rb", "app/models/città.rb")
      end
    end

    it "reads SimpleCov paths that are not tagged UTF-8 the same way" do
      config.project_root = "/srv/caffè"
      simplecov_data.transform_keys!(&:b)

      expect(calculator.call[:file_coverage].map { |f| f[:path] }).to contain_exactly("app/models/order.rb", "app/models/città.rb")
    end

    it "leaves a path outside the root as it is" do
      config.project_root = "/srv/altrove".b

      expect(calculator.call[:file_coverage].map { |f| f[:path] })
        .to contain_exactly("/srv/caffè/app/models/order.rb", "/srv/caffè/app/models/città.rb")
    end
  end
end
