# frozen_string_literal: true

require "open3"
require "set"
require_relative "text"
require_relative "coverage_pct"

module TestReportKit
  # Computes coverage for lines changed in the current branch against a base ref
  # (`diff_base_branch`, default "main"). The base ref is used ONLY to derive the
  # git diff (which lines changed) — coverage data from main is NEVER fetched or
  # compared. Every run is independent: the percentage reflects only the current
  # RSpec run's SimpleCov data, restricted to lines that appear in the diff.
  #
  # This intentionally provides a "you must test what you change" gate rather
  # than a "your coverage didn't drop vs main" gate. For the latter, persist
  # summary.json from main runs and compare client-side.
  class DiffCoverage
    include Text

    HUNK_HEADER_RE     = /^@@\s+-\d+(?:,\d+)?\s+\+(\d+)(?:,(\d+))?\s+@@/
    DIFF_HEADER_PREFIX = "diff --git "
    DIFF_FILE_RE       = /^diff --git a\/.+ b\/(.+)$/
    RUBY_APP_RE        = /\A(?:app|lib)\/.+\.rb\z/

    # `diff_base_branch` reaches git as an argument, so it is validated before use.
    # Git refname rules permit `;`, `|`, `&` and `$()` — and `${IFS}` sidesteps the
    # ban on spaces — so a base branch taken from ENV, YAML or a CI variable rather
    # than a literal is untrusted input.
    #
    # Argv form is the actual defence: nothing here reaches a shell. This allowlist
    # is the second layer, and also keeps git from reading a ref as an option, hence
    # the restricted first character (`--upload-pack=...` is rejected).
    #
    # Unicode letters are deliberately allowed — `développement` and `主分支` are
    # valid branch names, and rejecting them would silently disable the gate.
    BASE_REF_RE = %r{\A[\p{L}\p{N}_][\p{L}\p{N}._/+-]*\z}

    # How much of git's own error message #unavailable_reason quotes.
    GIT_ERROR_MAX_LENGTH = 200

    # git may print warnings and hints before the line that says why it gave up.
    GIT_FAILURE_LINE_RE = /\A(?:fatal|error):/i
    GIT_NOISE_LINE_RE   = /\A(?:warning|hint):/i

    private_constant :GIT_ERROR_MAX_LENGTH, :GIT_FAILURE_LINE_RE, :GIT_NOISE_LINE_RE

    Result = Struct.new(
      :base_branch, :base_sha, :head_sha,
      :total_changed_lines, :executable_changed_lines,
      :covered_changed_lines, :uncovered_changed_lines,
      :diff_coverage_pct, :threshold, :passed, :files,
      keyword_init: true
    )

    FileCoverage = Struct.new(
      :path, :changed_lines, :covered_lines, :uncovered_lines,
      :non_executable_lines, :diff_coverage_pct, :not_loaded,
      :uncovered_content,
      keyword_init: true
    )

    # Why the last #call could not compute diff coverage: nil when the diff was
    # computed — including an empty diff, or one that touches no app/ or lib/ Ruby
    # file — otherwise a short human-readable String (base branch not found, git
    # diff failed, git missing, invalid branch name).
    #
    # #call returns nil both for "nothing changed" and for "could not tell", and
    # only this tells them apart. A gate that reads nil as "nothing to check" must
    # look here first, or a shallow clone passes it.
    attr_reader :unavailable_reason

    def initialize(coverage_data:, config: TestReportKit.configuration)
      @coverage_data = coverage_data
      @config = config
      @coverage_index = build_coverage_index
      @unavailable_reason = nil
    end

    def call
      @unavailable_reason = nil

      diff_text = run_git_diff
      if diff_text.nil?
        # run_git_diff says why; this covers a nil that arrives without a reason.
        unavailable!("git diff failed") unless @unavailable_reason
        return nil
      end

      # Empty for an empty diff as well as for one with no app/ or lib/ Ruby file.
      changed_files = parse_git_diff(diff_text)
      return nil if changed_files.empty?

      file_results = changed_files.map { |path, lines| analyze_file(path, lines) }

      total_changed     = file_results.sum { |f| f.changed_lines.size }
      total_executable  = file_results.sum { |f| f.covered_lines.size + f.uncovered_lines.size }
      total_covered     = file_results.sum { |f| f.covered_lines.size }
      total_uncovered   = file_results.sum { |f| f.uncovered_lines.size }
      pct = total_executable > 0 ? CoveragePct.of(total_covered, total_executable) : nil

      Result.new(
        base_branch: @config.diff_base_branch,
        base_sha: git_merge_base,
        head_sha: git_head_sha,
        total_changed_lines: total_changed,
        executable_changed_lines: total_executable,
        covered_changed_lines: total_covered,
        uncovered_changed_lines: total_uncovered,
        diff_coverage_pct: pct,
        threshold: @config.diff_coverage_threshold,
        passed: pct.nil? ? nil : pct >= @config.diff_coverage_threshold,
        files: file_results.sort_by { |f| f.diff_coverage_pct || -1 }
      )
    end

    def parse_git_diff(diff_text)
      files = {}
      current_file = nil

      utf8(diff_text).each_line do |line|
        if line.start_with?(DIFF_HEADER_PREFIX)
          # Every header ends the file before it, including one DIFF_FILE_RE cannot
          # read (see #run_git_diff for which). The hunks under such a header then
          # belong to no file, rather than being counted as lines of the previous one.
          candidate = line[DIFF_FILE_RE, 1]
          current_file = candidate&.match?(RUBY_APP_RE) ? candidate : nil
        elsif current_file && (match = line.match(HUNK_HEADER_RE))
          start_line = match[1].to_i
          count = (match[2] || "1").to_i
          next if count == 0 # pure deletion

          files[current_file] ||= []
          (start_line...(start_line + count)).each { |n| files[current_file] << n }
        end
      end

      files.each_value(&:uniq!)
      files
    end

    private

    def analyze_file(relative_path, changed_lines)
      absolute_path = File.join(@config.project_root, relative_path)
      file_coverage = find_coverage(absolute_path)

      covered = []
      uncovered = []
      non_executable = []
      not_loaded = file_coverage.nil?

      changed_lines.each do |line_num|
        if not_loaded
          uncovered << line_num
        else
          line_cov = file_coverage[line_num - 1] # 0-indexed array
          if line_cov.nil?
            non_executable << line_num
          elsif line_cov > 0
            covered << line_num
          else
            uncovered << line_num
          end
        end
      end

      executable = covered.size + uncovered.size
      pct = executable > 0 ? CoveragePct.of(covered.size, executable) : nil

      FileCoverage.new(
        path: relative_path,
        changed_lines: changed_lines,
        covered_lines: covered,
        uncovered_lines: uncovered,
        non_executable_lines: non_executable,
        diff_coverage_pct: pct,
        not_loaded: not_loaded,
        uncovered_content: not_loaded ? [] : build_uncovered_content(relative_path, uncovered)
      )
    end

    def build_uncovered_content(relative_path, uncovered)
      return [] if uncovered.empty?

      source_lines = read_source_lines(File.join(@config.project_root, relative_path))
      return [] if source_lines.empty?

      content = []
      emitted = Set.new

      group_consecutive_lines(uncovered).each_with_index do |group, idx|
        content << { type: :gap } if idx > 0

        # 1 context line before (skip if already emitted)
        ctx_before = group.first - 1
        if ctx_before >= 1 && ctx_before <= source_lines.size && !uncovered.include?(ctx_before) && emitted.add?(ctx_before)
          content << { type: :context, line: ctx_before, content: source_lines[ctx_before - 1] }
        end

        # Uncovered lines
        group.each do |line_num|
          next if line_num < 1 || line_num > source_lines.size
          emitted.add(line_num)
          content << { type: :uncovered, line: line_num, content: source_lines[line_num - 1] }
        end

        # 1 context line after (skip if already emitted)
        ctx_after = group.last + 1
        if ctx_after >= 1 && ctx_after <= source_lines.size && !uncovered.include?(ctx_after) && emitted.add?(ctx_after)
          content << { type: :context, line: ctx_after, content: source_lines[ctx_after - 1] }
        end
      end

      content
    end

    # Always UTF-8 (minus a byte order mark), never the locale's encoding: with no
    # UTF-8 locale Ruby reads files as US-ASCII and the first accented character
    # makes the line unusable. Invalid bytes are replaced rather than raised on.
    def read_source_lines(source_path)
      return [] unless File.file?(source_path)

      File.read(source_path, encoding: "BOM|UTF-8").scrub.lines(chomp: true)
    rescue SystemCallError
      []
    end

    def group_consecutive_lines(lines)
      return [] if lines.empty?
      lines.sort.chunk_while { |a, b| b == a + 1 }.to_a
    end

    def find_coverage(absolute_path)
      relative = utf8(absolute_path).sub(%r{^#{Regexp.escape(utf8(@config.project_root))}/?}, "")
      @coverage_index[absolute_path] || @coverage_index[relative]
    end

    def build_coverage_index
      index = {}
      return index unless @coverage_data

      @coverage_data.each do |path, data|
        lines = data.is_a?(Hash) ? data["lines"] : data
        index[path] = lines
        # Also index by relative path suffix
        relative = utf8(path).sub(%r{^#{Regexp.escape(utf8(@config.project_root))}/?}, "")
        index[relative] = lines
      end
      index
    end

    def run_git_diff
      base = resolve_base_ref
      unless base
        # Already announced if this is the call that resolved (and rejected) the ref.
        unavailable!(@base_ref_failure || "the base branch could not be resolved") unless @unavailable_reason
        return nil
      end

      # The prefixes and --no-ext-diff pin the output to the shape DIFF_FILE_RE
      # expects. A `diff.noprefix`, `diff.mnemonicPrefix` or `diff.external` setting
      # would otherwise yield a diff in which no file is recognised — reported as
      # "no changes", with nothing to say why.
      #
      # core.quotePath=false is there for the same reason. By default git writes a
      # path that has non-ASCII bytes as a quoted, octal-escaped string
      # (`diff --git "a/app/models/caff\303\250.rb" "b/app/models/caff\303\250.rb"`),
      # and quotes one side only when a rename has such a name on one side only;
      # DIFF_FILE_RE matches neither. Unquoted, the header carries the path's own
      # bytes, which #parse_git_diff reads as UTF-8. `-c` on the command line
      # overrides every configuration file.
      #
      # git quotes a path that has a double quote, a backslash or a control
      # character in it whatever the setting. DIFF_FILE_RE does not match those
      # headers, so such a file is left out of diff coverage.
      diff = git_capture("-c", "core.quotePath=false",
                         "diff", "#{base}...HEAD", "--unified=0", "--no-color",
                         "--diff-filter=ACMR", "--find-renames",
                         "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/",
                         "--inter-hunk-context=0")
      unavailable!(git_diff_failure) if diff.nil?
      diff
    end

    # Memoised so a run resolves the base ref once instead of per call site, and so
    # a rejected ref warns once rather than on every caller.
    def resolve_base_ref
      return @resolved_base_ref if defined?(@resolved_base_ref)

      @resolved_base_ref = compute_base_ref
    end

    def compute_base_ref
      # dup before force_encoding: `to_s` returns the config's own String, and the
      # tag must not be mutated in place. A ref arriving as ASCII-8BIT with a high
      # byte would otherwise raise Encoding::CompatibilityError against the Unicode
      # character class, and `call` is unrescued — one bad byte would abort the
      # whole report rather than just skipping diff coverage.
      base = @config.diff_base_branch.to_s.dup.force_encoding("UTF-8")
      unless base.valid_encoding? && base.match?(BASE_REF_RE)
        # Never fail silently here. A rejected ref disables diff coverage, and the
        # dashboard renders that identically to "this branch has no diff" — so
        # without this line a typo'd or exotic branch name looks like a passing gate.
        return base_ref_unavailable!("diff_base_branch #{base.inspect} is not a usable branch name")
      end

      [base, "origin/#{base}"].each do |ref|
        result = git_capture("rev-parse", "--verify", ref).to_s.strip
        return result[0..11] unless result.empty?
      end

      # Same silence, different cause: a shallow or single-branch CI checkout has
      # neither `main` nor `origin/main`, and used to look like "no changes".
      base_ref_unavailable!(
        repository_unusable_reason ||
          "base branch #{base.inspect} was not found locally or as origin/#{base} (shallow or single-branch clone?)"
      )
    end

    # `rev-parse --verify` fails the same way whether the ref is missing or git
    # will not touch the repository at all (a checkout owned by another user, as
    # in a bind-mounted container: "detected dubious ownership"). Asking a
    # question that does not involve the ref tells the two apart, in any
    # language git answers in: nil when git reads the repository fine.
    def repository_unusable_reason
      unusable = git_unusable_reason
      return unusable if unusable
      return nil if git_capture("rev-parse", "--git-dir")

      git_unusable_reason || ["git cannot use this repository", @last_git_error.to_s].reject(&:empty?).join(": ")
    end

    def base_ref_unavailable!(reason)
      @base_ref_failure = reason
      unavailable!(reason)
    end

    def git_diff_failure
      unusable = git_unusable_reason
      return unusable if unusable

      reason = "git diff against base branch #{@config.diff_base_branch.to_s.inspect} failed"
      detail = @last_git_error.to_s
      return reason if detail.empty?

      reason = "#{reason}: #{detail}"
      detail.include?("no merge base") ? "#{reason} (shallow clone?)" : reason
    end

    # A cause that has nothing to do with the ref being asked about.
    def git_unusable_reason
      case @last_git_error
      when :not_installed then "git is not installed or not on PATH"
      when :not_runnable then "git could not be run"
      when /not a git repository/i then "the working directory is not a git repository"
      end
    end

    # Records why diff coverage is unavailable and says so once on stderr. Returns
    # nil so a caller can `return unavailable!(...)`.
    def unavailable!(reason)
      @unavailable_reason = reason
      warn "TestReportKit: #{reason} — skipping diff coverage"
      nil
    end

    def git_merge_base
      base = resolve_base_ref
      return "" unless base

      git_capture("merge-base", base, "HEAD").to_s.strip[0..6].to_s
    end

    def git_head_sha
      git_capture("rev-parse", "--short", "HEAD").to_s.strip
    end

    # Runs git in argv form so arguments are passed to execve directly and are
    # never parsed by a shell. Returns nil on non-zero exit or a missing binary,
    # matching the previous backtick behaviour (callers treat nil as "no git");
    # the line of git's complaint that says why is kept for #unavailable_reason.
    def git_capture(*args)
      stdout, stderr, status = Open3.capture3("git", *args)
      if status.success?
        @last_git_error = nil
        utf8(stdout)
      else
        @last_git_error = git_failure_line(stderr)
        nil
      end
    rescue Errno::ENOENT
      @last_git_error = :not_installed
      nil
    rescue SystemCallError
      @last_git_error = :not_runnable
      nil
    end

    # The `fatal:` or `error:` line when there is one. Failing that (git can be
    # localised), the first line that is not a warning or a hint, then the first
    # line of any kind.
    def git_failure_line(stderr)
      lines = utf8(stderr).each_line.map(&:strip).reject(&:empty?)
      line = lines.find { |candidate| candidate.match?(GIT_FAILURE_LINE_RE) } ||
             lines.find { |candidate| !candidate.match?(GIT_NOISE_LINE_RE) } ||
             lines.first
      line.to_s[0, GIT_ERROR_MAX_LENGTH]
    end
  end
end
