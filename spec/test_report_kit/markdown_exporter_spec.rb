# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/diff_coverage"
require "test_report_kit/markdown_exporter"
require "test_report_kit/git_info"
require "tmpdir"
require "fileutils"
require "digest"

RSpec.describe TestReportKit::MarkdownExporter do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) do
    TestReportKit.configure do |c|
      c.output_dir = tmpdir
      c.project_name = "test_app"
    end
    TestReportKit.configuration
  end

  let(:metrics) do
    {
      overall_coverage: { total_lines: 100, covered_lines: 70, missed_lines: 30, coverage_pct: 70.0, branch_coverage_pct: 55.0 },
      rspec_summary: { duration_seconds: 10.5, duration_formatted: "10s", example_count: 50, failure_count: 0, pending_count: 2 },
      file_coverage: [
        { path: "app/services/cart.rb", coverage_pct: 45.0, missed_lines: 20, churn: 10, risk_score: 550 },
        { path: "app/models/order.rb", coverage_pct: 90.0, missed_lines: 3, churn: 2, risk_score: 20 }
      ],
      factory_health: { total_count: 500, suggestions: [{ severity: "high", factory: "order", message: "cascade ratio 5x" }] },
      risk_scores: [{ path: "app/services/cart.rb", coverage_pct: 45.0, churn: 10, risk_score: 550 }],
      insights: {
        high_risk: [{ path: "app/services/cart.rb", coverage_pct: 45.0, churn: 10 }],
        untested_hot_paths: [{ path: "app/services/pricing.rb", churn: 15 }],
        over_tested: [], false_security: []
      },
      slowest_tests: [],
      pr_metrics: {
        file_count: 1,
        diff_coverage_pct: 62.5,
        diff_coverage_threshold: 90,
        diff_coverage_passed: false,
        files: [{ path: "app/services/cart.rb", coverage_pct: 33.3, uncovered: 2, not_loaded: false }],
        related_test_count: 4,
        related_passes: 4,
        related_failures: 0,
        related_total_test_time: 1.23,
        related_total_test_time_formatted: "1s",
        related_slowest_tests: [
          { description: "Cart#optimize handles empty", file: "spec/services/cart_spec.rb:10", duration: 0.5, status: "passed", slow: false }
        ],
        pr_paths: ["app/services/cart.rb"],
        pr_spec_paths: ["spec/services/cart_spec.rb"]
      }
    }
  end

  let(:diff_coverage) do
    TestReportKit::DiffCoverage::Result.new(
      base_branch: "main", base_sha: "abc", head_sha: "def",
      total_changed_lines: 10, executable_changed_lines: 8,
      covered_changed_lines: 5, uncovered_changed_lines: 3,
      diff_coverage_pct: 62.5, threshold: 90, passed: false,
      files: [
        TestReportKit::DiffCoverage::FileCoverage.new(
          path: "app/services/cart.rb", changed_lines: [1, 2, 3],
          covered_lines: [1], uncovered_lines: [2, 3], non_executable_lines: [],
          diff_coverage_pct: 33.3, not_loaded: false,
          uncovered_content: [
            { type: :context, line: 1, content: "  def optimize" },
            { type: :uncovered, line: 2, content: "    raise 'error'" },
            { type: :uncovered, line: 3, content: "  end" }
          ]
        )
      ]
    )
  end

  let(:exporter) { described_class.new(metrics: metrics, diff_coverage: diff_coverage, config: config) }

  after { FileUtils.rm_rf(tmpdir) }

  # Explicit encoding: with no locale (LANG unset) Ruby reads files as US-ASCII,
  # and comparing that against a UTF-8 literal such as "—" raises.
  def read_report
    File.read(File.join(tmpdir, "report.md"), encoding: "UTF-8")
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
    it "creates report.md" do
      path = exporter.export
      expect(File.exist?(path)).to be true
      expect(path).to end_with("report.md")
    end

    it "includes overall stats" do
      exporter.export
      md = read_report
      expect(md).to include("## Overall")
      expect(md).to include("70.0%")
      expect(md).to include("50 examples")
    end

    it "includes a 'This PR' section with file count, diff coverage, and related tests" do
      exporter.export
      md = read_report
      expect(md).to include("## This PR")
      expect(md).to include("Files changed | 1")
      expect(md).to include("62.5%")
      expect(md).to include("Related tests | 4 examples")
    end

    it "lists files changed in the PR" do
      exporter.export
      md = read_report
      expect(md).to include("### Files changed")
      expect(md).to include("`app/services/cart.rb`")
    end

    it "lists slowest related tests when present" do
      exporter.export
      md = read_report
      expect(md).to include("### Slowest related tests")
      expect(md).to include("Cart#optimize handles empty")
    end

    context "with github_url and github_pr_number configured" do
      let(:config) do
        TestReportKit.configure do |c|
          c.output_dir = tmpdir
          c.project_name = "test_app"
          c.github_url = "https://github.com/acme/widgets"
          c.github_pr_number = 123
        end
        TestReportKit.configuration
      end

      before { allow(exporter).to receive(:sha).and_return("deadbee") }

      it "links each section to GitHub", :aggregate_failures do
        exporter.export
        md = read_report

        # Files changed -> per-file diff anchor on the PR "Files changed" tab.
        diff_anchor = Digest::SHA256.hexdigest("app/services/cart.rb")
        expect(md).to include("[`app/services/cart.rb`](https://github.com/acme/widgets/pull/123/files#diff-#{diff_anchor})")

        # Slowest related test -> spec source at the exact line, on the tested SHA.
        expect(md).to include("[Cart#optimize handles empty](https://github.com/acme/widgets/blob/deadbee/spec/services/cart_spec.rb#L10)")
      end

      context "with failing tests carrying a ./ prefix" do
        let(:metrics) do
          super().merge(failed_tests: [
                          {
                            description: "Cart#optimize handles empty cart",
                            file: "./spec/services/cart_spec.rb:42",
                            duration: 0.12, status: "failed", slow: false,
                            exception: { class: "RSpec::Expectations::ExpectationNotMetError", message: "boom", backtrace: [] }
                          }
                        ])
        end

        it "links the failing-test header to the line, stripping the ./ prefix", :aggregate_failures do
          exporter.export
          md = read_report

          expect(md).to include("[`./spec/services/cart_spec.rb:42`](https://github.com/acme/widgets/blob/deadbee/spec/services/cart_spec.rb#L42)")
          expect(md).not_to include("/blob/deadbee/./spec")
        end
      end
    end

    context "with github_url but no PR number" do
      let(:config) do
        TestReportKit.configure do |c|
          c.output_dir = tmpdir
          c.project_name = "test_app"
          c.github_url = "https://github.com/acme/widgets/" # trailing slash on purpose
        end
        TestReportKit.configuration
      end

      before { allow(exporter).to receive(:sha).and_return("deadbee") }

      it "falls back to a blob link for files changed, no double slash", :aggregate_failures do
        exporter.export
        md = read_report

        expect(md).to include("[`app/services/cart.rb`](https://github.com/acme/widgets/blob/deadbee/app/services/cart.rb)")
        expect(md).not_to include("/pull/")
        expect(md).not_to include("widgets//blob")
      end
    end

    context "when a test description contains table-breaking characters" do
      let(:metrics) do
        super().merge(pr_metrics: super()[:pr_metrics].merge(
          related_slowest_tests: [
            { description: "renders [admin] | when piped", file: "spec/services/cart_spec.rb:10", duration: 0.5, status: "passed", slow: false }
          ]
        ))
      end

      it "escapes | [ ] so the table and link stay intact" do
        exporter.export
        md = read_report
        expect(md).to include('renders \[admin\] \| when piped')
      end
    end

    it "includes uncovered changes (diff coverage code excerpts)" do
      exporter.export
      md = read_report
      expect(md).to include("## Uncovered Changes")
      expect(md).to include("cart.rb")
      expect(md).to include("raise 'error'")
    end

    it "includes action items focused on the PR" do
      exporter.export
      md = read_report
      expect(md).to include("## Action Items")
      expect(md).to include("Diff coverage below threshold")
      # Global insights (high_risk, untested_hot_paths) are no longer in the comment
      expect(md).not_to include("Untested hot path")
      expect(md).not_to include("High-risk")
    end

    it "no longer lists global low-coverage files (kept in HTML report only)" do
      exporter.export
      md = read_report
      expect(md).not_to include("Below 80%")
      # The 90% file is not under any section
      expect(md).not_to include("| `app/models/order.rb`")
    end

    context "when there is no diff coverage (e.g. running on main)" do
      let(:diff_coverage) { nil }
      let(:metrics) { super().merge(pr_metrics: nil) }

      it "still produces overall metrics, no PR section" do
        exporter.export
        md = read_report
        expect(md).to include("## Overall")
        expect(md).not_to include("## This PR")
      end
    end

    # `generate` or `merge` on downloaded artifacts, outside a checkout and
    # without a CI variable: two empty code spans in a row read as one.
    context "when neither the branch nor the SHA is known" do
      before { allow(exporter).to receive_messages(branch: "", sha: "") }

      it "leaves them out of the header", :aggregate_failures do
        md = exporter.build

        expect(md).not_to include("Branch:")
        expect(md).not_to include("SHA:")
        expect(md.split("\n\n---\n\n").first).not_to include("`")
        expect(md).to match(/^Generated: \S+$/)
      end
    end

    context "when only the SHA is known" do
      before { allow(exporter).to receive_messages(branch: "", sha: "deadbee") }

      it "prints what there is", :aggregate_failures do
        md = exporter.build

        expect(md).to include("  \nSHA: `deadbee`\n")
        expect(md).not_to include("Branch:")
      end
    end

    context "with text that would close a code fence once the report is normalised" do
      let(:metrics) do
        super().merge(failed_tests: [{
                        description: "payload", file: "./spec/a_spec.rb:1", duration: 0.1, status: "failed", slow: false,
                        exception: { class: "RuntimeError", message: "mismatch\n``\u0000``\n# INJECTED HEADING", backtrace: [] }
                      }])
      end
      let(:diff_coverage) do
        content = [{ type: :uncovered, line: 7, content: "    DOC = \"usage:\r```\r# INJECTED FROM SOURCE\"" }]
        super().tap { |result| result.files.first.uncovered_content = content }
      end

      it "keeps the injected lines inside their blocks", :aggregate_failures do
        md = exporter.build

        # The fence is longer than the four backticks left once the NUL is gone.
        expect(md).to include("`````\nRuntimeError:\nmismatch\n````\n# INJECTED HEADING\n`````")
        expect(md).to include("- 7:     DOC = \"usage: ``` # INJECTED FROM SOURCE\"\n```")
        expect(md.lines.map(&:chomp)).not_to include("# INJECTED FROM SOURCE\"")
      end
    end

    context "with exactly one of something" do
      let(:metrics) do
        super().merge(
          rspec_summary: super()[:rspec_summary].merge(example_count: 1, failure_count: 1),
          pr_metrics: super()[:pr_metrics].merge(related_test_count: 1)
        )
      end

      it "writes the singular", :aggregate_failures do
        exporter.export
        md = read_report
        expect(md).to include("| Tests | 1 example (1 failure, 2 pending) |")
        expect(md).to include("| Related tests | 1 example (")
        expect(md).not_to match(/\b1 (examples|failures)\b/)
      end
    end

    context "when there are failing tests" do
      let(:pr_related_failure) do
        {
          description: "Cart#optimize handles empty cart",
          file: "./spec/services/cart_spec.rb:42",
          duration: 0.12,
          status: "failed",
          slow: false,
          exception: {
            class: "RSpec::Expectations::ExpectationNotMetError",
            message: "expected: 0\n     got: 1",
            backtrace: []
          }
        }
      end

      let(:unrelated_failure) do
        {
          description: "weird helper does the thing",
          file: "./spec/helpers/weird_helper_spec.rb:7",
          duration: 0.04,
          status: "failed",
          slow: false,
          exception: {
            class: "NoMethodError",
            message: "undefined method `bar' for nil:NilClass",
            backtrace: []
          }
        }
      end

      let(:metrics) { super().merge(failed_tests: [pr_related_failure, unrelated_failure]) }

      it "emits a Failing Tests section with each failure", :aggregate_failures do
        exporter.export
        md = read_report

        expect(md).to include("## Failing Tests")
        expect(md).to include("2 tests failing in this run.")
        expect(md).to include("Cart#optimize handles empty cart")
        expect(md).to include("`./spec/services/cart_spec.rb:42`")
        expect(md).to include("RSpec::Expectations::ExpectationNotMetError")
        expect(md).to include("expected: 0")
      end

      it "marks PR-related failures with 🔴 and a tag", :aggregate_failures do
        exporter.export
        md = read_report

        expect(md).to include("### 🔴 `./spec/services/cart_spec.rb:42` — in PR-related file")
        expect(md).to include("### `./spec/helpers/weird_helper_spec.rb:7`")
        expect(md).not_to include("🔴 `./spec/helpers/weird_helper_spec.rb")
      end

      context "with more than MAX_FAILURES_IN_MARKDOWN failures" do
        let(:many_failures) do
          (1..15).map do |i|
            {
              description: "spec number #{i}",
              file: "./spec/foo_spec.rb:#{i}",
              duration: 0.01,
              status: "failed",
              slow: false,
              exception: { class: "RuntimeError", message: "boom #{i}", backtrace: [] }
            }
          end
        end
        let(:metrics) { super().merge(failed_tests: many_failures) }

        it "caps the rendered list and shows a remainder footer", :aggregate_failures do
          exporter.export
          md = read_report

          expect(md).to include("15 tests failing in this run.")
          expect(md).to include("spec number 1")
          expect(md).to include("spec number 10")
          expect(md).not_to include("spec number 11")
          expect(md).to include("…and 5 more. Full list in the HTML dashboard._")
        end
      end
    end

    context "when there are no failing tests" do
      let(:metrics) { super().merge(failed_tests: []) }

      it "omits the Failing Tests section entirely" do
        exporter.export
        md = read_report
        expect(md).not_to include("## Failing Tests")
      end
    end
  end

  describe "diff coverage gate" do
    def gate_row(markdown)
      markdown.lines.find { |line| line.start_with?("| Diff Coverage |") }.to_s.strip
    end

    it "prints PASS / FAIL only when there is a verdict", :aggregate_failures do
      expect(gate_row(exporter.build)).to eq("| Diff Coverage | 62.5% (gate 90% — FAIL) |")

      passing = described_class.new(
        metrics: metrics.merge(pr_metrics: metrics[:pr_metrics].merge(diff_coverage_pct: 95.0, diff_coverage_passed: true)),
        diff_coverage: nil, config: config
      )
      expect(gate_row(passing.build)).to eq("| Diff Coverage | 95.0% (gate 90% — PASS) |")
    end

    # A PR that touches only comments, blank lines or non-tracked files has no
    # executable changed line: pct and passed are both nil. nil is "no verdict",
    # not a failure.
    context "when the PR changes no executable lines" do
      let(:metrics) do
        super().merge(pr_metrics: super()[:pr_metrics].merge(
          diff_coverage_pct: nil, diff_coverage_passed: nil,
          files: [{ path: "app/services/cart.rb", coverage_pct: nil, uncovered: 0, not_loaded: false }]
        ))
      end

      let(:diff_coverage) do
        TestReportKit::DiffCoverage::Result.new(
          base_branch: "main", base_sha: "abc", head_sha: "def",
          total_changed_lines: 3, executable_changed_lines: 0,
          covered_changed_lines: 0, uncovered_changed_lines: 0,
          diff_coverage_pct: nil, threshold: 90, passed: nil,
          files: [
            TestReportKit::DiffCoverage::FileCoverage.new(
              path: "app/services/cart.rb", changed_lines: [1, 2, 3],
              covered_lines: [], uncovered_lines: [], non_executable_lines: [1, 2, 3],
              diff_coverage_pct: nil, not_loaded: false, uncovered_content: []
            )
          ]
        )
      end

      it "renders not applicable, never FAIL", :aggregate_failures do
        md = exporter.build

        expect(gate_row(md)).to eq("| Diff Coverage | N/A (no executable lines changed) |")
        expect(md).not_to include("FAIL")
        expect(md).not_to include("PASS")
      end

      it "raises no action item and no uncovered-changes section", :aggregate_failures do
        md = exporter.build

        expect(md).not_to include("## Action Items")
        expect(md).not_to include("Diff coverage below threshold")
        expect(md).not_to include("## Uncovered Changes")
      end
    end
  end

  describe "why diff coverage is missing" do
    let(:reason) { 'base branch "main" was not found locally or as origin/main (shallow or single-branch clone?)' }
    let(:metrics) { super().merge(pr_metrics: nil) }
    let(:marker) { "**Diff coverage: not computed**" }

    def build_report(diff: nil, report_metrics: metrics, **options)
      described_class.new(metrics: report_metrics, diff_coverage: diff, config: config, **options).build
    end

    # The line of the report that carries the notice, without its line ending.
    def notice_line(markdown)
      markdown.lines(chomp: true).find { |line| line.include?(marker) }
    end

    it "says so, with the reason, right under the Overall table", :aggregate_failures do
      md = build_report(diff_unavailable_reason: reason)
      overall = md.split("\n\n---\n\n")[1]

      expect(overall).to start_with("## Overall")
      expect(overall).to end_with("| Factory Creates | 500 |\n\n#{marker} — `#{reason}`")
      expect(md.scan(marker).size).to eq(1)
    end

    it "cannot be read as a verdict", :aggregate_failures do
      md = build_report(diff_unavailable_reason: reason)

      expect(md).not_to match(/PASS|FAIL/)
      expect(md).not_to include("## This PR")
      expect(md).not_to include("## Action Items")
    end

    it "renders exactly as before without a reason", :aggregate_failures do
      allow(Time).to receive(:now).and_return(Time.at(1_780_000_000))

      [nil, diff_coverage].each do |diff|
        baseline = build_report(diff: diff)

        expect(baseline).not_to include("not computed")
        expect(build_report(diff: diff, diff_unavailable_reason: nil)).to eq(baseline)
        expect(build_report(diff: diff, diff_unavailable_reason: "")).to eq(baseline)
        expect(build_report(diff: diff, diff_unavailable_reason: " \n\t")).to eq(baseline)
      end
    end

    it "ignores the reason when there is a diff coverage result" do
      allow(Time).to receive(:now).and_return(Time.at(1_780_000_000))

      expect(build_report(diff: diff_coverage, diff_unavailable_reason: reason)).to eq(build_report(diff: diff_coverage))
    end

    # The reason carries a configured branch name and a line of git's stderr.
    # Inside a code span nothing in it is markup: no HTML, no links, no
    # @mentions or #123 references for GitHub to act on.
    context "with a hostile reason" do
      # Backticks in the reason become apostrophes, so the span is the text
      # between the only two backticks on the line.
      {
        "backticks" => "bad ref `main` and ``more`` and ```ruby",
        "a leading and a trailing backtick" => "`main`",
        "only backticks" => "```",
        "more backticks in a row than GitHub matches as a delimiter (80)" => "x #{'`' * 100} [link](https://example.com) @octocat",
        "pipes" => "a | b || c |",
        "HTML" => %(<details><summary>x</summary><img src=x onerror="alert(1)"></details><!-- ),
        "markdown" => "# heading **bold** [link](https://example.com) ![img](x) @octocat #123 ~~x~~",
        "a closing script tag" => "</script><script>alert(1)</script>"
      }.each do |label, hostile|
        it "keeps #{label} inside the code span", :aggregate_failures do
          line = notice_line(build_report(diff_unavailable_reason: hostile))

          expect(line).to eq("#{marker} — `#{hostile.tr('`', "'").strip}`")
          expect(line.count("`")).to eq(2)
        end
      end

      it "folds line breaks and control characters into one line", :aggregate_failures do
        hostile = "fatal: bad revision\r\n\n## Overall\n| Line Coverage | 100% |\n```\n\e[31mred\e[0m\u2028next\u0000end"
        md = build_report(diff_unavailable_reason: hostile)

        expect(notice_line(md)).to eq("#{marker} — `fatal: bad revision ## Overall | Line Coverage | 100% | ''' [31mred [0m next end`")
        expect(md.scan(/^## Overall$/).size).to eq(1)
        expect(md.scan(/^\| Line Coverage/).size).to eq(1)
        expect(md.lines.grep(/\A {0,3}```/)).to be_empty
      end

      it "reads a reason that is not valid UTF-8" do
        md = build_report(diff_unavailable_reason: "fatal: caf\xE9 perch\xC3\xA9".b)

        expect(notice_line(md)).to eq("#{marker} — `fatal: caf\uFFFD perché`")
      end

      it "cuts a very long reason without leaving the code span open", :aggregate_failures do
        limit = described_class::DIFF_REASON_BYTES
        line = notice_line(build_report(diff_unavailable_reason: "è`" * 50_000))

        expect(line).to be_valid_encoding
        expect(line).to start_with("#{marker} — `è'è'")
        expect(line).to end_with("…`")
        expect(line.count("`")).to eq(2)
        expect(line.bytesize).to be <= limit + 60
      end
    end

    it "survives truncation", :aggregate_failures do
      failures = Array.new(described_class::MAX_FAILURES_IN_MARKDOWN) do |n|
        { description: "perché così #{n} " * 1_000, file: "./spec/models/order_spec.rb:#{n + 1}", exception: nil }
      end
      md = build_report(report_metrics: metrics.merge(failed_tests: failures), diff_unavailable_reason: "x`y " * 30_000)

      expect(md.bytesize).to be <= described_class::MAX_BYTES
      expect(md).to include("_Report truncated (")
      expect(notice_line(md)).to start_with("#{marker} — `x'y x'y").and end_with("…`")
    end
  end

  describe "branch and sha in the header" do
    let(:header) { exporter.build.lines.find { |line| line.start_with?("Branch:") }.to_s.strip }

    it "uses TEST_REPORT_BRANCH and TEST_REPORT_SHA when given" do
      with_env("TEST_REPORT_BRANCH" => "feature/login", "TEST_REPORT_SHA" => "deadbee") do
        expect(header).to eq("Branch: `feature/login` | SHA: `deadbee`")
      end
    end

    # CI checks out a pull request as a detached merge commit, for which
    # `git rev-parse --abbrev-ref HEAD` answers "HEAD".
    it "names the PR branch instead of HEAD on a detached checkout" do
      allow(Open3).to receive(:capture3).and_return(["HEAD\n", "", instance_double(Process::Status, success?: true)])

      with_env("TEST_REPORT_BRANCH" => nil, "TEST_REPORT_SHA" => "deadbee",
               "GITHUB_HEAD_REF" => "feature/login", "GITHUB_REF_NAME" => "42/merge") do
        expect(header).to eq("Branch: `feature/login` | SHA: `deadbee`")
      end
    end

    it "does not let an empty TEST_REPORT_BRANCH blank the branch" do
      allow(Open3).to receive(:capture3).and_return(["main\n", "", instance_double(Process::Status, success?: true)])

      with_env("TEST_REPORT_BRANCH" => "", "TEST_REPORT_SHA" => "deadbee") do
        expect(header).to eq("Branch: `main` | SHA: `deadbee`")
      end
    end
  end

  describe "names chosen outside the project" do
    # On a pull request the branch is GITHUB_HEAD_REF: whatever the author named
    # it. Git allows backticks, "@", "<" and ">" in a branch name.
    it "keeps a hostile branch name and SHA inside their code spans" do
      header = with_env("TEST_REPORT_BRANCH" => "fix`@octocat`www.example.com/<b>", "TEST_REPORT_SHA" => "dead`bee\n# x") do
        exporter.build.lines.find { |line| line.start_with?("Branch:") }.to_s.chomp
      end

      expect(header).to eq("Branch: `fix'@octocat'www.example.com/<b>` | SHA: `dead'bee # x`")
    end
  end

  # A file name is as free as a branch name, and a link target sits between
  # parentheses: ")" used to end the link and leave the rest as markdown.
  describe "hostile file names" do
    let(:config) do
      TestReportKit.configure do |c|
        c.output_dir = tmpdir
        c.github_url = "https://github.com/acme/widgets"
      end
      TestReportKit.configuration
    end
    let(:source) { "app/z) @octocat **pwned** [x](https://evil.example) | pipe `tick`.rb" }
    let(:spec_file) { "./spec/y) **pwned** | `t`_spec.rb:3" }
    let(:hostile_metrics) do
      metrics.merge(
        failed_tests: [{ description: "fails", file: spec_file, exception: nil }],
        pr_metrics: metrics[:pr_metrics].merge(files: [{ path: source, coverage_pct: 0.0, uncovered: 2, not_loaded: false }])
      )
    end
    let(:hostile_diff) do
      diff_coverage.files.first.path = source
      diff_coverage
    end
    let(:md) do
      with_env("TEST_REPORT_SHA" => "abc) **sha** [l](https://evil.example)") do
        described_class.new(metrics: hostile_metrics, diff_coverage: hostile_diff, config: config).build
      end
    end
    # Everything on the page that is not inside a code span or a link target.
    let(:live_text) { md.gsub(/`[^`\n]*`/, "").gsub(/\]\([^)\s]*\)/, "]") }

    it "leaves nothing of them outside code spans and link targets", :aggregate_failures do
      expect(live_text).not_to include("pwned")
      expect(live_text).not_to include("evil.example")
      expect(live_text).not_to include("**sha**")
      expect(md).not_to match(/\]\([^)\n]*[ <>|`]/) # no link target holds a space, a pipe, a bracket or a backtick
    end

    it "percent-encodes the path and the SHA in link targets", :aggregate_failures do
      expect(md).to include("/blob/abc%29%20%2A%2Asha%2A%2A%20%5Bl%5D%28https%3A%2F%2Fevil.example%29/spec/y%29%20%2A%2Apwned%2A%2A%20%7C%20%60t%60_spec.rb#L3)")
      expect(md).to include("### [`./spec/y) **pwned** | 't'_spec.rb:3`](")
    end

    it "keeps the Files changed row at three cells" do
      row = md.lines.find { |line| line.start_with?("| [") && line.include?("pwned") }

      expect(row.gsub("\\|", "").count("|")).to eq(4)
    end
  end

  describe "a test run that did not finish" do
    let(:run_marker) { "**Test run did not finish**" }

    def build_with(test_run, rspec_summary: metrics[:rspec_summary])
      described_class.new(metrics: metrics.merge(test_run: test_run, rspec_summary: rspec_summary),
                          diff_coverage: nil, config: config).build
    end

    it "says nothing for a passed or a failed run", :aggregate_failures do
      expect(build_with({ status: :passed, detail: nil, messages: [] })).not_to include(run_marker)
      expect(build_with({ status: :failed, detail: nil, messages: [] })).not_to include(run_marker)
      expect(exporter.build).not_to include(run_marker)
    end

    it "says so under the Overall table, with what RSpec printed in a fence", :aggregate_failures do
      message = "An error occurred while loading ./spec/a_spec.rb.\r\nNameError: `Foo`\n```\n## Overall\e[0m"
      md = build_with({ status: :errored, detail: "1 error occurred outside of examples\n## Overall", messages: [message] },
                      rspec_summary: metrics[:rspec_summary].merge(errors_outside_count: 1))
      overall = md.split("\n\n---\n\n")[1]

      expect(overall).to include("1 error outside of examples) |")
      expect(overall).to include("#{run_marker} — `1 error occurred outside of examples ## Overall`\n\n````\n" \
                                 "An error occurred while loading ./spec/a_spec.rb.\nNameError: `Foo`\n```\n## Overall[0m\n````")
      expect(md.scan(/^## Overall$/).size).to eq(1) # the quoted one is inside the fence, and not alone on its line
      expect(md).not_to include("\r")
    end

    it "does not call a finished run unfinished when only the exit code is wrong", :aggregate_failures do
      md = build_with({ status: :errored, finished: true, detail: "RSpec exited with code 2 after every example ran", messages: [] })

      expect(md).to include("**Test process exited with an error** — `RSpec exited with code 2 after every example ran`")
      expect(md).not_to include(run_marker)
    end

    it "has a Tests row even when RSpec left no results", :aggregate_failures do
      md = build_with({ status: :errored, detail: "RSpec was killed by SIGKILL before it finished (exit code 137)", messages: [] },
                      rspec_summary: nil)

      expect(md).to include("| Tests | no results |")
      expect(md).to include("#{run_marker} — `RSpec was killed by SIGKILL before it finished (exit code 137)`")
    end
  end

  # The dashboard embeds this text in an HTML element, where the parser turns
  # CR LF and a lone CR into LF. The file has to be the same text.
  describe "NUL bytes" do
    it "drops them: the HTML parser would replace them in the embedded copy" do
      failures = [{ description: "responds", file: "./spec/a_spec.rb:1",
                    exception: { class: "RuntimeError", message: "binary\u0000payload", backtrace: [] } }]

      md = described_class.new(metrics: metrics.merge(failed_tests: failures), diff_coverage: nil, config: config).build

      expect(md).to include("binarypayload")
    end
  end

  describe "line endings" do
    it "writes LF only, whatever a failure message contained" do
      failures = [{ description: "responds", file: "./spec/a_spec.rb:1",
                    exception: { class: "RuntimeError", message: "got: HTTP/1.1 500\r\nServer: x\rend", backtrace: [] } }]

      md = described_class.new(metrics: metrics.merge(failed_tests: failures), diff_coverage: nil, config: config).build

      expect(md).to include("got: HTTP/1.1 500\nServer: x\nend")
      expect(md).not_to include("\r")
    end
  end

  describe "branch coverage row" do
    it "prints the percentage when branch coverage was collected" do
      expect(exporter.build).to include("| Branch Coverage | 55.0% |")
    end

    context "when no branch data was collected" do
      let(:metrics) { super().merge(overall_coverage: super()[:overall_coverage].merge(branch_coverage_pct: nil)) }

      it "omits the row instead of printing an empty or 0.0% figure", :aggregate_failures do
        md = exporter.build

        expect(md).to include("| Line Coverage | 70.0% (70/100) |")
        expect(md).not_to include("Branch Coverage")
        expect(md).not_to include("| % |")
      end
    end
  end

  describe "truncation" do
    let(:max_bytes) { described_class::MAX_BYTES }
    let(:notice_marker) { "_Report truncated (" }

    # ~3000 uncovered lines of accented source. Every line is the same width, so
    # the byte offset of the cut moves by exactly one byte per extra character in
    # the project name -- sweeping 0..70 lands the cut on every byte of a
    # multi-byte character and on both sides of a line break.
    def big_diff_coverage(line_count: 3000)
      content = (1..line_count).map do |n|
        { type: :uncovered, line: n, content: format("    puts 'riga %04d: àèìòù perché così'", n) }
      end

      TestReportKit::DiffCoverage::Result.new(
        base_branch: "main", base_sha: "abc", head_sha: "def",
        total_changed_lines: line_count, executable_changed_lines: line_count,
        covered_changed_lines: 0, uncovered_changed_lines: line_count,
        diff_coverage_pct: 0.0, threshold: 90, passed: false,
        files: [
          TestReportKit::DiffCoverage::FileCoverage.new(
            path: "app/services/cart.rb", changed_lines: (1..line_count).to_a,
            covered_lines: [], uncovered_lines: (1..line_count).to_a, non_executable_lines: [],
            diff_coverage_pct: 0.0, not_loaded: false, uncovered_content: content
          )
        ]
      )
    end

    def build_with_project_name(name, diff)
      TestReportKit.configure do |c|
        c.output_dir = tmpdir
        c.project_name = name
      end
      described_class.new(metrics: metrics.merge(pr_metrics: nil), diff_coverage: diff, config: TestReportKit.configuration).build
    end

    # CommonMark: a fence opened by N backticks is closed by a line of >= N.
    def open_fence?(markdown)
      open = nil
      markdown.each_line do |line|
        match = line.match(/\A {0,3}(`{3,})([^`]*)$/)
        next unless match

        if open.nil?
          open = match[1].length
        elsif match[1].length >= open && match[2].strip.empty?
          open = nil
        end
      end
      !open.nil?
    end

    it "leaves a report under the limit untouched" do
      expect(exporter.build).not_to include(notice_marker)
    end

    it "never cuts a multi-byte character, whatever byte the limit falls on", :aggregate_failures do
      diff = big_diff_coverage

      (0..70).each do |padding|
        md = build_with_project_name("p#{'x' * padding}", diff)

        expect(md.encoding).to eq(Encoding::UTF_8)
        expect(md).to be_valid_encoding, "invalid UTF-8 with #{padding} bytes of padding"
        expect(md.bytesize).to be <= max_bytes
        expect(md).to include(notice_marker)
      end
    end

    it "cuts at a line boundary and closes the open code fence before the notice", :aggregate_failures do
      diff = big_diff_coverage

      (0..70).step(7).each do |padding|
        md = build_with_project_name("p#{'x' * padding}", diff)
        body, _, notice = md.rpartition("\n\n---\n\n")

        expect(notice).to start_with(notice_marker)
        expect(open_fence?(body)).to be(false), "notice would render inside a code block (padding #{padding})"
        expect(body.lines.last).to eq("```")
        # Every kept source line is whole: none was cut mid-way.
        expect(body.lines.grep(/riga \d{4}/)).to all(match(/\A- \d+:     puts 'riga \d{4}: àèìòù perché così'\n\z/))
      end
    end

    it "reports the original size in the notice" do
      md = build_with_project_name("p", big_diff_coverage)

      expect(md).to match(/_Report truncated \(\d{6,} → #{max_bytes} bytes\)\. See the full HTML report/)
    end

    it "writes a truncated report that reads back as valid UTF-8" do
      TestReportKit.configure do |c|
        c.output_dir = tmpdir
        c.project_name = "p#{'x' * 3}"
      end
      described_class.new(metrics: metrics.merge(pr_metrics: nil), diff_coverage: big_diff_coverage,
                          config: TestReportKit.configuration).export

      expect(read_report).to be_valid_encoding
      expect(File.size(File.join(tmpdir, "report.md"))).to be <= max_bytes
    end

    it "does not split a multi-byte character when shortening a failure message", :aggregate_failures do
      limit = described_class::FAILURE_MESSAGE_BYTES

      (0..3).each do |offset|
        failure = {
          description: "Cart fails", file: "./spec/services/cart_spec.rb:42", duration: 0.1, status: "failed", slow: false,
          exception: { class: "RuntimeError", message: ("a" * offset) + ("è" * limit), backtrace: [] }
        }
        md = described_class.new(metrics: metrics.merge(failed_tests: [failure]), diff_coverage: nil, config: config).build

        expect(md).to be_valid_encoding, "invalid UTF-8 at offset #{offset}"
        expect(md).to include("è…\n```")
      end
    end

    it "keeps a failure message containing a code fence inside its own block" do
      failure = {
        description: "Docs render", file: "./spec/docs_spec.rb:3", duration: 0.1, status: "failed", slow: false,
        exception: { class: "RuntimeError", message: "expected:\n```\nfoo\n```\nto be rendered", backtrace: [] }
      }
      md = described_class.new(metrics: metrics.merge(failed_tests: [failure]), diff_coverage: nil, config: config).build

      expect(md).to include("````\nRuntimeError:\nexpected:\n```\nfoo\n```\nto be rendered\n````")
      expect(open_fence?(md)).to be(false)
    end

    it "does not raise on source lines that are not valid UTF-8", :aggregate_failures do
      diff_coverage.files.first.uncovered_content << { type: :uncovered, line: 4, content: "  name = 'caf\xE9'".b }
      diff_coverage.files.first.uncovered_content << { type: :uncovered, line: 5, content: "  note = '\xFF\xFEok'" }

      md = exporter.build

      expect(md).to be_valid_encoding
      expect(md).to include("- 4:   name = 'caf\uFFFD'")
      expect(md).to include("\uFFFDok'")
    end

    # The cut does not always land in the "Uncovered Changes" code block: a PR
    # touching thousands of files overflows in the "Files changed" table, where
    # no fence is open and nothing but the line rule keeps the last row whole.
    context "when the cut lands outside a code block" do
      let(:row_pattern) { /\A\| `app\/modelli\/città_\d{4}\.rb` \| 12\.5% \| 7 \|\n?\z/ }

      def build_with_many_files(name, file_count: 2500)
        TestReportKit.configure do |c|
          c.output_dir = tmpdir
          c.project_name = name
        end
        files = (1..file_count).map do |n|
          { path: format("app/modelli/città_%04d.rb", n), coverage_pct: 12.5, uncovered: 7, not_loaded: false }
        end
        pr = metrics[:pr_metrics].merge(file_count: file_count, files: files, related_slowest_tests: [])
        described_class.new(metrics: metrics.merge(pr_metrics: pr), diff_coverage: nil, config: TestReportKit.configuration).build
      end

      it "keeps only whole table rows and adds no fence", :aggregate_failures do
        (0..40).each do |padding|
          md = build_with_many_files("p#{'x' * padding}")
          body, _, notice = md.rpartition("\n\n---\n\n")
          rows = body.lines.drop_while { |line| !line.start_with?("|------|---------------|") }.drop(1)

          expect(md).to be_valid_encoding
          expect(md.bytesize).to be <= max_bytes
          expect(notice).to start_with(notice_marker)
          expect(rows.size).to be > 1000
          expect(rows).to all(match(row_pattern)), "a table row was cut mid-way (padding #{padding})"
          expect(body).not_to include("```")
        end
      end
    end

    # A minified file or a data blob: one source line longer than the whole
    # budget. Whole lines cannot be kept then.
    context "when a single line is longer than the limit" do
      it "drops the line and still closes the code block", :aggregate_failures do
        diff_coverage.files.first.uncovered_content << { type: :uncovered, line: 4, content: "dati = '#{'è' * 40_000}'" }
        diff_coverage.files.first.uncovered_content << { type: :uncovered, line: 5, content: "puts dati" }

        md = exporter.build
        body, _, notice = md.rpartition("\n\n---\n\n")

        expect(md).to be_valid_encoding
        expect(md.bytesize).to be <= max_bytes
        expect(notice).to start_with(notice_marker)
        expect(body).to end_with("- 3:   end\n```")
        expect(open_fence?(body)).to be(false)
      end

      # No line break to fall back on: a cut inside the line is the only way to
      # keep anything. It must still not split a character, wherever it lands.
      it "cuts inside it without splitting a character when there is no earlier line", :aggregate_failures do
        (0..3).each do |offset|
          md = exporter.send(:truncate, ("a" * offset) + ("è" * 40_000))

          expect(md).to be_valid_encoding, "invalid UTF-8 at offset #{offset}"
          expect(md.bytesize).to be <= max_bytes
          expect(md.bytesize).to be > max_bytes - 200
          expect(md).to include(notice_marker)
          expect(md).not_to include("\uFFFD")
        end
      end
    end
  end

  # With no locale, Dir.pwd is tagged ASCII-8BIT and so is the project name
  # derived from it. Interpolated into a UTF-8 report next to any non-ASCII
  # character, that raised Encoding::CompatibilityError.
  describe "a project name that is not tagged UTF-8" do
    def build_in(project_root)
      TestReportKit.configure do |c|
        c.output_dir = tmpdir
        c.project_name = nil
        c.project_root = project_root
      end
      described_class.new(metrics: metrics, diff_coverage: diff_coverage, config: TestReportKit.configuration).build
    end

    it "reads the name as UTF-8", :aggregate_failures do
      ["/srv/caffè".b, "/srv/caffè".dup.force_encoding(Encoding::US_ASCII)].each do |project_root|
        md = nil
        expect { md = build_in(project_root) }.not_to raise_error

        expect(md.encoding).to eq(Encoding::UTF_8)
        expect(md.lines.first).to eq("# Test Report: caffè\n")
        expect(md).to include("gate 90% — FAIL")
      end
    end

    it "replaces bytes that are not valid UTF-8", :aggregate_failures do
      md = nil
      expect { md = build_in("/srv/caf\xE9".b) }.not_to raise_error

      expect(md).to be_valid_encoding
      expect(md.lines.first).to eq("# Test Report: caf\uFFFD\n")
    end
  end

  describe "a related test whose description is not valid UTF-8" do
    it "prints it with a replacement character instead of raising", :aggregate_failures do
      metrics[:pr_metrics][:related_slowest_tests].first[:description] = "Cart [caf\xE9] perch\xC3\xA9".b

      md = nil
      expect { md = exporter.build }.not_to raise_error

      expect(md).to be_valid_encoding
      expect(md).to include("| Cart \\[caf\uFFFD\\] perché | 0.5s | passed |")
    end
  end

  # File references are split with a regexp to build line links; a regexp on a
  # string that is not valid in its own encoding raises.
  describe "a failing test whose file path is not valid UTF-8" do
    let(:config) do
      TestReportKit.configure do |c|
        c.output_dir = tmpdir
        c.project_name = "test_app"
        c.github_url = "https://github.com/acme/widgets"
      end
      TestReportKit.configuration
    end

    it "links it with a replacement character instead of raising", :aggregate_failures do
      [Encoding::ASCII_8BIT, Encoding::US_ASCII, Encoding::UTF_8].each do |encoding|
        failure = {
          description: "Caffè fails", file: "./spec/models/caf\xE9_spec.rb:7".dup.force_encoding(encoding),
          duration: 0.1, status: "failed", slow: false, exception: nil
        }
        md = nil
        expect do
          md = with_env("TEST_REPORT_SHA" => "deadbee") do
            described_class.new(metrics: metrics.merge(failed_tests: [failure]), diff_coverage: diff_coverage, config: config).build
          end
        end.not_to raise_error

        expect(md).to be_valid_encoding
        expect(md).to include("### [`./spec/models/caf\uFFFD_spec.rb:7`](https://github.com/acme/widgets/blob/deadbee/spec/models/caf%EF%BF%BD_spec.rb#L7)")
      end
    end
  end
end
