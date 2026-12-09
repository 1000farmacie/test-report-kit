# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/data_loader"
require "test_report_kit/diff_coverage"
require "test_report_kit/metrics_calculator"
require "test_report_kit/generator"
require "test_report_kit/git_info"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe TestReportKit::Generator do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) do
    TestReportKit.configure do |c|
      c.project_root = "/app"
      c.output_dir = tmpdir
      c.project_name = "test_app"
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
      }
    }
  end

  let(:rspec_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "rspec_results.json"), encoding: "UTF-8")) }
  let(:factory_prof_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "factory_prof.json"), encoding: "UTF-8")) }
  let(:event_prof_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "event_prof.json"), encoding: "UTF-8")) }
  let(:rspec_dissect_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "rspec_dissect.json"), encoding: "UTF-8")) }
  let(:git_churn_data) { JSON.parse(File.read(File.join(FIXTURES_PATH, "git_churn.json"), encoding: "UTF-8")) }

  let(:diff_coverage) do
    TestReportKit::DiffCoverage::Result.new(
      base_branch: "main", base_sha: "abc1234", head_sha: "def5678",
      total_changed_lines: 15, executable_changed_lines: 12,
      covered_changed_lines: 8, uncovered_changed_lines: 4,
      diff_coverage_pct: 66.7, threshold: 90, passed: false,
      files: [
        TestReportKit::DiffCoverage::FileCoverage.new(
          path: "app/services/cart_optimizer.rb",
          changed_lines: [4, 5, 6, 14],
          covered_lines: [4, 6, 14],
          uncovered_lines: [5],
          non_executable_lines: [],
          diff_coverage_pct: 75.0,
          not_loaded: false,
          uncovered_content: [
            { type: :context, line: 4, content: "  def optimize_cart(cart)" },
            { type: :uncovered, line: 5, content: '    raise CartOptimizationError, "no pharmacies"' },
            { type: :context, line: 6, content: "    select_best_pharmacy(cart)" }
          ]
        ),
        TestReportKit::DiffCoverage::FileCoverage.new(
          path: "app/services/pricing_engine.rb",
          changed_lines: [1, 2, 3, 4, 5],
          covered_lines: [],
          uncovered_lines: [1, 2, 3, 4, 5],
          non_executable_lines: [],
          diff_coverage_pct: 0.0,
          not_loaded: true,
          uncovered_content: []
        )
      ]
    )
  end

  let(:data_loader) do
    loader = TestReportKit::DataLoader.new(config: config)
    allow(loader).to receive(:simplecov_data).and_return(simplecov_data)
    allow(loader).to receive(:rspec_data).and_return(rspec_data)
    allow(loader).to receive(:factory_prof_data).and_return(factory_prof_data)
    allow(loader).to receive(:event_prof_data).and_return(event_prof_data)
    allow(loader).to receive(:rspec_dissect_data).and_return(rspec_dissect_data)
    allow(loader).to receive(:git_churn_data).and_return(git_churn_data)
    loader
  end

  let(:metrics) do
    TestReportKit::MetricsCalculator.new(
      simplecov_data: simplecov_data,
      rspec_data: rspec_data,
      factory_prof_data: factory_prof_data,
      event_prof_data: event_prof_data,
      rspec_dissect_data: rspec_dissect_data,
      git_churn_data: git_churn_data,
      diff_coverage: diff_coverage,
      config: config
    ).call
  end

  let(:generator) do
    described_class.new(
      metrics: metrics,
      diff_coverage: diff_coverage,
      data_loader: data_loader,
      config: config
    )
  end

  after { FileUtils.rm_rf(tmpdir) }

  # Explicit encoding: with no locale (LANG unset) Ruby reads files as US-ASCII,
  # and matching that against a UTF-8 literal such as "—" raises.
  def read_html
    File.read(File.join(tmpdir, "index.html"), encoding: "UTF-8")
  end

  def generate_html
    generator.generate
    read_html
  end

  # What a reader sees: tags stripped, entities resolved, whitespace collapsed.
  def visible_text(fragment)
    fragment.to_s.gsub(/<[^>]+>/, " ").gsub("&middot;", "·").gsub("&mdash;", "—").gsub(/\s+/, " ").strip
  end

  # The visible text of one summary card.
  def card_text(page, label)
    card = page.split('<div class="card"').find { |chunk| chunk.include?(%(<div class="card-label">#{label}</div>)) }
    visible_text("<div#{card}")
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

  describe "#generate" do
    let(:html) { generate_html }

    it "creates index.html in output directory" do
      path = generator.generate
      expect(File.exist?(path)).to be true
      expect(path).to end_with("index.html")
    end

    it "produces valid HTML with doctype" do
      expect(html).to start_with("<!DOCTYPE html>")
      expect(html).to include("</html>")
    end

    it "includes the project name" do
      expect(html).to include("test_app")
    end

    it "includes all five tabs" do
      expect(html).to include('data-tab="diff"')
      expect(html).to include('data-tab="coverage"')
      expect(html).to include('data-tab="performance"')
      expect(html).to include('data-tab="factories"')
      expect(html).to include('data-tab="insights"')
    end

    it "includes diff coverage data" do
      expect(html).to include("66.7%")
      expect(html).to include("cart_optimizer.rb")
      expect(html).to include("pricing_engine.rb")
      expect(html).to include("not loaded by tests")
    end

    it "includes coverage table" do
      expect(html).to include("File Coverage Breakdown")
    end

    it "includes slowest tests" do
      expect(html).to include("payment capture timeout")
      expect(html).to include("12.41s")
    end

    it "includes factory data" do
      expect(html).to include("Factory Usage Ranking")
      expect(html).to include(":order")
    end

    it "includes insights" do
      expect(html).to include("High-Risk Files")
      expect(html).to include("Untested Hot Paths")
    end

    it "embeds JSON data for client-side features" do
      expect(html).to include('id="report-data"')
      expect(html).to include("application/json")
    end

    # Plain `json` (the standalone command: no ActiveSupport) writes a Struct as
    # its #inspect string, and Struct#to_h does not reach the files inside.
    it "embeds the changed files as objects, not as inspected structs", :aggregate_failures do
      data = JSON.parse(generator.send(:json_data))

      expect(data.dig("diff_coverage", "files")).to all(be_a(Hash))
      expect(data.dig("diff_coverage", "files", 0, "path")).to eq(diff_coverage.files.first.path)
      expect(generator.send(:json_data)).not_to include("#<struct")
    end

    it "includes inline CSS" do
      expect(html).to include("--bg-deep: #0b0e14")
      expect(html).to include("JetBrains Mono")
    end

    it "includes inline JavaScript" do
      expect(html).to include("addEventListener")
      expect(html).to include("table-filter")
    end
  end

  describe "with nil diff coverage" do
    let(:diff_coverage) { nil }

    it "shows empty state for diff tab" do
      html = generate_html
      expect(html).to include("Diff coverage is not available")
    end
  end

  describe "with nil factory data" do
    let(:factory_prof_data) { nil }

    it "shows empty state for factories tab" do
      html = generate_html
      expect(html).to include("No factory profiling data available")
    end
  end

  describe "template link safety" do
    # The hand-written GitHub links interpolated `sha` and `test_file` into an href
    # without escaping, unlike `gh_link`, which escapes the whole URL. `test_file`
    # comes from the RSpec JSON, so a spec filename containing a double quote --
    # which any contributor can create -- closed the attribute and injected an
    # event handler into the report.
    #
    # This is a ratchet, not a grammar: every interpolation that currently sits in
    # an HTML attribute without h() was read and confirmed to yield a fixed palette
    # token (`var(--red)`), a boolean, or a number -- never attacker text. Anything
    # NEW must be looked at by a human and added here deliberately. A static sweep
    # rather than a render assertion because the failure mode is someone writing
    # another link, which must fail regardless of what a fixture happens to render.
    KNOWN_SAFE_ATTRIBUTE_EXPRESSIONS = [
      "bucket[:color]",
      "bucket[:count] > 0 ? '2px' : '0'",
      "bucket[:pct]",
      "coverage_color(diff_cov.diff_coverage_pct)",
      "coverage_color(f.diff_coverage_pct)",
      "coverage_color(f[:coverage_pct])",
      "coverage_color(overall_coverage[:coverage_pct])",
      "f.diff_coverage_pct || 0",
      "f.uncovered_lines.any? ? 'var(--red)' : 'var(--text-muted)'",
      "f.uncovered_lines.size > 10 ? ' font-weight: 700;' : ''",
      "f[:branch_coverage_pct] ? coverage_color(f[:branch_coverage_pct]) : 'var(--text-muted)'",
      "f[:coverage_pct]",
      "f[:hook_pct] >= 70 ? 'var(--red)' : 'var(--yellow)'",
      "f[:hook_pct] >= 70 ? 'var(--red-dim)' : 'var(--yellow-dim)'",
      "in_pr?(f[:path])",
      "in_pr_attr",
      "in_pr_spec?(ep_parts[0])",
      "in_pr_spec?(fp)",
      "in_pr_spec?(loc_p[0])",
      "in_pr_spec?(loc_parts[0])",
      "overall_coverage ? coverage_color(overall_coverage[:coverage_pct]) : 'var(--accent)'",
      "risk_bg(f[:risk_score])",
      "risk_color(f[:risk_score])",
      "s[:cascade_ratio] >= 5 ? 'var(--red)' : s[:cascade_ratio] >= 3 ? 'var(--yellow)' : 'var(--green)'",
      "s[:cascade_ratio] >= 5 ? 'var(--red-dim)' : s[:cascade_ratio] >= 3 ? 'var(--yellow-dim)' : 'var(--green-dim)'",
      "s[:count_pct]",
      "s[:dep_per_call] >= 3 ? 'var(--red)' : s[:dep_per_call] >= 1 ? 'var(--yellow)' : 'var(--green)'",
      "s[:time_pct]",
      "s[:total_count] >= 1000 ? 'var(--red)' : s[:total_count] >= 500 ? 'var(--orange)' : 'var(--text-secondary)'",
      "severity_color(s[:severity])",
      "t[:slow] ? 'var(--red)' : 'var(--yellow)'",
      "t[:status] == 'passed' ? 'pass' : 'fail'",
    ].freeze

    let(:template_dir) { File.expand_path("../../lib/test_report_kit/templates", __dir__) }

    # Any attribute, either quote style -- not just double-quoted href/src. The
    # narrow first version of this sweep missed the JS link builder entirely.
    let(:attribute_interpolations) do
      Dir.glob(File.join(template_dir, "*.erb")).sort.flat_map do |path|
        File.readlines(path, encoding: "UTF-8").each_with_index.flat_map do |line, idx|
          line.scan(/[\w:-]+=(?:"[^"]*"|'[^']*')/).flat_map do |attr|
            attr.scan(/<%=(.+?)%>/)
                .map { |m| m.first.strip }
                .reject { |expr| expr.start_with?("h(") }
                .map { |expr| { where: "#{File.basename(path)}:#{idx + 1}", expr: expr } }
          end
        end
      end
    end

    it "has no unreviewed interpolation inside an HTML attribute" do
      unreviewed = attribute_interpolations
                   .reject { |i| KNOWN_SAFE_ATTRIBUTE_EXPRESSIONS.include?(i[:expr]) }
                   .map { |i| "#{i[:where]}: #{i[:expr]}" }

      expect(unreviewed).to be_empty
    end

    # The allowlist is only a review record while it mirrors the templates. An
    # entry nothing uses any more would silently pre-approve whoever writes that
    # expression next, in any attribute.
    it "has no stale allowlist entry" do
      stale = KNOWN_SAFE_ATTRIBUTE_EXPRESSIONS - attribute_interpolations.map { |i| i[:expr] }

      expect(stale).to be_empty
    end

    it "builds every GitHub link through blob_url, never from the raw configured URL" do
      raw_uses = Dir.glob(File.join(template_dir, "*.erb")).sort.flat_map do |path|
        File.readlines(path, encoding: "UTF-8").each_with_index
            .select { |line, _| line.include?("@config.github_url") }
            .map { |_, idx| "#{File.basename(path)}:#{idx + 1}" }
      end

      expect(raw_uses).to be_empty
    end

    it "escapes a double quote in a spec path so it cannot close the attribute" do
      escaped = generator.send(:h, 'spec/x" onmouseover="alert(1)')
      expect(escaped).not_to include('"')
      expect(escaped).to include("&quot;")
    end
  end

  describe "coverage viewer JS safety" do
    # The viewer builds the same GitHub link client-side and assigns it via
    # innerHTML. `path` is a repository file path and `covConfig.sha` comes from
    # TEST_REPORT_SHA, so both need escHtml() exactly as the server-rendered links
    # need h(). Neither the attribute ratchet nor a render assertion covers this:
    # it is JS string concatenation, not an ERB attribute.
    let(:dashboard_js) { File.read(File.expand_path("../../lib/test_report_kit/templates/dashboard.html.erb", __dir__), encoding: "UTF-8") }
    let(:link_line) { dashboard_js.lines.find { |l| l.include?("cov-line-num") && l.include?("href") } }

    it "escapes every interpolated value in the client-side link" do
      expect(link_line).not_to be_nil

      aggregate_failures do
        expect(link_line).to include("escHtml(covConfig.github_url)")
        # Encoded for the URL first (a "#" in a file name must not start the
        # fragment), then escaped for the attribute.
        expect(link_line).to include("escHtml(encodeURIComponent(covConfig.sha))")
        expect(link_line).to include("escHtml(path.split('/').map(encodeURIComponent).join('/'))")
        expect(link_line).not_to match(/\+\s*covConfig\.sha\s*\+/)
        expect(link_line).not_to match(/\+\s*path\s*\+/)
      end
    end
  end

  describe "embedded JSON safety" do
    # `to_json` escapes neither `<` nor `/`, so any string reaching a JSON block
    # could emit a literal `</script>` and turn the rest of the document into live
    # markup -- no quote character needed. coverage_file_data_json embeds the full
    # source of every uncovered file, i.e. arbitrary repository content.
    let(:payload) { "</script><img src=x onerror=alert(1)>" }

    it "neutralises a script closer coming from file contents" do
      json = generator.send(:script_safe_json, { "app/evil.rb" => { lines: [payload] } })

      expect(json).not_to match(%r{</script}i)
      expect(JSON.parse(json).dig("app/evil.rb", "lines", 0)).to eq(payload)
    end

    it "routes every embedded JSON block through the escaper" do
      # Matched case-insensitively and without requiring the closing `>`: a parser
      # also ends the element on `</SCRIPT>`, `</script >` and `</script/>`, so an
      # exact-string assertion would pass against a partial defence.
      aggregate_failures do
        %i[json_data coverage_file_data_json coverage_config_json].each do |helper|
          expect(generator.send(helper)).not_to match(%r{</script}i), "#{helper} can close its script element"
        end
      end
    end

    # "<!--" puts the HTML tokenizer in its escaped script states; a "<script"
    # after it then makes the parser skip the element's real closing tag, and the
    # dashboard's own script is swallowed as text.
    it "neutralises a comment opener in the embedded markdown", :aggregate_failures do
      generator.instance_variable_set(:@markdown_content, "x = '<!--<script>'\n")

      expect(generator.send(:embedded_markdown)).to eq("x = '<\\!--<script>'\n")
      expect(generator.send(:embedded_markdown)).not_to include("<!--")
    end

    # The page takes one backslash away again on download (dashboard.html.erb), so
    # the escape has to be exactly reversible -- also for text that already holds
    # the escaped form.
    it "escapes the embedded markdown reversibly", :aggregate_failures do
      undo = ->(text) { text.gsub(%r{<\\(\\*(?:/script|!--))}i) { "<#{Regexp.last_match(1)}" } }
      originals = ["a</script>b", "a</SCRIPT >b", "a<!--b", "a<\\/script>b", "a<\\\\!--b", "plain <b> text \\ <\\ x"]

      originals.each do |original|
        generator.instance_variable_set(:@markdown_content, original)
        embedded = generator.send(:embedded_markdown)

        expect(embedded).not_to match(%r{</script|<!--}i)
        expect(undo.call(embedded)).to eq(original)
      end
    end

    # Ruby's /i matches "ſ" (U+017F) for "s"; the HTML parser and the JavaScript
    # regexp that undoes the escape do not. Escaping it would not be undone.
    it "leaves a look-alike of the script closer alone" do
      generator.instance_variable_set(:@markdown_content, "a</\u017Fcript>b")

      expect(generator.send(:embedded_markdown)).to eq("a</\u017Fcript>b")
    end

    it "undoes the escape in the download handler" do
      handler = <<~'JS'.chomp
        md.textContent.replace(/<\\(\\*(?:\/script|!--))/gi, '<$1')
      JS

      expect(generate_html).to include(handler)
    end

    it "neutralises every script-closer variant in the embedded markdown" do
      variants = ["a</SCRIPT>b", "a</script >b", "a</script/>b", "a</script\tb", "a</script\nb", "a</script>b"]

      aggregate_failures do
        variants.each do |variant|
          generator.instance_variable_set(:@markdown_content, variant)
          expect(generator.send(:embedded_markdown)).not_to match(%r{</script}i), "#{variant.inspect} closes the element"
        end
      end
    end
  end

  describe "how the test run ended" do
    let(:test_run) { { status: :passed, detail: nil, messages: [] } }
    let(:generator) do
      described_class.new(metrics: metrics.merge(test_run: test_run), diff_coverage: diff_coverage,
                          data_loader: data_loader, config: config)
    end
    let(:html) { generate_html }

    it "shows a green badge and no alert for a passed run", :aggregate_failures do
      expect(html).to include('<span class="badge badge-pass">all passing</span>')
      expect(html).not_to include('id="run-alert"')
    end

    context "when an example failed" do
      let(:test_run) { { status: :failed, detail: nil, messages: [] } }

      it "shows a red badge", :aggregate_failures do
        expect(html).to include('<span class="badge badge-fail">failures detected</span>')
        expect(html).not_to include('id="run-alert"')
      end
    end

    # "0 failures" used to be enough for the green badge: a spec file that failed
    # to load and a killed RSpec process both had it.
    context "when RSpec did not finish" do
      let(:test_run) do
        { status: :errored, detail: %(RSpec was killed by SIGKILL <b>"now"</b>),
          messages: ["NameError: uninitialized constant <script>alert(1)</script>", "caf\xE9 & more".b] }
      end

      it "shows a red badge and says why, escaped", :aggregate_failures do
        expect(html).to include('<span class="badge badge-fail">run did not finish</span>')
        expect(html).not_to include("all passing")
        expect(html).to include("<strong>The test run did not finish.</strong> " \
                                "RSpec was killed by SIGKILL &lt;b&gt;&quot;now&quot;&lt;/b&gt;.")
        expect(html).to include("<pre>NameError: uninitialized constant &lt;script&gt;alert(1)&lt;/script&gt;</pre>")
        expect(html).to include("<pre>caf\uFFFD &amp; more</pre>")
        expect(generator.send(:all_passing?)).to be(false)
      end
    end

    # SimpleCov's minimum coverage fails the process after a complete, green run.
    context "when RSpec finished and then exited non-zero" do
      let(:test_run) { { status: :errored, finished: true, detail: "RSpec exited with code 2 after every example ran", messages: [] } }

      it "does not call the results incomplete", :aggregate_failures do
        expect(html).to include('<span class="badge badge-fail">exited with an error</span>')
        expect(html).to include("<strong>The test process exited with an error.</strong> RSpec exited with code 2 after every example ran.")
        expect(html).not_to include("did not finish")
        expect(html).not_to include("Results below are incomplete")
      end
    end

    context "when there are no test results" do
      let(:test_run) { { status: :unknown, detail: nil, messages: [] } }

      it "claims neither a pass nor a failure", :aggregate_failures do
        expect(html).to include('<span class="badge badge-unknown">no test results</span>')
        expect(html).not_to include("all passing")
      end
    end

    it "falls back to the failure count for metrics built without a run status", :aggregate_failures do
      bare = described_class.new(metrics: metrics.reject { |key, _| key == :test_run }, diff_coverage: diff_coverage,
                                 data_loader: data_loader, config: config)

      expect(bare.send(:test_run)[:status]).to eq(metrics[:rspec_summary][:failure_count].to_i.positive? ? :failed : :passed)
    end
  end

  # A ratchet for the templates: a value read straight from a JSON artifact
  # (string-keyed hashes: profiler suites, resource usage, parallel info) is
  # printed through h() or a helper, never bare.
  describe "values from JSON artifacts in the templates" do
    it "are never printed without a helper", :aggregate_failures do
      Dir[File.join(described_class::TEMPLATE_DIR, "*.erb")].each do |template|
        bare = File.read(template, encoding: "UTF-8").scan(/<%=\s*((?:suite|ru|pi|n|ep|parallel_info)\[[^%]*)%>/).flatten
        printed = bare.reject { |code| code =~ /\?|\.to_f|\.to_i/ } # conditions that pick a literal, numeric coercions

        expect(printed).to be_empty, "#{File.basename(template)} prints #{printed.inspect} unescaped"
      end
    end

    it "escapes a string where a count or a time is expected", :aggregate_failures do
      tag = "<img src=x onerror=1>"
      allow(data_loader).to receive(:resource_usage_data)
        .and_return("peak_memory_mb" => 10, "cpu_user_seconds" => tag, "cpu_system_seconds" => tag)
      allow(data_loader).to receive(:parallel_info_data).and_return(
        "node_count" => tag, "wall_clock_seconds" => 1.0, "total_cpu_seconds" => 1.0, "efficiency" => tag, "balance" => [],
        "nodes" => [{ "node" => "n", "examples" => tag, "duration" => 1.0, "failures" => tag, "slowest_test" => "s",
                      "slowest_duration" => tag, "exit_code" => 1, "signal" => tag }]
      )
      hostile = metrics.merge(rspec_summary: metrics[:rspec_summary].merge(pending_count: tag, example_count: tag))
      html = described_class.new(metrics: hostile, diff_coverage: diff_coverage, data_loader: data_loader, config: config)
                            .then { |generator| generator.generate && read_html }

      expect(html).not_to include(tag)
      expect(html.scan("&lt;img src=x onerror=1&gt;").size).to be >= 9
    end
  end

  # Counts come from JSON artifacts a pull request's own test process writes.
  describe "format_number" do
    it "groups digits, shows a dash for nil and escapes anything else", :aggregate_failures do
      expect(generator.send(:format_number, 1_234_567)).to eq("1,234,567")
      expect(generator.send(:format_number, nil)).to eq("—")
      expect(generator.send(:format_number, "<img src=x onerror=alert(1)>")).to eq("&lt;img src=x onerror=alert(1)&gt;")
    end
  end

  describe "diff coverage gate" do
    def diff_result(pct:, passed:, executable:, covered:)
      TestReportKit::DiffCoverage::Result.new(
        base_branch: "main", base_sha: "abc1234", head_sha: "def5678",
        total_changed_lines: 3, executable_changed_lines: executable,
        covered_changed_lines: covered, uncovered_changed_lines: executable - covered,
        diff_coverage_pct: pct, threshold: 90, passed: passed,
        files: [
          TestReportKit::DiffCoverage::FileCoverage.new(
            path: "app/services/cart_optimizer.rb", changed_lines: [1, 2, 3],
            covered_lines: (1..covered).to_a, uncovered_lines: [], non_executable_lines: [],
            diff_coverage_pct: pct, not_loaded: false, uncovered_content: []
          )
        ]
      )
    end

    let(:diff_tab) { generate_html[/id="tab-diff">(.*?)<div class="tab-content"/m, 1].to_s }

    context "when the gate failed" do
      it "says so on the card and in the tab", :aggregate_failures do
        html = generate_html

        expect(card_text(html, "Diff Coverage")).to eq("Diff Coverage 66.7% 8/12 changed lines · below 90%")
        expect(html).to include('<div class="card" style="border-color: rgba(239, 68, 68, 0.3);">')
        expect(diff_tab).to include('<span class="badge badge-fail">below 90% threshold</span>')
        expect(generator.send(:diff_gate_color)).to eq("var(--red)")
      end
    end

    context "when the gate passed" do
      let(:diff_coverage) { diff_result(pct: 100.0, passed: true, executable: 3, covered: 3) }

      it "says so on the card and in the tab", :aggregate_failures do
        html = generate_html

        expect(card_text(html, "Diff Coverage")).to eq("Diff Coverage 100.0% 3/3 changed lines")
        expect(diff_tab).to include('<span class="badge badge-pass">above 90% threshold</span>')
        expect(generator.send(:diff_gate_color)).to eq("var(--green)")
      end
    end

    # passed is nil when no executable line changed: no verdict, so neither the
    # failure styling nor the success styling applies.
    context "when the PR changes no executable lines" do
      let(:diff_coverage) { diff_result(pct: nil, passed: nil, executable: 0, covered: 0) }

      it "renders not applicable, with neither a pass nor a fail signal", :aggregate_failures do
        html = generate_html

        expect(card_text(html, "Diff Coverage")).to eq("Diff Coverage N/A no executable lines changed")
        expect(html).not_to include("border-color: rgba(239, 68, 68, 0.3);\">")
        expect(generator.send(:diff_gate_color)).to eq("var(--text-muted)")
        expect(diff_tab).to include("no executable lines changed")
        expect(diff_tab).not_to include("of changed lines are covered")
        expect(diff_tab).not_to include("badge-fail")
        expect(diff_tab).not_to include("badge-pass")
        expect(diff_tab).not_to include("threshold")
      end
    end

    context "without diff coverage at all" do
      let(:diff_coverage) { nil }

      it "does not paint the card green", :aggregate_failures do
        expect(card_text(generate_html, "Diff Coverage")).to eq("Diff Coverage N/A no diff available")
        expect(generator.send(:diff_gate_color)).to eq("var(--text-muted)")
      end
    end
  end

  describe "why diff coverage is missing" do
    let(:diff_coverage) { nil }
    let(:reason) { 'base branch "main" was not found locally or as origin/main (shallow or single-branch clone?)' }
    let(:options) { { diff_unavailable_reason: reason } }
    let(:generator) do
      described_class.new(metrics: metrics, diff_coverage: diff_coverage, data_loader: data_loader, config: config, **options)
    end
    let(:html) { generate_html }
    let(:diff_tab) { html[/id="tab-diff">(.*?)<div class="tab-content"/m, 1].to_s }

    def html_for(diff: diff_coverage, **generator_options)
      described_class.new(metrics: metrics, diff_coverage: diff, data_loader: data_loader, config: config, **generator_options).generate
      read_html
    end

    it "says not computed, with the reason, on the card and in the tab", :aggregate_failures do
      expect(card_text(html, "Diff Coverage")).to eq("Diff Coverage N/A not computed — #{reason.gsub('"', '&quot;')}")
      expect(visible_text(diff_tab)).to start_with("Diff coverage: not computed #{reason.gsub('"', '&quot;')}")
      expect(diff_tab).not_to include("Diff coverage is not available")
    end

    it "is neither a pass nor a fail", :aggregate_failures do
      expect(generator.send(:diff_gate)).to be_nil
      expect(generator.send(:diff_gate_color)).to eq("var(--text-muted)")
      expect(html).not_to include("border-color: rgba(239, 68, 68, 0.3);\">")
      expect(html).to include(%(<div class="card-glow" style="background: var(--text-muted);"></div>\n    <div class="card-label">Diff Coverage</div>))
      expect(html).to include(%(<div class="card-value" style="color: var(--text-muted);">N/A</div>\n    <div class="card-sub" style="overflow-wrap: anywhere;">not computed))
      expect(diff_tab).not_to match(/badge-(pass|fail)|var\(--(red|green|yellow)\)/)
      expect(html).not_to include('name="scope"')
    end

    context "with markup in the reason" do
      let(:reason) { %(fatal: bad revision '<img src=x onerror="alert(1)">' & </div></script><script>alert(2)</script>) }

      it "escapes it everywhere it is shown", :aggregate_failures do
        escaped = "fatal: bad revision &#39;&lt;img src=x onerror=&quot;alert(1)&quot;&gt;&#39; &amp; " \
                  "&lt;/div&gt;&lt;/script&gt;&lt;script&gt;alert(2)&lt;/script&gt;"

        expect(html.scan(escaped).size).to eq(2)
        expect(html).not_to include("<img src=x")
        expect(html).not_to include("<script>alert(2)")
      end
    end

    context "with a reason that is not valid UTF-8" do
      let(:reason) { "fatal: caf\xE9 perch\xC3\xA9".b }

      it "still renders the dashboard", :aggregate_failures do
        expect { html }.not_to raise_error

        expect(html).to be_valid_encoding
        expect(card_text(html, "Diff Coverage")).to eq("Diff Coverage N/A not computed — fatal: caf\uFFFD perché")
      end
    end

    it "renders exactly as before without a reason", :aggregate_failures do
      allow(Time).to receive(:now).and_return(Time.at(1_780_000_000))
      baseline = html_for

      expect(baseline).to include("Diff coverage is not available")
      expect(card_text(baseline, "Diff Coverage")).to eq("Diff Coverage N/A no diff available")
      expect(baseline).not_to include("not computed")
      expect(html_for(diff_unavailable_reason: nil)).to eq(baseline)
      expect(html_for(diff_unavailable_reason: "")).to eq(baseline)
      expect(html_for(diff_unavailable_reason: " \n")).to eq(baseline)
    end

    context "when there is a diff coverage result" do
      let(:diff_coverage) do
        TestReportKit::DiffCoverage::Result.new(
          base_branch: "main", base_sha: "abc1234", head_sha: "def5678",
          total_changed_lines: 3, executable_changed_lines: 3, covered_changed_lines: 3, uncovered_changed_lines: 0,
          diff_coverage_pct: 100.0, threshold: 90, passed: true, files: []
        )
      end

      it "ignores the reason" do
        allow(Time).to receive(:now).and_return(Time.at(1_780_000_000))

        expect(html_for(diff_unavailable_reason: reason)).to eq(html_for)
      end
    end
  end

  describe "parallel tab" do
    let(:nodes) do
      [
        { "node" => "node_1", "examples" => 1, "duration" => 0.0, "failures" => 0, "slowest_test" => "adds", "slowest_duration" => 0.0 },
        { "node" => "node_2", "examples" => 1, "duration" => 0.0, "failures" => 0, "slowest_test" => "subtracts", "slowest_duration" => 0.0 }
      ]
    end
    let(:parallel_info) do
      { "node_count" => nodes.size, "wall_clock_seconds" => 0.0, "total_cpu_seconds" => 0.0, "efficiency" => 0, "nodes" => nodes, "balance" => [] }
    end
    let(:parallel_tab) { generate_html[/id="tab-parallel">(.*)\z/m, 1].to_s }
    let(:bar_widths) { parallel_tab.scan(/<div style="width: (\S+)%; height: 100%; background: var\(--accent\)/).flatten }

    before { allow(data_loader).to receive(:parallel_info_data).and_return(parallel_info) }

    # Two shards whose only spec ran in under half a millisecond: every node's
    # duration rounds to 0.0, so the longest one is 0.0 too.
    context "when every node took no measurable time" do
      it "renders empty bars instead of dividing zero by zero", :aggregate_failures do
        expect { generate_html }.not_to raise_error

        expect(bar_widths).to eq(%w[0 0])
        expect(parallel_tab).to include("node_1").and include("node_2")
      end
    end

    # A node that ran nothing is the one a reader has to find.
    context "when a node did not finish" do
      let(:nodes) do
        [super()[0].merge("exit_code" => 0, "signal" => nil),
         super()[1].merge("examples" => 0, "exit_code" => 137, "signal" => "KILL<b>"),
         { "node" => "node_3", "examples" => 0, "duration" => 0.0, "failures" => 0, "exit_code" => 1, "signal" => nil },
         { "node" => "node_4", "examples" => 7, "duration" => 0.0, "failures" => 2, "exit_code" => 1, "signal" => nil }]
      end

      it "marks it with how it ended, and only it", :aggregate_failures do
        expect(visible_text(parallel_tab)).to include("node_2 · killed (SIGKILL&lt;b&gt;)")
        expect(visible_text(parallel_tab)).to include("node_3 · exit 1, no examples run")
        expect(parallel_tab).not_to include("KILL<b>")
        expect(visible_text(parallel_tab)).not_to match(/node_1 ·|node_4 ·/)
      end
    end

    context "when the nodes took different times" do
      let(:nodes) do
        super().each_with_index.map { |node, index| node.merge("duration" => [30.0, 12.0][index]) }
      end

      it "sizes each bar against the slowest node" do
        expect(bar_widths).to eq(%w[100 40])
      end
    end

    context "when a node has no usable duration" do
      let(:nodes) do
        super().each_with_index.map { |node, index| node.merge("duration" => [nil, "n/a"][index]) }
      end

      it "renders empty bars" do
        expect(bar_widths).to eq(%w[0 0])
      end
    end

    context "with no nodes at all" do
      let(:nodes) { [] }

      it "renders the tab without bars", :aggregate_failures do
        expect { generate_html }.not_to raise_error
        expect(bar_widths).to be_empty
      end
    end
  end

  describe "#bar_pct" do
    it "is the share of the whole as a whole percentage", :aggregate_failures do
      expect(generator.send(:bar_pct, 12.0, 30.0)).to eq(40)
      expect(generator.send(:bar_pct, 30, 30)).to eq(100)
      expect(generator.send(:bar_pct, 1, 3)).to eq(33)
    end

    it "is 0 when there is nothing to take a share of", :aggregate_failures do
      [[0.0, 0.0], [5.0, 0.0], [0, 0], [nil, nil], [5.0, nil], ["n/a", "n/a"], [Float::NAN, 1.0], [1.0, Float::NAN],
       [Float::INFINITY, Float::INFINITY], [{}, []]].each do |part, whole|
        expect(generator.send(:bar_pct, part, whole)).to eq(0), "#{part.inspect} of #{whole.inspect}"
      end
    end

    it "stays within the bar", :aggregate_failures do
      expect(generator.send(:bar_pct, 45.0, 30.0)).to eq(100)
      expect(generator.send(:bar_pct, -5.0, 30.0)).to eq(0)
    end
  end

  describe "#format_duration_val" do
    it "formats milliseconds, seconds and minutes", :aggregate_failures do
      expect(generator.send(:format_duration_val, 0.0)).to eq("0ms")
      expect(generator.send(:format_duration_val, 0.042)).to eq("42ms")
      expect(generator.send(:format_duration_val, 1.24)).to eq("1.2s")
      expect(generator.send(:format_duration_val, 150)).to eq("2m 30s")
    end

    it "carries into the next unit instead of printing 60s or 1000ms", :aggregate_failures do
      expect(generator.send(:format_duration_val, 119.6)).to eq("2m 0s")
      expect(generator.send(:format_duration_val, 3599.7)).to eq("60m 0s")
      expect(generator.send(:format_duration_val, 59.96)).to eq("1m 0s")
      expect(generator.send(:format_duration_val, 59.94)).to eq("59.9s")
      expect(generator.send(:format_duration_val, 0.9996)).to eq("1.0s")
    end

    it "shows a dash for a value that is not a duration instead of raising", :aggregate_failures do
      expect(generator.send(:format_duration_val, nil)).to eq("—")
      expect(generator.send(:format_duration_val, Float::NAN)).to eq("—")
      expect(generator.send(:format_duration_val, Float::INFINITY)).to eq("—")
    end
  end

  describe "factory times" do
    let(:factories_tab) { generate_html[/id="tab-factories">(.*?)<div class="tab-content"/m, 1].to_s }
    let(:header) { visible_text(factories_tab[/<div class="table-header">(.*?)<table>/m, 1]) }
    # The "Time" share of the first factory in the ranking (:order, 12.5s).
    let(:first_time_share) { factories_tab[%r{<span>Time</span>\s*<span[^>]*>([^<]*)</span>}, 1] }

    context "with the total as test-prof <= 1.6 writes it" do
      let(:factory_prof_data) { super().merge("total_time" => "00:45.230") }

      it "shows it as written and computes each factory's share of it", :aggregate_failures do
        expect(header).to end_with("15,832 total creates · 00:45.230")
        expect(first_time_share).to eq("27.6%") # 12.5s of 45.23s
        expect(factories_tab).to include('<div style="width: 27.6%; height: 100%; background: var(--orange);')
      end
    end

    context "with the total as test-prof 1.7 writes it" do
      let(:factory_prof_data) { super().merge("total_time" => 45.230912) }

      it "shows it in seconds, like the per-factory times", :aggregate_failures do
        expect(header).to end_with("15,832 total creates · 45.2s")
        expect(first_time_share).to eq("27.6%")
      end
    end

    context "with a merged total" do
      it "shows it as written", :aggregate_failures do
        expect(header).to end_with("15,832 total creates · 45.23s")
        expect(first_time_share).to eq("27.6%")
      end
    end

    it "formats a time for display", :aggregate_failures do
      expect(generator.send(:format_factory_time, 12.54)).to eq("12.5s")
      expect(generator.send(:format_factory_time, 3)).to eq("3s")
      expect(generator.send(:format_factory_time, "00:45.230")).to eq("00:45.230")
      expect(generator.send(:format_factory_time, nil)).to eq("")
      expect(generator.send(:format_factory_time, "caf\xE9".b)).to eq("caf\uFFFD")
    end
  end

  describe "branch and sha in the header" do
    let(:header_meta) { generate_html[/<div class="header-meta">(.*?)<button|<div class="header-meta">(.*?)<\/div>/m].to_s }

    it "uses TEST_REPORT_BRANCH, and shows a full TEST_REPORT_SHA abbreviated", :aggregate_failures do
      with_env("TEST_REPORT_BRANCH" => "feature/login", "TEST_REPORT_SHA" => "0123456789abcdef0123456789abcdef01234567") do
        expect(header_meta).to include("branch <code>feature/login</code>")
        expect(header_meta).to include("sha <code>0123456</code>")
      end
    end

    it "names the PR branch instead of HEAD on a detached checkout" do
      allow(Open3).to receive(:capture3).and_return(["HEAD\n", "", instance_double(Process::Status, success?: true)])

      with_env("TEST_REPORT_BRANCH" => nil, "TEST_REPORT_SHA" => "deadbee",
               "GITHUB_HEAD_REF" => "feature/login", "GITHUB_REF_NAME" => "42/merge") do
        expect(header_meta).to include("branch <code>feature/login</code>")
      end
    end

    it "escapes the branch name" do
      with_env("TEST_REPORT_BRANCH" => "x<img src=y>", "TEST_REPORT_SHA" => "deadbee") do
        expect(header_meta).to include("branch <code>x&lt;img src=y&gt;</code>")
      end
    end
  end

  describe "GitHub links" do
    let(:config) do
      TestReportKit.configure do |c|
        c.project_root = "/app"
        c.output_dir = tmpdir
        c.project_name = "test_app"
        c.github_url = github_url
      end
      TestReportKit.configuration
    end

    around { |example| with_env("TEST_REPORT_SHA" => "0123456789abcdef0123456789abcdef01234567") { example.run } }

    context "with a trailing slash in github_url (MarkdownExporter tolerates it too)" do
      let(:github_url) { "https://github.com/acme/widgets/" }

      it "builds links without a double slash, at the full commit id", :aggregate_failures do
        full = "0123456789abcdef0123456789abcdef01234567"

        expect(generator.send(:blob_url, "app/models/order.rb", line: 7))
          .to eq("https://github.com/acme/widgets/blob/#{full}/app/models/order.rb#L7")
        # A "#" in a file name must not become the fragment.
        expect(generator.send(:blob_url, "./app/models/report#summary 2.rb", line: 7))
          .to eq("https://github.com/acme/widgets/blob/#{full}/app/models/report%23summary%202.rb#L7")
        expect(generator.send(:gh_link, "app/models/order.rb"))
          .to include(%(href="https://github.com/acme/widgets/blob/#{full}/app/models/order.rb"))
        expect(JSON.parse(generator.send(:coverage_config_json)))
          .to eq("github_url" => "https://github.com/acme/widgets", "sha" => full)
        expect(generate_html).not_to include("widgets//blob")
      end
    end

    context "with an empty github_url" do
      let(:github_url) { "" }

      it "renders no link rather than a relative /blob/ URL", :aggregate_failures do
        expect(generator.send(:blob_url, "app/models/order.rb")).to be_nil
        expect(generator.send(:gh_link, "app/models/order.rb")).to eq("")
        expect(JSON.parse(generator.send(:coverage_config_json))["github_url"]).to be_nil
        expect(generate_html).not_to include('href="/blob/')
      end
    end

    context "when the commit is unknown" do
      let(:github_url) { "https://github.com/acme/widgets" }

      it "renders no link rather than /blob//path" do
        allow(TestReportKit::GitInfo).to receive(:sha).and_return("")

        expect(generator.send(:gh_link, "app/models/order.rb")).to eq("")
      end
    end
  end

  describe "branch coverage on the Coverage card" do
    it "shows the figure when branch data was collected" do
      metrics[:overall_coverage][:branch_coverage_pct] = 55.0

      expect(card_text(generate_html, "Coverage")).to eq("Coverage 69.2% branch: 55.0% · threshold: 80%")
    end

    # The fixture has `"branches" => {}` for every file: nothing was collected.
    it "shows a dash, not 0.0%, when no branch data was collected", :aggregate_failures do
      expect(metrics[:overall_coverage][:branch_coverage_pct]).to be_nil
      expect(card_text(generate_html, "Coverage")).to eq("Coverage 69.2% branch: — · threshold: 80%")
    end
  end

  describe "resource usage bar" do
    let(:stats_bar) { visible_text(generate_html[/<div class="stats-bar"[^>]*>(.*?)<\/div>/m, 1]) }
    let(:resource_usage) { nil }

    before { allow(data_loader).to receive(:resource_usage_data).and_return(resource_usage) }

    context "with a measured peak" do
      let(:resource_usage) { { "peak_memory_mb" => 812.4, "cpu_user_seconds" => 120.5, "cpu_system_seconds" => 9.1 } }

      it "labels it as the RSpec process's peak RSS" do
        expect(stats_bar).to start_with("rspec peak RSS 812.4 MB cpu 120.5s user / 9.1s sys")
      end
    end

    context "when the peak could not be measured" do
      let(:resource_usage) { { "peak_memory_mb" => nil, "cpu_user_seconds" => 120.5, "cpu_system_seconds" => 9.1 } }

      it "shows a dash rather than hiding the figure or printing an empty value" do
        expect(stats_bar).to start_with("rspec peak RSS — cpu 120.5s user / 9.1s sys")
      end
    end

    it "treats a non-positive or non-numeric value as not measured", :aggregate_failures do
      expect(generator.send(:format_memory_mb, 0)).to eq("—")
      expect(generator.send(:format_memory_mb, "n/a")).to eq("—")
      expect(generator.send(:format_memory_mb, 512)).to eq("512 MB")
    end
  end

  describe "embedded markdown" do
    # MarkdownExporter used to cut the report at a fixed byte offset; half a
    # character then reached this gsub and raised "invalid byte sequence in
    # UTF-8", aborting the whole run before index.html and summary.json existed.
    let(:broken_markdown) { "# Report\n\nperch\xC3".dup.force_encoding(Encoding::UTF_8) }

    let(:generator) do
      described_class.new(metrics: metrics, diff_coverage: diff_coverage, data_loader: data_loader,
                          config: config, markdown_content: broken_markdown)
    end

    it "tolerates markdown that is not valid UTF-8", :aggregate_failures do
      expect(broken_markdown).not_to be_valid_encoding
      expect(generator.send(:embedded_markdown)).to eq("# Report\n\nperch�")
      expect { generator.generate }.not_to raise_error
      expect(read_html).to be_valid_encoding
    end

    it "tolerates markdown tagged with a non-UTF-8 encoding" do
      generator.instance_variable_set(:@markdown_content, "caf\xC3\xA9 </script>".b)

      expect(generator.send(:embedded_markdown)).to eq("café <\\/script>")
    end
  end

  describe "encoding" do
    let(:project_root) { Dir.mktmpdir("generator-project") }

    let(:config) do
      TestReportKit.configure do |c|
        c.project_root = project_root
        c.output_dir = tmpdir
        c.project_name = "test_app"
      end
      TestReportKit.configuration
    end

    let(:simplecov_data) do
      {
        File.join(project_root, "app/services/cart_optimizer.rb") => { "lines" => [1, 0, nil, 1], "branches" => {} },
        File.join(project_root, "app/models/order.rb") => { "lines" => [1, 0, 1], "branches" => {} }
      }
    end

    before do
      FileUtils.mkdir_p(File.join(project_root, "app/services"))
      FileUtils.mkdir_p(File.join(project_root, "app/models"))
      FileUtils.mkdir_p(File.join(project_root, "spec/models"))
      File.write(File.join(project_root, "app/services/cart_optimizer.rb"),
                 "# Ottimizza il carrello: perché così\nraise 'città'\n\nputs 'fine'\n", encoding: "UTF-8")
      # Latin-1 "é" (0xE9): not valid UTF-8. Legacy files like this exist.
      File.binwrite(File.join(project_root, "app/models/order.rb"), "name = 'caf\xE9'\nputs name\nputs 'ok'\n".b)
      # The fixture's slowest example is spec/models/order_spec.rb:342.
      File.binwrite(File.join(project_root, "spec/models/order_spec.rb"),
                    (("\n" * 341) + "it 'gestisce l’errore \xFF' do\n  expect(true).to be true\nend\n").b)
    end

    after { FileUtils.rm_rf(project_root) }

    it "renders sources with non-ASCII and invalid bytes", :aggregate_failures do
      html = generate_html

      expect(html).to be_valid_encoding
      expect(html).to include("perché così")
      expect(html).to include("caf�")
      expect(html).to include("gestisce l’errore �")
      expect(JSON.parse(generator.send(:coverage_file_data_json)).dig("app/models/order.rb", "lines"))
        .to eq(["name = 'caf�'", "puts name", "puts 'ok'"])
    end

    it "does not depend on the process locale" do
      original = Encoding.default_external
      verbose = $VERBOSE
      $VERBOSE = nil
      Encoding.default_external = Encoding::US_ASCII

      html = nil
      expect { html = generate_html }.not_to raise_error
      expect(html).to include("perché così").and include("—")
    ensure
      Encoding.default_external = original
      $VERBOSE = verbose
    end

    # The "Test Source" panels build their own line links; they only render when
    # the spec file exists, so they need a real project root to be exercised.
    context "with github_url configured" do
      let(:config) do
        TestReportKit.configure do |c|
          c.project_root = project_root
          c.output_dir = tmpdir
          c.project_name = "test_app"
          c.github_url = "https://github.com/acme/widgets/"
        end
        TestReportKit.configuration
      end

      it "links test source lines through blob_url (no double slash, no ./ segment)", :aggregate_failures do
        html = with_env("TEST_REPORT_SHA" => "deadbee") { generate_html }

        expect(html).to include('<a href="https://github.com/acme/widgets/blob/deadbee/spec/models/order_spec.rb#L342" target="_blank" rel="noopener" class="cov-line-num">342</a>')
        expect(html).to include('<a href="https://github.com/acme/widgets/blob/deadbee/spec/models/order_spec.rb#L343" target="_blank" rel="noopener" class="cov-line-num">343</a>')
        expect(html).to match(%r{<a href="https://github.com/acme/widgets/blob/deadbee/spec/models/order_spec.rb#L342" target="_blank" rel="noopener" style=[^>]*>\s*<svg.*?</svg>\s*View on GitHub}m)
        expect(html).not_to include("widgets//blob")
        expect(html).not_to include("/blob/deadbee/./")
      end
    end

    it "skips a source path that is not a readable file" do
      FileUtils.rm_f(File.join(project_root, "app/models/order.rb"))
      FileUtils.mkdir_p(File.join(project_root, "app/models/order.rb"))

      expect { generator.generate }.not_to raise_error
      expect(generator.send(:build_file_line_data, "app/models/order.rb")).to be_nil
    end
  end

  # Strings that do not come from a file this class reads itself. DiffCoverage
  # hands over whatever `git diff` printed and whatever the changed file
  # contains, tagged with the locale's encoding: ASCII-8BIT or US-ASCII when no
  # locale is set, and not necessarily valid UTF-8 (a Latin-1 source line).
  # Every one of them must reach the page as valid UTF-8 without raising --
  # h() and highlight_ruby are what guarantees that.
  describe "text that is not UTF-8" do
    let(:binary_accents)   { "x = 'àè'".b }
    let(:us_ascii_accents) { "y = 'ù'".dup.force_encoding(Encoding::US_ASCII) }
    let(:latin1_line)      { "z = 'caf\xE9'".b }

    def diff_with(path:, contents:)
      TestReportKit::DiffCoverage::Result.new(
        base_branch: "main", base_sha: "abc1234", head_sha: "def5678",
        total_changed_lines: contents.size, executable_changed_lines: contents.size,
        covered_changed_lines: 0, uncovered_changed_lines: contents.size,
        diff_coverage_pct: 0.0, threshold: 90, passed: false,
        files: [
          TestReportKit::DiffCoverage::FileCoverage.new(
            path: path, changed_lines: (1..contents.size).to_a, covered_lines: [],
            uncovered_lines: (1..contents.size).to_a, non_executable_lines: [],
            diff_coverage_pct: 0.0, not_loaded: false,
            uncovered_content: contents.each_with_index.map { |content, i| { type: i.zero? ? :context : :uncovered, line: i + 1, content: content } }
          )
        ]
      )
    end

    describe "#h" do
      it "reads binary and US-ASCII-tagged bytes as UTF-8", :aggregate_failures do
        expect(generator.send(:h, "perché <b>".b)).to eq("perché &lt;b&gt;")
        expect(generator.send(:h, "perché".dup.force_encoding(Encoding::US_ASCII))).to eq("perché")
        expect(generator.send(:h, "perché".b).encoding).to eq(Encoding::UTF_8)
      end

      it "replaces bytes that are not valid UTF-8 instead of raising", :aggregate_failures do
        expect(generator.send(:h, "caf\xE9 & co".b)).to eq("caf� &amp; co")
        expect(generator.send(:h, "caf\xE9".dup.force_encoding(Encoding::UTF_8))).to eq("caf�")
        expect(generator.send(:h, nil)).to eq("")
      end
    end

    describe "#highlight_ruby" do
      it "highlights binary and US-ASCII-tagged source as UTF-8", :aggregate_failures do
        [binary_accents, us_ascii_accents].each do |code|
          highlighted = generator.send(:highlight_ruby, code)

          expect(highlighted.encoding).to eq(Encoding::UTF_8)
          expect(highlighted).to be_valid_encoding
        end
        expect(generator.send(:highlight_ruby, binary_accents)).to include("&#39;àè&#39;")
        expect(generator.send(:highlight_ruby, us_ascii_accents)).to include("&#39;ù&#39;")
      end

      it "replaces bytes that are not valid UTF-8 instead of raising", :aggregate_failures do
        expect(generator.send(:highlight_ruby, latin1_line)).to include("caf�")
        expect(generator.send(:highlight_ruby, "# caf\xE9".dup.force_encoding(Encoding::UTF_8))).to include("# caf�")
      end
    end

    context "in the uncovered lines of the diff" do
      let(:diff_coverage) { diff_with(path: "app/services/cart_optimizer.rb", contents: [binary_accents, us_ascii_accents, latin1_line]) }

      it "renders every line", :aggregate_failures do
        html = nil
        expect { html = generate_html }.not_to raise_error

        expect(html).to be_valid_encoding
        expect(html).to include("&#39;àè&#39;").and include("&#39;ù&#39;").and include("caf�")
      end
    end

    context "in the path of a changed file" do
      let(:diff_coverage) { diff_with(path: "app/models/caffè.rb".b, contents: %w[a b]) }

      it "renders the path", :aggregate_failures do
        html = nil
        expect { html = generate_html }.not_to raise_error

        expect(html).to be_valid_encoding
        expect(html).to include("app/models/caffè.rb")
      end

      it "still recognises the file as part of the PR" do
        expect(generator.send(:in_pr?, "app/models/caffè.rb")).to be(true)
      end
    end

    # Latin-1 file name. With github_url set the path also goes into a link.
    context "in a path that is not valid UTF-8 at all" do
      let(:config) do
        TestReportKit.configure do |c|
          c.project_root = "/app"
          c.output_dir = tmpdir
          c.project_name = "test_app"
          c.github_url = "https://github.com/acme/widgets"
        end
        TestReportKit.configuration
      end

      [Encoding::ASCII_8BIT, Encoding::US_ASCII, Encoding::UTF_8].each do |encoding|
        context "tagged #{encoding}" do
          let(:diff_coverage) { diff_with(path: "app/models/caf\xE9.rb".dup.force_encoding(encoding), contents: %w[a b]) }

          it "renders the path with a replacement character", :aggregate_failures do
            html = nil
            expect { html = with_env("TEST_REPORT_SHA" => "deadbee") { generate_html } }.not_to raise_error

            expect(html).to be_valid_encoding
            expect(html).to include("app/models/caf\uFFFD.rb")
            expect(html).to include("https://github.com/acme/widgets/blob/deadbee/app/models/caf%EF%BF%BD.rb")
          end
        end
      end
    end

    context "in a failing test" do
      let(:rspec_data) do
        {
          "examples" => [
            {
              "id" => "./spec/models/x_spec.rb[1:1]", "description" => "perché".b, "full_description" => "X sa perché".b,
              "status" => "failed", "file_path" => "./spec/models/x_spec.rb", "line_number" => 3, "run_time" => 0.1,
              "exception" => { "class" => "Errore".b, "message" => "caf\xE9 \xC3 città".b, "backtrace" => ["./spec/models/x_spec.rb:3:in `più'".b] }
            }
          ],
          "summary" => { "duration" => 1.0, "example_count" => 1, "failure_count" => 1, "pending_count" => 0 }
        }
      end

      it "renders the description, the message and the backtrace", :aggregate_failures do
        html = nil
        expect { html = generate_html }.not_to raise_error

        expect(html).to be_valid_encoding
        expect(html).to include("X sa perché")
        expect(html).to include("caf� � città")
        expect(html).to include("in `più&#39;")
      end
    end

    describe "embedded JSON" do
      it "does not raise on a string that JSON cannot encode", :aggregate_failures do
        json = nil
        expect { json = generator.send(:script_safe_json, { "caf\xE9".b => ["perch\xC3\xA9".b, "\xFF", :sym, 1, nil, 1.5, true] }) }.not_to raise_error

        expect(JSON.parse(json)).to eq({ "caf�" => ["perché", "�", "sym", 1, nil, 1.5, true] })
      end
    end
  end

  # With no locale, Dir.pwd -- the default project_root -- is tagged ASCII-8BIT.
  # In a checkout whose path has a non-ASCII character, joining it with a UTF-8
  # relative path that has one too raises Encoding::CompatibilityError.
  describe "a project root that is not tagged UTF-8" do
    let(:parent_dir) { Dir.mktmpdir("generator-root") }
    let(:project_root) { File.join(parent_dir, "caffè") }

    let(:config) do
      TestReportKit.configure do |c|
        c.project_root = project_root.b
        c.output_dir = tmpdir
        c.project_name = nil
      end
      TestReportKit.configuration
    end

    let(:simplecov_data) do
      { File.join(project_root, "app/models/città.rb") => { "lines" => [1, 0, nil], "branches" => {} } }
    end

    let(:diff_coverage) { nil }

    before do
      FileUtils.mkdir_p(File.join(project_root, "app/models"))
      File.write(File.join(project_root, "app/models/città.rb"), "class Città\n  NOME = 'Forlì'\nend\n", encoding: "UTF-8")
    end

    after { FileUtils.rm_rf(parent_dir) }

    it "still finds, reads and renders the sources", :aggregate_failures do
      html = nil
      expect { html = generate_html }.not_to raise_error

      expect(html).to be_valid_encoding
      expect(html).to include("<title>caffè")
      expect(html).to include("app/models/città.rb")
      expect(JSON.parse(generator.send(:coverage_file_data_json)).dig("app/models/città.rb", "lines"))
        .to eq(["class Città", "  NOME = 'Forlì'", "end"])
      expect(generator.send(:build_file_line_data, "app/models/città.rb").map { |line| line[:executed] }).to eq([1, 0, nil])
    end
  end
  describe "the churn look-back window" do
    it "is the one the churn counts were taken over, not a fixed 90 days", :aggregate_failures do
      git_churn_data["days"] = 30

      html = File.read(generator.generate, encoding: "UTF-8")

      expect(html).to include("Churn (30d)")
      expect(html).not_to include("Churn (90d)")
      expect(html).not_to include("in 90 days")
    end

    it "falls back to the configured window when the data does not say" do
      git_churn_data.delete("days")
      config.churn_days = 14

      expect(File.read(generator.generate, encoding: "UTF-8")).to include("Churn (14d)")
    end
  end

  # Sorting used to know one kind of detail row (the coverage viewer's). The
  # hidden detail rows of the other tables were sorted in as data and lost
  # their place under the row that opens them.
  describe "sorting a table with expandable rows" do
    it "moves every kind of detail row with the row above it", :aggregate_failures do
      html = File.read(generator.generate, encoding: "UTF-8")

      expect(html).to include("const isDetailRow = tr =>")
      expect(html).to include("detail: isDetailRow(tr.nextElementSibling) ? tr.nextElementSibling : null")
      expect(html).not_to include("tbody.querySelectorAll('tr:not(.cov-file-detail)'));")
    end
  end

end
