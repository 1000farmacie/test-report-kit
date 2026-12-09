# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "data_loader"

module TestReportKit
  class ParallelMerger
    # test-prof prints durations as "MM:SS.mmm" (minutes are not capped at 59);
    # FactoryProf fixtures and this merger's own output also use "12.5s".
    DURATION_CLOCK_RE   = /\A\d+(?::\d+)*(?:\.\d+)?\z/
    DURATION_SECONDS_RE = /\A(\d+(?:\.\d+)?)\s*s?\z/

    # The parts an RSpecDissect suite row splits its total time into.
    DISSECT_PARTS = %w[before let example].freeze

    private_constant :DURATION_CLOCK_RE, :DURATION_SECONDS_RE, :DISSECT_PARTS

    def initialize(artifact_dirs:, config: TestReportKit.configuration)
      @dirs = artifact_dirs
      @config = config
    end

    def merge!
      FileUtils.mkdir_p(@config.output_dir)
      FileUtils.mkdir_p(simplecov_dir)

      merge_simplecov
      merge_rspec_results
      merge_factory_prof
      merge_event_prof
      merge_rspec_dissect
      merge_resource_usage
      copy_first("git_churn.json")
      save_parallel_info

      puts "TestReportKit: Merged #{@dirs.size} parallel nodes → #{@config.output_dir}"
    end

    private

    def collect(filename, subdirs: nil)
      search_dirs = subdirs || ["", "tmp/test_report"]
      @dirs.filter_map do |dir|
        found = search_dirs.map { |sub| File.join(dir, sub, filename) }.find { |p| File.exist?(p) }
        found
      end
    end

    # The name of the node an artifact directory, or a file found in it, belongs
    # to. One function for both: the nodes that reported are named from their
    # files and the nodes expected from the directories given, and a difference
    # between the two reads as a node that left no results. `<shard>/tmp/test_report`
    # names the shard, so does `<shard>` and so does `<shard>/`.
    def node_name(path)
      shard = path.to_s.sub(%r{/+\z}, "").sub(%r{(?<=[^/])/+tmp/+test_report\z}, "")
      File.basename(shard).sub(/^test-results-/, "node-")
    end

    # ── SimpleCov ──

    def merge_simplecov
      files = collect(".resultset.json", subdirs: ["coverage"])
      return if files.empty?

      merged = {}
      files.each_with_index do |f, i|
        data = read_json(f)
        next unless data

        data.each do |command, result|
          key = "#{command}-node#{i}"
          merged[key] = result
        end
      end

      File.write(File.join(simplecov_dir, ".resultset.json"), JSON.pretty_generate(merged))
    end

    def simplecov_dir
      File.join(@config.project_root, "coverage")
    end

    # ── RSpec Results ──

    def merge_rspec_results
      files = collect("rspec_results.json")
      return if files.empty?

      all_examples = []
      messages = []
      total_duration = total_examples = total_failures = total_pending = total_errors = 0

      reporting_nodes = []

      files.each do |f|
        data = read_json(f)
        next unless data

        node = node_name(File.dirname(f))
        reporting_nodes << node

        hashes(data["examples"]).each do |e|
          e["_node"] = node
          all_examples << e
        end

        s = data["summary"].is_a?(Hash) ? data["summary"] : {}
        total_duration += s["duration"].to_f
        total_examples += s["example_count"].to_i
        total_failures += s["failure_count"].to_i
        total_pending  += s["pending_count"].to_i
        # Errors raised while spec files load: RSpec runs no example of that
        # node and says why in "messages". Dropping them made a broken shard
        # look like a small, green one.
        total_errors += s["errors_outside_of_examples_count"].to_i
        # RSpec starts these with a blank line; the node name belongs on the first line of text.
        messages.concat(Array(data["messages"]).grep(String).map { |message| "[#{node}] #{message.lstrip}" })
      end

      merged = {
        "version" => "merged",
        "examples" => all_examples,
        "summary" => {
          "duration" => total_duration.round(3),
          "example_count" => total_examples,
          "failure_count" => total_failures,
          "pending_count" => total_pending,
          "errors_outside_of_examples_count" => total_errors
        }
      }
      merged["messages"] = messages if messages.any?
      # Nodes whose results are missing, empty or unreadable (a killed process, a
      # crash before RSpec started). Their examples are simply absent from the
      # totals above, which would otherwise read as a smaller, complete run.
      silent_nodes = @dirs.map { |dir| node_name(dir) }.uniq - reporting_nodes
      merged["_nodes_without_results"] = silent_nodes.sort if silent_nodes.any?
      write_merged("rspec_results.json", merged)
    end

    # ── FactoryProf ──

    def merge_factory_prof
      payloads = factory_prof_files.filter_map { |f| read_json(f) }
                                   .map { |data| DataLoader.test_prof_payload(data) }
      return if payloads.empty?

      total_count = total_top_level = 0
      total_time = 0.0
      stats_by_name = Hash.new { |h, k| h[k] = { total_count: 0, top_level_count: 0, total_time: 0.0, top_level_time: 0.0 } }

      payloads.each do |data|
        total_count += data["total_count"].to_i
        total_top_level += data["total_top_level_count"].to_i
        total_time += parse_duration(data["total_time"]) || 0.0

        hashes(data["stats"]).each do |s|
          entry = stats_by_name[s["name"]]
          entry[:total_count] += s["total_count"].to_i
          entry[:top_level_count] += s["top_level_count"].to_i
          entry[:total_time] += s["total_time"].to_f
          entry[:top_level_time] += (s["top_level_time"] || 0).to_f
        end
      end

      # Most-created first, the order test-prof writes each node's own file in and
      # the order the "Factory Usage Ranking" table shows as-is.
      stats = stats_by_name.map { |name, s| { "name" => name }.merge(s.transform_keys(&:to_s)) }
      stats = stats.sort_by.with_index { |s, index| [-s["total_count"], index] }

      merged = {
        "total_count" => total_count,
        "total_top_level_count" => total_top_level,
        # Seconds with an "s" suffix: the form MetricsCalculator#parse_factory_time
        # reads, whichever form the nodes used.
        "total_time" => "#{total_time.round(2)}s",
        "total_uniq_factories" => stats.size,
        "stats" => stats
      }
      write_merged("factory_prof.json", merged)
    end

    # One file per node. Runner copies tmp/test_prof/test-prof.result.json to
    # factory_prof.json, so a node that uploaded both directories carries the same
    # numbers twice; the raw file is only a fallback.
    def factory_prof_files
      candidates = [
        "factory_prof.json",
        File.join("tmp/test_report", "factory_prof.json"),
        File.join("tmp/test_prof", "test-prof.result.json")
      ]
      @dirs.filter_map do |dir|
        candidates.map { |relative| File.join(dir, relative) }.find { |p| File.exist?(p) }
      end
    end

    # ── EventProf ──

    def merge_event_prof
      payloads = collect("event_prof.json").filter_map { |f| read_json(f) }
      return if payloads.empty?

      suites_by_loc = {}
      payloads.each do |data|
        hashes(data["suites"]).each do |s|
          loc = s["location"]
          suites_by_loc[loc] = suites_by_loc[loc] ? combine_event_suites(suites_by_loc[loc], s) : s.dup
        end
      end

      total_time = sum_durations(payloads.map { |data| data["total_time"] })
      total_run_time = sum_durations(payloads.map { |data| data["total_run_time"] })

      merged = {
        "event" => payloads.filter_map { |data| data["event"] }.first,
        "total_time" => format_clock(total_time),
        "total_run_time" => format_clock(total_run_time),
        "total_percentage" => percentage(total_time, total_run_time, 2),
        "total_events" => payloads.sum { |data| data["total_events"].to_i },
        # Each node lists its own slowest suites; rank the union the same way.
        "suites" => suites_by_loc.values.sort_by.with_index { |s, index| [-(parse_duration(s["time"]) || 0.0), index] }
      }
      write_merged("event_prof.json", merged)
    end

    # The same suite on two nodes (a spec file split across shards): counts and
    # times add up, and the share of run time is recomputed from the sums.
    def combine_event_suites(first, second)
      merged = first.dup
      merged["event_count"] = first["event_count"].to_i + second["event_count"].to_i
      merged["example_count"] = first["example_count"].to_i + second["example_count"].to_i

      time = sum_durations([first["time"], second["time"]])
      run_time = sum_durations([first["run_time"], second["run_time"]])
      merged["time"] = format_clock(time) if time
      merged["run_time"] = format_clock(run_time) if run_time

      pct = percentage(time, run_time, 2)
      merged["percentage"] = pct if pct
      merged
    end

    # ── RSpecDissect ──

    def merge_rspec_dissect
      payloads = collect("rspec_dissect.json").filter_map { |f| read_json(f) }
      return if payloads.empty?

      suites_by_loc = {}
      payloads.each do |data|
        hashes(data["suites"]).each do |s|
          loc = s["location"]
          suites_by_loc[loc] = suites_by_loc[loc] ? combine_dissect_suites(suites_by_loc[loc], s) : s.dup
        end
      end

      merged = {
        "total_time" => format_clock(sum_durations(payloads.map { |data| data["total_time"] })),
        "suites" => suites_by_loc.values
      }
      write_merged("rspec_dissect.json", merged)
    end

    # The same suite on two nodes: times and example counts add up, and each
    # part's share is recomputed against the summed total.
    def combine_dissect_suites(first, second)
      merged = first.dup
      merged["example_count"] = first["example_count"].to_i + second["example_count"].to_i

      total = sum_durations([first["total_time"], second["total_time"]])
      merged["total_time"] = format_clock(total) if total

      DISSECT_PARTS.each do |part|
        time = sum_durations([first["#{part}_time"], second["#{part}_time"]])
        next unless time

        merged["#{part}_time"] = format_clock(time)
        pct = percentage(time, total, 1)
        merged["#{part}_pct"] = pct if pct
      end
      merged
    end

    # ── Resource Usage ──

    def merge_resource_usage
      files = collect("resource_usage.json")
      return if files.empty?

      peak_memory_values = []
      total_cpu_user = total_cpu_sys = 0.0
      @node_exits = {}
      # node => how many examples it set out to run, for the nodes that say.
      expected_examples = {}

      files.each do |f|
        data = read_json(f)
        next unless data

        exit_code = data["rspec_exit_code"]
        if exit_code.is_a?(Integer)
          node = node_name(File.dirname(f))
          @node_exits[node] = { "exit_code" => exit_code, "signal" => data["rspec_signal"].is_a?(String) ? data["rspec_signal"] : nil }
        end
        expected = data["rspec_expected_examples"]
        expected_examples[node_name(File.dirname(f))] = expected if expected.is_a?(Integer)
        peak_memory_values << data["peak_memory_mb"] if data["peak_memory_mb"].is_a?(Numeric)
        total_cpu_user += data["cpu_user_seconds"].to_f
        total_cpu_sys += data["cpu_system_seconds"].to_f
      end

      merged = {
        # nil when no node could sample its memory: unknown, not zero.
        "peak_memory_mb" => peak_memory_values.max,
        "cpu_user_seconds" => total_cpu_user.round(1),
        "cpu_system_seconds" => total_cpu_sys.round(1)
      }.merge(merged_exit_status)
      merged["rspec_expected_examples_by_node"] = expected_examples.sort.to_h unless expected_examples.empty?
      write_merged("resource_usage.json", merged)
    end

    # How the merged run ended: the worst exit code of any node, the signal that
    # killed one (if any did), and which nodes did not exit 0. Empty when no node
    # recorded its exit (artifacts written by an older version).
    def merged_exit_status
      return {} if @node_exits.empty?

      failed = @node_exits.reject { |_node, exit| exit["exit_code"].zero? }
      killed = failed.select { |_node, exit| exit["signal"] }
      # The signal and the exit code are read together ("killed by SIGKILL, exit
      # code 137"), so they come from the same node: the first killed one by name.
      # The nodes named with it are the ones that signal killed; a node another
      # signal killed is still among the failed ones.
      first_killed = killed.min_by { |node, _exit| node }&.last
      same_signal = killed.select { |_node, exit| exit["signal"] == first_killed["signal"] } if first_killed
      {
        "rspec_exit_code" => first_killed ? first_killed["exit_code"] : @node_exits.values.map { |exit| exit["exit_code"] }.max,
        "rspec_signal" => first_killed && first_killed["signal"],
        "rspec_failed_nodes" => failed.keys.sort,
        "rspec_killed_nodes" => (same_signal || {}).keys.sort
      }
    end

    # ── Parallel Info ──

    def save_parallel_info
      rspec_path = File.join(@config.output_dir, "rspec_results.json")
      return unless File.exist?(rspec_path)

      data = read_json(rspec_path)
      return unless data

      examples = hashes(data["examples"])
      nodes = examples.group_by { |e| e["_node"] || "unknown" }
      # A node that ran no example (killed, or its spec files failed to load)
      # is still a node: leaving it out made a merge of two shards read "1 node".
      @dirs.each { |dir| nodes[node_name(dir)] ||= [] }
      node_exits = @node_exits || {}

      node_stats = nodes.map do |node, exs|
        duration = exs.sum { |e| e["run_time"].to_f }
        failures = exs.count { |e| e["status"] == "failed" }
        slowest = exs.max_by { |e| e["run_time"].to_f }
        {
          "node" => node,
          "examples" => exs.size,
          "duration" => duration.round(3),
          "failures" => failures,
          "slowest_test" => slowest&.dig("full_description")&.to_s&.[](0..60),
          "slowest_duration" => slowest&.dig("run_time")&.round(3),
          "exit_code" => node_exits.dig(node, "exit_code"),
          "signal" => node_exits.dig(node, "signal")
        }
      end.sort_by { |n| n["node"] }

      durations = node_stats.map { |n| n["duration"] }
      # The average the nodes are compared with counts the ones that ran: a node
      # that ran nothing would pull it down and get every healthy node flagged.
      ran = node_stats.reject { |n| n["examples"].zero? }.map { |n| n["duration"] }
      avg = ran.sum / ran.size if ran.any?
      max_dur = durations.max || 0
      wall_clock = max_dur # parallel wall clock = slowest node

      info = {
        "node_count" => node_stats.size,
        "wall_clock_seconds" => wall_clock.round(3),
        "total_cpu_seconds" => durations.sum.round(3),
        "efficiency" => wall_clock > 0 ? ((durations.sum / (wall_clock * node_stats.size)) * 100).round(1) : 0,
        "nodes" => node_stats,
        "balance" => balance_analysis(node_stats, avg)
      }
      write_merged("parallel_info.json", info)
    end

    def balance_analysis(node_stats, avg)
      return [] unless avg && avg > 0

      node_stats.filter_map do |n|
        next if n["examples"].zero? # it did not run: nothing to rebalance

        pct_diff = ((n["duration"] - avg) / avg * 100).round(0)
        next if pct_diff.abs < 20

        {
          "node" => n["node"],
          "message" => pct_diff > 0 ?
            "#{n['node']} took #{pct_diff}% longer than average — consider rebalancing" :
            "#{n['node']} finished #{pct_diff.abs}% faster than average — could take more tests"
        }
      end
    end

    # ── Helpers ──

    def copy_first(filename)
      files = collect(filename)
      return if files.empty?
      FileUtils.cp(files.first, File.join(@config.output_dir, filename))
    end

    def write_merged(filename, data)
      File.write(File.join(@config.output_dir, filename), JSON.pretty_generate(data))
    end

    # Always UTF-8, never the locale's encoding (US-ASCII when no UTF-8 locale is
    # set), with invalid bytes replaced. A file that cannot be read or is not a
    # JSON object costs that node's contribution, never the whole merge.
    def read_json(path)
      data = JSON.parse(File.read(path, encoding: "BOM|UTF-8").scrub)
      return data if data.is_a?(Hash)

      warn "TestReportKit: Skipping #{path}: expected a JSON object"
      nil
    rescue JSON::ParserError, SystemCallError => e
      warn "TestReportKit: Skipping #{path}: #{e.message}"
      nil
    end

    def hashes(value)
      value.is_a?(Array) ? value.grep(Hash) : []
    end

    # ── Durations ──

    # Seconds as a Float, or nil when the value is not a duration.
    def parse_duration(value)
      return value.to_f if value.is_a?(Numeric)
      return nil unless value.is_a?(String)

      text = value.strip
      if text.include?(":")
        return nil unless text.match?(DURATION_CLOCK_RE)

        text.split(":").inject(0.0) { |seconds, part| seconds * 60 + part.to_f }
      elsif (match = text.match(DURATION_SECONDS_RE))
        match[1].to_f
      end
    end

    # nil when no value is a duration, so an absent total stays absent instead of
    # turning into a made-up zero.
    def sum_durations(values)
      seconds = values.filter_map { |value| parse_duration(value) }
      seconds.sum unless seconds.empty?
    end

    # Rounds to whole milliseconds first so 59.9996s prints as "01:00.000", not
    # "00:60.000".
    def format_clock(seconds)
      return nil unless seconds

      millis = (seconds * 1000).round
      format("%02d:%02d.%03d", millis / 60_000, (millis % 60_000) / 1000, millis % 1000)
    end

    def percentage(part, whole, digits)
      return nil unless part && whole && whole.positive?

      (part / whole * 100).round(digits)
    end
  end
end
