# frozen_string_literal: true

require "open3"

module TestReportKit
  # Branch and commit of the code under test, for the report header, summary.json
  # and GitHub links. The single source for Generator, MarkdownExporter and
  # SummaryExporter, which used to carry three slightly different copies.
  #
  # Resolution order
  #   branch: TEST_REPORT_BRANCH, else `git rev-parse --abbrev-ref HEAD`. CI checks
  #           out pull requests as a detached commit, for which git answers the
  #           literal "HEAD"; in that case (or when git has no answer at all)
  #           GITHUB_HEAD_REF and then GITHUB_REF_NAME are used.
  #   sha:    TEST_REPORT_SHA verbatim, else `git rev-parse --short HEAD`.
  #
  # An environment variable that is set but empty counts as not set: GitHub
  # Actions exports GITHUB_HEAD_REF="" on push events, and an expression such as
  # `${{ inputs.branch }}` expands to "" when the input is missing.
  #
  # Only git's answers are memoised (per directory). The environment is read on
  # every call, so setting a variable later in the same process still wins.
  module GitInfo
    DETACHED_HEAD = "HEAD"
    SHORT_SHA_LENGTH = 7

    @git_answers = {}
    @mutex = Mutex.new

    class << self
      # Never nil. "" when nothing is known; "HEAD" for a detached checkout that
      # no environment variable names.
      def branch(dir: nil)
        explicit = env("TEST_REPORT_BRANCH")
        return explicit if explicit

        from_git = git(dir, "rev-parse", "--abbrev-ref", "HEAD")
        return from_git unless from_git.empty? || from_git == DETACHED_HEAD

        env("GITHUB_HEAD_REF") || env("GITHUB_REF_NAME") || from_git
      end

      # The commit to link to. Never nil, "" when unknown. Not shortened beyond
      # what the caller (or git, which picks an unambiguous length) provided, so
      # a blob URL built from it always resolves.
      def sha(dir: nil)
        env("TEST_REPORT_SHA") || git(dir, "rev-parse", "--short", "HEAD")
      end

      # For display only: a 40-character id does not fit a header.
      def short_sha(dir: nil)
        sha(dir: dir)[0, SHORT_SHA_LENGTH]
      end

      # Forgets git's memoised answers (specs, or a long-lived process that moves
      # HEAD between reports).
      def reset!
        @mutex.synchronize { @git_answers.clear }
      end

      private

      def env(name)
        value = utf8(ENV.fetch(name, nil)).strip
        value.empty? ? nil : value
      end

      def git(dir, *args)
        key = [dir ? File.expand_path(dir) : Dir.pwd, args]
        @mutex.synchronize do
          @git_answers.fetch(key) { @git_answers[key] = run_git(dir, args) }
        end
      rescue SystemCallError
        # Dir.pwd raises when the working directory has been removed.
        ""
      end

      # Argv form: nothing reaches a shell. A missing binary, a directory that is
      # not a repository and a repository without commits all yield "".
      def run_git(dir, args)
        options = dir ? { chdir: dir } : {}
        stdout, _stderr, status = Open3.capture3("git", *args, **options)
        status.success? ? utf8(stdout).strip : ""
      rescue SystemCallError, IOError
        ""
      end

      # Process output and ENV values carry the locale's encoding, which is
      # US-ASCII when no locale is set; a branch named `développement` would then
      # raise Encoding::CompatibilityError as soon as it is interpolated into the
      # report. Refs are UTF-8 in practice, so read the bytes as such.
      def utf8(text)
        string = text.to_s
        string = string.dup.force_encoding(Encoding::UTF_8) unless string.encoding == Encoding::UTF_8
        string.valid_encoding? ? string : string.scrub
      end
    end
  end
end
