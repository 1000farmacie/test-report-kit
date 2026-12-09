# test_report_kit

A Ruby gem that generates a unified RSpec coverage + profiling HTML dashboard. Replaces Codecov with a free, self-hosted solution.

**Repo:** github.com/1000farmacie/test-report-kit

## Running Tests

```bash
docker compose run --rm gem bundle exec rspec          # full suite
docker compose run --rm gem bundle exec rspec spec/test_report_kit/diff_coverage_spec.rb  # single file
docker compose build                                    # rebuild after Gemfile changes
```

Without Docker: `bundle exec rspec`. The suite must be green with and without a UTF-8 locale — CI (`.github/workflows/ci.yml`, Ruby 3.1–3.4) runs both:

```bash
LANG=C.UTF-8 bundle exec rspec
env -u LANG -u LC_ALL -u LC_CTYPE bundle exec rspec
```

`runner_spec.rb` starts real `bundle exec` child processes in a temp project, so it needs `bundle` on PATH. Without a locale the suite also needs an ASCII-only `TMPDIR`: Bundler itself fails to start in a non-ASCII directory then.

## Architecture

### Data Flow

```
rake test_report:full   (or: bundle exec test_report_kit full — no Rails boot)
  → Runner.run!
    → setup_simplecov (generates tmp/test_report_kit_simplecov_init.rb unless the host has its own)
    → run_rspec (child process with ENV vars)
      → FPROF=json, EVENT_PROF=factory.create, RD_PROF=1
      → generated init: `bundle exec ruby -e RSPEC_BOOTSTRAP -- <init> <rspec args>` (init loads before RSpec)
      → host SimpleCov or profile-only: plain `bundle exec rspec`
      → captures stdout → splits EventProf/RSpecDissect text → parses to JSON
      → locates FactoryProf test-prof.result*.json → copies to output_dir
      → `--require rspec_example_count.rb` in the child: writes how many examples RSpec sets out to run
      → samples the child's peak memory (RSS) + CPU time, records exit code / signal / expected examples → saves resource_usage.json
    → compute_git_churn (git log --since)
    → DataLoader.load_all (reads all JSON files)
    → DiffCoverage.call (git diff + SimpleCov cross-reference)
    → MetricsCalculator.call (risk scores, insights, distributions)
    → MarkdownExporter.export (report.md for Claude Code)
    → Generator.generate (ERB → single index.html, embeds report.md)
    → SummaryExporter.export (summary.json for CI)
    → incomplete_run_exit (RSpec exited 0 but the report says `:errored` → 1)
    → check_thresholds (fail_on_* gates → exit code)
```

### Key Design Decisions

- **Zero runtime deps** on simplecov or test-prof. The gem reads their output files. The host app manages those gems.
- **Single HTML file** with all CSS/JS inlined. No external dependencies except Google Fonts (graceful fallback).
- **ERB templates** rendered via Ruby's `ERB` directly (not Rails). Templates access generator methods via `binding`.
- **Railtie** auto-loads rake tasks when the gem is in a Rails Gemfile. No manual require needed.
- **Two entry points, one implementation.** The rake tasks need `:environment` (Rails boot); `exe/test_report_kit` does not. Both call `TestReportKit.run!` / `TestReportKit.merge!`.
- **Gates fail closed.** An enabled `fail_on_*` gate that cannot be evaluated (no coverage data, unreadable summary, diff not computable) fails the run. `DiffCoverage#unavailable_reason` is what tells "nothing to check" (nil) from "could not tell" (String).
- **"0 failures" is not "all passing".** `MetricsCalculator#test_run` gives `:passed` / `:failed` / `:errored` / `:unknown` from RSpec's `errors_outside_of_examples_count` and the exit code and signal the runner stores in `resource_usage.json`. `finished: true` with `:errored` means the results are complete and the process failed afterwards (SimpleCov's `minimum_coverage`, an `after(:all)` hook); never word that as "did not finish". `:passed` needs every example to have a result: `short_runs` compares the results with `rspec_expected_examples` (per node after a merge) and leaves a run with a failure of its own to `--fail-fast`. Every writer (badge, `report.md`, `summary.json`) goes through it; never judge a run by `failure_count` alone.
- **Unknown is not zero.** `branch_coverage_pct` and `peak_memory_mb` are nil / JSON `null` when not measured, and render as "—" or are left out.

## File Layout

