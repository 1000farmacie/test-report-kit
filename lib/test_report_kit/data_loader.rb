# frozen_string_literal: true

require "json"

module TestReportKit
  class DataLoader
    # A resultset key is Ruby's `[type, id, start_line, start_col, end_line, end_col]`
    # tuple in its inspect form, e.g. "[:if, 0, 3, 4, 3, 21]". The id is a counter
    # handed out by whatever produced the tuple — Ruby's Coverage while the file
    # ran, or SimpleCov's static analysis of a file it only simulated — so two
    # results can number the same branch differently. Like SimpleCov's combiner,
    # identify it by everything except the id. A key in any other shape is its
    # own identity.
    BRANCH_KEY_RE = /\A\[\s*(:?"?[^,\s]+"?)\s*,\s*-?\d+\s*,\s*(-?\d+)\s*,\s*(-?\d+)\s*,\s*(-?\d+)\s*,\s*(-?\d+)\s*\]\z/

    # A line with nothing on it but whitespace or a comment.
    NOT_CODE_LINE_RE = /\A\s*(?:#|\z)/

    private_constant :BRANCH_KEY_RE, :NOT_CODE_LINE_RE

    attr_reader :simplecov_data, :rspec_data, :factory_prof_data,
                :event_prof_data, :rspec_dissect_data, :git_churn_data,
                :resource_usage_data, :parallel_info_data

    def initialize(config: TestReportKit.configuration)
      @config = config
    end

    def load_all
      @simplecov_data    = load_simplecov
      @rspec_data        = load_json(rspec_results_path)
      @factory_prof_data = load_json(factory_prof_path)
      @event_prof_data   = load_json(event_prof_path)
      @rspec_dissect_data = load_json(rspec_dissect_path)
      @git_churn_data    = load_json(git_churn_path)
      @resource_usage_data = load_json(resource_usage_path)
      @parallel_info_data  = load_json(parallel_info_path)
      self
    end

    private

    def load_simplecov
      path = simplecov_path
      return nil unless File.exist?(path)

      merge_coverage_results(JSON.parse(read_utf8(path)))
    rescue JSON::ParserError => e
      warn "TestReportKit: Failed to parse SimpleCov data: #{e.message}"
      nil
    rescue SystemCallError => e
      warn "TestReportKit: Failed to read SimpleCov data: #{e.message}"
      nil
    end

    def merge_coverage_results(raw)
      return nil unless raw.is_a?(Hash)

      merged = {}
      results = raw.each_value.select { |command_data| command_data.is_a?(Hash) && command_data["coverage"].is_a?(Hash) }

      results.each do |command_data|
        command_data["coverage"].each do |filename, data|
          normalized = normalize_file_coverage(data)
          merged[filename] = merged[filename] ? merge_file_coverage(merged[filename], normalized) : normalized
        end
      end

      add_never_loaded_files(merged, results)
      merged
    end

    # Every count goes through #hit_count here, so a file one result reported and
    # a file merged from several come out in the same shape: Integer or nil per
    # line, an Integer per branch arm.
    def normalize_file_coverage(data)
      lines, branches =
        case data
        when Array then [data, nil]
        when Hash then [data["lines"], data["branches"]]
        end

      {
        "lines" => lines.is_a?(Array) ? lines.map { |hits| hit_count(hits) unless hits.nil? } : [],
        "branches" => branches.is_a?(Hash) ? normalize_branches(branches) : {}
      }
    end

    def normalize_branches(branches)
      branches.transform_values do |arms|
        arms.is_a?(Hash) ? arms.transform_values { |hits| hit_count(hits) } : {}
      end
    end

    # Combines one file's coverage from two SimpleCov command results — in CI, two
    # shards — the way SimpleCov's own combiners do: line and branch hits add up.
    # Both sides have been through #normalize_file_coverage.
    def merge_file_coverage(first, second)
      {
        "lines" => merge_lines(first["lines"], second["lines"]),
        "branches" => merge_branches(first["branches"], second["branches"])
      }
    end

    # nil + nil = nil (not executable), anything else sums with nil as 0, so a line
    # one shard saw as executable-but-unhit stays in the denominator. Walks the
    # longer array: `zip` would silently drop the tail of the second one.
    def merge_lines(first, second)
      Array.new([first.size, second.size].max) do |index|
        first_hits = first[index]
        second_hits = second[index]
        next nil if first_hits.nil? && second_hits.nil?

        (first_hits || 0) + (second_hits || 0)
      end
    end

    # Deep sum: every condition and every arm from either side is kept, and arms
    # present on both sides add up. `Hash#merge` kept only the last shard's counts,
    # so a branch taken in shard A and never in shard B read as never taken.
    #
    # Conditions and arms are matched on their source span rather than on the raw
    # key, because the id inside the key is not stable across processes (see
    # BRANCH_KEY_RE). The first key seen is the one kept.
    def merge_branches(first, second)
      merged = {}

      [first, second].each do |branches|
        branches.each do |condition, arms|
          _key, merged_arms = (merged[branch_identity(condition)] ||= [condition, {}])

          arms.each do |arm, hits|
            slot = (merged_arms[branch_identity(arm)] ||= [arm, 0])
            slot[1] += hits
          end
        end
      end

      merged.each_value.to_h { |condition, arms| [condition, arms.each_value.to_h] }
    end

    # Memoised: the same keys come back once per shard, and matching each of them
    # again is most of the cost of merging a large resultset.
    def branch_identity(key)
      @branch_identities ||= {}
      @branch_identities[key] ||= begin
        match = BRANCH_KEY_RE.match(key.to_s)
        match ? match.captures.join(":") : key
      end
    end

    # Hit counts are external input: tolerate "3", 3.0 and nil rather than raise
    # out of the middle of a merge, or hand a String to code that compares counts
    # with zero.
    def hit_count(value)
      case value
      when Integer then value
      when Float then value.finite? ? value.to_i : 0
      when Numeric, String then value.to_i
      else 0
      end
    end

    # SimpleCov >= 1.0 no longer writes a tracked file that the process never
    # loaded into "coverage". It lists it under "tracked_files" and adds it, all
    # lines unhit, when it builds its own report. Do the same, or a file no shard
    # loaded is missing from the denominator and coverage is overstated. (Older
    # versions write such files into "coverage" themselves and list nothing.)
    #
    # A listed file that cannot be read where this report is built is left out,
    # as it was before. Unlike SimpleCov this neither honours `# :nocov:` — the
    # report does not for loaded files either — nor derives branches for a file
    # nobody ran.
    def add_never_loaded_files(merged, results)
      tracked_file_paths(results).each do |path|
        next if merged.key?(path)

        lines = never_loaded_lines(path)
        merged[path] = { "lines" => lines, "branches" => {} } if lines
      end
    end

    def tracked_file_paths(results)
      results.flat_map do |command_data|
        tracked = command_data["tracked_files"]
        tracked.is_a?(Array) ? tracked.select { |path| path.is_a?(String) && !path.empty? } : []
      end.uniq
    end

    # 0 for each line Ruby would have counted had the file been loaded, nil for
    # the rest; nil when the file is not there to be read. ArgumentError is what
    # a path with a NUL byte or an unknown `~user` raises.
    def never_loaded_lines(tracked_path)
      path = File.expand_path(tracked_path, @config.project_root)
      return nil unless File.file?(path)

      line_stub(path) || classify_source_lines(path)
    rescue SystemCallError, ArgumentError
      nil
    end

    # Ruby's own answer, from compiling the file without running it. nil when the
    # runtime has no such helper or the file does not parse.
    def line_stub(path)
      require "coverage"
      return nil unless Coverage.respond_to?(:line_stub)

      without_warnings { Coverage.line_stub(path) }
    rescue ScriptError, StandardError
      nil
    end

    # What Ruby has to say while compiling someone's source file is not this
    # report's business.
    def without_warnings
      original_verbose = $VERBOSE
      $VERBOSE = nil
      yield
    ensure
      $VERBOSE = original_verbose
    end

    # The fallback SimpleCov itself uses: every line that is not blank or a
    # comment counts as code.
    def classify_source_lines(path)
      read_utf8(path).each_line.map { |line| line.match?(NOT_CODE_LINE_RE) ? nil : 0 }
    end

    def load_json(path)
      return nil unless path && File.exist?(path)

      JSON.parse(read_utf8(path))
    rescue JSON::ParserError => e
      warn "TestReportKit: Failed to parse #{path}: #{e.message}"
      nil
    rescue SystemCallError => e
      warn "TestReportKit: Failed to read #{path}: #{e.message}"
      nil
    end

    # Always UTF-8, never the locale's encoding: with no UTF-8 locale Ruby's
    # default external encoding is US-ASCII, and any non-ASCII text (a test
    # description, a file path) comes back as an invalid string. Invalid bytes
    # are replaced so that one of them does not cost the whole file.
    def read_utf8(path)
      File.read(path, encoding: "BOM|UTF-8").scrub
    end

    # File path helpers

    def simplecov_path
      File.join(@config.project_root, "coverage", ".resultset.json")
    end

    def rspec_results_path
      File.join(@config.output_dir, "rspec_results.json")
    end

    def factory_prof_path
      candidates = [
        File.join(@config.output_dir, "factory_prof.json"),
        File.join(@config.project_root, "tmp", "test_prof", "factory_prof.json"),
        File.join(@config.project_root, "tmp", "test_prof", "test-prof.result.json")
      ]
      found = candidates.find { |p| File.exist?(p) }
      return found if found

      # Glob for timestamped variants
      Dir.glob(File.join(@config.project_root, "tmp", "test_prof", "test-prof.result*.json"))
         .max_by { |f| File.mtime(f) }
    end

    def event_prof_path    = find_prof_file("event_prof")
    def rspec_dissect_path = find_prof_file("rspec_dissect")

    def find_prof_file(name)
      [
        File.join(@config.output_dir, "#{name}.json"),
        File.join(@config.project_root, "tmp", "test_prof", "#{name}.json")
      ].find { |p| File.exist?(p) }
    end

    def git_churn_path
      File.join(@config.output_dir, "git_churn.json")
    end

    def resource_usage_path
      File.join(@config.output_dir, "resource_usage.json")
    end

    def parallel_info_path
      File.join(@config.output_dir, "parallel_info.json")
    end
  end
end
