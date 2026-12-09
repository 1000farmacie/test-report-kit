# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/data_loader"
require "tmpdir"
require "fileutils"

RSpec.describe TestReportKit::DataLoader do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) do
    TestReportKit.configure do |c|
      c.project_root = tmpdir
      c.output_dir = File.join(tmpdir, "tmp/test_report")
    end
    TestReportKit.configuration
  end
  let(:loader) { described_class.new(config: config) }

  after { FileUtils.rm_rf(tmpdir) }

  def setup_fixture(relative_path, fixture_name)
    dest = File.join(tmpdir, relative_path)
    FileUtils.mkdir_p(File.dirname(dest))
    FileUtils.cp(File.join(FIXTURES_PATH, fixture_name), dest)
  end

  describe "#load_all" do
    it "returns self for chaining" do
      expect(loader.load_all).to eq(loader)
    end

    it "sets all data attributes to nil when no files exist" do
      loader.load_all
      expect(loader.simplecov_data).to be_nil
      expect(loader.rspec_data).to be_nil
      expect(loader.factory_prof_data).to be_nil
      expect(loader.event_prof_data).to be_nil
      expect(loader.rspec_dissect_data).to be_nil
      expect(loader.git_churn_data).to be_nil
    end
  end

  describe "SimpleCov loading" do
    before { setup_fixture("coverage/.resultset.json", "simplecov_resultset.json") }

    it "loads and merges SimpleCov data" do
      loader.load_all
      expect(loader.simplecov_data).to be_a(Hash)
      expect(loader.simplecov_data.keys.size).to eq(2)
    end

    it "normalizes coverage to lines/branches hash" do
      loader.load_all
      file_data = loader.simplecov_data.values.first
      expect(file_data).to have_key("lines")
      expect(file_data).to have_key("branches")
      expect(file_data["lines"]).to be_an(Array)
    end

    context "with legacy array format" do
      before do
        legacy = {
          "RSpec" => {
            "coverage" => {
              "/app/models/user.rb" => [1, 0, nil, 1]
            },
            "timestamp" => 12345
          }
        }
        File.write(File.join(tmpdir, "coverage/.resultset.json"), JSON.generate(legacy))
      end

      it "normalizes arrays to lines/branches hash" do
        loader.load_all
        data = loader.simplecov_data["/app/models/user.rb"]
        expect(data["lines"]).to eq([1, 0, nil, 1])
        expect(data["branches"]).to eq({})
      end
    end

    context "with multiple commands" do
      before do
        multi = {
          "RSpec" => {
            "coverage" => { "/app/models/user.rb" => { "lines" => [1, 0, nil], "branches" => {} } },
            "timestamp" => 1
          },
          "Cucumber" => {
            "coverage" => { "/app/models/user.rb" => { "lines" => [0, 1, nil], "branches" => {} } },
            "timestamp" => 2
          }
        }
        File.write(File.join(tmpdir, "coverage/.resultset.json"), JSON.generate(multi))
      end

      it "merges coverage by summing line counts" do
        loader.load_all
        data = loader.simplecov_data["/app/models/user.rb"]
        expect(data["lines"]).to eq([1, 1, nil])
      end
    end

    context "when several shards cover the same file" do
      let(:condition) { "[:if, 0, 1, 0, 1, 10]" }
      let(:then_arm) { "[:then, 1, 1, 0, 1, 5]" }
      let(:else_arm) { "[:else, 2, 1, 6, 1, 10]" }
      let(:first_shard_file) { { "lines" => [1, 0, nil], "branches" => { condition => { then_arm => 3, else_arm => 0 } } } }
      let(:second_shard_file) { { "lines" => [0, 1, nil], "branches" => { condition => { then_arm => 0, else_arm => 2 } } } }
      let(:merged_file) { loader.load_all.simplecov_data["/app/models/user.rb"] }

      def write_resultset(*shard_files)
        resultset = shard_files.each_with_index.to_h do |file_coverage, index|
          ["RSpec-#{index}-node#{index}", { "coverage" => { "/app/models/user.rb" => file_coverage }, "timestamp" => index }]
        end
        File.write(File.join(tmpdir, "coverage/.resultset.json"), JSON.generate(resultset))
      end

      # SimpleCov 0.22 lists a file a shard never loaded with 0 on every line that
      # is not blank or a comment, `end` included; the shard that loaded it has nil
      # there. SimpleCov's own combiner keeps such a line non-executable.
      it "keeps a line non-executable when the only side calling it executable never ran it", :aggregate_failures do
        write_resultset({ "lines" => [1, 3, nil, nil, 0] }, { "lines" => [0, 0, 0, nil, 0] })

        expect(merged_file["lines"]).to eq([1, 3, nil, nil, 0])
      end

      it "sums branch hit counts instead of keeping the last shard's" do
        write_resultset(first_shard_file, second_shard_file)

        expect(merged_file["branches"]).to eq(condition => { then_arm => 3, else_arm => 2 })
      end

      it "sums branch hit counts across more than two shards" do
        write_resultset(first_shard_file, second_shard_file, first_shard_file)

        expect(merged_file["branches"]).to eq(condition => { then_arm => 6, else_arm => 2 })
      end

      it "keeps conditions and arms that only one shard reported" do
        other_condition = "[:unless, 3, 5, 2, 5, 20]"
        other_arm = "[:then, 4, 5, 2, 5, 9]"
        when_arm = "[:when, 5, 2, 0, 2, 9]"
        write_resultset(
          { "lines" => [1], "branches" => { condition => { then_arm => 1 }, other_condition => { other_arm => 4 } } },
          { "lines" => [1], "branches" => { condition => { then_arm => 1, when_arm => 7 } } }
        )

        expect(merged_file["branches"]).to eq(
          condition => { then_arm => 2, when_arm => 7 },
          other_condition => { other_arm => 4 }
        )
      end

      it "matches a branch on its source span when shards numbered it differently" do
        # A file one shard never loaded is reported with statically derived branch
        # tuples, whose ids need not match the runtime's. SimpleCov merges on the
        # span (type + start/end line and column), so the report must too, or the
        # same `if` is counted twice — once per id — with all-zero arms.
        renumbered_condition = "[:if, 7, 1, 0, 1, 10]"
        renumbered_then = "[:then, 8, 1, 0, 1, 5]"
        renumbered_else = "[:else, 9, 1, 6, 1, 10]"
        write_resultset(
          first_shard_file,
          { "lines" => [0, 0, nil], "branches" => { renumbered_condition => { renumbered_then => 0, renumbered_else => 5 } } }
        )

        expect(merged_file["branches"]).to eq(condition => { then_arm => 3, else_arm => 5 })
      end

      it "merges line arrays of different lengths without dropping the tail" do
        write_resultset({ "lines" => [1, nil] }, { "lines" => [1, nil, 0, 2] }, { "lines" => [nil, nil, 1] })

        expect(merged_file["lines"]).to eq([2, nil, 1, 2])
      end

      it "treats a missing or malformed lines/branches entry as empty" do
        write_resultset(
          { "branches" => { condition => { then_arm => 1, else_arm => 0 } } },
          { "lines" => [1, 0, nil] },
          { "lines" => nil, "branches" => nil },
          [0, 1, nil],
          "garbage"
        )

        expect(merged_file).to eq(
          "lines" => [1, 1, nil],
          "branches" => { condition => { then_arm => 1, else_arm => 0 } }
        )
      end

      it "coerces hit counts written as strings or floats" do
        write_resultset(
          { "lines" => ["2", 1.0, nil], "branches" => { condition => { then_arm => "3", else_arm => nil } } },
          { "lines" => [1, 1, nil], "branches" => { condition => { then_arm => 1.0, else_arm => 1 } } }
        )

        expect(merged_file).to eq(
          "lines" => [3, 2, nil],
          "branches" => { condition => { then_arm => 4, else_arm => 1 } }
        )
      end
    end

    context "when a file appears in a single command result" do
      let(:condition) { "[:if, 0, 1, 0, 1, 10]" }
      let(:then_arm) { "[:then, 1, 1, 0, 1, 5]" }
      let(:else_arm) { "[:else, 2, 1, 6, 1, 10]" }
      let(:only_file) { loader.load_all.simplecov_data["/app/models/user.rb"] }

      def write_single_result(file_coverage)
        resultset = { "RSpec" => { "coverage" => { "/app/models/user.rb" => file_coverage }, "timestamp" => 1 } }
        File.write(File.join(tmpdir, "coverage/.resultset.json"), JSON.generate(resultset))
      end

      it "coerces hit counts written as strings or floats, as it does when merging" do
        write_single_result(
          "lines" => ["2", 1.0, nil, 0, "0"],
          "branches" => { condition => { then_arm => "3", else_arm => nil } }
        )

        expect(only_file).to eq(
          "lines" => [2, 1, nil, 0, 0],
          "branches" => { condition => { then_arm => 3, else_arm => 0 } }
        )
      end

      it "hands MetricsCalculator counts it can compare", :aggregate_failures do
        require "test_report_kit/metrics_calculator"
        write_single_result(
          "lines" => ["2", 1.0, nil, "0"],
          "branches" => { condition => { then_arm => "3", else_arm => 0.0 }, "[:case, 3, 2, 0, 4, 3]" => "garbage" }
        )

        overall = TestReportKit::MetricsCalculator.new(
          simplecov_data: loader.load_all.simplecov_data, rspec_data: nil, factory_prof_data: nil,
          event_prof_data: nil, rspec_dissect_data: nil, git_churn_data: nil, diff_coverage: nil, config: config
        ).call[:overall_coverage]

        expect(overall).to include(total_lines: 3, covered_lines: 2, branch_total: 2, branch_covered: 1)
      end

      it "does not raise on a count too large to be a number" do
        File.write(File.join(tmpdir, "coverage/.resultset.json"),
                   '{"RSpec":{"coverage":{"/app/models/user.rb":{"lines":[1e999, 1, true]}}}}')

        expect(only_file["lines"]).to eq([0, 1, 0])
      end
    end

    context "when the resultset lists tracked files no process loaded (SimpleCov >= 1.0)" do
      let(:loaded_path) { File.join(tmpdir, "app/models/farmacia.rb") }
      let(:never_loaded_path) { File.join(tmpdir, "app/models/mai.rb") }
      let(:never_loaded_source) do
        <<~RUBY
          # frozen_string_literal: true

          class Mai
            # Citt\u00E0 non ancora servita
            def nome
              "mai"
            end
          end
        RUBY
      end
      let(:never_loaded_lines) { [nil, nil, 0, nil, 0, 0, nil, nil] }

      before do
        FileUtils.mkdir_p(File.dirname(loaded_path))
        File.write(loaded_path, "class Farmacia\nend\n")
        File.write(never_loaded_path, never_loaded_source, encoding: "UTF-8")
      end

      def write_shards(*shards)
        resultset = shards.each_with_index.to_h { |shard, index| ["RSpec-node#{index}", { "timestamp" => index }.merge(shard)] }
        File.write(File.join(tmpdir, "coverage/.resultset.json"), JSON.generate(resultset))
      end

      it "counts a tracked file no shard loaded, with every executable line unhit", :aggregate_failures do
        write_shards(
          { "coverage" => { loaded_path => { "lines" => [1, nil] } }, "tracked_files" => [never_loaded_path] },
          { "coverage" => {}, "tracked_files" => [loaded_path, never_loaded_path] }
        )

        data = loader.load_all.simplecov_data

        expect(data.keys).to contain_exactly(loaded_path, never_loaded_path)
        expect(data[never_loaded_path]).to eq("lines" => never_loaded_lines, "branches" => {})
        expect(data[loaded_path]).to eq("lines" => [1, nil], "branches" => {})
      end

      it "lowers overall coverage accordingly instead of overstating it" do
        require "test_report_kit/metrics_calculator"
        write_shards({ "coverage" => { loaded_path => { "lines" => [1, nil] } }, "tracked_files" => [never_loaded_path] })

        overall = TestReportKit::MetricsCalculator.new(
          simplecov_data: loader.load_all.simplecov_data, rspec_data: nil, factory_prof_data: nil,
          event_prof_data: nil, rspec_dissect_data: nil, git_churn_data: nil, diff_coverage: nil, config: config
        ).call[:overall_coverage]

        expect(overall).to include(total_lines: 4, covered_lines: 1, coverage_pct: 25.0)
      end

      it "leaves real coverage alone when another shard did load the file" do
        write_shards(
          { "coverage" => {}, "tracked_files" => [never_loaded_path] },
          { "coverage" => { never_loaded_path => { "lines" => [nil, nil, 1, nil, 1, 4, nil, nil] } } }
        )

        expect(loader.load_all.simplecov_data[never_loaded_path]["lines"]).to eq([nil, nil, 1, nil, 1, 4, nil, nil])
      end

      it "skips a tracked file that is not there to be read, and anything that is not a path", :aggregate_failures do
        FileUtils.mkdir_p(File.join(tmpdir, "app/models/directory.rb"))
        write_shards(
          { "coverage" => { loaded_path => { "lines" => [1, nil] } },
            "tracked_files" => [File.join(tmpdir, "app/models/gone.rb"), File.join(tmpdir, "app/models/directory.rb"),
                                nil, 42, "", { "path" => never_loaded_path }] },
          { "coverage" => {}, "tracked_files" => "not a list" },
          { "coverage" => {}, "tracked_files" => { never_loaded_path => true } }
        )

        data = nil
        # gone.rb and the directory are counted; what is not a path is ignored silently.
        expect { data = loader.load_all.simplecov_data }
          .to output("TestReportKit: 2 tracked files that no test loaded could not be read here and are left out of coverage\n")
          .to_stderr
        expect(data.keys).to eq([loaded_path])
      end

      it "says nothing when every tracked file is accounted for" do
        write_shards({ "coverage" => { loaded_path => { "lines" => [1, nil] } }, "tracked_files" => [never_loaded_path] })

        expect { loader.load_all }.not_to output.to_stderr
      end

      context "when a shard ran under another checkout directory" do
        let(:other_root) { "/home/runner/_work/negozio/negozio" }
        let(:other_loaded_path) { File.join(other_root, "app/models/farmacia.rb") }
        let(:other_never_loaded_path) { File.join(other_root, "app/models/mai.rb") }

        it "treats the same file as one entry, whichever machine reported it", :aggregate_failures do
          write_shards(
            { "coverage" => { other_loaded_path => { "lines" => [1, nil] } }, "tracked_files" => [other_never_loaded_path] },
            { "coverage" => { loaded_path => { "lines" => [2, nil] } }, "tracked_files" => [never_loaded_path] }
          )

          data = loader.load_all.simplecov_data

          expect(data.keys).to contain_exactly(loaded_path, never_loaded_path)
          expect(data[loaded_path]["lines"]).to eq([3, nil])
          expect(data[never_loaded_path]["lines"]).to eq(never_loaded_lines)
        end

        it "does not add a file as never loaded when only the other machine loaded it" do
          write_shards(
            { "coverage" => { other_never_loaded_path => { "lines" => [nil, nil, 1, nil, 1, 1, nil, nil] } } },
            { "coverage" => {}, "tracked_files" => [never_loaded_path] }
          )

          expect(loader.load_all.simplecov_data).to eq(
            never_loaded_path => { "lines" => [nil, nil, 1, nil, 1, 1, nil, nil], "branches" => {} }
          )
        end

        it "counts the other machine's tracked files when no shard ran under this directory", :aggregate_failures do
          write_shards({ "coverage" => { other_loaded_path => { "lines" => [1, nil] } },
                         "tracked_files" => [other_never_loaded_path] })

          data = nil
          expect { data = loader.load_all.simplecov_data }.not_to output.to_stderr
          expect(data.keys).to contain_exactly(loaded_path, never_loaded_path)
        end

        it "maps a file that no longer exists here once the other root is known", :aggregate_failures do
          removed = File.join(other_root, "app/models/rimosso.rb")
          write_shards({ "coverage" => { other_loaded_path => { "lines" => [1, nil] }, removed => { "lines" => [1] } } })

          expect(loader.load_all.simplecov_data.keys)
            .to contain_exactly(loaded_path, File.join(tmpdir, "app/models/rimosso.rb"))
        end

        it "keeps a path as reported when nothing here corresponds to it", :aggregate_failures do
          elsewhere = "/opt/altro/progetto/lib/sconosciuto.rb"
          # Same file name as a project file, but a bare name is not enough to match.
          same_name = "/opt/altro/farmacia.rb"
          write_shards({ "coverage" => { elsewhere => { "lines" => [1] }, same_name => { "lines" => [0] } } })

          expect(loader.load_all.simplecov_data.keys).to contain_exactly(elsewhere, same_name)
        end
      end

      it "skips a tracked path Ruby refuses to resolve instead of raising", :aggregate_failures do
        write_shards({ "coverage" => { loaded_path => { "lines" => [1, nil] } },
                       "tracked_files" => ["~no-such-user-trk/app/models/mai.rb", "app/models/ma\u0000i.rb", never_loaded_path] })

        data = loader.load_all.simplecov_data

        expect(data.keys).to contain_exactly(loaded_path, never_loaded_path)
      end

      it "ignores tracked files of an entry that carries no coverage" do
        write_shards({ "coverage" => "garbage", "tracked_files" => [never_loaded_path] })

        expect(loader.load_all.simplecov_data).to eq({})
      end

      it "still counts a file Ruby cannot parse, classifying its lines by their text" do
        File.write(never_loaded_path, "# comment\n\nclass Mai\n  def nome(\n    @@@\nend\n")
        write_shards({ "coverage" => {}, "tracked_files" => [never_loaded_path] })

        data = nil
        expect { data = loader.load_all.simplecov_data }.not_to output.to_stderr
        expect(data[never_loaded_path]["lines"]).to eq([nil, nil, 0, 0, 0, 0])
      end

      it "reads a tracked file that is not valid UTF-8 whatever the locale", :aggregate_failures do
        File.binwrite(never_loaded_path, "class Mai\n  NOME = 'Citt\xE0'\n\n  # Citt\xE0\nend\n".b)
        write_shards({ "coverage" => {}, "tracked_files" => [never_loaded_path] })
        original_external = Encoding.default_external
        original_verbose = $VERBOSE
        $VERBOSE = nil
        Encoding.default_external = Encoding::US_ASCII

        lines = loader.load_all.simplecov_data[never_loaded_path]["lines"]

        expect(lines.size).to eq(5)
        expect(lines.values_at(0, 1)).to eq([0, 0])
        expect(lines.values_at(2, 3)).to eq([nil, nil])
      ensure
        Encoding.default_external = original_external
        $VERBOSE = original_verbose
      end

      it "resolves a relative tracked path against the project root" do
        write_shards({ "coverage" => {}, "tracked_files" => ["app/models/mai.rb"] })

        expect(loader.load_all.simplecov_data).to eq("app/models/mai.rb" => { "lines" => never_loaded_lines, "branches" => {} })
      end
    end

    it "treats a resultset that is not a JSON object as no coverage data", :aggregate_failures do
      # An empty Hash here would read as "coverage ran and loaded no file".
      ['"oops"', "[1, 2, 3]", "42"].each do |not_a_resultset|
        File.write(File.join(tmpdir, "coverage/.resultset.json"), not_a_resultset)

        expect(loader.load_all.simplecov_data).to be_nil
      end
    end
  end

  describe "RSpec results loading" do
    before { setup_fixture("tmp/test_report/rspec_results.json", "rspec_results.json") }

    it "loads RSpec JSON results" do
      loader.load_all
      expect(loader.rspec_data).to be_a(Hash)
      expect(loader.rspec_data["summary"]["example_count"]).to eq(4521)
      expect(loader.rspec_data["examples"]).to be_an(Array)
    end
  end

  describe "FactoryProf loading" do
    before { setup_fixture("tmp/test_report/factory_prof.json", "factory_prof.json") }

    it "loads FactoryProf JSON" do
      loader.load_all
      expect(loader.factory_prof_data).to be_a(Hash)
      expect(loader.factory_prof_data["total_count"]).to eq(15832)
      expect(loader.factory_prof_data["stats"]).to be_an(Array)
      expect(loader.factory_prof_data["stats"].first["name"]).to eq("order")
    end

    it "unwraps the envelope test-prof 1.7 puts around the payload", :aggregate_failures do
      payload = JSON.parse(File.read(File.join(FIXTURES_PATH, "factory_prof.json"), encoding: "UTF-8"))
      File.write(File.join(tmpdir, "tmp/test_report/factory_prof.json"),
                 JSON.generate("profiler" => "factory_prof", "schema_version" => 1, "test_prof_version" => "1.7.0",
                               "data" => payload))

      loader.load_all

      expect(loader.factory_prof_data).to eq(payload)
    end
  end

  describe "EventProf loading" do
    before { setup_fixture("tmp/test_report/event_prof.json", "event_prof.json") }

    it "loads EventProf JSON" do
      loader.load_all
      expect(loader.event_prof_data).to be_a(Hash)
      expect(loader.event_prof_data["event"]).to eq("sql.active_record")
      expect(loader.event_prof_data["total_events"]).to eq(4567)
    end
  end

  describe "RSpecDissect loading" do
    before { setup_fixture("tmp/test_report/rspec_dissect.json", "rspec_dissect.json") }

    it "loads RSpecDissect JSON" do
      loader.load_all
      expect(loader.rspec_dissect_data).to be_a(Hash)
      expect(loader.rspec_dissect_data["suites"]).to be_an(Array)
      expect(loader.rspec_dissect_data["suites"].first["description"]).to eq("UsersController")
    end
  end

  describe "Git churn loading" do
    before { setup_fixture("tmp/test_report/git_churn.json", "git_churn.json") }

    it "loads git churn JSON" do
      loader.load_all
      expect(loader.git_churn_data).to be_a(Hash)
      expect(loader.git_churn_data["files"]).to be_a(Hash)
      expect(loader.git_churn_data["files"]["app/services/cart_optimizer.rb"]).to eq(18)
    end
  end

  describe "error handling" do
    it "returns nil for malformed JSON" do
      dest = File.join(tmpdir, "tmp/test_report/rspec_results.json")
      FileUtils.mkdir_p(File.dirname(dest))
      File.write(dest, "not valid json {{{")

      expect { loader.load_all }.to output(/Failed to parse/).to_stderr
      expect(loader.rspec_data).to be_nil
    end
  end

  describe "encoding" do
    # CI images often run with no UTF-8 locale, where Ruby's default external
    # encoding is US-ASCII. Simulated here so the examples mean the same thing
    # whatever locale the suite itself runs under.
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

    def write_bytes(relative_path, bytes)
      dest = File.join(tmpdir, relative_path)
      FileUtils.mkdir_p(File.dirname(dest))
      File.binwrite(dest, bytes)
    end

    it "reads JSON artifacts as UTF-8 whatever the locale" do
      write_bytes("tmp/test_report/rspec_results.json",
                  %({"examples":[{"full_description":"Farmacia \xC3\xA8 aperta"}],"summary":{"example_count":1}}).b)

      description = loader.load_all.rspec_data["examples"].first["full_description"]

      expect(description.encoding).to eq(Encoding::UTF_8)
      expect(description).to eq("Farmacia \u00E8 aperta")
    end

    it "reads the SimpleCov resultset as UTF-8 whatever the locale" do
      write_bytes("coverage/.resultset.json",
                  %({"RSpec":{"coverage":{"/app/models/citt\xC3\xA0.rb":{"lines":[1,0]}},"timestamp":1}}).b)

      path = loader.load_all.simplecov_data.keys.first

      expect(path.encoding).to eq(Encoding::UTF_8)
      expect(path).to eq("/app/models/citt\u00E0.rb")
    end

    it "replaces invalid bytes instead of discarding the whole file" do
      write_bytes("tmp/test_report/rspec_results.json",
                  %({"examples":[{"full_description":"bad \xFF byte"}],"summary":{"example_count":1}}).b)

      data = nil
      expect { data = loader.load_all.rspec_data }.not_to output.to_stderr

      expect(data["summary"]["example_count"]).to eq(1)
      expect(data["examples"].first["full_description"]).to eq("bad \uFFFD byte")
    end

    it "tolerates a UTF-8 byte order mark" do
      write_bytes("tmp/test_report/git_churn.json", %(\xEF\xBB\xBF{"files":{"app/models/user.rb":3}}).b)

      expect(loader.load_all.git_churn_data).to eq("files" => { "app/models/user.rb" => 3 })
    end

    it "returns nil instead of raising when an artifact path is not a readable file" do
      FileUtils.mkdir_p(File.join(tmpdir, "tmp/test_report/rspec_results.json"))

      expect { loader.load_all }.to output(/Failed to read/).to_stderr
      expect(loader.rspec_data).to be_nil
    end
  end
end