```
lib/
  test_report_kit.rb              # Entry point, configure block, run! and merge!
  test_report_kit/
    version.rb                    # VERSION constant
    configuration.rb              # All config options with defaults
    railtie.rb                    # Rails::Railtie for rake task loading
    cli.rb                        # Standalone command: option parsing, config file lookup
    runner.rb                     # Orchestrator: runs tests, captures output, generates report, gates
    rspec_example_count.rb        # Loaded by the RSpec child only: writes the number of examples it is about to run
    text.rb                       # Text.utf8 (unknown text → valid UTF-8), Text.url_path (percent-encoding for links)
    coverage_pct.rb               # CoveragePct.of — the one rounding rule: never 100.0 while a line is uncovered
    git_info.rb                   # Branch / SHA for header, links and summary (env → git → GitHub env)
    diff_coverage.rb              # Git diff parser + SimpleCov cross-reference
    data_loader.rb                # Reads all JSON/text inputs
    metrics_calculator.rb         # Risk scores, insights, test distribution, factory stats
    generator.rb                  # ERB renderer + all template helpers
    summary_exporter.rb           # summary.json writer (with delta from previous run)
    markdown_exporter.rb          # report.md writer (for Claude Code/AI consumption)
    parallel_merger.rb            # Merges artifacts from parallel CI nodes
    templates/
      dashboard.html.erb          # Main HTML shell: head, CSS, tabs, JS
      _summary_cards.html.erb     # 5 summary cards + resource stats bar
      _tab_diff_coverage.html.erb # Diff coverage: per-file table + uncovered code viewer
      _tab_failures.html.erb      # Failed tests (conditional tab)
      _tab_coverage.html.erb      # File coverage with inline Codecov-style viewer
      _tab_performance.html.erb   # Time dist, file grouping, slowest tests, RSpecDissect, EventProf
      _tab_factories.html.erb     # Factory ranking + expandable details + suggestions
      _tab_insights.html.erb      # High-risk, over-tested, false security, untested hot paths
      _tab_parallel.html.erb      # Parallel runs: per-node stats, balance (conditional)
  tasks/
    test_report_kit.rake          # Rake task definitions (full, coverage, profile, generate, merge)
exe/
  test_report_kit                 # `bundle exec test_report_kit <command>` (no Rails boot)
spec/
  fixtures/                       # Sample JSON files for testing
  test_report_kit/                # Per-class specs
```

## Configuration

```ruby
# In host app: config/initializers/test_report_kit.rb
TestReportKit.configure do |config|
  config.project_name             = "my_app"           # Dashboard header
  config.output_dir               = "tmp/test_report"  # Report output directory
  config.diff_base_branch         = "main"             # Git diff base for diff coverage
  config.coverage_threshold       = 80                 # Overall coverage gate (%)
  config.diff_coverage_threshold  = 90                 # Diff coverage gate (%)
  config.churn_days               = 90                 # Git churn lookback (days)
  config.slow_test_threshold      = 5.0                # Flag tests slower than this (seconds)
  config.github_url               = "https://github.com/org/repo"  # Enables source links
  config.event_prof_event         = "factory.create"   # EventProf event to track
  config.profilers                = %i[factory_prof rspec_dissect event_prof]  # Which profilers
  config.branch_coverage          = true               # Branch coverage in the generated SimpleCov init
  config.verify_example_count     = true               # RSpec child notes how many examples it sets out to run
  config.fail_on_coverage         = false              # Exit 1 if below coverage_threshold
  config.fail_on_diff_coverage    = false              # Exit 1 if below diff_coverage_threshold
end
```

## Generator Helpers

Key methods available in templates (via `generator.rb`):

| Helper | Purpose |
|--------|---------|
| `h(text)` | HTML escape |
| `file_link(path, line:)` | Plain text path + GitHub icon link |
| `gh_link(path, line:)` | Just the GitHub icon `<a>` tag |
| `factory_file_link(name)` | GitHub link to factory definition file |
| `highlight_ruby(code)` | Syntax-highlighted Ruby (StringScanner tokenizer) |
| `build_test_source(file, line)` | Extract test block source with smart `end` detection |
| `build_file_line_data(path)` | Per-line coverage data for inline file viewer |
| `coverage_color(pct)` | Returns CSS color var for coverage percentage |
| `risk_color(score)` / `risk_bg(score)` | Color for risk score badges. Risk = `churn * (100 - coverage_pct)`. Green <200, yellow <500, red >=500 |
| `severity_color(severity)` | Color for suggestion severity (critical/high/medium) |
| `format_number(n)` | Number with comma separators |
| `format_duration_val(seconds)` | Smart duration: 42ms / 1.2s / 2m 30s |

