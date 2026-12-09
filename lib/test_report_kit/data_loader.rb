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

    # test-prof >= 1.7 wraps what a profiler writes in an envelope:
    #   { "profiler" => "factory_prof", "schema_version" => 1, "data" => { ... } }
    # Older versions write the payload itself. Returns the payload either way.
    def self.test_prof_payload(data)
      return data unless data.is_a?(Hash) && data.key?("profiler") && data["data"].is_a?(Hash)

      data["data"]
    end

    def initialize(config: TestReportKit.configuration)
      @config = config
    end

    def load_all
      @simplecov_data    = load_simplecov
      @rspec_data        = load_json(rspec_results_path)
      @factory_prof_data = self.class.test_prof_payload(load_json(factory_prof_path))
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
        command_data["coverage"].each do |reported_path, data|
          filename = local_path(reported_path)
          normalized = normalize_file_coverage(data)
          merged[filename] = merged[filename] ? merge_file_coverage(merged[filename], normalized) : normalized
        end
      end

      add_never_loaded_files(merged, results)
      merged
    end

    # Coverage keys are absolute paths on the machine that ran the tests. Shards can
    # run under different checkout directories (hosted and self-hosted runners in
    # one matrix) and the report can be built under yet another one. A path outside
    # the project root is therefore mapped to the same file inside it, so that one
    # file is one entry whichever machine reported it; otherwise it would be listed
    # once per checkout directory, and again as never loaded.
    #
    # The other machine's root is learned from the first of its paths that has a
    # counterpart here (the longest suffix naming an existing file, directory
    # included) and then applied to every path under it, existing here or not.
    # A path that matches nothing is kept as reported.
    def local_path(reported_path)
      @local_paths ||= {}
      @local_paths[reported_path] ||= compute_local_path(reported_path)
    end

    def compute_local_path(reported_path)
      path = reported_path.to_s
      return path unless path.start_with?("/")
      return path if path == project_root || path.start_with?("#{project_root}/")

      known = foreign_roots.find { |root| path.start_with?("#{root}/") }
      return File.join(project_root, path[(known.size + 1)..]) if known

      segments = path.split("/")
      # From the longest suffix down to "directory/file": a bare file name would
      # match an unrelated file of the same name at the project root.
      (2..(segments.size - 2)).each do |index|
        candidate = File.join(project_root, *segments[index..])
        next unless File.file?(candidate)

        foreign_roots << segments[0...index].join("/")
        return candidate
      end
      path
    end

    def foreign_roots
      @foreign_roots ||= []
    end

    def project_root
      @project_root ||= File.expand_path(@config.project_root.to_s)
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

    # SimpleCov's own rule (Combine::LinesCombiner): hits add up, and a line stays
    # non-executable (nil) unless a side that calls it executable also ran it or
    # both sides call it executable. The nil + 0 case is not a corner: SimpleCov
    # 0.22 lists a file a shard never loaded with 0 on every line that is not
    # blank or a comment, `end` and `else` included, while a shard that did load
    # it has nil there. Counting those as missed turned every such `end` red.
    # Walks the longer array: `zip` would silently drop the tail of the second one.
    def merge_lines(first, second)
      Array.new([first.size, second.size].max) do |index|
        first_hits = first[index]
        second_hits = second[index]
        sum = first_hits.to_i + second_hits.to_i
        next nil if sum.zero? && (first_hits.nil? || second_hits.nil?)

        sum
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
      unreadable = 0
      tracked_file_paths(results).each do |path|
        next if merged.key?(path)

        lines = never_loaded_lines(path)
        if lines
          merged[path] = { "lines" => lines, "branches" => {} }
        else
          unreadable += 1
        end
      end
      return if unreadable.zero?

      # Said out loud: without these files total coverage is higher than it should be.
      warn "TestReportKit: #{unreadable} tracked file#{'s' unless unreadable == 1} that no test loaded " \
           "could not be read here and #{unreadable == 1 ? 'is' : 'are'} left out of coverage"
    end

    def tracked_file_paths(results)
      results.flat_map do |command_data|
        tracked = command_data["tracked_files"]
        tracked.is_a?(Array) ? tracked.select { |path| path.is_a?(String) && !path.empty? } : []
      end.map { |path| local_path(path) }.uniq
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
