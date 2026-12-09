# frozen_string_literal: true

require "erb"
require "json"
require "set"
require "fileutils"
require "strscan"
require_relative "git_info"
require_relative "text"

module TestReportKit
  class Generator
    include Text

    TEMPLATE_DIR = File.expand_path("templates", __dir__)

    # What must not appear as written inside the <script type="text/plain"> that
    # carries report.md (see #embedded_markdown): a script closer or a comment
    # opener, with any backslashes an earlier escape put after the "<".
    # Letter case is spelled out rather than left to /i: Ruby's /i also matches
    # "ſ" (U+017F) for "s", which neither the HTML parser nor the JavaScript
    # regexp that undoes the escape does.
    EMBEDDED_MARKDOWN_BREAKOUT_RE = %r{<(\\*(?:/[sS][cC][rR][iI][pP][tT]|!--))}

    # diff_unavailable_reason: why there is no diff coverage result (nil when there
    # is nothing to explain). Untrusted text: it can quote a branch name and git's
    # stderr.
    def initialize(metrics:, diff_coverage:, data_loader:, config: TestReportKit.configuration, markdown_content: nil,
                   diff_unavailable_reason: nil)
      @metrics                 = metrics
      @diff_coverage           = diff_coverage
      @data_loader             = data_loader
      @config                  = config
      @markdown_content        = markdown_content
      @diff_unavailable_reason = diff_unavailable_reason
    end

    def generate
      html = render_template("dashboard")
      output_path = File.join(@config.output_dir, "index.html")
      FileUtils.mkdir_p(@config.output_dir)
      File.write(output_path, html, encoding: "UTF-8")
      output_path
    end

    private

    # The look-back window the churn counts were taken over: what the run that
    # counted them recorded, which a later `generate` with another setting does
    # not change.
    def churn_window_days
      churn = @data_loader.respond_to?(:git_churn_data) ? @data_loader.git_churn_data : nil
      recorded = churn.is_a?(Hash) ? churn["days"] : nil
      recorded.is_a?(Integer) && recorded.positive? ? recorded : @config.churn_days
    end

    # Templates are read as UTF-8 explicitly. ERB compiles its source in the
    # encoding of the template string, and File.read without an encoding returns
    # the locale's -- US-ASCII when LANG is unset, as in many CI containers and
    # cron jobs -- which made every template with a "—" or "·" a SyntaxError
    # ("invalid multibyte char (US-ASCII)").
    def render_template(name)
      path = File.join(TEMPLATE_DIR, "#{name}.html.erb")
      template = File.read(path, encoding: "UTF-8")
      ERB.new(template, trim_mode: "-").result(binding)
    end

    def render_partial(name)
      path = File.join(TEMPLATE_DIR, "_#{name}.html.erb")
      template = File.read(path, encoding: "UTF-8")
      ERB.new(template, trim_mode: "-").result(binding)
    end

    # ── Data accessors for templates ──

    def project_name
      @config.resolved_project_name
    end

    def timestamp
      Time.now.strftime("%b %d, %Y · %H:%M %Z").downcase
    end

    def branch
      GitInfo.branch
    end

    # The commit links point at. Deliberately not shortened here: cutting git's
    # own abbreviation (longer than 7 characters in a large repository) can make
    # it ambiguous, and GitHub then answers 404.
    def sha
      GitInfo.sha
    end

    # For the header only.
    def short_sha
      GitInfo.short_sha
    end

    def overall_coverage
      @metrics[:overall_coverage]
    end

    def file_coverage
      @metrics[:file_coverage] || []
    end

    def rspec_summary
      @metrics[:rspec_summary]
    end

    def slowest_tests
      @metrics[:slowest_tests] || []
    end

    def failed_tests
      @metrics[:failed_tests] || []
    end

    def test_time_distribution
      @metrics[:test_time_distribution]
    end

    def time_by_file
      @metrics[:time_by_file] || []
    end

    def build_test_source(file_path, line_number, max_lines: 30)
      path = file_path.to_s.sub(%r{^\./}, "")
      all_lines = read_source_lines(project_path(path))
      return nil unless all_lines

      start = [line_number.to_i - 1, 0].max
      first_line = all_lines[start]
      return nil unless first_line

      indent = first_line[/\A\s*/].length
      result = []

      all_lines[start..].each_with_index do |line, i|
        if i > 0 && line.strip == "end" && line[/\A\s*/].length <= indent
          result << { line: start + i + 1, content: line }
          break
        end
        result << { line: start + i + 1, content: line }
        break if result.size >= max_lines
      end

      result
    end

    def factory_health
      @metrics[:factory_health]
    end

    def insights
      @metrics[:insights] || {}
    end

    def diff_cov
      @diff_coverage
    end

    # The verdict of the diff coverage gate: :pass, :fail, or nil when there is
    # none -- no diff at all, or a diff that changes no executable line (`passed`
    # is nil then). Templates must branch on this, never on the truthiness of
    # `passed`: nil is "not applicable", not a failure and not a success.
    def diff_gate
      case @diff_coverage&.passed
      when true then :pass
      when false then :fail
      end
    end

    # Why diff coverage is missing; nil when there is a result or no reason was
    # given. "Not computed" is not a verdict either: it keeps the neutral colour
    # of diff_gate_color. Not escaped -- templates wrap it in h().
    def diff_unavailable_reason
      return nil if @diff_coverage

      reason = utf8(@diff_unavailable_reason).strip
      reason.empty? ? nil : reason
    end

    def diff_gate_color
      case diff_gate
      when :pass then "var(--green)"
      when :fail then "var(--red)"
      else "var(--text-muted)"
      end
    end

    # ── PR scope helpers (used by dashboard's PR-only filter) ──
    #
    # When diff coverage is available, has_pr? is true and the dashboard
    # adds a top-level toggle (default: PR only) that filters every
    # file-listing table to rows whose path matches a PR-changed file
    # (or, for spec-file rows, whose source equivalent is in the PR).

    def pr_files_set
      @pr_files_set ||= @diff_coverage ? Set.new(@diff_coverage.files.map { |f| utf8(f.path) }) : nil
    end

    def pr_spec_files_set
      @pr_spec_files_set ||= begin
        paths = @metrics.dig(:pr_metrics, :pr_spec_paths)
        paths ? Set.new(paths) : nil
      end
    end

    def pr_metrics
      @metrics[:pr_metrics]
    end

    def has_pr?
      pr_files_set && !pr_files_set.empty?
    end

    def in_pr?(path)
      return false unless pr_files_set
      pr_files_set.include?(path.to_s)
    end

    def in_pr_spec?(spec_file)
      return false unless pr_spec_files_set
      normalized = spec_file.to_s.sub(%r{^\./}, "").split(":").first
      pr_spec_files_set.include?(normalized)
    end

    def rspec_dissect_data
      @data_loader.rspec_dissect_data
    end

    def event_prof_data
      @data_loader.event_prof_data
    end

    # ── Formatting helpers ──

    def coverage_color(pct)
      return "var(--text-muted)" unless pct
      if pct >= 80 then "var(--green)"
      elsif pct >= 60 then "var(--yellow)"
      else "var(--red)"
      end
    end

    def risk_color(score)
      if score >= 500 then "var(--red)"
      elsif score >= 200 then "var(--yellow)"
      else "var(--green)"
      end
    end

    def risk_bg(score)
      if score >= 500 then "var(--red-dim)"
      elsif score >= 200 then "var(--yellow-dim)"
      else "var(--green-dim)"
      end
    end

    def severity_color(severity)
      case severity
      when "critical" then "var(--red)"
      when "high" then "var(--orange)"
      when "medium" then "var(--yellow)"
      else "var(--text-muted)"
      end
    end

    GH_ICON_SVG = '<svg width="14" height="14" viewBox="0 0 16 16" fill="currentColor" style="vertical-align: -2px;"><path d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.013 8.013 0 0016 8c0-4.42-3.58-8-8-8z"/></svg>'

    # github_url without trailing slashes; "" when not configured.
    def github_base
      @github_base ||= @config.github_url.to_s.strip.sub(%r{/+\z}, "")
    end

    # A link needs both the repository URL and a commit to pin it to.
    def github_links?
      !github_base.empty? && !sha.empty?
    end

    # Blob URL for a repo-relative path at the tested commit, optionally pinned to
    # a line. nil when a link cannot be built (no github_url, unknown commit), so
    # callers render plain text. Same rules as MarkdownExporter#blob_url: every
    # GitHub link in the dashboard goes through here.
    def blob_url(path, line: nil)
      return nil unless github_links?

      # Encoded per segment: a "#" or "?" in a file name would otherwise start
      # the fragment or the query, and the link would open another path.
      url = "#{github_base}/blob/#{Text.url_path(sha)}/#{Text.url_path(utf8(path).sub(%r{\A\./}, ''))}"
      line ? "#{url}#L#{line}" : url
    end

    def gh_link(path, line: nil)
      url = blob_url(path, line: line)
      return "" unless url

      %( <a href="#{h(url)}" target="_blank" rel="noopener" title="Open on GitHub" class="gh-icon">#{GH_ICON_SVG}</a>)
    end

    def file_link(path, line: nil)
      "#{h(path)}#{gh_link(path, line: line)}"
    end

    def factory_file_link(name)
      n = name.to_s
      plural = if n.end_with?("y") && !n.end_with?("ey", "ay", "oy", "uy")
                 n.sub(/y$/, "ies")
               elsif n.end_with?("s", "x", "ch", "sh")
                 "#{n}es"
               else
                 "#{n}s"
               end
      gh_link("spec/factories/#{plural}.rb")
    end

    def resource_usage
      data = @data_loader.respond_to?(:resource_usage_data) ? @data_loader.resource_usage_data : nil
      data.is_a?(Hash) ? data : nil
    end

    def parallel_info
      @data_loader.respond_to?(:parallel_info_data) ? @data_loader.parallel_info_data : nil
    end

    def markdown_content
      @markdown_content
    end

    def embedded_markdown
      return "" unless @markdown_content

      # The markdown sits in a <script type="text/plain">, and two things in it can
      # end that element or keep it from ending:
      #
      # - "</script" in any case, followed by ">", "/", a space, a tab or a line
      #   break, closes it and turns the rest of the report into live markup.
      # - "<!--" switches the HTML tokenizer to its "escaped" script states, where
      #   a later "<script" makes it skip the real closing tag -- the element then
      #   runs on and swallows the dashboard's own script.
      #
      # report.md embeds uncovered source lines verbatim, so both are reachable
      # from ordinary repository content. A backslash after the "<" defuses them;
      # one that was already there gets a second, so the page can take exactly one
      # away again (see the download handler in dashboard.html.erb) and the file
      # the user saves is report.md byte for byte.
      #
      # script_safe_json is not usable here -- this block is text/plain, so a
      # \\u003c escape would appear literally in the markdown the user copies.
      #
      # utf8() first: gsub raises ArgumentError on a string that is not valid
      # UTF-8, and that used to abort the whole report (no index.html, no
      # summary.json) over one stray byte in the markdown.
      utf8(@markdown_content).gsub(EMBEDDED_MARKDOWN_BREAKOUT_RE) { "<\\#{Regexp.last_match(1)}" }
    end

    # JSON destined for a <script> block must not be able to close the element.
    # `to_json` leaves `<` and `/` untouched, so any string that reaches one of
    # these blocks can emit a literal `</script>` and turn the rest of the document
    # into live markup — no quote character required. That matters most for
    # `coverage_file_data_json`, which embeds the full source of every uncovered
    # file, i.e. arbitrary repository content.
    #
    # Escaping `<` and `>` as \\u003c / \\u003e keeps the payload valid JSON that
    # JSON.parse returns byte-identical, so no consumer needs to change.
    #
    # to_json raises on a string that is not valid UTF-8, and one such string
    # would cost the whole dashboard. Sanitising is a second pass taken only then:
    # the coverage payload holds every line of every uncovered file, and walking
    # it on every run would double the time spent here.
    def script_safe_json(value)
      json = begin
        value.to_json
      rescue JSON::GeneratorError, EncodingError
        json_safe(value).to_json
      end
      json.gsub("<", '\\u003c').gsub(">", '\\u003e')
    end

    # `value` with every string -- hash keys included -- as valid UTF-8.
    def json_safe(value)
      case value
      when String, Symbol then utf8(value)
      when Hash then value.to_h { |key, item| [json_safe(key), json_safe(item)] }
      when Array then value.map { |item| json_safe(item) }
      else value
      end
    end

    # "—" for nil and for NaN or infinity, which #floor and #round refuse
    # (FloatDomainError).
    def format_duration_val(seconds)
      return "—" unless seconds
      s = seconds.to_f
      return "—" unless s.finite?

      # Each branch is chosen on the rounded value it would print, so 119.6s is
      # "2m 0s" and not "1m 60s", and 0.9996s is "1.0s" and not "1000ms".
      if s.round(1) >= 60
        whole = s.round
        "#{whole / 60}m #{whole % 60}s"
      elsif (s * 1000).round >= 1000
        "#{s.round(1)}s"
      else
        "#{(s * 1000).round}ms"
      end
    end

    # `part` as a whole percentage of `whole`, 0..100, for the width of a bar.
    # 0 when there is nothing to take a share of: 0.0 / 0.0 is NaN, NaN#round
    # raises FloatDomainError, and one such bar would cost the whole dashboard.
    def bar_pct(part, whole)
      ratio = Float(part, exception: false).to_f / Float(whole, exception: false).to_f
      ratio.finite? ? (ratio * 100).round.clamp(0, 100) : 0
    end

    # A FactoryProf time for display. Numbers are seconds (the per-factory times,
    # and the total as test-prof 1.7 writes it); strings are already formatted by
    # whoever wrote them ("00:45.230", "45.23s"). Not escaped.
    def format_factory_time(value)
      value.is_a?(Numeric) ? "#{value.round(1)}s" : utf8(value)
    end

    # Templates print the result as is, and the counts come from JSON artifacts:
    # anything that is not a number is escaped instead of grouped.
    def format_number(n)
      return "—" if n.nil?
      return h(n) unless n.is_a?(Numeric)

      n.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
    end

    # nil means "not collected" (e.g. branch coverage when SimpleCov ran without
    # it), which is not the same as 0%.
    def format_pct(value)
      value.is_a?(Numeric) ? "#{value}%" : "—"
    end

    # Peak RSS in MB; "—" when it could not be measured. A process cannot have a
    # peak of 0 MB, so non-positive values are treated as "not measured" too.
    def format_memory_mb(value)
      value.is_a?(Numeric) && value.positive? ? "#{value} MB" : "—"
    end

    def h(text)
      ERB::Util.html_escape(utf8(text))
    end

    # Absolute path of a repo-relative one. Both halves are read as UTF-8 first:
    # project_root defaults to Dir.pwd, which is tagged ASCII-8BIT when no locale
    # is set, and File.join raises Encoding::CompatibilityError when that and a
    # UTF-8 relative path each contain a non-ASCII character.
    def project_path(relative_path)
      File.join(utf8(@config.project_root), utf8(relative_path))
    end

    # Lines of a source file, without line endings, as valid UTF-8; nil when the
    # path is not a readable file. The encoding is explicit because the default
    # follows the locale (US-ASCII when LANG is unset), and the result is
    # scrubbed because repositories do contain Latin-1 and binary-ish files --
    # one invalid byte would otherwise raise in the highlighter or in to_json.
    def read_source_lines(abs_path)
      return nil unless File.file?(abs_path)

      utf8(File.read(abs_path, encoding: "UTF-8")).lines(chomp: true)
    rescue SystemCallError, IOError
      nil
    end

    def highlight_ruby(code)
      return "" if code.nil? || code.empty?

      code = utf8(code)
      result = +""
      scanner = StringScanner.new(code)
      until scanner.eos?
        if scanner.scan(/#.*$/)
          result << %(<span style="color: var(--text-muted);">#{h(scanner.matched)}</span>)
        elsif scanner.scan(/"[^"]*"|'[^']*'/)
          result << %(<span style="color: #98c379;">#{h(scanner.matched)}</span>)
        elsif scanner.scan(/:[a-zA-Z_]\w*/)
          result << %(<span style="color: #98c379;">#{h(scanner.matched)}</span>)
        elsif scanner.scan(/\b(?:def|end|if|else|elsif|unless|do|class|module|raise|return|next|begin|rescue|ensure|yield|nil|true|false|self)\b/)
          result << %(<span style="color: #c678dd;">#{h(scanner.matched)}</span>)
        elsif scanner.scan(/\b[A-Z][a-zA-Z0-9]*(?:::[A-Z][a-zA-Z0-9]*)*\b/)
          result << %(<span style="color: var(--cyan);">#{h(scanner.matched)}</span>)
        else
          result << h(scanner.scan(/./m))
        end
      end
      result
    end

    def build_file_line_data(relative_path)
      lines_array = resolve_simplecov_lines(relative_path)
      return nil unless lines_array

      source_lines = read_source_lines(project_path(relative_path))
      return nil unless source_lines

      source_lines.each_with_index.map do |content, idx|
        { line: idx + 1, executed: lines_array[idx], content: content }
      end
    end

    def json_data
      script_safe_json({
        # Struct#to_h is shallow, and plain `json` writes a struct left inside as
        # its #inspect string (ActiveSupport, under the rake tasks, does not).
        diff_coverage: @diff_coverage && @diff_coverage.to_h.merge(files: Array(@diff_coverage.files).map(&:to_h)),
        file_coverage: file_coverage,
        factory_health: factory_health,
        insights: insights
      })
    end

    def coverage_file_data_json
      return "{}" unless @data_loader.simplecov_data

      result = {}
      file_coverage.each do |f|
        next if f[:coverage_pct] >= 100

        line_data = resolve_simplecov_lines(f[:path])
        next unless line_data

        source_lines = read_source_lines(project_path(f[:path]))
        next unless source_lines

        result[f[:path]] = { lines: source_lines, cov: line_data }
      end

      script_safe_json(result)
    end

    def coverage_config_json
      # github_url is nil unless a link can actually be built, so the viewer's
      # `if (covConfig.github_url)` check covers both a missing URL and an
      # unknown commit.
      script_safe_json({ github_url: (github_base if github_links?), sha: sha })
    end

    # How the test run ended (see MetricsCalculator#test_run). Metrics built
    # without it (an older caller) fall back to the failure count alone.
    def test_run
      @metrics[:test_run] || begin
        failures = rspec_summary ? rspec_summary[:failure_count].to_i : 0
        { status: failures.positive? ? :failed : :passed, detail: nil, finished: true, messages: [] }
      end
    end

    def all_passing?
      test_run[:status] == :passed
    end

    TEST_RUN_BADGES = {
      passed: ["badge-pass", "all passing"],
      failed: ["badge-fail", "failures detected"],
      errored: ["badge-fail", "run did not finish"],
      unknown: ["badge-unknown", "no test results"]
    }.freeze

    # [css class, label] for the header badge.
    def test_run_badge
      return ["badge-fail", "exited with an error"] if test_run[:status] == :errored && test_run[:finished]

      TEST_RUN_BADGES.fetch(test_run[:status], TEST_RUN_BADGES[:unknown])
    end

    private

    def resolve_simplecov_lines(relative_path)
      simplecov = @data_loader.simplecov_data
      return nil unless simplecov

      cov_data = simplecov[project_path(relative_path)]

      unless cov_data
        simplecov.each do |path, data|
          if path.end_with?("/#{relative_path}")
            cov_data = data
            break
          end
        end
      end
      return nil unless cov_data

      cov_data.is_a?(Hash) ? cov_data["lines"] : cov_data
    end
  end
end
