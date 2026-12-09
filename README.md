# test_report_kit

RSpec coverage + profiling HTML dashboard. Reads SimpleCov and test-prof output files, generates a single self-contained HTML report.

## Setup

### From GitHub

```ruby
# Gemfile
group :test do
  gem "test_report_kit", github: "1000farmacie/test-report-kit", tag: "v0.5.0"
  gem "simplecov", require: false
  gem "simplecov-json", require: false
  gem "test-prof", "~> 1.0"
end
```

### From local path

If you have the gem checked out locally (e.g. at `~/projects/test_report_kit`):

```ruby
# Gemfile
group :test do
  gem "test_report_kit", path: "~/projects/test_report_kit"
  gem "simplecov", require: false
  gem "simplecov-json", require: false
  gem "test-prof", "~> 1.0"
end
```

### Configure

```ruby
# config/initializers/test_report_kit.rb
if Rails.env.test?
  TestReportKit.configure do |config|
    config.project_name = "my_app"
    config.github_url = "https://github.com/org/repo"
  end
end
```

### Run

```bash
bundle exec rake test_report:full
open tmp/test_report/index.html
```

Auto-integrates via Railtie. No manual require needed.

For non-Rails projects use the [standalone command](#standalone-command-no-rails-boot): `bundle exec test_report_kit full`. The rake tasks depend on an `:environment` task, which only Rails defines; to use them anyway, add to your Rakefile:

```ruby
require "test_report_kit"
task :environment            # Rails defines this; elsewhere an empty one will do
load "tasks/test_report_kit.rake"
```

## Rake Tasks

| Task | Description |
|------|-------------|
| `test_report:full` | Run tests with coverage + profiling, generate report |
| `test_report:coverage` | Coverage only (no profiling) |
| `test_report:profile` | Profiling only (no coverage) |
| `test_report:generate` | Re-generate from existing JSON (no test run) |
| `test_report:merge[pattern]` | Merge parallel CI artifacts and generate report |

## Standalone command (no Rails boot)

The rake tasks depend on `:environment`, so they boot the whole application first — including every initializer that connects to a database or Redis. The `test_report_kit` executable does the same work from a plain Ruby process:

```bash
bundle exec test_report_kit full        # same as rake test_report:full
bundle exec test_report_kit coverage    # same as rake test_report:coverage
bundle exec test_report_kit profile     # same as rake test_report:profile
bundle exec test_report_kit generate    # same as rake test_report:generate
bundle exec test_report_kit merge "artifacts/test-results-*"   # same as rake "test_report:merge[...]"
bundle exec test_report_kit --help
bundle exec test_report_kit --version
```

- `full` / `coverage` / `profile` still run `bundle exec rspec` as a subprocess, so the application boots once (inside RSpec) instead of twice (rake, then RSpec). `TEST_REPORT_SPECS` and `TEST_ENV_NUMBER` work as before.
- `generate` and `merge` only read and write files. They need the bundle installed, but no database, no Redis and no application config.
- `merge` takes the same glob as the rake task (default `test-results-*`). Quote it, or let the shell expand it: several arguments are accepted, and one that names an existing directory is used as is, even if the name contains glob characters such as `[` or `{`. The default applies only when no argument is given — an empty one (`merge "$UNSET_VARIABLE"`) matches nothing and fails.
- The exit status is the one the rake task would give: RSpec's status for the run commands (`1` when RSpec exits 0 from a run the report calls unfinished, or when a `fail_on_*` gate fails), `1` for a usage or config error, and `1` when `merge` matches no directory. Errors go to stderr.

### Configuration file

Without Rails there is no initializer, so the command reads a plain Ruby file:

1. `--config PATH` if given (a missing file is an error), otherwise
2. `config/test_report_kit.rb`, otherwise
3. `.test_report_kit.rb`, otherwise the defaults.

Paths are relative to the directory the command runs in, and so are the spec paths and the output directory: run it from the project root. Unlike rake, which changes to the Rakefile's directory, the command stays where it is started. It prints a note when it finds no config file and the bundle's Gemfile is in another directory.

```ruby
# config/test_report_kit.rb
TestReportKit.configure do |config|
  config.project_name = "my_app"
  config.github_url = "https://github.com/org/repo"
end
```

A Rails initializer cannot be used for this: it is usually guarded by `return unless Rails.env.test?` (or `if Rails.env.test?`), and `Rails` is not defined in the standalone process. Keep the settings in `config/test_report_kit.rb` and have the initializer load that same file, so the rake tasks and the command share one source of truth:

```ruby
# config/initializers/test_report_kit.rb
return unless Rails.env.test?

load Rails.root.join("config/test_report_kit.rb")
```

### Report job without database services

In the [CI integration](#ci-integration-sticky-pr-comment) below, the `report` job only merges JSON files. With the standalone command it needs Ruby and the bundle — no `services:` block, no `RAILS_ENV`, no application config files:

```yaml
  report:
    needs: rspec
    if: always()
    runs-on: ubuntu-latest      # no mysql / postgres / redis services
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }   # diff coverage needs full history
      - uses: ruby/setup-ruby@v1
        with: { bundler-cache: true }
      - uses: actions/download-artifact@v4
        with:
          path: artifacts
          pattern: test-results-*
      - run: bundle exec test_report_kit merge "artifacts/test-results-*"
        env:
          TEST_REPORT_PR_NUMBER: ${{ github.event.pull_request.number }}   # optional: PR-diff links in report.md
      # ...upload tmp/test_report/ and post tmp/test_report/report.md as in the full example below
```

The shards can switch from `bundle exec rake test_report:full` to `bundle exec test_report_kit full` in the same way.

## Dashboard Tabs

| Tab | Content |
|-----|---------|
| Diff Coverage | Changed lines coverage with uncovered code viewer |
| Failures | Failed tests with error details + source (conditional) |
| Coverage | Per-file coverage with inline line viewer (click to expand) |
| Performance | Time distribution, file grouping, slowest tests, RSpecDissect, EventProf |
| Factory Health | FactoryBot usage, cascade analysis, optimization suggestions |
| Insights | High-risk files, over-tested, false security, untested hot paths |
| Parallel | Per-node stats, efficiency %, duration balance (conditional, after merge) |

## Configuration

| Option | Default | Description |
|--------|---------|-------------|
| `project_name` | dir name | Dashboard header |
| `output_dir` | `tmp/test_report` | Output directory |
| `diff_base_branch` | `main` | Git diff base |
| `coverage_threshold` | `80` | Coverage gate (%) |
| `diff_coverage_threshold` | `90` | Diff coverage gate (%) |
| `churn_days` | `90` | Git churn lookback (days) |
| `slow_test_threshold` | `5.0` | Slow test flag (seconds) |
| `github_url` | `nil` | Enables source links |
| `event_prof_event` | `factory.create` | EventProf event |
| `profilers` | `[:factory_prof, :rspec_dissect, :event_prof]` | Enabled profilers |
| `branch_coverage` | `true` | Collect branch coverage in the SimpleCov setup the gem generates |
| `verify_example_count` | `true` | Have RSpec note how many examples it sets out to run, so a run cut short without a failure is not reported as passed |
| `fail_on_coverage` | `false` | Exit 1 if below `coverage_threshold` |
| `fail_on_diff_coverage` | `false` | Exit 1 if below `diff_coverage_threshold` |

### Coverage gates

`fail_on_coverage` and `fail_on_diff_coverage` apply to every command that produces a report with coverage in it: `full`, `coverage`, `generate` and `merge` (not `profile`, which collects no coverage).

- A failing or killed test run keeps its own exit code; the gates are only evaluated after a green run. A run that RSpec exits 0 from although it did not finish (see below) exits 1.
- An enabled gate that cannot be evaluated **fails**: no coverage data, an unreadable `summary.json`, or a diff that could not be computed (base branch not fetched, git missing). The reason is printed, and shown in the report.
- A diff with nothing to measure passes: on the base branch itself, or when the change touches no executable line of `app/` or `lib/`.

### Branch coverage and memory

When the gem generates the SimpleCov setup (no `SimpleCov.start` in `.simplecov` or `spec/spec_helper.rb`), it loads that setup before RSpec reads `.rspec`, so coverage starts before the application boots and branch coverage is on. Branch coverage makes Ruby keep more data per file. If a CI shard runs out of memory — RSpec killed by `SIGKILL`, reported as exit code 137 — set `config.branch_coverage = false`.

Two differences from SimpleCov's own report:

- `# :nocov:` markers are not honoured. Lines between them count like any other line.
- A file that no test loaded (SimpleCov 1.x lists it under `tracked_files`) counts as uncovered **lines**, but adds nothing to **branch** coverage: its branches are not known without loading it.

A `rails_helper.rb` that starts SimpleCov itself should skip that when the gem is driving it:

```ruby
# spec/rails_helper.rb
if ENV["CI"] && !ENV["TEST_REPORT_KIT_SIMPLECOV"]
  require "simplecov"
  SimpleCov.start "rails"
end
```

### Environment variables

| Variable | Purpose |
|----------|---------|
| `TEST_REPORT_SPECS` | Space-separated spec paths to run (parallel shards) |
| `TEST_ENV_NUMBER` | Shard identifier, becomes part of SimpleCov's `command_name` |
| `TEST_REPORT_BRANCH` | Branch name shown in the report. Default: git, then `GITHUB_HEAD_REF` / `GITHUB_REF_NAME` when the checkout is a detached commit (pull requests in GitHub Actions) |
| `TEST_REPORT_SHA` | Commit used for source links. Default: `git rev-parse --short HEAD` |
| `TEST_REPORT_PR_NUMBER` | Pull request number, enables PR-diff links in `report.md` |
| `TEST_REPORT_KIT_SIMPLECOV` | Set by the gem for the RSpec process when it drives SimpleCov (read it, do not set it) |

`TEST_REPORT_SPECS`, `TEST_REPORT_BRANCH`, `TEST_REPORT_SHA` and `TEST_REPORT_PR_NUMBER` count as not set when they are empty.

### What "diff coverage" means here

Diff coverage answers a single question: **of the lines you added or changed in this branch, what percentage are covered by the test suite running right now?**

What it is NOT:

- It is **not** a comparison against main's coverage.
- It does **not** read or store any baseline. Each run is independent.
- It does **not** show "+/- X% vs main" deltas (Codecov-style).

The base branch (`diff_base_branch`, default `main`) is used **only to compute the git diff** (which lines changed), never to fetch coverage data from main.

The gate (`fail_on_diff_coverage` + `diff_coverage_threshold`) enforces "every PR must cover ≥ N% of its own diff" — a stronger signal than absolute-coverage-didn't-drop, since it forces test discipline on the lines that actually changed.

If you want Codecov-style "vs main" deltas, persist `summary.json` from main runs (e.g. as a long-retention CI artifact) and diff it client-side against PR runs. The gem doesn't do this for you.

## Output Files

All written to `output_dir` (default `tmp/test_report/`):

| File | Purpose |
|------|---------|
| `index.html` | Dashboard (self-contained, open in browser) |
| `summary.json` | CI consumption (PR comments, threshold gates) |
| `report.md` | Markdown report with action items (for AI/code review tools) |
| `resource_usage.json` | Peak memory of the RSpec process (MB, `null` if it could not be sampled), CPU time (user/system seconds), how RSpec ended (`rspec_exit_code`, `rspec_signal`) and how many examples it set out to run (`rspec_expected_examples`) |
| `rspec_results.json` | Raw RSpec JSON output |
| `factory_prof.json` | FactoryProf data |
| `event_prof.json` | EventProf data |
| `rspec_dissect.json` | RSpecDissect data |
| `git_churn.json` | Per-file commit counts (last N days) |

### A run that did not finish

"0 failures" is not the same as "all passing". The report tells four outcomes apart, in the header badge, in `report.md` and as `test_run_status` in `summary.json`:

| Status | Meaning |
|--------|---------|
| `passed` | Every example ran and none failed |
| `failed` | At least one example failed |
| `errored` | RSpec did not finish: a spec file failed to load (RSpec runs no example and counts an "error outside of examples"), the process was killed (out of memory), it exited inside an example or a `before` hook (`exit` reached from code under test), it was interrupted, or a merged shard left no results. Also: every example ran and the process failed afterwards — an error in an `after(:all)` / `after(:suite)` hook, or a non-zero exit although no example failed, as SimpleCov's `minimum_coverage` does. The report then says "exited with an error", not "did not finish" |
| `unknown` | There are no test results (for instance `generate` without a run) |

"Every example ran" is checked, not assumed: the gem has the RSpec child note how many examples it sets out to run (a `--require` of one small file, after the `.rspec` ones) and compares that with the results. A run that ends early without a failure of its own is `errored` ("RSpec stopped after 2 of 40 examples"); one that `--fail-fast` stopped is `failed`. Results written by an older version carry no such number and are judged as before.

The number is the examples RSpec's own filters leave. A suite that drops examples some other way once it is running (a custom global ordering that returns fewer items, a hook that edits `RSpec.world.filtered_examples` after the first group started) would be reported as cut short: set `config.verify_example_count = false` for it.

For `errored` the report says why and quotes what RSpec printed. In a merged report a shard that ran nothing stays in the Parallel tab, marked with how it ended. `summary.json` also carries `errors_outside_of_examples` and `rspec_exit_code`.

## CI integration (sticky PR comment)

The recommended CI shape for matrix-based parallel test runs that posts a single sticky PR comment with the merged report. Two jobs: `rspec` (runs the matrix shards) and `report` (merges and comments).

```yaml
jobs:
  rspec:
    strategy:
      matrix:
        include:
          - shard: 0
            specs: "spec/models/ spec/jobs/"
          - shard: 1
            specs: "spec/services/"
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }   # diff coverage needs full history
      - uses: ruby/setup-ruby@v1
        with: { bundler-cache: true }
      - run: bundle exec rake test_report:full
        env:
          TEST_REPORT_SPECS: ${{ matrix.specs }}
          TEST_ENV_NUMBER: ${{ matrix.shard }}
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: test-results-${{ matrix.shard }}
          include-hidden-files: true   # required for SimpleCov's .resultset.json
          path: |
            coverage/
            tmp/test_report/
            tmp/test_prof/

  report:
    needs: rspec
    if: always()
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }
      - uses: ruby/setup-ruby@v1
        with: { bundler-cache: true }
      - uses: actions/download-artifact@v4
        with:
          path: artifacts
          pattern: test-results-*
      - run: bundle exec rake "test_report:merge[artifacts/test-results-*]"

      - name: Upload merged report
        id: upload
        uses: actions/upload-artifact@v4
        with:
          name: test-report
          path: tmp/test_report/
          include-hidden-files: true

      - name: Find PR number
        id: pr
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          BRANCH: ${{ github.head_ref || github.ref_name }}
        run: |
          number=$(gh pr list --head "$BRANCH" --state open --json number --jq '.[0].number // empty')
          echo "number=$number" >> "$GITHUB_OUTPUT"

      - name: Post sticky PR comment
        if: steps.pr.outputs.number != ''
        uses: marocchino/sticky-pull-request-comment@v2
        with:
          number: ${{ steps.pr.outputs.number }}
          header: test-report-kit
          path: tmp/test_report/report.md

      - name: Diagnose missing comment
        if: steps.pr.outputs.number == ''
        run: echo "::warning::No open PR found for branch ${{ github.head_ref || github.ref_name }} — skipping sticky comment."
```

Key points:

- `include-hidden-files: true` is mandatory — SimpleCov writes `.resultset.json` (leading dot) and `actions/upload-artifact@v4` skips dotfiles by default.
- `fetch-depth: 0` is required on both jobs — diff coverage walks the git history to compute the diff.
- The sticky comment uses the `header:` to dedupe; subsequent CI runs replace the previous comment in place rather than stacking.
- `TEST_ENV_NUMBER` becomes part of SimpleCov's `command_name` so per-shard `.resultset.json` files don't collide when merged.

## Architecture

Zero runtime deps on simplecov/test-prof. Reads their output files after RSpec completes.

```
Runner → shells out to rspec with ENV vars (FPROF, EVENT_PROF, RD_PROF)
       → DataLoader reads all JSON outputs
       → DiffCoverage parses git diff + cross-refs SimpleCov
       → MetricsCalculator computes risk scores + insights
       → MarkdownExporter writes report.md
       → Generator renders ERB templates → single HTML
       → SummaryExporter writes summary.json
       → coverage gates decide the exit code
```

## Development

```bash
git clone git@github.com:1000farmacie/test-report-kit.git
cd test-report-kit
docker compose build
docker compose run --rm gem bundle exec rspec
```

Without Docker: `bundle install && bundle exec rspec`. The suite must pass with and without a UTF-8 locale (`env -u LANG -u LC_ALL -u LC_CTYPE bundle exec rspec`); CI runs both.

MIT License
