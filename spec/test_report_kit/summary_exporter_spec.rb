# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/diff_coverage"
require "test_report_kit/summary_exporter"
require "test_report_kit/git_info"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe TestReportKit::SummaryExporter do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) do
    TestReportKit.configure do |c|
      c.output_dir = tmpdir
      c.diff_coverage_threshold = 90
    end
    TestReportKit.configuration
  end

  let(:metrics) do
    {
      overall_coverage: {
        total_lines: 1000,
        covered_lines: 785,
        missed_lines: 215,
        coverage_pct: 78.5,
        branch_coverage_pct: 65.3
      },
      rspec_summary: {
        duration_seconds: 342.7,
        duration_formatted: "5m 42s",
        example_count: 4521,
        failure_count: 0,
        pending_count: 23
      },
      slowest_tests: [
        { description: "Order#process handles timeout", file: "spec/models/order_spec.rb:342", duration: 12.41 },
        { description: "CartOptimizer selects pharmacy", file: "spec/services/cart_optimizer_spec.rb:187", duration: 9.83 }
      ],
      factory_health: { total_count: 15832 },
      risk_scores: [
        { path: "app/services/cart_optimizer.rb", coverage_pct: 45.2, churn: 18 },
        { path: "app/models/order.rb", coverage_pct: 62.1, churn: 14 }
      ]
    }
  end

  let(:diff_coverage) do
    TestReportKit::DiffCoverage::Result.new(
      base_branch: "main", base_sha: "abc1234", head_sha: "def5678",
      total_changed_lines: 142, executable_changed_lines: 118,
      covered_changed_lines: 97, uncovered_changed_lines: 21,
      diff_coverage_pct: 82.2, threshold: 90, passed: false,
      files: [
        TestReportKit::DiffCoverage::FileCoverage.new(
          path: "app/services/cart_optimizer.rb",
          changed_lines: [45, 46, 47], covered_lines: [45, 46],
          uncovered_lines: [47], non_executable_lines: [],
          diff_coverage_pct: 66.7, not_loaded: false, uncovered_content: []
        )
      ]
    )
  end

  let(:exporter) { described_class.new(metrics: metrics, diff_coverage: diff_coverage, config: config) }

  after { FileUtils.rm_rf(tmpdir) }

  def read_summary
    JSON.parse(File.read(File.join(tmpdir, "summary.json"), encoding: "UTF-8"))
  end

  # Runs the block with the given variables set (nil = unset) and git's memoised
  # answers cleared, restoring both afterwards.
  def with_env(vars)
    saved = vars.to_h { |key, _| [key, ENV.fetch(key, nil)] }
    vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    TestReportKit::GitInfo.reset!
    yield
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    TestReportKit::GitInfo.reset!
  end

  describe "#export" do
    it "creates summary.json" do
      path = exporter.export
      expect(File.exist?(path)).to be true
      expect(path).to end_with("summary.json")
    end

    it "outputs valid JSON with expected fields" do
      exporter.export
      summary = read_summary

      expect(summary["coverage_pct"]).to eq(78.5)
      expect(summary["branch_coverage_pct"]).to eq(65.3)
      expect(summary["diff_coverage_pct"]).to eq(82.2)
      expect(summary["diff_coverage_passed"]).to be false
      expect(summary["diff_coverage_threshold"]).to eq(90)
      expect(summary["duration_seconds"]).to eq(342.7)
      expect(summary["duration_formatted"]).to eq("5m 42s")
      expect(summary["total_examples"]).to eq(4521)
      expect(summary["total_factory_creates"]).to eq(15832)
      expect(summary["slowest_test_name"]).to include("timeout")
      expect(summary["slowest_test_duration"]).to eq(12.41)
      expect(summary["top_risks"]).to be_an(Array)
      expect(summary["generated_at"]).to be_a(String)
    end

    it "includes diff uncovered files" do
      exporter.export
      summary = read_summary

      uncovered = summary["diff_uncovered_files"]
      expect(uncovered.size).to eq(1)
      expect(uncovered.first["file"]).to eq("app/services/cart_optimizer.rb")
      expect(uncovered.first["uncovered_count"]).to eq(1)
    end

    it "saves previous summary for delta computation" do
      exporter.export
      exporter.export # run twice

      expect(File.exist?(File.join(tmpdir, "previous_summary.json"))).to be true
    end

    it "computes coverage delta from previous run" do
      # First run
      exporter.export

      # Modify coverage for second run
      metrics[:overall_coverage][:coverage_pct] = 80.0
      exporter2 = described_class.new(metrics: metrics, diff_coverage: diff_coverage, config: config)
      exporter2.export

      summary = read_summary
      expect(summary["coverage_delta"]).to eq("+1.5")
    end
  end

  describe "with nil diff coverage" do
    let(:diff_coverage) { nil }

    it "handles nil diff coverage gracefully" do
      exporter.export
      summary = read_summary
      expect(summary["diff_coverage_pct"]).to be_nil
      expect(summary["diff_uncovered_files"]).to eq([])
    end
  end

  describe "why diff coverage is missing" do
    let(:reason) { 'base branch "main" was not found locally or as origin/main (shallow or single-branch clone?)' }

    def export_summary(**options)
      described_class.new(metrics: metrics, diff_coverage: diff_coverage, config: config, **options).export
      read_summary
    end

    context "without a diff coverage result" do
      let(:diff_coverage) { nil }

      it "records the reason next to the null verdict", :aggregate_failures do
        summary = export_summary(diff_unavailable_reason: reason)

        expect(summary["diff_coverage_unavailable_reason"]).to eq(reason)
        expect(summary["diff_coverage_pct"]).to be_nil
        expect(summary["diff_coverage_passed"]).to be_nil
      end

      it "writes null when there is no reason", :aggregate_failures do
        expect(export_summary).to include("diff_coverage_unavailable_reason" => nil)
        expect(export_summary(diff_unavailable_reason: nil)).to include("diff_coverage_unavailable_reason" => nil)
        expect(export_summary(diff_unavailable_reason: " \n")).to include("diff_coverage_unavailable_reason" => nil)
      end

      it "keeps untrusted text as data", :aggregate_failures do
        hostile = %(fatal: bad revision '`|</script>\n<b>"x"</b>')

        expect(export_summary(diff_unavailable_reason: hostile)["diff_coverage_unavailable_reason"]).to eq(hostile)
      end

      it "writes the summary even when the reason is not valid UTF-8", :aggregate_failures do
        summary = nil
        expect { summary = export_summary(diff_unavailable_reason: "fatal: caf\xE9 perch\xC3\xA9".b) }.not_to raise_error

        expect(summary["diff_coverage_unavailable_reason"]).to eq("fatal: caf\uFFFD perché")
      end
    end

    it "is null when there is a diff coverage result, whatever was passed" do
      expect(export_summary(diff_unavailable_reason: reason)).to include(
        "diff_coverage_unavailable_reason" => nil, "diff_coverage_pct" => 82.2, "diff_coverage_passed" => false
      )
    end

    it "changes nothing else in the summary", :aggregate_failures do
      allow(Time).to receive(:now).and_return(Time.at(1_780_000_000))

      [diff_coverage, nil].each do |diff|
        build = ->(**options) { described_class.new(metrics: metrics, diff_coverage: diff, config: config, **options).send(:build_summary) }
        baseline = build.call

        expect(build.call(diff_unavailable_reason: nil)).to eq(baseline)
        expect(build.call(diff_unavailable_reason: reason).except(:diff_coverage_unavailable_reason))
          .to eq(baseline.except(:diff_coverage_unavailable_reason))
      end
    end
  end

  describe "branch and sha" do
    it "uses TEST_REPORT_BRANCH and TEST_REPORT_SHA when given", :aggregate_failures do
      with_env("TEST_REPORT_BRANCH" => "feature/login", "TEST_REPORT_SHA" => "deadbee") do
        exporter.export

        expect(read_summary).to include("branch" => "feature/login", "sha" => "deadbee")
      end
    end

    # CI checks out a pull request as a detached merge commit, for which
    # `git rev-parse --abbrev-ref HEAD` answers "HEAD".
    it "names the PR branch instead of HEAD on a detached checkout" do
      allow(Open3).to receive(:capture3).and_return(["HEAD\n", "", instance_double(Process::Status, success?: true)])

      with_env("TEST_REPORT_BRANCH" => nil, "TEST_REPORT_SHA" => "deadbee",
               "GITHUB_HEAD_REF" => "feature/login", "GITHUB_REF_NAME" => "42/merge") do
        exporter.export

        expect(read_summary["branch"]).to eq("feature/login")
      end
    end

    it "ignores an empty TEST_REPORT_BRANCH" do
      allow(Open3).to receive(:capture3).and_return(["main\n", "", instance_double(Process::Status, success?: true)])

      with_env("TEST_REPORT_BRANCH" => "", "TEST_REPORT_SHA" => "deadbee") do
        exporter.export

        expect(read_summary["branch"]).to eq("main")
      end
    end
  end

  describe "values that were not collected" do
    it "writes branch coverage as null when no branch data was collected", :aggregate_failures do
      metrics[:overall_coverage][:branch_coverage_pct] = nil
      exporter.export

      expect(read_summary).to have_key("branch_coverage_pct")
      expect(read_summary["branch_coverage_pct"]).to be_nil
      expect(read_summary["coverage_pct"]).to eq(78.5)
    end

    it "writes the gate verdict as null, not false, when no executable line changed", :aggregate_failures do
      diff_coverage.diff_coverage_pct = nil
      diff_coverage.passed = nil
      exporter.export

      expect(read_summary).to have_key("diff_coverage_passed")
      expect(read_summary["diff_coverage_passed"]).to be_nil
      expect(read_summary["diff_coverage_pct"]).to be_nil
    end

    it "writes peak memory as null when it could not be measured", :aggregate_failures do
      File.write(File.join(tmpdir, "resource_usage.json"),
                 JSON.generate("peak_memory_mb" => nil, "cpu_user_seconds" => 12.5), encoding: "UTF-8")
      exporter.export

      expect(read_summary["peak_memory_mb"]).to be_nil
      expect(read_summary["cpu_user_seconds"]).to eq(12.5)
    end
  end

  describe "robustness" do
    it "reads and writes UTF-8 whatever the process locale", :aggregate_failures do
      metrics[:slowest_tests].first[:description] = "Ordine gestisce l\u2019errore perché così"
      File.write(File.join(tmpdir, "resource_usage.json"),
                 JSON.generate("peak_memory_mb" => 512, "note" => "memória"), encoding: "UTF-8")
      exporter.export

      original = Encoding.default_external
      verbose = $VERBOSE
      $VERBOSE = nil
      Encoding.default_external = Encoding::US_ASCII
      begin
        expect { described_class.new(metrics: metrics, diff_coverage: diff_coverage, config: config).export }
          .not_to output.to_stderr
      ensure
        Encoding.default_external = original
        $VERBOSE = verbose
      end

      expect(read_summary["slowest_test_name"]).to eq("Ordine gestisce l\u2019errore perché così")
      expect(read_summary["peak_memory_mb"]).to eq(512)
      expect(read_summary["coverage_delta"]).to eq("+0.0")
    end

    it "survives a previous summary that is not the expected shape", :aggregate_failures do
      File.write(File.join(tmpdir, "summary.json"), JSON.generate([1, 2, 3]), encoding: "UTF-8")
      expect { exporter.export }.not_to raise_error
      expect(read_summary["coverage_delta"]).to be_nil

      File.write(File.join(tmpdir, "summary.json"), JSON.generate("coverage_pct" => "n/a"), encoding: "UTF-8")
      expect { exporter.export }.not_to raise_error
      expect(read_summary["coverage_delta"]).to be_nil
    end

    it "survives a resource_usage.json that is not an object", :aggregate_failures do
      File.write(File.join(tmpdir, "resource_usage.json"), "[1, 2]", encoding: "UTF-8")

      expect { exporter.export }.not_to output.to_stderr
      expect(read_summary["peak_memory_mb"]).to be_nil
    end

    # JSON.generate raises on a string that is not valid UTF-8, and a changed
    # path is whatever bytes `git diff` printed. Without a summary.json the CI
    # gate has nothing to read.
    it "writes the summary even when a string is not valid UTF-8", :aggregate_failures do
      diff_coverage.files.first.path = "app/models/caf\xE9.rb".b
      metrics[:slowest_tests].first[:description] = "Ordine perch\xC3\xA9 \xFF".b
      metrics[:risk_scores].first[:path] = "app/models/città.rb".dup.force_encoding(Encoding::US_ASCII)

      expect { exporter.export }.not_to raise_error

      summary = read_summary
      expect(summary["diff_uncovered_files"].first["file"]).to eq("app/models/caf\uFFFD.rb")
      expect(summary["slowest_test_name"]).to eq("Ordine perché \uFFFD")
      expect(summary["slowest_tests"].first["description"]).to eq("Ordine perché \uFFFD")
      expect(summary["top_risks"].first["file"]).to eq("app/models/città.rb")
      expect(summary["coverage_pct"]).to eq(78.5)
      expect(summary["diff_coverage_passed"]).to be(false)
    end

    # failed_examples == 0 is also what a run that never got to its examples has.
    it "says how the test run ended", :aggregate_failures do
      metrics[:rspec_summary][:errors_outside_count] = 2
      metrics[:test_run] = { status: :errored, detail: "2 errors occurred outside of examples", exit_code: 1 }

      exporter.export

      expect(read_summary).to include("test_run_status" => "errored", "errors_outside_of_examples" => 2,
                                      "rspec_exit_code" => 1, "failed_examples" => 0)
    end

    it "leaves the run status null for metrics that carry none" do
      exporter.export

      expect(read_summary).to include("test_run_status" => nil, "rspec_exit_code" => nil)
    end

    # JSON has no Infinity or NaN and JSON.generate raises on them. Unknown is
    # not zero: they become null.
    it "writes the summary even when a number is not finite", :aggregate_failures do
      metrics[:slowest_tests].first[:duration] = Float::INFINITY
      metrics[:risk_scores].first[:coverage_pct] = Float::NAN

      expect { exporter.export }.not_to raise_error

      summary = read_summary
      expect(summary["slowest_tests"].first["duration"]).to be_nil
      expect(summary["slowest_test_duration"]).to be_nil
      expect(summary["top_risks"].first["coverage"]).to be_nil
      expect(summary["coverage_pct"]).to eq(78.5)
    end
  end
end
