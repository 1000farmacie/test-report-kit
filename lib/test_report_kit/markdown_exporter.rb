# frozen_string_literal: true

require "fileutils"
require "time"
require "digest"
require_relative "git_info"
require_relative "text"

module TestReportKit
  class MarkdownExporter
    include Text

    # GitHub PR/issue comment bodies are capped at 65,536 chars. Stay well below so
    # callers (e.g. CI workflows) can prepend headers / append download links without
    # blowing the limit.
    MAX_BYTES = 60_000

    # Caps for the `## Failing Tests` section. Keeps the comment well under
    # MAX_BYTES even on a heavily-failing suite; full failure list is in HTML.
    MAX_FAILURES_IN_MARKDOWN = 10
    FAILURE_MESSAGE_BYTES = 500

    # Cap for the reason diff coverage is missing. It quotes git's stderr, and the
    # line it is printed on has to stay short enough to never be what truncation
    # cuts.
    DIFF_REASON_BYTES = 300

    # A fenced code block opens (and closes) on a line of three or more
    # backticks indented by at most three spaces.
    FENCE_RE = /\A {0,3}(`{3,})([^`\n]*)$/

    # diff_unavailable_reason: why there is no diff coverage result (nil when there
    # is nothing to explain). Untrusted text: it can quote a branch name and git's
    # stderr.
    def initialize(metrics:, diff_coverage:, config: TestReportKit.configuration, diff_unavailable_reason: nil)
      @metrics                 = metrics
      @diff_coverage           = diff_coverage
      @config                  = config
      @diff_unavailable_reason = diff_unavailable_reason
    end

    def export
      output_path = File.join(@config.output_dir, "report.md")
      FileUtils.mkdir_p(@config.output_dir)
      File.write(output_path, build, encoding: "UTF-8")
      output_path
    end

    # The comment is intentionally split into two scopes:
    #   1. **Overall** — totals over the whole suite (coverage %, test count,
    #      duration, factory creates). No per-file lists.
    #   2. **This PR** — only files changed on the current branch + the rspec
    #      examples whose spec file maps to one of those source files (mapped
    #      by Rails convention in MetricsCalculator#candidate_spec_paths).
    #
    # Per-file detail (low-coverage tables, global insights) is intentionally
    # omitted — the full HTML report covers that and the comment should stay
    # actionable for the reviewer reading a PR.
    def build
      @build ||= begin
        sections = []
        sections << header_section
        sections << overall_section
        sections << failures_section
        sections << pr_section
        sections << diff_coverage_section
        sections << action_items_section
        # Line endings are LF throughout: a CR in a failure message (an HTTP
        # response, a mail body) would not survive the HTML parser anyway, and
        # the copy embedded in the dashboard has to be this file exactly.
        # NUL goes for the same reason: the parser replaces it.
        body = utf8(sections.compact.join("\n\n---\n\n")).gsub(/\r\n?/, "\n").delete("\u0000")
        truncate(body)
      end
    end

    private

    # Guarantees, whatever the input: valid UTF-8, at most MAX_BYTES, cut on a
    # line boundary, and the truncation notice outside any code block.
    #
    # A plain `byteslice(0, n)` satisfied none of these. It could stop in the
    # middle of a multi-byte character, and the resulting invalid string made
    # Generator#embedded_markdown raise -- no dashboard and no summary.json for
    # the whole run. It also usually stopped inside the "Uncovered Changes"
    # ```ruby block, so the notice rendered as a line of code.
    def truncate(body)
      body = utf8(body)
      return body if body.bytesize <= MAX_BYTES

      notice = "\n\n---\n\n_Report truncated (#{body.bytesize} → #{MAX_BYTES} bytes). " \
               "See the full HTML report in the workflow artifact._\n"
      kept = whole_lines(body, MAX_BYTES - notice.bytesize)

      loop do
        fence = open_fence(kept)
        result = fence ? "#{kept}\n#{fence}#{notice}" : "#{kept}#{notice}"
        return result if result.bytesize <= MAX_BYTES

        # Closing the fence pushed it over the limit: give up one more line.
        kept = drop_last_line(kept)
      end
    end

    # The longest prefix of `text` that fits in `limit` bytes and ends at the end
    # of a line (without its trailing newline).
    def whole_lines(text, limit)
      return text if text.bytesize <= limit

      # byteslice may stop inside a character; scrub("") drops the stray bytes.
      head = text.byteslice(0, [limit, 0].max).scrub("")
      return head.chomp if head.end_with?("\n") || text.byteslice(head.bytesize, 1) == "\n"

      # A single line longer than the limit: a mid-line cut beats an empty report.
      head.include?("\n") ? drop_last_line(head) : head
    end

    def drop_last_line(text)
      index = text.rindex("\n")
      index ? text[0, index] : ""
    end

    # The fence a closing line must repeat if `text` ends inside a code block,
    # nil otherwise. CommonMark: a block opened by N backticks is closed only by
    # a bare line of at least N.
    def open_fence(text)
      open = nil
      text.each_line do |line|
        match = line.match(FENCE_RE)
        next unless match

        if open.nil?
          open = match[1]
        elsif match[1].length >= open.length && match[2].strip.empty?
          open = nil
        end
      end
      open
    end

    # A fence strictly longer than any backtick run in `text`, so content that
    # itself contains ``` (a failure message quoting markdown) cannot end the
    # block early.
    def fence_for(text)
      longest = text.scan(/`+/).map(&:length).max.to_i
      "`" * [3, longest + 1].max
    end

    # Keeps at most `limit` bytes (plus an ellipsis) without splitting a character.
    def shorten(text, limit)
      return text if text.bytesize <= limit

      "#{text.byteslice(0, limit).scrub('')}…"
    end

    def header_section
      # utf8: without project_name the name is the directory's, and Dir.pwd is
      # tagged ASCII-8BIT when no locale is set.
      # Outside a git checkout with no CI variable set, neither is known: an empty
      # code span is no code span, and the two of them would read as one.
      commit = { "Branch" => one_line(branch), "SHA" => one_line(sha) }
               .reject { |_label, value| value.empty? }
               .map { |label, value| "#{label}: #{code_span(value)}" }
      "# Test Report: #{utf8(@config.resolved_project_name)}\n\n" \
      "Generated: #{Time.now.iso8601}#{"  \n#{commit.join(' | ')}" if commit.any?}"
    end

    def overall_section
      cov = @metrics[:overall_coverage]
      rspec = @metrics[:rspec_summary]
      factory = @metrics[:factory_health]

      lines = ["## Overall\n"]
      lines << "| Metric | Value |"
      lines << "|--------|-------|"
      if cov
        lines << "| Line Coverage | #{cov[:coverage_pct]}% (#{cov[:covered_lines]}/#{cov[:total_lines]}) |"
        # nil = SimpleCov collected no branch data. Leave the row out rather than
        # print a figure that reads as "nothing covered".
        lines << "| Branch Coverage | #{cov[:branch_coverage_pct]}% |" if cov[:branch_coverage_pct]
      end
      if rspec
        errors = rspec[:errors_outside_count].to_i
        outside = errors.positive? ? ", #{count_of(errors, 'error')} outside of examples" : ""
        lines << "| Tests | #{count_of(rspec[:example_count], 'example')} (#{count_of(rspec[:failure_count], 'failure')}, #{rspec[:pending_count]} pending#{outside}) |"
        lines << "| Duration | #{rspec[:duration_formatted]} |"
      elsif test_run_errored?
        lines << "| Tests | no results |"
      end
      lines << "| Factory Creates | #{factory[:total_count]} |" if factory
      [test_run_notice, diff_unavailable_notice].compact.each { |notice| lines.push("", notice) }
      lines.join("\n")
    end

    def test_run_errored?
      @metrics.dig(:test_run, :status) == :errored
    end

    # Says, in the part of the report that survives truncation, that the numbers
    # come from a run that did not finish -- a spec file that failed to load, or
    # an RSpec process that was killed -- or from one that finished and then
    # exited non-zero. "0 failures" alone reads as a pass. What
    # RSpec printed about it follows in a fenced block; like the reason above it
    # is untrusted text, and nothing inside a code span or a fence is markup.
    def test_run_notice
      return nil unless test_run_errored?

      run = @metrics[:test_run]
      heading = run[:finished] ? "Test process exited with an error" : "Test run did not finish"
      lines = ["**#{heading}** — #{code_span(shorten(one_line(run[:detail]), DIFF_REASON_BYTES))}"]
      Array(run[:messages]).each do |message|
        text = utf8(message).gsub(/[[:cntrl:]&&[^\n\t]]/, "")
        fence = fence_for(text)
        lines.push("", fence, text, fence)
      end
      lines.join("\n")
    end

    # One line saying that diff coverage is missing and why; nil when there is a
    # result or no reason. Without it a report with no "This PR" section looks
    # the same whether the branch changed nothing or the diff failed.
    #
    # It sits in the first section because truncation keeps the head of the
    # report. The reason goes in a code span: nothing in one is markup, so git's
    # stderr cannot add HTML, links, @mentions or #123 references to a PR
    # comment.
    def diff_unavailable_notice
      return nil if @diff_coverage

      reason = one_line(@diff_unavailable_reason)
      return nil if reason.empty?

      "**Diff coverage: not computed** — #{code_span(shorten(reason, DIFF_REASON_BYTES))}"
    end

    # "1 example", "2 examples".
    def count_of(number, noun)
      "#{number} #{number == 1 ? noun : "#{noun}s"}"
    end

    # `text` on a single line: every run of whitespace and control characters,
    # line breaks included, becomes one space. A line break would end the
    # paragraph and let the rest start a block of its own.
    def one_line(text)
      utf8(text).gsub(/[[:space:][:cntrl:]]+/, " ").strip
    end

    # `text` as an inline code span, its own backticks turned into apostrophes.
    # Used for everything a repository or a pull request author names: the
    # branch (GITHUB_HEAD_REF on a pull request), the SHA, file paths.
    # CommonMark would let a longer delimiter carry them, but GitHub's parser
    # stops matching backtick runs past 80 in a row, so a long enough run inside
    # would end the span early and put the rest of the text back in play.
    def code_span(text)
      "`#{text.tr('`', "'")}`"
    end

    # Lists individual failing tests with file:line, description, and exception
    # message. Tests whose spec file maps to a PR-changed source file (per
    # MetricsCalculator#candidate_spec_paths) are prefixed with 🔴 — the same
    # "related" logic used by pr_metrics elsewhere.
    def failures_section
      failures = @metrics[:failed_tests] || []
      return nil if failures.empty?

      pr_spec_paths = @metrics.dig(:pr_metrics, :pr_spec_paths) || []
      shown = failures.first(MAX_FAILURES_IN_MARKDOWN)
      remaining = failures.size - shown.size

      lines = ["## Failing Tests\n"]
      lines << "#{failures.size} test#{'s' unless failures.size == 1} failing in this run."
      lines << ""

      shown.each do |t|
        path, line = split_file_line(t[:file])
        pr_related = pr_spec_paths.include?(path)
        marker = pr_related ? "🔴 " : ""
        related_tag = pr_related ? " — in PR-related file" : ""

        lines << "### #{marker}#{md_link(code_span(one_line(t[:file])), blob_url(path, line: line))}#{related_tag}"
        lines << "**#{utf8(t[:description])}**"
        exc = t[:exception]
        if exc
          # Normalised here as the whole report is in #build, and before the fence
          # is chosen: two backticks, a NUL and two more are four in a row once the
          # NUL is gone, which would close a three-backtick fence.
          msg = "#{utf8(exc[:class])}:\n#{utf8(exc[:message])}".gsub(/\r\n?/, "\n").delete("\u0000")
          msg = shorten(msg, FAILURE_MESSAGE_BYTES)
          fence = fence_for(msg)
          lines << fence
          lines << msg
          lines << fence
        end
        lines << ""
      end

      lines << "_…and #{remaining} more. Full list in the HTML dashboard._" if remaining > 0

      lines.join("\n")
    end

    def pr_section
      pr = @metrics[:pr_metrics]
      return nil unless pr && pr[:file_count] > 0

      lines = ["## This PR\n"]
      lines << "| Metric | Value |"
      lines << "|--------|-------|"
      lines << "| Files changed | #{pr[:file_count]} |"
      lines << "| Diff Coverage | #{diff_coverage_cell(pr)} |"
      if pr[:related_test_count] > 0
        lines << "| Related tests | #{count_of(pr[:related_test_count], 'example')} (#{pr[:related_passes]} passed, #{pr[:related_failures]} failed) |"
        lines << "| Related test time | #{pr[:related_total_test_time_formatted]} |"
      end

      if pr[:files].any?
        lines << ""
        lines << "### Files changed"
        lines << "| File | Diff Coverage | Uncovered |"
        lines << "|------|---------------|-----------|"
        pr[:files].each do |f|
          pct = f[:not_loaded] ? "not loaded" : (f[:coverage_pct] ? "#{f[:coverage_pct]}%" : "N/A")
          path = utf8(f[:path])
          file_cell = md_link(code_span(one_line(path)).gsub("|", "\\|"), diff_url(path))
          lines << "| #{file_cell} | #{pct} | #{f[:uncovered]} |"
        end
      end

      if pr[:related_slowest_tests].any?
        lines << ""
        lines << "### Slowest related tests"
        lines << "| Test | Duration | Status |"
        lines << "|------|----------|--------|"
        pr[:related_slowest_tests].each do |t|
          desc = utf8(t[:description])[0..80]
          path, line = split_file_line(t[:file])
          test_cell = md_link(md_cell(desc), blob_url(path, line: line))
          lines << "| #{test_cell} | #{t[:duration]}s | #{t[:status]} |"
        end
      end

      lines.join("\n")
    end

    # The gate has three outcomes, not two. `passed` is nil when the PR changes
    # no executable line (comments, blank lines, files SimpleCov does not track):
    # there is nothing to measure, so there is no verdict -- and `nil ? 'PASS' :
    # 'FAIL'` used to print FAIL for exactly those harmless PRs.
    def diff_coverage_cell(pr)
      pct = pr[:diff_coverage_pct]
      return "N/A (no executable lines changed)" if pct.nil?

      case pr[:diff_coverage_passed]
      when true  then "#{pct}% (gate #{pr[:diff_coverage_threshold]}% — PASS)"
      when false then "#{pct}% (gate #{pr[:diff_coverage_threshold]}% — FAIL)"
      else "#{pct}%"
      end
    end

    def diff_coverage_section
      return nil unless @diff_coverage

      relevant = @diff_coverage.files.select { |f| f.uncovered_lines.any? || f.not_loaded }
      return nil if relevant.empty?

      lines = ["## Uncovered Changes\n"]
      relevant.each do |f|
        status = f.not_loaded ? "NOT LOADED BY TESTS" : "#{f.diff_coverage_pct}%"
        lines << "### #{code_span(one_line(f.path))} — #{status}\n"

        if f.not_loaded
          lines << "> This file was never loaded during the test suite. All #{f.uncovered_lines.size} changed lines are uncovered.\n"
          next
        end

        lines << "Uncovered lines: `#{f.uncovered_lines.join(', ')}`\n"
        lines << "```ruby"
        f.uncovered_content.each do |entry|
          next if entry[:type] == :gap
          prefix = entry[:type] == :uncovered ? "- " : "  "
          # A control character in the source (a lone CR is enough) becomes a line
          # break once the report is normalised, and the rest of the line would
          # stand outside the "N: " prefix, free to close the fence.
          lines << "#{prefix}#{entry[:line]}: #{utf8(entry[:content]).gsub(/[[:cntrl:]&&[^\t]]/, ' ')}"
        end
        lines << "```"
      end
      lines.join("\n")
    end

    def action_items_section
      items = []

      if @diff_coverage&.passed == false
        items << "- [ ] **Diff coverage below threshold** (#{@diff_coverage.diff_coverage_pct}% < #{@diff_coverage.threshold}%)"
        @diff_coverage.files.select { |f| f.uncovered_lines.any? }.each do |f|
          items << "  - #{code_span(one_line(f.path))}: #{count_of(f.uncovered_lines.size, 'uncovered line')}"
        end
      end

      pr = @metrics[:pr_metrics]
      if pr && pr[:related_failures].to_i > 0
        items << "- [ ] **#{pr[:related_failures]} failing test(s) in PR-related files**"
      end

      return nil if items.empty?
      (["## Action Items\n"] + items).join("\n")
    end

    def branch
      GitInfo.branch
    end

    def sha
      GitInfo.sha
    end

    def github_base
      @github_base ||= @config.github_url.to_s.strip.sub(%r{/+\z}, "") # tolerate trailing slashes
    end

    # Blob URL for a repo-relative path at the tested commit, optionally pinned
    # to a line. Same shape as Generator#gh_link. Returns nil when links can't
    # be built so callers degrade to bare text.
    def blob_url(path, line: nil)
      return nil if github_base.empty? || sha.to_s.empty?

      # The URL is pasted between the parentheses of a markdown link, and a file
      # name is as free as a branch name: a ")" in it would end the link and put
      # the rest of the name on the page as markdown. Hence the encoding.
      url = "#{github_base}/blob/#{url_segment(sha)}/#{Text.url_path(path)}"
      line_number = line.to_s[/\A\d+\z/]
      line_number ? "#{url}#L#{line_number}" : url
    end

    # Percent-encodes everything but RFC 3986's unreserved characters.
    def url_segment(text)
      Text.url_segment(text)
    end

    # Per-file anchor on the PR "Files changed" tab: `diff-` + SHA256(new path).
    # Needs the PR number; without it, fall back to the blob view at the tested
    # SHA. If the anchor ever fails to match (e.g. a renamed file), GitHub just
    # lands on /pull/N/files rather than 404ing.
    def diff_url(path)
      return blob_url(path) if github_base.empty? || pr_number.nil?

      "#{github_base}/pull/#{pr_number}/files#diff-#{Digest::SHA256.hexdigest(path)}"
    end

    def md_link(text, url)
      url ? "[#{text}](#{url})" : text
    end

    # RSpec file_path keeps a "./" prefix in some sections (failures) and not in
    # others (slowest) — strip it so the blob path resolves cleanly.
    #   "./spec/foo_spec.rb:10" => ["spec/foo_spec.rb", "10"]
    def split_file_line(ref)
      raw = utf8(ref).sub(%r{\A\./}, "")
      (m = raw.match(/\A(.+):(\d+)\z/)) ? [m[1], m[2]] : [raw, nil]
    end

    # Escape characters that would break a GitHub markdown table cell ("|") or a
    # link's bracketed text ("[", "]").
    def md_cell(text)
      text.to_s.gsub(/[|\[\]]/) { |c| "\\#{c}" }
    end

    def pr_number
      @pr_number ||= (@config.github_pr_number || ENV["TEST_REPORT_PR_NUMBER"]).to_s[/\d+/]
    end
  end
end
