# frozen_string_literal: true

RSpec.describe TestReportKit do
  it "has a version number" do
    expect(TestReportKit::VERSION).to eq("0.5.0")
  end

  describe ".configuration" do
    it "returns a Configuration instance" do
      expect(TestReportKit.configuration).to be_a(TestReportKit::Configuration)
    end

    it "has sensible defaults" do
      config = TestReportKit.configuration
      expect(config.output_dir).to eq("tmp/test_report")
      expect(config.diff_base_branch).to eq("main")
      expect(config.coverage_threshold).to eq(80)
      expect(config.diff_coverage_threshold).to eq(90)
      expect(config.slow_test_threshold).to eq(5.0)
      expect(config.churn_days).to eq(90)
    end
  end

  describe ".configure" do
    it "yields the configuration" do
      TestReportKit.configure do |config|
        config.project_name = "my_project"
        config.output_dir = "custom/output"
        config.diff_base_branch = "develop"
      end

      expect(TestReportKit.configuration.project_name).to eq("my_project")
      expect(TestReportKit.configuration.output_dir).to eq("custom/output")
      expect(TestReportKit.configuration.diff_base_branch).to eq("develop")
    end
  end

  # Without a UTF-8 locale Ruby tags Dir.pwd as ASCII-8BIT / US-ASCII, and a
  # non-ASCII directory then cannot be joined with UTF-8 text.
  describe "a relative project_root" do
    it "is made absolute when assigned, an absolute one is kept as given", :aggregate_failures do
      config = TestReportKit::Configuration.new
      absolute = "/srv/app"

      config.project_root = "."
      expect(config.project_root).to eq(Dir.pwd)
      config.project_root = "sub/dir"
      expect(config.project_root).to eq(File.join(Dir.pwd, "sub/dir"))
      config.project_root = absolute
      expect(config.project_root).to equal(absolute)
    end
  end

  describe "configured paths" do
    let(:config) { TestReportKit::Configuration.new }

    it "stores output_dir and project_root tagged as UTF-8, bytes unchanged", :aggregate_failures do
      config.output_dir = "/srv/caf\xC3\xA9/out".b
      config.project_root = "/srv/caf\xC3\xA9".dup.force_encoding(Encoding::US_ASCII)

      expect(config.output_dir).to eq("/srv/café/out")
      expect(config.project_root).to eq("/srv/café")
      expect([config.output_dir.encoding, config.project_root.encoding]).to all(eq(Encoding::UTF_8))
      expect { "→ #{config.output_dir}" }.not_to raise_error
    end

    it "tags the default project_root as UTF-8 too" do
      allow(Dir).to receive(:pwd).and_return("/srv/caf\xC3\xA9".b)

      expect(TestReportKit::Configuration.new.project_root.encoding).to eq(Encoding::UTF_8)
    end

    # Retagged on assignment, not on every read: the reader returns the stored string.
    it "keeps in-place edits of the path" do
      config.output_dir = "/srv/caf\xC3\xA9/out".b
      config.output_dir << "/shard-2"

      expect(config.output_dir).to eq("/srv/café/out/shard-2")
    end

    it "never alters a path: one that is not UTF-8, a Pathname and nil are stored as given", :aggregate_failures do
      latin1 = "/srv/caf\xE9".b
      pathname = Pathname.new("/srv/out")

      config.project_root = latin1
      config.output_dir = pathname
      expect(config.project_root).to equal(latin1)
      expect(config.output_dir).to equal(pathname)

      config.output_dir = nil
      expect(config.output_dir).to be_nil
    end
  end

  describe ".reset_configuration!" do
    it "resets to defaults" do
      TestReportKit.configure { |c| c.project_name = "changed" }
      TestReportKit.reset_configuration!
      expect(TestReportKit.configuration.project_name).to be_nil
    end
  end
end