## Dashboard Tabs

### 1. Diff Coverage (`_tab_diff_coverage.html.erb`)
- Shows on feature branches only (nil on base branch)
- Per-file table sorted by coverage ascending (worst first)
- Uncovered code viewer with syntax highlighting and context lines
- Summary stats: files changed, 100% covered, partially covered, not loaded

### 2. Failures (`_tab_failures.html.erb`)
- Only appears when `failed_tests` is not empty
- Red badge count on tab header
- Expandable rows: error class, message, backtrace + test source code
- "All tests passed" empty state when no failures

### 3. Coverage (`_tab_coverage.html.erb`)
- File table with line/branch coverage, churn, risk scores
- Click any row → inline Codecov-style line viewer (green/red/neutral per line)
- Execution counts (`1x`, `0x`) per line
- Clickable line numbers linking to GitHub
- "Hide 100% coverage" checkbox

### 4. Performance (`_tab_performance.html.erb`)
- Time distribution bar chart (buckets: <0.01s to >1s)
- Time by spec file (grouped, sorted by total time)
- Slowest examples (top 20, expandable with test source)
- RSpecDissect: setup vs example time with stacked bars
- EventProf: event counts per suite

### 5. Factory Health (`_tab_factories.html.erb`)
- Factory ranking table (creates, top-level, cascade ratio, time)
- Expandable detail: share of total, dependency inference, optimization potential
- GitHub icon linking to factory definition file
- Auto-generated optimization suggestions

### 6. Insights (`_tab_insights.html.erb`)
- High-Risk Files: churn > 5 AND coverage < 70%
- Over-Tested Files: coverage > 90% AND test time > 10s
- False Security: >70% of test time in hooks
- Untested Hot Paths: churn > 10 AND coverage < 40%

### 7. Parallel (`_tab_parallel.html.erb`) — conditional
- Only appears when `parallel_info.json` exists (after `test_report:merge`)
- Node count, wall clock vs CPU time, parallelization efficiency %
- Per-node table: examples, duration, failures, slowest test
- Duration balance bar chart
- Balance suggestions (flags nodes >20% off average)

## Key Metrics

- **Risk score** = `churn * (100 - coverage_pct)`. Higher = worse. Color: green <200, yellow <500, red >=500.
- **Coverage delta** = difference from `previous_summary.json` (saved automatically between runs).
- **Resource usage** = peak RSS of the RSpec child process (`Runner::PeakMemorySampler`: `VmHWM` from `/proc/<pid>/status`, `ps` elsewhere; nil when it could not be sampled), CPU time via `Process.times`.

## Conventions

- **Frozen string literals** in all Ruby files
- **ERB trim mode** `-` for clean output
- **CSS variables** for all colors (defined in dashboard.html.erb `:root`)
- **No external JS/CSS** — everything inline for self-contained HTML
- **Graceful degradation** — missing data shows empty states, never crashes
- **Explicit encodings** — every read is `encoding: "UTF-8"` (or `"BOM|UTF-8"`) and text of unknown origin goes through `Text.utf8`. Never rely on the locale: CI containers often have none
- **Git in argv form** — `Open3.capture3("git", ...)`, never backticks or a shell string
- **GitHub links** via `gh_link()` helper everywhere, never raw `<a>` tags for file paths
- **Expandable rows** pattern: `.xxx-row` + `.xxx-detail` + JS click handler with `e.target.closest('a')` guard

## Gotchas

