# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/git_info"
require "tmpdir"
require "fileutils"
require "open3"

RSpec.describe TestReportKit::GitInfo do
  def env_keys
    %w[TEST_REPORT_BRANCH TEST_REPORT_SHA GITHUB_HEAD_REF GITHUB_REF_NAME]
  end

  # Every example starts from a clean slate: none of the variables set, nothing
  # memoised. The surrounding environment (a developer shell, a CI job that sets
  # GITHUB_HEAD_REF) must not be able to change what these examples observe.
  around do |example|
    saved = env_keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    env_keys.each { |key| ENV.delete(key) }
    described_class.reset!
    example.run
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    described_class.reset!
  end

  let(:repo) { Dir.mktmpdir("git-info-repo") }

  after { FileUtils.rm_rf(repo) }

  def git!(*args)
    out, err, status = Open3.capture3(
      { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL },
      "git", "-c", "user.name=spec", "-c", "user.email=spec@example.invalid",
      "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main", *args, chdir: repo
    )
    raise "git #{args.join(' ')} failed: #{err}" unless status.success?

    out.strip
  end

  def commit!(message)
    File.write(File.join(repo, "file.txt"), message, encoding: "UTF-8")
    git!("add", "file.txt")
    git!("commit", "-q", "-m", message)
  end

  def init_repo_on(branch_name)
    git!("init", "-q")
    git!("checkout", "-q", "-b", branch_name)
    commit!("first")
  end

  def detach!
    git!("checkout", "-q", "--detach", "HEAD")
  end

  describe ".branch" do
    it "returns the checked-out branch" do
      init_repo_on("feature/login")

      expect(described_class.branch(dir: repo)).to eq("feature/login")
    end

    it "prefers TEST_REPORT_BRANCH over git" do
      init_repo_on("feature/login")
      ENV["TEST_REPORT_BRANCH"] = "release/1.2"

      expect(described_class.branch(dir: repo)).to eq("release/1.2")
    end

    it "ignores an empty TEST_REPORT_BRANCH instead of reporting an empty branch" do
      init_repo_on("feature/login")
      ENV["TEST_REPORT_BRANCH"] = ""

      expect(described_class.branch(dir: repo)).to eq("feature/login")
    end

    it "does not let GITHUB_HEAD_REF override a real branch" do
      init_repo_on("feature/login")
      ENV["GITHUB_HEAD_REF"] = "something-else"
      ENV["GITHUB_REF_NAME"] = "something-else"

      expect(described_class.branch(dir: repo)).to eq("feature/login")
    end

    context "with a detached HEAD (how CI checks out a pull request)" do
      before do
        init_repo_on("feature/login")
        detach!
      end

      it "uses GITHUB_HEAD_REF rather than the literal HEAD" do
        ENV["GITHUB_HEAD_REF"] = "feature/login"
        ENV["GITHUB_REF_NAME"] = "42/merge"

        expect(described_class.branch(dir: repo)).to eq("feature/login")
      end

      it "falls back to GITHUB_REF_NAME when GITHUB_HEAD_REF is empty (push events)" do
        ENV["GITHUB_HEAD_REF"] = ""
        ENV["GITHUB_REF_NAME"] = "main"

        expect(described_class.branch(dir: repo)).to eq("main")
      end

      it "still prefers TEST_REPORT_BRANCH" do
        ENV["TEST_REPORT_BRANCH"] = "explicit"
        ENV["GITHUB_HEAD_REF"] = "feature/login"

        expect(described_class.branch(dir: repo)).to eq("explicit")
      end

      it "reports HEAD when nothing better is known" do
        expect(described_class.branch(dir: repo)).to eq("HEAD")
      end
    end

    it "falls back to the GitHub variables outside a git repository" do
      ENV["GITHUB_REF_NAME"] = "main"

      expect(described_class.branch(dir: repo)).to eq("main")
    end

    it "returns an empty string, without raising, when nothing is known" do
      expect(described_class.branch(dir: repo)).to eq("")
    end

    it "returns valid UTF-8 for a non-ASCII branch name whatever the locale" do
      ENV["TEST_REPORT_BRANCH"] = "développement"

      branch = described_class.branch(dir: repo)

      expect(branch.encoding).to eq(Encoding::UTF_8)
      expect(branch).to be_valid_encoding
      expect("— #{branch}").to eq("— développement")
    end
  end

  describe ".sha" do
    it "returns the abbreviated commit id of HEAD" do
      init_repo_on("main")

      expect(described_class.sha(dir: repo)).to eq(git!("rev-parse", "--short", "HEAD"))
      expect(described_class.sha(dir: repo)).to match(/\A\h{7,}\z/)
    end

    it "prefers TEST_REPORT_SHA, verbatim" do
      init_repo_on("main")
      full = "0123456789abcdef0123456789abcdef01234567"
      ENV["TEST_REPORT_SHA"] = full

      expect(described_class.sha(dir: repo)).to eq(full)
    end

    it "ignores an empty TEST_REPORT_SHA" do
      init_repo_on("main")
      ENV["TEST_REPORT_SHA"] = "  "

      expect(described_class.sha(dir: repo)).to eq(git!("rev-parse", "--short", "HEAD"))
    end

    it "returns an empty string outside a git repository" do
      expect(described_class.sha(dir: repo)).to eq("")
    end
  end

  describe ".short_sha" do
    it "abbreviates a full commit id to seven characters for display" do
      ENV["TEST_REPORT_SHA"] = "0123456789abcdef0123456789abcdef01234567"

      expect(described_class.short_sha(dir: repo)).to eq("0123456")
    end

    it "leaves a short id alone" do
      ENV["TEST_REPORT_SHA"] = "abc12"

      expect(described_class.short_sha(dir: repo)).to eq("abc12")
    end
  end

  describe "running git" do
    let(:success) { instance_double(Process::Status, success?: true) }

    it "tolerates a missing git binary" do
      allow(Open3).to receive(:capture3).and_raise(Errno::ENOENT)

      aggregate_failures do
        expect(described_class.branch(dir: repo)).to eq("")
        expect(described_class.sha(dir: repo)).to eq("")
      end
    end

    it "calls git in argv form, never through a shell" do
      allow(Open3).to receive(:capture3).and_return(["main\n", "", success])

      described_class.branch(dir: repo)

      expect(Open3).to have_received(:capture3).with("git", "rev-parse", "--abbrev-ref", "HEAD", chdir: repo)
    end

    it "runs each git command once per process and directory" do
      allow(Open3).to receive(:capture3).and_return(["main\n", "", success])

      3.times { described_class.branch(dir: repo) }

      expect(Open3).to have_received(:capture3).once
    end

    it "re-reads the environment on every call, so memoisation never hides an override" do
      allow(Open3).to receive(:capture3).and_return(["HEAD\n", "", success])

      first = described_class.branch(dir: repo)
      ENV["GITHUB_HEAD_REF"] = "feature/late"
      second = described_class.branch(dir: repo)
      ENV["TEST_REPORT_BRANCH"] = "explicit"
      third = described_class.branch(dir: repo)

      expect([first, second, third]).to eq(%w[HEAD feature/late explicit])
    end

    it "keeps separate answers for separate directories" do
      other = Dir.mktmpdir("git-info-other")
      allow(Open3).to receive(:capture3) do |*_args, chdir:|
        [chdir == repo ? "one\n" : "two\n", "", success]
      end

      expect([described_class.branch(dir: repo), described_class.branch(dir: other)]).to eq(%w[one two])
    ensure
      FileUtils.rm_rf(other)
    end
  end
end
