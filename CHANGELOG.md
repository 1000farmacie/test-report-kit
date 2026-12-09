# Changelog

All notable changes to `test_report_kit` are documented in this file. Format follows [Keep a Changelog](https://keepachangelog.com/).

## [Unreleased]

## [0.5.0] - 2026-12-07

Upgrade notes — numbers that change without any change in your code:

- **Branch coverage is now really collected** when the gem generates the SimpleCov
  setup. It was reported as 0% before. It costs memory; `config.branch_coverage = false`
  turns it off.
- **Line coverage can drop to its true value** on SimpleCov 1.x: files that no test
  loaded are now counted as uncovered, as SimpleCov's own report does.
- **Factory counts in a merged report halve** to their true value (each shard's
  FactoryProf file was read twice).
- **Peak memory is the RSpec process's**, not the launcher's, so the figure rises.
- **Enabled gates fail when they cannot be evaluated**, and are applied by
  `generate` and `merge` too.
- **A run that did not finish is no longer "all passing".** A spec file that fails to
  load, or an RSpec process that is killed, now shows "run did not finish" with the
  reason. `summary.json` has `test_run_status`.
- **A run that RSpec exits 0 from but that did not finish now exits 1**: an `exit` reached
  inside an example, or in a `before` hook, with the remaining examples missing.
- **Coverage is never shown as 100% while a line is uncovered** (99.96% rounds to 99.9),
  so a threshold of 100 means what it says.
- **Only the top-level `spec/`, `config/`, `db/` and `vendor/` directories are left out**
  of coverage by the generated SimpleCov setup. `app/services/vendor/x.rb` used to be
  dropped with them.

### Added
- **`test_report_kit` executable** (`bundle exec test_report_kit full|coverage|profile|generate|merge`).
  Runs the same commands as the rake tasks without booting the host application, so a CI
  job that only merges artifacts needs no database or Redis. Settings come from
  `--config PATH`, `config/test_report_kit.rb` or `.test_report_kit.rb`.
- **`config.branch_coverage`** (default `true`) controls branch coverage in the generated
  SimpleCov setup.
- **Branch name on detached checkouts.** When git answers `HEAD` (pull requests in GitHub
  Actions), the report uses `GITHUB_HEAD_REF`, then `GITHUB_REF_NAME`. `TEST_REPORT_BRANCH`
  still wins.
- **`DiffCoverage#unavailable_reason`** tells "nothing to check" apart from "could not be
  computed" (base branch not fetched, git failing, git missing). The reason is printed
  once, shown in `report.md` and the dashboard, and written to `summary.json` as
  `diff_coverage_unavailable_reason`.
- **CI for the gem itself**: the suite runs on Ruby 3.1–3.4, and once without a UTF-8 locale.

### Fixed
- **The report said "all passing" when RSpec had not finished.** A spec file that failed
  to load left "0 examples, 0 failures" and a green badge; so did a killed run, and after
  a merge the shard simply disappeared. The runner now records how RSpec ended
  (`rspec_exit_code`, `rspec_signal` in `resource_usage.json`), and the dashboard,
  `report.md` and `summary.json` (`test_run_status`, `errors_outside_of_examples`,
  `rspec_exit_code`) say that the run did not finish, why, and what RSpec printed. A
  merged report keeps the shard in the Parallel tab and names it. The same goes for a
  run that stops inside an example (`exit` reached from code under test: RSpec exits 0
  with the remaining examples missing). A green run that exits non-zero afterwards
  (SimpleCov's `minimum_coverage`) is reported as "exited with an error", with complete
  results.
  Of what RSpec printed, the errors come first and its "Run options" lines are left
  out: a suite that filters by tag has one per shard, enough to fill the few lines shown.
- **A run cut short without a failure read "all passing".** `exit` in a `before(:all)` or
  `before(:suite)` hook, or an interrupt, leaves a summary with 0 failures, and often exit
  code 0. The RSpec child now writes down how many examples it sets out to run
  (`rspec_expected_examples` in `resource_usage.json`, per node after a merge), and a run
  with fewer results and no failure of its own is `errored`: "RSpec stopped after 2 of 40
  examples". A run that `--fail-fast` stopped is still `failed`. The run commands exit 1
  for a run their own report calls unfinished, also when RSpec exited 0.
  `config.verify_example_count = false` switches the check off.
- **A relative `project_root`** (`"."` in a config file) made every changed file "not
  loaded" in diff coverage. It is made absolute when assigned.
- **An error in an `after(:all)` / `after(:suite)` hook was worded "did not finish"**,
  with "results below are incomplete", although every example had run. It now reads
  "exited with an error".
- **Merging by the inner `tmp/test_report` directories** reported a healthy run as
  "1 node left no test results — node: test_report".
- **Merged reports**: the "killed by SIGKILL (exit code N)" line could pair one node's
  signal with another node's exit code; a node that ran nothing dragged the balance
  average down and flagged every healthy node; a line that one result marked as not
  executable and another as never run was counted as uncovered, where SimpleCov's own
  merge leaves it out.
- **Suites whose description contains parentheses** (`RSpec.describe "Orders (admin)"`)
  were missing from the EventProf and RSpecDissect tables.
- **`report.md`**: a failure message or a changed source line could close its code block
  early; colour escapes in failure messages were shown raw (`--force-color`); "1 examples";
  an empty "Branch: | SHA:" header outside a git checkout.
- **Dashboard**: sorting the Factory Health or Slowest Examples table left the rows
  unable to expand; GitHub links to a path containing `#`, `?` or `%` pointed elsewhere;
  "1m 60s"; the churn column said "90d" whatever `churn_days` was; the standalone
  command embedded diff-coverage files as text instead of objects in the page's data.
- **Branch coverage was always 0% and boot-loaded files were missing** when the host's
  `rails_helper.rb` started SimpleCov. RSpec loads what `.rspec` requires before
  command-line `--require`s, so the host's `SimpleCov.start` ran first and the gem's
  could no longer enable branches. The generated setup is now loaded before RSpec starts.
- **"Diff Coverage N/A (gate 90% — FAIL)"** for changes with no executable line. The
  report now says there is no verdict.
- **Coverage gates were skipped** by `test_report:generate` and `test_report:merge`, and
  passed when there was no coverage data or the diff could not be computed.
- **A killed RSpec run crashed the rake task** with a `TypeError`. It now reports the
  signal, hints at out-of-memory for `SIGKILL`, still writes the report and exits with
  128 + signal number.
- **Peak memory was the rake process's own**, not the test run's.
- **Merged reports lost data**: FactoryProf total time was always `0.0s`, EventProf and
  RSpecDissect totals and per-suite times were dropped, and branch hit counts from
  several SimpleCov results overwrote each other instead of adding up.
- **Reports crashed without a UTF-8 locale** (`LANG` unset or `C`) on the first
  non-ASCII byte in a template, source file, git diff or test output. Everything is read
  as UTF-8 and invalid bytes are replaced.
- **`report.md` truncation** could cut inside a multi-byte character (which then crashed
  the dashboard) and inside a code block (so the truncation notice rendered as code). It
  now cuts on a line boundary and closes an open block.
- **Factory time share was 0% on a single run**: FactoryProf's `MM:SS.mmm` total was
  parsed as zero.
- **The Parallel tab crashed** when every node's duration was zero.
- **Source links were broken** when `github_url` ended with a slash, and short SHAs were
  cut to seven characters even when git needed more to be unambiguous.
- **Changed Ruby files with non-ASCII names** were silently left out of diff coverage.
- **`git diff` settings in the user's git config** (`diff.noprefix`,
  `diff.mnemonicPrefix`, external diff tools) made every diff look empty.
- **A `.resultset.json` that is not a JSON object** raised instead of being skipped.
- **The RSpecDissect tables were empty on test-prof 1.5 and later**, which prints one
  list ("setup of total / count, before / before let / lazy let") instead of two. Both
  layouts are read.
- **FactoryProf data was not read on test-prof 1.7**, which wraps its JSON in an
  envelope (`profiler`, `schema_version`, `data`).
- **Shards that ran under different checkout directories** (self-hosted and hosted
  runners in one matrix) produced a merged coverage with every file twice, or with
  files counted as never loaded although another shard had run them. Paths from another
  root are mapped onto this project.
- **Diff coverage counted unchanged lines** when the git config set
  `diff.interHunkContext`.
- **Churn was 0 for files with non-ASCII names** (git printed them quoted).
- **Merged peak memory was 0 MB** when no node could sample it; it is `null`.
- **"Hook time" on the Insights tab** showed only the `before` part while the percentage
  next to it included `let`. It is the sum of both.
- **A `<!--` in a changed source line** could stop the dashboard's script from running.
  The markdown downloaded from the dashboard is now `report.md` byte for byte.
- **A non-finite number** (`Infinity`, `NaN`) in the metrics aborted `summary.json`; it is
  written as `null`.
- **A branch name with backticks** (on a pull request the name is the author's choice)
  left its code span in `report.md`, so part of it was rendered as markdown in the PR
  comment; a file name with `)` did the same through its link. Branch, SHA and file
  paths are written as code spans, and link targets are percent-encoded.
- **`TEST_REPORT_SPECS` with `POSIXLY_CORRECT` set** made RSpec load `--format` as a spec
  file. Options now come before the paths.
- **Numbers read from JSON artifacts were printed unescaped** in about twenty places of
  the dashboard. A string in their place could inject markup.
- **A carriage return or a NUL byte in a failure message** made the markdown downloaded
  from the dashboard differ from `report.md`. The report uses LF throughout and drops
  NUL.
- **The standalone command could not load a config file** whose path was not valid UTF-8
  from a directory with a non-ASCII name, and the rake tasks crashed in such a directory
  when no UTF-8 locale was set.
- **A previous run's `rspec_results.json` was reported** when RSpec died before writing a
  new one.
- **A host that assigns `config.backtrace_exclusion_patterns`** got the launcher's own
  `-e:1` frames at the end of every failure backtrace.

### Changed
- `summary.json`: `branch_coverage_pct` is `null` (not `0.0`) when no branch data was
  collected, and `peak_memory_mb` is `null` when it could not be sampled. The dashboard
  and `report.md` show "—" or leave the row out.
- `rake test_report:merge` prints "No artifact directories found" to stderr, accepts an
  existing directory whose name contains glob characters, and reads one FactoryProf file
  per node.
- The generated SimpleCov setup uses `skip` / `group` on SimpleCov 1.x, which no longer
  prints ten deprecation warnings per run.
- Over-tested detection maps a source file to its specs the same way the PR section does
  (`app/**` and `lib/**` only).
- The standalone command prints a note when it finds no config file and the bundle's
  Gemfile is in another directory: it takes the current directory as the project.
- README: the non-Rails Rakefile snippet defines the `:environment` task the tasks need,
  and the standalone report job uses the same artifact names as the full example.
- A warning says how many tracked files that no test loaded could not be read on this
  machine (and are therefore left out of coverage).

### Removed
- Two unreferenced screenshots from the repository root.

## [0.4.4] - 2026-09-11

### Security
- **Escaped `sha` and the spec path in the report's GitHub links.** The four
  hand-written links in `_tab_failures.html.erb` and `_tab_performance.html.erb`
  interpolated `sha` and `test_file` into an `href` without escaping, unlike
  `gh_link`, which escapes the whole URL. `test_file` comes straight from the
  RSpec JSON, so a spec filename containing a double quote — something any
  contributor can create in a pull request — closed the attribute and injected
  an event handler into the generated dashboard, which CI then publishes.
  `sha` was injectable the same way via `TEST_REPORT_SHA`, though truncation to
  seven characters limited it to a malformed tag.

  All four links now escape every interpolated component.

- **Escaped the same values in the client-side coverage viewer.**
  `buildViewer` in `dashboard.html.erb` rebuilds that link in JavaScript and
  assigns it through `innerHTML`, escaping only `github_url` — not the file path
  or `sha`. Opening a poisoned file in the viewer put a live event handler in the
  DOM. The comment claiming all text content was escaped was wrong, and has been
  corrected along with the code.

- **Stopped the embedded JSON blocks from closing their own `<script>` element.**
  `to_json` escapes neither `<` nor `/`, so any string reaching `report-data`,
  `cov-file-data` or `cov-config` could emit a literal `</script>` and turn the
  remainder of the document into live markup — with no quote character involved.
  `cov-file-data` embeds the full source of every uncovered `app/` and `lib/`
  file, so this was reachable from ordinary repository content. All three blocks
  now escape `<` and `>` as `\u003c`/`\u003e`, which stays valid JSON and parses
  back byte-identical.

- **Completed the same defence in the embedded markdown block.**
  `embedded_markdown` neutralised only the exact lowercase `</script>`, but an
  HTML parser also ends the element on `</SCRIPT>`, `</script >`, `</script/>`
  and `</script` followed by a tab or newline — each confirmed to terminate it.
  `report.md` embeds uncovered source lines verbatim, so this was reachable from
  ordinary repository content, and a markdown body containing
  `</SCRIPT><img src=x onerror=…>` produced a live element in the report. Now
  matched case-insensitively without requiring the closing `>`, preserving the
  original case so copied markdown still reads as written.

- **Escaped the remaining strings read from profiler JSON** — the RSpec status
  fallback, and the `total_time` / `total_run_time` / `total_events` /
  `total_percentage` fields from FactoryProf, EventProf and RSpecDissect. These
  were not reachable the way a spec filename is, so this is defence in depth
  rather than a fix; the invariant is now simply that no raw string from a JSON
  artifact reaches the document.

- **Escaped the factory optimisation suggestions**
  (`_tab_factories.html.erb:104`), which rendered a message containing a factory
  name as raw HTML.

  Three specs lock these: a ratchet over every interpolation inside any HTML
  attribute, a check that each JSON helper cannot emit `</script>`, and a guard
  on the client-side link builder. Each was confirmed to fail when its fix is
  reverted.

## [0.4.3] - 2026-09-11

### Security
- **Fixed shell injection in the git invocations** (`diff_coverage.rb`,
  `runner.rb`). `config.diff_base_branch` and `config.churn_days` were
  interpolated into backtick strings, so both reached `/bin/sh` verbatim. Git
  refname rules permit `;`, `|`, `&` and `$()` — and `${IFS}` sidesteps the ban
  on spaces — so any deployment that sourced either value from ENV, YAML or a CI
  variable rather than a literal could execute arbitrary commands on the runner.
  `churn_days` needed a quote-breaking payload (`90' ; … ; echo '`) because that
  command single-quoted it; `diff_base_branch` was unquoted and took any payload.

  Both git calls that interpolate a value now use argv form via `Open3.capture3`,
  which passes arguments straight to `execve` and never invokes a shell. (The
  remaining backticks in `generator.rb`, `summary_exporter.rb` and
  `markdown_exporter.rb` run fixed command strings with nothing interpolated.)
  As a second layer, `diff_base_branch` is validated against
  `/\A[\p{L}\p{N}_][\p{L}\p{N}._\/+-]*\z/` — the leading character is
  restricted so a ref can never be read by git as an option such as
  `--upload-pack`, while Unicode letters stay valid — and `churn_days` is coerced
  with `Integer()`. A rejected base branch now warns instead of silently
  disabling the diff-coverage gate.

  Projects that set neither option, or set them to literal values, were not
  affected.

### Changed
- A malformed `churn_days` now warns and skips the churn panel instead of
  aborting the run, and a missing `git` binary is handled the same way.

## [0.4.2] - 2026-05-21

### Added
- **Clickable code links in the markdown PR comment.** When `github_url` is
  configured (already required for the HTML dashboard), the comment now links:
  - each **"Files changed"** row to its diff on the PR "Files changed" tab
    (`/pull/<n>/files#diff-<sha256(path)>`) — requires the new
    `config.github_pr_number` (or `TEST_REPORT_PR_NUMBER` env); falls back to
    the blob view of the file at the tested SHA when no PR number is available;
  - each **"Slowest related tests"** row and each **"Failing Tests"** header to
    its spec source at the exact line (`/blob/<sha>/<path>#L<line>`), the same
    URL shape the HTML report already uses.

  When `github_url` is unset the comment renders bare `` `path` `` text exactly
  as before. Table cells now escape `|`/`[`/`]` so a pipe or bracket in a test
  name can no longer break the table or a link.

### Configuration
- New `config.github_pr_number` (default `nil`); also read from the
  `TEST_REPORT_PR_NUMBER` environment variable.

## [0.4.1] - 2026-05-18

### Changed
- **RSpec stdout is now teed to the console** in addition to the captured
  `test_output.log`. Previously the runner redirected the child process's
  output straight to the log file, leaving CI step logs with only
  `TestReportKit: Running RSpec...` / `RSpec finished with exit code 1` and
  nothing in between. Now progress dots, the `Failures:` block, and the final
  summary stream to the terminal as RSpec emits them, so a failing CI step is
  diagnosable without downloading the HTML artifact or opening the PR comment.
  Implemented via `IO.popen` + `readpartial`; byte-for-byte content of
  `test_output.log` is preserved so the downstream profiler parsers keep
  working unchanged.

## [0.4.0] - 2026-05-12

### Added
- **`## Failing Tests` section in the markdown report** listing each failing
  test with its spec `file:line`, full description, and exception class +
  message (truncated to 500 bytes). Capped at 10 failures with a
  "…and N more" footer pointing readers to the HTML dashboard for the rest;
  tests whose spec file maps to a PR-changed source file are prefixed with
  🔴 — the same "related" logic already used by `pr_metrics`. Removes the
  need to download the HTML artifact to learn which test failed.

## [0.3.1] - 2026-05-08

### Changed
- Migrated to `1000farmacie/test-report-kit`. Update your `Gemfile`:
  ```ruby
  gem "test_report_kit", github: "1000farmacie/test-report-kit", tag: "v0.3.1"
  ```
- Gemspec: added `homepage` and `metadata` (`source_code_uri`, `bug_tracker_uri`, `changelog_uri`).
- README: documented the recommended sticky-PR-comment CI shape inline (replaces the previous link to a personal demo workflow).
- Added this CHANGELOG.

No code changes vs. v0.3.0.

## [0.3.0] - 2026-05-05

### Added
- **PR-scope filter**: dashboard defaults to "PR-only" view (toggleable to "Everything"); preference persists in `localStorage`. Empty-state notes appear in each tab when the current PR has no relevant entries for that section.
- **Comment restructured**: markdown report split into `## Overall` and `## This PR` sections. The PR section reports diff coverage, file count, related test count and runtime, and the slowest related tests.
- **`simplecov_track_files` config option** (default `'{app,lib}/**/*.rb'`): filters the *Untested Hot Paths* insight so non-Ruby churn (locales, schema dumps) doesn't surface as "untested code".
- **Markdown size guard**: report.md is truncated at ~60 KB to stay under GitHub's PR-comment limit.

## [0.2.0] - 2026-05-04

### Added
- Documented diff-coverage semantics in the README (it answers "what % of *this branch's* changed lines are covered now," not a delta-vs-main).

### Fixed
- `untested_hot_paths` insight now respects the (then-implicit) Ruby-files filter — prior versions could surface YAML and SQL changes.

## [0.1.0] - 2026-05-04

Initial release.

### Highlights
- Single self-contained HTML dashboard combining SimpleCov coverage, FactoryProf, EventProf, RSpecDissect.
- Diff coverage tab with per-file table and uncovered-code viewer.
- Failures tab (conditional) with error details and test source.
- Coverage tab with inline Codecov-style line viewer (click row to expand).
- Performance tab: time distribution, file grouping, slowest tests, RSpecDissect, EventProf.
- Factory Health tab: usage ranking, cascade analysis, optimization suggestions.
- Insights tab: high-risk files, over-tested, false security, untested hot paths.
- Parallel CI support: `test_report:merge[pattern]` rake task to merge per-shard artifacts.
- Markdown export (`report.md`) for AI/code-review tool consumption.
- Resource-usage capture: peak RSS memory, CPU time.