1. **highlight_ruby** uses `StringScanner` single-pass tokenizer. Comments (`#`) matched FIRST to prevent matching `#hex` in CSS color strings.
2. **SimpleCov coverage arrays** are 0-indexed: `coverage[0]` = line 1. `null` = non-executable, `0` = uncovered, `>0` = covered.
3. **split_profiler_output** regex must use specific boundaries (`\n\nRSpecDissect`, `\n\nFinished in`) — generic `\n\n[A-Z]` truncates because `\n\nTotal` matches immediately after the header.
4. **resolve_base_ref** tries local branch then `origin/` prefix for CI where only the current branch is checked out locally.
5. **build_test_source** uses indentation-aware `end` detection — stops at `end` matching the `it` block's indent level.
6. **gh-pages deploy** uses concurrency group to serialize deploys from different branches. Each branch deploys to its own subdirectory.
7. **FactoryProf** writes to `tmp/test_prof/test-prof.result.json` (not `factory_prof.json`). The DataLoader globs for `test-prof.result*.json`.
8. **EventProf/RSpecDissect** output text to stdout. The Runner captures stdout to a file, splits by section headers, then parses text→JSON.
9. **SimpleCov must start before RSpec reads `.rspec`.** RSpec requires what `.rspec` lists (`--require rails_helper`) before command-line `--require`s. A host `SimpleCov.start` that runs first makes branch coverage impossible to enable, and starting ours after `rails_helper` loses every file loaded at boot. Hence `RSPEC_BOOTSTRAP` in `runner.rb`, which also sets `$0` / the process title and hides its own `-e` frames from RSpec backtraces.
10. **`TEST_REPORT_KIT_SIMPLECOV=1`** is exported to the RSpec child when the gem drives SimpleCov. Host helpers guard their own `SimpleCov.start` on it.
11. **A killed RSpec child has no exit status.** `Process::Status#exitstatus` is nil for a signaled process; the runner returns 128 + signal.
12. **SimpleCov 1.x** lists never-loaded files under a separate `tracked_files` key (DataLoader adds them as uncovered) and renames `add_filter`/`add_group` to `skip`/`group`.
13. **Detached HEAD in CI**: `git rev-parse --abbrev-ref HEAD` answers the literal `HEAD` on a pull-request checkout; `GitInfo` falls back to `GITHUB_HEAD_REF` / `GITHUB_REF_NAME`.
14. **test-prof output differs by version.** FactoryProf `total_time` is `"MM:SS.mmm"` up to 1.6 and a number in 1.7, which also wraps the JSON in `{profiler, schema_version, data}` (`DataLoader.test_prof_payload` unwraps it). RSpecDissect prints two lists before 1.5 and one split list after (`DISSECT_SPLIT_RE` / `DISSECT_SECTION_RE` in `runner.rb`).
15. **Shards can run under different checkout directories** (self-hosted vs hosted runners). `DataLoader#local_path` maps coverage keys and `tracked_files` from another root onto `project_root`; never compare absolute coverage paths without it.
16. **The embedded `report.md` is escaped reversibly.** `Generator#embedded_markdown` puts a backslash after the `<` of `</script` and `<!--`; the download handler in `dashboard.html.erb` takes one away. Change both or neither.
17. **The generated SimpleCov filter is one anchored Regexp**, `%r{\A/?(?:spec|config|db|vendor)/}`. SimpleCov matches a Regexp against the path inside the project ("/spec/a.rb" in 0.22, "spec/a.rb" in 1.x); a String filter matches anywhere in it and drops `app/services/vendor/x.rb`.
18. **`rspec_example_count.rb` leaves RSpec's setup alone.** It does not ask for `RSpec.configuration.reporter` while options are still being read: the listener is registered from inside a `before(:suite)` hook. The count is written twice: before the other suite hooks (one of them may `exit`) and when the first group starts (one of them may narrow the run, as test-prof's `SAMPLE` does).
19. **A suite description may contain parentheses** (`RSpec.describe "Orders (admin)"`). In the profiler text parsers the description group is `.+?`; the location is the parenthesised part right before the timings.

## Parallel Support

**Key env vars:**
- `TEST_REPORT_SPECS` — space-separated spec paths to run (e.g., `"spec/models/ spec/jobs/"`)
- `TEST_ENV_NUMBER` — unique node identifier for SimpleCov command_name

**ParallelMerger** (`lib/test_report_kit/parallel_merger.rb`):
- Takes an array of artifact directories from parallel CI nodes
- Merges: SimpleCov, RSpec results (tagged with `_node`), FactoryProf, EventProf, RSpecDissect, resource usage
- Generates `parallel_info.json` with per-node stats and balance analysis
- Rake task: `test_report:merge[pattern]`; standalone: `test_report_kit merge PATTERN...` (same `TestReportKit.merge!`)
- Ends with a `:generate` run, so the `fail_on_*` gates apply to the merged report

**Parallel tab** (`_tab_parallel.html.erb`): conditional, only shows when `parallel_info.json` exists.

**Critical gotcha:** `actions/upload-artifact@v4` skips hidden files by default. SimpleCov's `.resultset.json` starts with a dot. Must set `include-hidden-files: true`.
