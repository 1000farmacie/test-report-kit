# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/parallel_merger"
require "test_report_kit/data_loader"
require "test_report_kit/metrics_calculator"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe TestReportKit::ParallelMerger do
  let(:tmpdir) { Dir.mktmpdir }
  let(:node0_dir) { File.join(tmpdir, "test-results-0") }
  let(:node1_dir) { File.join(tmpdir, "test-results-1") }
  let(:config) do
    TestReportKit.configure do |c|
      c.project_root = tmpdir
      c.output_dir = File.join(tmpdir, "tmp/test_report")
    end
    TestReportKit.configuration
  end

  let(:merger) { described_class.new(artifact_dirs: [node0_dir, node1_dir], config: config) }

  before do
    # Create node directories with test data
    [node0_dir, node1_dir].each do |dir|
      FileUtils.mkdir_p(dir)
      FileUtils.mkdir_p(File.join(dir, "coverage"))
    end

    # Node 0: rspec results
    File.write(File.join(node0_dir, "rspec_results.json"), JSON.generate({
      "examples" => [
        { "full_description" => "Test A", "file_path" => "./spec/models/a_spec.rb", "line_number" => 5, "run_time" => 0.5, "status" => "passed" },
        { "full_description" => "Test B", "file_path" => "./spec/models/b_spec.rb", "line_number" => 10, "run_time" => 1.2, "status" => "passed" }
      ],
      "summary" => { "duration" => 1.7, "example_count" => 2, "failure_count" => 0, "pending_count" => 0 }
    }))

    # Node 1: rspec results
    File.write(File.join(node1_dir, "rspec_results.json"), JSON.generate({
      "examples" => [
        { "full_description" => "Test C", "file_path" => "./spec/services/c_spec.rb", "line_number" => 3, "run_time" => 0.8, "status" => "passed" },
        { "full_description" => "Test D", "file_path" => "./spec/services/d_spec.rb", "line_number" => 7, "run_time" => 0.3, "status" => "failed",
          "exception" => { "class" => "RSpec::Expectations::ExpectationNotMetError", "message" => "expected 1, got 2" } }
      ],
      "summary" => { "duration" => 1.1, "example_count" => 2, "failure_count" => 1, "pending_count" => 0 }
    }))

    # Node 0: SimpleCov
    File.write(File.join(node0_dir, "coverage", ".resultset.json"), JSON.generate({
      "RSpec-0" => { "coverage" => { "/app/models/a.rb" => { "lines" => [1, 1, nil, 0] } }, "timestamp" => 1 }
    }))

    # Node 1: SimpleCov
    File.write(File.join(node1_dir, "coverage", ".resultset.json"), JSON.generate({
      "RSpec-1" => { "coverage" => { "/app/services/c.rb" => { "lines" => [1, 0, 1] } }, "timestamp" => 2 }
    }))

    # Node 0: factory_prof
    File.write(File.join(node0_dir, "factory_prof.json"), JSON.generate({
      "total_count" => 30, "total_top_level_count" => 20, "total_time" => "1.5s",
      "stats" => [{ "name" => "user", "total_count" => 20, "top_level_count" => 15, "total_time" => 0.8 }]
    }))

    # Node 1: factory_prof
    File.write(File.join(node1_dir, "factory_prof.json"), JSON.generate({
      "total_count" => 25, "total_top_level_count" => 18, "total_time" => "1.2s",
      "stats" => [{ "name" => "user", "total_count" => 15, "top_level_count" => 10, "total_time" => 0.5 },
                  { "name" => "order", "total_count" => 10, "top_level_count" => 8, "total_time" => 0.7 }]
    }))

    # Resource usage
    File.write(File.join(node0_dir, "resource_usage.json"), JSON.generate({ "peak_memory_mb" => 100, "cpu_user_seconds" => 1.5, "cpu_system_seconds" => 0.2 }))
    File.write(File.join(node1_dir, "resource_usage.json"), JSON.generate({ "peak_memory_mb" => 120, "cpu_user_seconds" => 1.2, "cpu_system_seconds" => 0.3 }))
  end

  after { FileUtils.rm_rf(tmpdir) }

  describe "#merge!" do
    before { merger.merge! }

    it "merges RSpec results" do
      data = JSON.parse(File.read(File.join(config.output_dir, "rspec_results.json")))
      expect(data["examples"].size).to eq(4)
      expect(data["summary"]["example_count"]).to eq(4)
      expect(data["summary"]["failure_count"]).to eq(1)
      expect(data["summary"]["duration"]).to be_within(0.01).of(2.8)
    end

    it "tags examples with node identifier" do
      data = JSON.parse(File.read(File.join(config.output_dir, "rspec_results.json")))
      nodes = data["examples"].map { |e| e["_node"] }.uniq
      expect(nodes.size).to eq(2)
    end

    it "merges SimpleCov coverage" do
      data = JSON.parse(File.read(File.join(tmpdir, "coverage", ".resultset.json")))
      expect(data.keys.size).to eq(2)
      expect(data.keys).to include("RSpec-0-node0", "RSpec-1-node1")
    end

    it "merges FactoryProf stats by factory name" do
      data = JSON.parse(File.read(File.join(config.output_dir, "factory_prof.json")))
      expect(data["total_count"]).to eq(55)
      user = data["stats"].find { |s| s["name"] == "user" }
      expect(user["total_count"]).to eq(35) # 20 + 15
      order = data["stats"].find { |s| s["name"] == "order" }
      expect(order["total_count"]).to eq(10)
    end

    it "merges resource usage (max memory, sum CPU)" do
      data = JSON.parse(File.read(File.join(config.output_dir, "resource_usage.json")))
      expect(data["peak_memory_mb"]).to eq(120) # max of 100, 120
      expect(data["cpu_user_seconds"]).to eq(2.7) # 1.5 + 1.2
    end

    it "generates parallel_info.json" do
      data = JSON.parse(File.read(File.join(config.output_dir, "parallel_info.json")))
      expect(data["node_count"]).to eq(2)
      expect(data["nodes"].size).to eq(2)
      expect(data["nodes"].first["examples"]).to be_a(Integer)
      expect(data["efficiency"]).to be_a(Numeric)
    end
  end

  def write_node_json(node_dir, relative_path, payload)
    path = File.join(node_dir, relative_path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate(payload))
  end

  def merged_json(filename)
    JSON.parse(File.read(File.join(config.output_dir, filename), encoding: "UTF-8"))
  end

  def merge_quietly
    expect { merger.merge! }.to output(/Merged 2 parallel nodes/).to_stdout
  end

  describe "FactoryProf total time" do
    let(:factory_health) do
      loader = TestReportKit::DataLoader.new(config: config).load_all
      TestReportKit::MetricsCalculator.new(
        simplecov_data: nil, rspec_data: nil, factory_prof_data: loader.factory_prof_data,
        event_prof_data: nil, rspec_dissect_data: nil, git_churn_data: nil,
        diff_coverage: nil, config: config
      ).call[:factory_health]
    end

    it "sums the per-node total time instead of reporting 0.0s" do
      merge_quietly

      expect(merged_json("factory_prof.json")["total_time"]).to eq("2.7s") # 1.5s + 1.2s
    end

    it "gives every factory a real share of the merged time", :aggregate_failures do
      merge_quietly

      shares = factory_health[:stats].to_h { |stat| [stat[:name], stat[:time_pct]] }
      expect(shares["user"]).to eq(48.1)  # (0.8 + 0.5) / 2.7
      expect(shares["order"]).to eq(25.9) # 0.7 / 2.7
    end

    it "reads test-prof's own MM:SS.mmm duration format" do
      write_node_json(node0_dir, "factory_prof.json", "total_count" => 1, "total_time" => "00:01.500", "stats" => [])
      write_node_json(node1_dir, "factory_prof.json", "total_count" => 1, "total_time" => "01:01.250", "stats" => [])
      merge_quietly

      expect(merged_json("factory_prof.json")["total_time"]).to eq("62.75s")
    end

    it "accepts a numeric total time and tolerates a node without one" do
      write_node_json(node0_dir, "factory_prof.json", "total_count" => 1, "total_time" => 1.5, "stats" => [])
      write_node_json(node1_dir, "factory_prof.json", "total_count" => 1, "stats" => [])
      merge_quietly

      expect(merged_json("factory_prof.json")["total_time"]).to eq("1.5s")
    end

    it "reads the envelope test-prof 1.7 puts around the payload", :aggregate_failures do
      [node0_dir, node1_dir].each do |node_dir|
        payload = JSON.parse(File.read(File.join(node_dir, "factory_prof.json")))
        write_node_json(node_dir, "factory_prof.json", "profiler" => "factory_prof", "schema_version" => 1,
                                                       "test_prof_version" => "1.7.0", "data" => payload)
      end

      merge_quietly

      expect(merged_json("factory_prof.json")).to include("total_count" => 55, "total_time" => "2.7s")
      expect(merged_json("factory_prof.json")["stats"].map { |stat| stat["name"] }).to eq(%w[user order])
    end

    it "counts a node once when it uploaded both factory_prof.json and the raw test-prof file", :aggregate_failures do
      # Runner copies tmp/test_prof/test-prof.result.json to factory_prof.json, and a
      # CI job that uploads both tmp/test_report/ and tmp/test_prof/ ships both copies.
      [node0_dir, node1_dir].each do |node_dir|
        raw_copy = JSON.parse(File.read(File.join(node_dir, "factory_prof.json")))
        write_node_json(node_dir, "tmp/test_prof/test-prof.result.json", raw_copy)
      end
      merge_quietly

      merged = merged_json("factory_prof.json")
      expect(merged["total_count"]).to eq(55)
      expect(merged["total_time"]).to eq("2.7s")
      expect(merged["stats"].find { |stat| stat["name"] == "user" }["total_count"]).to eq(35)
    end

    it "falls back to the raw test-prof file for a node that has no factory_prof.json" do
      FileUtils.rm(File.join(node1_dir, "factory_prof.json"))
      write_node_json(node1_dir, "tmp/test_prof/test-prof.result.json",
                      "total_count" => 7, "total_time" => "00:02.000", "stats" => [])
      merge_quietly

      expect(merged_json("factory_prof.json")).to include("total_count" => 37, "total_time" => "3.5s")
    end

    it "ranks the merged factories by total creates, like each node's own file" do
      write_node_json(node0_dir, "factory_prof.json", "total_count" => 5, "total_time" => "0.1s",
                                                      "stats" => [{ "name" => "rare", "total_count" => 5, "top_level_count" => 5, "total_time" => 0.1 }])
      write_node_json(node1_dir, "factory_prof.json", "total_count" => 51, "total_time" => "0.9s",
                                                      "stats" => [{ "name" => "busy", "total_count" => 50, "top_level_count" => 10, "total_time" => 0.8 },
                                                                  { "name" => "rare", "total_count" => 1, "top_level_count" => 1, "total_time" => 0.1 }])
      merge_quietly

      expect(merged_json("factory_prof.json")["stats"].map { |stat| [stat["name"], stat["total_count"]] })
        .to eq([["busy", 50], ["rare", 6]])
    end
  end

  describe "resource usage" do
    it "leaves peak memory unknown when no node could sample it", :aggregate_failures do
      [node0_dir, node1_dir].each do |node_dir|
        write_node_json(node_dir, "resource_usage.json", "peak_memory_mb" => nil, "cpu_user_seconds" => 1.0,
                                                         "cpu_system_seconds" => 0.5)
      end

      merge_quietly

      expect(merged_json("resource_usage.json")).to eq("peak_memory_mb" => nil, "cpu_user_seconds" => 2.0,
                                                       "cpu_system_seconds" => 1.0)
    end

    it "takes the largest sampled peak and ignores nodes without one" do
      write_node_json(node0_dir, "resource_usage.json", "peak_memory_mb" => nil)

      merge_quietly

      expect(merged_json("resource_usage.json")["peak_memory_mb"]).to eq(120)
    end
  end

  describe "a node that did not finish" do
    # RSpec opens its output file first: a killed node leaves it empty.
    before do
      File.write(File.join(node1_dir, "rspec_results.json"), "")
      write_node_json(node0_dir, "resource_usage.json", "peak_memory_mb" => 100, "rspec_exit_code" => 0, "rspec_signal" => nil)
      write_node_json(node1_dir, "resource_usage.json", "peak_memory_mb" => 900, "rspec_exit_code" => 137, "rspec_signal" => "KILL")
    end

    it "keeps the node in the parallel info, with how it ended", :aggregate_failures do
      expect { merger.merge! }.to output.to_stdout.and output.to_stderr

      info = merged_json("parallel_info.json")
      expect(info["node_count"]).to eq(2)
      expect(info["nodes"].map { |node| node.slice("node", "examples", "exit_code", "signal") }).to eq(
        [{ "node" => "node-0", "examples" => 2, "exit_code" => 0, "signal" => nil },
         { "node" => "node-1", "examples" => 0, "exit_code" => 137, "signal" => "KILL" }]
      )
      expect(info["balance"].map { |entry| entry["node"] }).not_to include("node-1")
    end

    it "records the worst exit and the nodes behind it in the merged resource usage" do
      expect { merger.merge! }.to output.to_stdout.and output.to_stderr

      expect(merged_json("resource_usage.json")).to include(
        "rspec_exit_code" => 137, "rspec_signal" => "KILL", "rspec_failed_nodes" => ["node-1"], "rspec_killed_nodes" => ["node-1"]
      )
    end

    it "tells a killed node from one that only had failing examples" do
      write_node_json(node0_dir, "resource_usage.json", "rspec_exit_code" => 1, "rspec_signal" => nil)
      expect { merger.merge! }.to output.to_stdout.and output.to_stderr

      expect(merged_json("resource_usage.json"))
        .to include("rspec_failed_nodes" => %w[node-0 node-1], "rspec_killed_nodes" => ["node-1"])
    end

    it "names the node whose results are missing in the merged results", :aggregate_failures do
      expect { merger.merge! }.to output.to_stdout.and output.to_stderr
      expect(merged_json("rspec_results.json")["_nodes_without_results"]).to eq(["node-1"])

      FileUtils.rm_f(File.join(node1_dir, "rspec_results.json"))
      expect { merger.merge! }.to output.to_stdout
      expect(merged_json("rspec_results.json")["_nodes_without_results"]).to eq(["node-1"])
    end
  end

  describe "naming the nodes" do
    # `test_report_kit merge 'artifacts/*/tmp/test_report'`: the directories given
    # are the shards' output directories themselves.
    it "names a shard the same whether its directory or its tmp/test_report is given", :aggregate_failures do
      inner_dirs = [node0_dir, node1_dir].map do |dir|
        inner = File.join(dir, "tmp/test_report")
        FileUtils.mkdir_p(inner)
        FileUtils.mv(File.join(dir, "rspec_results.json"), inner)
        "#{inner}/"
      end
      write_node_json(node0_dir, "tmp/test_report/resource_usage.json", "rspec_exit_code" => 0)

      expect { described_class.new(artifact_dirs: inner_dirs, config: config).merge! }.to output.to_stdout

      expect(merged_json("rspec_results.json")).not_to have_key("_nodes_without_results")
      expect(merged_json("parallel_info.json")["nodes"].map { |node| node["node"] }).to eq(%w[node-0 node-1])
      expect(merged_json("resource_usage.json")["rspec_failed_nodes"]).to eq([])
    end
  end

  describe "nodes that ended differently" do
    before do
      write_node_json(node0_dir, "resource_usage.json", "rspec_exit_code" => 255, "rspec_signal" => nil)
      write_node_json(node1_dir, "resource_usage.json", "rspec_exit_code" => 137, "rspec_signal" => "KILL")
    end

    it "reports the signal with the exit code of the node it killed" do
      expect { merger.merge! }.to output.to_stdout

      expect(merged_json("resource_usage.json")).to include(
        "rspec_exit_code" => 137, "rspec_signal" => "KILL", "rspec_failed_nodes" => %w[node-0 node-1], "rspec_killed_nodes" => ["node-1"]
      )
    end
  end

  describe "nodes killed by different signals" do
    before do
      write_node_json(node0_dir, "resource_usage.json", "rspec_exit_code" => 143, "rspec_signal" => "TERM")
      write_node_json(node1_dir, "resource_usage.json", "rspec_exit_code" => 137, "rspec_signal" => "KILL")
    end

    it "names under the reported signal only the nodes it killed" do
      expect { merger.merge! }.to output.to_stdout

      expect(merged_json("resource_usage.json")).to include(
        "rspec_exit_code" => 143, "rspec_signal" => "TERM", "rspec_failed_nodes" => %w[node-0 node-1], "rspec_killed_nodes" => ["node-0"]
      )
    end
  end

  describe "how many examples each node set out to run" do
    it "is kept per node, for the nodes that recorded it", :aggregate_failures do
      write_node_json(node0_dir, "resource_usage.json", "rspec_exit_code" => 0, "rspec_expected_examples" => 12)
      write_node_json(node1_dir, "resource_usage.json", "rspec_exit_code" => 0, "rspec_expected_examples" => nil)
      expect { merger.merge! }.to output.to_stdout

      expect(merged_json("resource_usage.json")).to include("rspec_expected_examples_by_node" => { "node-0" => 12 })
    end

    it "is left out when no node recorded it (artifacts of an older version)" do
      write_node_json(node0_dir, "resource_usage.json", "rspec_exit_code" => 0)
      expect { merger.merge! }.to output.to_stdout

      expect(merged_json("resource_usage.json")).not_to have_key("rspec_expected_examples_by_node")
    end
  end

  describe "the balance of a merge with a node that ran nothing" do
    let(:node2_dir) { File.join(tmpdir, "test-results-2") }
    let(:merger) { described_class.new(artifact_dirs: [node0_dir, node1_dir, node2_dir], config: config) }

    before do
      FileUtils.mkdir_p(node2_dir)
      [node0_dir, node1_dir].each do |dir|
        write_node_json(dir, "rspec_results.json",
                        "examples" => [{ "full_description" => "t", "run_time" => 30.0, "status" => "passed" }],
                        "summary" => { "duration" => 30.0, "example_count" => 1, "failure_count" => 0 })
      end
    end

    it "compares the nodes that ran with each other" do
      expect { merger.merge! }.to output.to_stdout

      expect(merged_json("parallel_info.json")).to include("node_count" => 3, "balance" => [])
    end
  end

  describe "errors outside of examples" do
    before do
      write_node_json(node1_dir, "rspec_results.json",
                      "examples" => [],
                      "summary" => { "duration" => 0.1, "example_count" => 0, "failure_count" => 0, "pending_count" => 0,
                                     "errors_outside_of_examples_count" => 1 },
                      "messages" => ["\nAn error occurred while loading ./spec/a_spec.rb."])
    end

    it "adds them up and keeps what RSpec said, by node", :aggregate_failures do
      merge_quietly

      merged = merged_json("rspec_results.json")
      expect(merged["summary"]).to include("example_count" => 2, "errors_outside_of_examples_count" => 1)
      expect(merged["messages"]).to eq(["[node-1] An error occurred while loading ./spec/a_spec.rb."])
      expect(merged).not_to have_key("_nodes_without_results")
      expect(merged_json("parallel_info.json")["node_count"]).to eq(2)
    end

    it "writes no exit status when no node recorded one (artifacts of an older version)" do
      merge_quietly

      expect(merged_json("resource_usage.json").keys).to eq(%w[peak_memory_mb cpu_user_seconds cpu_system_seconds])
    end
  end

  describe "EventProf merging" do
    let(:shared_location) { "./spec/models/shared_spec.rb:3" }

    before do
      write_node_json(node0_dir, "event_prof.json",
                      "event" => "factory.create", "total_time" => "00:05.250", "total_run_time" => "00:20.000",
                      "total_percentage" => 26.25, "total_events" => 100,
                      "suites" => [
                        { "description" => "Shared", "location" => shared_location, "time" => "00:03.000",
                          "event_count" => 60, "example_count" => 4, "run_time" => "00:10.000", "percentage" => 30.0 },
                        { "description" => "Quick", "location" => "./spec/models/quick_spec.rb:1", "time" => "00:02.250",
                          "event_count" => 40, "example_count" => 9, "run_time" => "00:10.000", "percentage" => 22.5 }
                      ])
      write_node_json(node1_dir, "event_prof.json",
                      "event" => "factory.create", "total_time" => "01:10.500", "total_run_time" => "02:00.000",
                      "total_percentage" => 58.75, "total_events" => 300,
                      "suites" => [
                        { "description" => "Shared", "location" => shared_location, "time" => "00:01.500",
                          "event_count" => 20, "example_count" => 2, "run_time" => "00:02.000", "percentage" => 75.0 },
                        { "description" => "Heavy", "location" => "./spec/services/heavy_spec.rb:1", "time" => "01:09.000",
                          "event_count" => 280, "example_count" => 30, "run_time" => "01:58.000", "percentage" => 58.47 }
                      ])
    end

    it "carries the totals the dashboard header prints" do
      merge_quietly

      expect(merged_json("event_prof.json")).to include(
        "event" => "factory.create",
        "total_events" => 400,
        "total_time" => "01:15.750",     # 5.25s + 70.5s
        "total_run_time" => "02:20.000", # 20s + 120s
        "total_percentage" => 54.11      # 75.75 / 140
      )
    end

    it "sums a suite that ran on two nodes, including its time" do
      merge_quietly

      shared = merged_json("event_prof.json")["suites"].find { |suite| suite["location"] == shared_location }
      expect(shared).to eq(
        "description" => "Shared", "location" => shared_location,
        "time" => "00:04.500", "event_count" => 80, "example_count" => 6,
        "run_time" => "00:12.000", "percentage" => 37.5
      )
    end

    it "ranks the merged suites by event time rather than by node" do
      merge_quietly

      expect(merged_json("event_prof.json")["suites"].map { |suite| suite["description"] })
        .to eq(%w[Heavy Shared Quick])
    end

    it "leaves totals no node reported as null rather than inventing a zero" do
      [node0_dir, node1_dir].each do |node_dir|
        write_node_json(node_dir, "event_prof.json",
                        "event" => "factory.create", "total_time" => nil, "total_run_time" => nil,
                        "total_percentage" => nil, "total_events" => 3, "suites" => [])
      end
      merge_quietly

      expect(merged_json("event_prof.json")).to include(
        "total_events" => 6, "total_time" => nil, "total_run_time" => nil, "total_percentage" => nil
      )
    end
  end

  describe "RSpecDissect merging" do
    let(:shared_location) { "./spec/models/shared_spec.rb:3" }
    let(:other_suite) do
      { "description" => "Other", "location" => "./spec/models/other_spec.rb:1", "total_time" => "00:35.500",
        "example_count" => 8, "before_time" => "00:30.000", "let_time" => "00:00.000", "example_time" => "00:05.500",
        "before_pct" => 84.5, "let_pct" => 0.0, "example_pct" => 15.5 }
    end

    before do
      write_node_json(node0_dir, "rspec_dissect.json",
                      "total_time" => "00:30.000",
                      "suites" => [
                        { "description" => "Shared", "location" => shared_location, "total_time" => "00:20.000",
                          "example_count" => 15, "before_time" => "00:08.000", "let_time" => "00:00.000",
                          "example_time" => "00:12.000", "before_pct" => 40.0, "let_pct" => 0.0, "example_pct" => 60.0 }
                      ])
      write_node_json(node1_dir, "rspec_dissect.json",
                      "total_time" => "00:45.500",
                      "suites" => [
                        { "description" => "Shared", "location" => shared_location, "total_time" => "00:10.000",
                          "example_count" => 5, "before_time" => "00:07.000", "let_time" => "00:00.000",
                          "example_time" => "00:03.000", "before_pct" => 70.0, "let_pct" => 0.0, "example_pct" => 30.0 },
                        other_suite
                      ])
    end

    it "sums the per-node total time" do
      merge_quietly

      expect(merged_json("rspec_dissect.json")["total_time"]).to eq("01:15.500")
    end

    it "combines a suite that ran on two nodes instead of keeping the first node's row" do
      merge_quietly

      shared = merged_json("rspec_dissect.json")["suites"].find { |suite| suite["location"] == shared_location }
      expect(shared).to eq(
        "description" => "Shared", "location" => shared_location, "total_time" => "00:30.000",
        "example_count" => 20, "before_time" => "00:15.000", "let_time" => "00:00.000",
        "example_time" => "00:15.000", "before_pct" => 50.0, "let_pct" => 0.0, "example_pct" => 50.0
      )
    end

    it "passes a suite seen on one node through untouched" do
      merge_quietly

      expect(merged_json("rspec_dissect.json")["suites"]).to include(other_suite)
    end

    it "does not add fields no node reported" do
      merge_quietly

      expect(merged_json("rspec_dissect.json").keys).to contain_exactly("total_time", "suites")
    end
  end

  describe "odd input" do
    around do |example|
      original_external = Encoding.default_external
      set_default_external(Encoding::US_ASCII)
      example.run
    ensure
      set_default_external(original_external)
    end

    # Assigning Encoding.default_external warns under -w; `warn` itself must keep
    # working inside the example, so only the assignment is silenced.
    def set_default_external(encoding)
      original_verbose = $VERBOSE
      $VERBOSE = nil
      Encoding.default_external = encoding
    ensure
      $VERBOSE = original_verbose
    end

    it "keeps non-ASCII text intact when the locale is not UTF-8", :aggregate_failures do
      File.binwrite(File.join(node0_dir, "rspec_results.json"), JSON.generate(
        "examples" => [{ "full_description" => "La farmacia \u00E8 aperta perch\u00E9 s\u00EC", "run_time" => 0.5, "status" => "passed" }],
        "summary" => { "duration" => 0.5, "example_count" => 1, "failure_count" => 0, "pending_count" => 0 }
      ))
      merge_quietly

      description = merged_json("rspec_results.json")["examples"].first["full_description"]
      expect(description).to eq("La farmacia \u00E8 aperta perch\u00E9 s\u00EC")
      expect(merged_json("parallel_info.json")["nodes"].map { |node| node["slowest_test"] }).to include(description)
    end

    it "replaces an invalid byte instead of failing the merge" do
      File.binwrite(File.join(node0_dir, "rspec_results.json"),
                    %({"examples":[{"full_description":"bad \xFF byte","run_time":0.1,"status":"passed"}],"summary":{"example_count":1}}).b)
      merge_quietly

      expect(merged_json("rspec_results.json")["examples"].map { |example| example["full_description"] })
        .to include("bad \uFFFD byte")
    end

    it "skips a node's unparseable file with a warning and still merges the others", :aggregate_failures do
      File.write(File.join(node0_dir, "factory_prof.json"), "not json {{{")
      File.write(File.join(node0_dir, "rspec_results.json"), "[1, 2, 3]")

      expect { merge_quietly }.to output(/Skipping .*factory_prof\.json/).to_stderr

      expect(merged_json("factory_prof.json")).to include("total_count" => 25, "total_time" => "1.2s")
      expect(merged_json("rspec_results.json")["summary"]["example_count"]).to eq(2)
    end
  end
end
