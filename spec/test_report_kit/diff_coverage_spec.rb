# frozen_string_literal: true

require "spec_helper"
require "test_report_kit/diff_coverage"
require "tmpdir"
require "fileutils"
require "open3"

RSpec.describe TestReportKit::DiffCoverage do
  let(:config) do
    TestReportKit.configure do |c|
      c.project_root = "/app"
      c.diff_base_branch = "main"
      c.diff_coverage_threshold = 90
    end
    TestReportKit.configuration
  end

  let(:coverage_data) do
    {
      "/app/app/services/cart_optimizer.rb" => {
        "lines" => [1, 1, nil, 1, 0, 1, nil, nil, nil, 1, 1, nil, nil, 1, 0, nil, nil, nil, nil, nil, nil, nil, nil, nil, 0, 0, 0, nil, nil]
      },
      "/app/app/models/order.rb" => {
        "lines" => [1, 1, 1, nil, 1, 0, 0, nil, 1, nil]
      }
    }
  end

  let(:diff_coverage) { described_class.new(coverage_data: coverage_data, config: config) }

  describe "#parse_git_diff" do
    let(:patch) { File.read(File.join(FIXTURES_PATH, "sample.patch")) }

    it "extracts changed lines from Ruby app/ and lib/ files only" do
      result = diff_coverage.parse_git_diff(patch)

      expect(result.keys).to contain_exactly(
        "app/services/cart_optimizer.rb",
        "app/models/order.rb",
        "app/services/pricing_engine.rb"
      )
    end

    it "skips spec files, config files, and non-Ruby files" do
      result = diff_coverage.parse_git_diff(patch)

      expect(result.keys).not_to include("spec/models/order_spec.rb")
      expect(result.keys).not_to include("config/routes.rb")
      expect(result.keys).not_to include("README.md")
    end

    it "parses hunk headers with count" do
      result = diff_coverage.parse_git_diff(patch)

      # cart_optimizer: @@ -3,0 +4,3 @@ → lines 4,5,6
      expect(result["app/services/cart_optimizer.rb"]).to include(4, 5, 6)
    end

    it "parses hunk headers with count=1 (replacement)" do
      result = diff_coverage.parse_git_diff(patch)

      # cart_optimizer: @@ -10,1 +14,1 @@ → line 14
      expect(result["app/services/cart_optimizer.rb"]).to include(14)
    end

    it "parses multi-line additions" do
      result = diff_coverage.parse_git_diff(patch)

      # cart_optimizer: @@ -20,0 +25,4 @@ → lines 25,26,27,28
      expect(result["app/services/cart_optimizer.rb"]).to include(25, 26, 27, 28)
    end

    it "handles new files (all lines are additions)" do
      result = diff_coverage.parse_git_diff(patch)

      # pricing_engine: @@ -0,0 +1,5 @@ → lines 1,2,3,4,5
      expect(result["app/services/pricing_engine.rb"]).to eq([1, 2, 3, 4, 5])
    end

    it "handles empty diff" do
      result = diff_coverage.parse_git_diff("")
      expect(result).to be_empty
    end

    it "handles diff with only deleted lines" do
      patch_delete = <<~PATCH
        diff --git a/app/models/user.rb b/app/models/user.rb
        index aaa..bbb 100644
        --- a/app/models/user.rb
        +++ b/app/models/user.rb
        @@ -5,2 +5,0 @@
      PATCH
      result = diff_coverage.parse_git_diff(patch_delete)
      expect(result).to be_empty
    end

    it "does not add the lines of a file whose header it cannot read to the file before it" do
      # git writes a path that has a double quote, a backslash or a control
      # character in it as a quoted string, whatever core.quotePath says.
      patch_quoted = <<~'PATCH'
        diff --git a/app/models/order.rb b/app/models/order.rb
        index aaa..bbb 100644
        --- a/app/models/order.rb
        +++ b/app/models/order.rb
        @@ -2 +2 @@ class Order
        diff --git "a/docs/note \"urgenti\".md" "b/docs/note \"urgenti\".md"
        new file mode 100644
        index 0000000..ccc
        --- /dev/null
        +++ "b/docs/note \"urgenti\".md"
        @@ -0,0 +1,5 @@
      PATCH

      expect(diff_coverage.parse_git_diff(patch_quoted)).to eq("app/models/order.rb" => [2])
    end
  end

  describe "#call" do
    before do
      allow(diff_coverage).to receive(:run_git_diff).and_return(
        File.read(File.join(FIXTURES_PATH, "sample.patch"))
      )
      allow(diff_coverage).to receive(:git_merge_base).and_return("abc1234")
      allow(diff_coverage).to receive(:git_head_sha).and_return("def5678")
    end

    it "returns a Result struct" do
      result = diff_coverage.call
      expect(result).to be_a(TestReportKit::DiffCoverage::Result)
    end

    it "computes overall diff coverage" do
      result = diff_coverage.call
      expect(result.total_changed_lines).to be > 0
      expect(result.executable_changed_lines).to be > 0
      expect(result.covered_changed_lines).to be >= 0
      expect(result.diff_coverage_pct).to be_a(Float)
    end

    it "cross-references coverage correctly for cart_optimizer" do
      result = diff_coverage.call
      cart = result.files.find { |f| f.path == "app/services/cart_optimizer.rb" }

      # Lines 4,5,6,14,25,26,27,28 are changed
      # Line 4 → coverage[3] = 1 (covered)
      # Line 5 → coverage[4] = 0 (uncovered)
      # Line 6 → coverage[5] = 1 (covered)
      # Line 14 → coverage[13] = 1 (covered)
      # Line 25 → coverage[24] = 0 (uncovered)
      # Line 26 → coverage[25] = 0 (uncovered)
      # Line 27 → coverage[26] = 0 (uncovered)
      # Line 28 → coverage[27] = nil (non-executable)
      expect(cart.covered_lines).to contain_exactly(4, 6, 14)
      expect(cart.uncovered_lines).to contain_exactly(5, 25, 26, 27)
      expect(cart.non_executable_lines).to contain_exactly(28)
    end

    it "cross-references coverage correctly for order" do
      result = diff_coverage.call
      order = result.files.find { |f| f.path == "app/models/order.rb" }

      # Lines 6,7 are changed
      # Line 6 → coverage[5] = 0 (uncovered)
      # Line 7 → coverage[6] = 0 (uncovered)
      expect(order.covered_lines).to be_empty
      expect(order.uncovered_lines).to contain_exactly(6, 7)
    end

    it "marks files not in SimpleCov as not_loaded" do
      result = diff_coverage.call
      pricing = result.files.find { |f| f.path == "app/services/pricing_engine.rb" }

      expect(pricing.not_loaded).to be true
      expect(pricing.uncovered_lines).to eq([1, 2, 3, 4, 5])
      expect(pricing.diff_coverage_pct).to eq(0.0)
    end

    it "computes threshold pass/fail" do
      result = diff_coverage.call
      # With many uncovered lines, should be below 90% threshold
      expect(result.passed).to be false
      expect(result.threshold).to eq(90)
    end

    it "sorts files by coverage ascending (worst first)" do
      result = diff_coverage.call
      pcts = result.files.map(&:diff_coverage_pct)
      expect(pcts).to eq(pcts.sort)
    end

    it "returns nil for empty diff" do
      allow(diff_coverage).to receive(:run_git_diff).and_return("")
      expect(diff_coverage.call).to be_nil
    end

    it "returns nil when git diff fails" do
      allow(diff_coverage).to receive(:run_git_diff).and_return(nil)
      expect { expect(diff_coverage.call).to be_nil }.to output(/git diff failed/).to_stderr
    end

    it "includes base/head sha info" do
      result = diff_coverage.call
      expect(result.base_branch).to eq("main")
      expect(result.base_sha).to eq("abc1234")
      expect(result.head_sha).to eq("def5678")
    end
  end

  describe "legacy SimpleCov format (array instead of hash)" do
    let(:coverage_data) do
      {
        "/app/app/services/cart_optimizer.rb" => [1, 1, nil, 1, 0, 1, nil, nil, nil, 1, 1, nil, nil, 1, 0, nil, nil, nil, nil, nil, nil, nil, nil, nil, 0, 0, 0, nil, nil],
        "/app/app/models/order.rb" => [1, 1, 1, nil, 1, 0, 0, nil, 1, nil]
      }
    end

    before do
      allow(diff_coverage).to receive(:run_git_diff).and_return(
        File.read(File.join(FIXTURES_PATH, "sample.patch"))
      )
      allow(diff_coverage).to receive(:git_merge_base).and_return("abc1234")
      allow(diff_coverage).to receive(:git_head_sha).and_return("def5678")
    end

    it "handles array-format coverage data" do
      result = diff_coverage.call
      cart = result.files.find { |f| f.path == "app/services/cart_optimizer.rb" }
      expect(cart.covered_lines).to contain_exactly(4, 6, 14)
    end
  end

  describe "git argument safety" do
    # Git refname rules permit `;`, `|`, `&` and `$()` (and `${IFS}` works around the
    # ban on spaces). Before argv-form calls, `diff_base_branch` was interpolated into
    # a backtick string, so any ref that came from ENV, YAML or a CI variable rather
    # than a literal executed as a shell command.
    let(:malicious_refs) do
      [
        "main; touch /tmp/pwned",
        "main && touch /tmp/pwned",
        "main | touch /tmp/pwned",
        "main$(touch /tmp/pwned)",
        "main`touch /tmp/pwned`",
        "--upload-pack=touch /tmp/pwned",
        "main\ntouch /tmp/pwned"
      ]
    end

    let(:evil_config) do
      TestReportKit.configure do |c|
        c.project_root = "/app"
        c.diff_base_branch = "main; touch /tmp/trk_pwned"
      end
      TestReportKit.configuration
    end

    let(:evil_diff_coverage) { described_class.new(coverage_data: coverage_data, config: evil_config) }

    it "rejects every shell metacharacter payload without spawning a process" do
      # Asserting only `be_nil` would be vacuous: in a checkout where neither `main`
      # nor `origin/main` resolves, the OLD vulnerable code also returned nil — while
      # still executing the payload. The load-bearing assertion is that git is never
      # invoked at all, which is environment-independent.
      aggregate_failures do
        malicious_refs.each do |ref|
          TestReportKit.configure do |c|
            c.project_root = "/app"
            c.diff_base_branch = ref
          end
          subject = described_class.new(coverage_data: coverage_data, config: TestReportKit.configuration)
          allow(Open3).to receive(:capture3)

          expect { subject.send(:resolve_base_ref) }.to output(/not a usable branch name/).to_stderr
          expect(Open3).not_to have_received(:capture3), "expected #{ref.inspect} to never reach git"
        end
      end
    end

    it "accepts ordinary refs including slashes, dots and dashes" do
      aggregate_failures do
        ["main", "develop", "release/2.1", "feature/foo-bar", "v1.0.0", "origin/main",
           "développement", "主分支", "fix+plus", "_private"].each do |ref|
          TestReportKit.configure do |c|
            c.project_root = "/app"
            c.diff_base_branch = ref
          end
          subject = described_class.new(coverage_data: coverage_data, config: TestReportKit.configuration)
          allow(subject).to receive(:git_capture).and_return("abcdef0123456789\n")
          expect(subject.send(:resolve_base_ref)).to eq("abcdef012345"), "expected #{ref.inspect} to be allowed"
        end
      end
    end

    it "skips diff coverage instead of raising on a non-UTF-8 ref" do
      # `call` is unrescued in Runner, so an encoding error here would abort the
      # entire report rather than degrade to "no diff coverage".
      TestReportKit.configure do |c|
        c.project_root = "/app"
        c.diff_base_branch = "main\xFF".dup.force_encoding("ASCII-8BIT")
      end
      subject = described_class.new(coverage_data: coverage_data, config: TestReportKit.configuration)

      expect { expect(subject.send(:resolve_base_ref)).to be_nil }
        .to output(/not a usable branch name/).to_stderr
    end

    it "does not mutate the configured branch string's encoding" do
      original = "main".dup.force_encoding("ASCII-8BIT")
      TestReportKit.configure do |c|
        c.project_root = "/app"
        c.diff_base_branch = original
      end
      subject = described_class.new(coverage_data: coverage_data, config: TestReportKit.configuration)
      allow(subject).to receive(:git_capture).and_return("abcdef0123456789\n")

      subject.send(:resolve_base_ref)
      expect(original.encoding.to_s).to eq("ASCII-8BIT")
    end

    it "passes each git argument separately so no shell parses them" do
      expect(Open3).to receive(:capture3)
        .with("git", "rev-parse", "--verify", "main")
        .and_return(["abcdef0123456789\n", "", instance_double(Process::Status, success?: true)])

      expect(diff_coverage.send(:resolve_base_ref)).to eq("abcdef012345")
    end

    it "switches git's path quoting off for the diff, ahead of the subcommand" do
      allow(Open3).to receive(:capture3).and_return(["abcdef0123456789\n", "", git_status(true)])

      diff_coverage.send(:run_git_diff)

      expect(Open3).to have_received(:capture3)
        .with("git", "-c", "core.quotePath=false", "diff", "abcdef012345...HEAD", any_args)
    end

    it "returns nil rather than raising when git is absent" do
      allow(Open3).to receive(:capture3).and_raise(Errno::ENOENT)
      expect(diff_coverage.send(:git_capture, "rev-parse", "HEAD")).to be_nil
    end

    it "returns nil when git exits non-zero" do
      allow(Open3).to receive(:capture3)
        .and_return(["", "fatal: bad revision", instance_double(Process::Status, success?: false)])
      expect(diff_coverage.send(:git_capture, "rev-parse", "nope")).to be_nil
    end
  end

  def git_status(success)
    instance_double(Process::Status, success?: success)
  end

  # The arguments of a stubbed git call from its subcommand on: `-c key=value`
  # pairs come before the subcommand.
  def without_git_options(arguments)
    arguments = arguments.drop(2) while arguments.first == "-c"
    arguments
  end

  # Runs the example as if no UTF-8 locale were set (Ruby then reads files and
  # tags subprocess output as US-ASCII), whatever locale the suite runs under.
  def with_default_external(encoding)
    original_external = Encoding.default_external
    original_verbose = $VERBOSE
    $VERBOSE = nil
    Encoding.default_external = encoding
    $VERBOSE = original_verbose
    yield
  ensure
    $VERBOSE = nil
    Encoding.default_external = original_external
    $VERBOSE = original_verbose
  end

  describe "#unavailable_reason" do
    let(:sample_patch) { File.read(File.join(FIXTURES_PATH, "sample.patch"), encoding: "UTF-8") }

    # Keyed by subcommand, or by the whole argument list where two calls of the
    # same subcommand must answer differently.
    def stub_git(responses)
      allow(Open3).to receive(:capture3) do |_git, *arguments|
        subcommand, *args = without_git_options(arguments)
        stdout, stderr, success = responses.fetch([subcommand, *args]) { responses.fetch(subcommand) }
        [stdout, stderr, git_status(success)]
      end
    end

    let(:repository_readable) { { %w[rev-parse --git-dir] => [".git\n", "", true] } }

    it "is nil before #call and when the diff was computed", :aggregate_failures do
      stub_git("rev-parse" => ["abcdef0123456789\n", "", true], "diff" => [sample_patch, "", true],
               "merge-base" => ["abc1234\n", "", true])

      expect(diff_coverage.unavailable_reason).to be_nil
      expect { expect(diff_coverage.call).to be_a(described_class::Result) }.not_to output.to_stderr
      expect(diff_coverage.unavailable_reason).to be_nil
    end

    it "is nil for a legitimately empty diff", :aggregate_failures do
      stub_git("rev-parse" => ["abcdef0123456789\n", "", true], "diff" => ["", "", true])

      expect { expect(diff_coverage.call).to be_nil }.not_to output.to_stderr
      expect(diff_coverage.unavailable_reason).to be_nil
    end

    it "is nil when the diff touches no app/ or lib/ Ruby file", :aggregate_failures do
      docs_only = "diff --git a/README.md b/README.md\n@@ -1,0 +2,1 @@\n+hello\n"
      stub_git("rev-parse" => ["abcdef0123456789\n", "", true], "diff" => [docs_only, "", true])

      expect { expect(diff_coverage.call).to be_nil }.not_to output.to_stderr
      expect(diff_coverage.unavailable_reason).to be_nil
    end

    it "explains an unresolvable base branch and warns once", :aggregate_failures do
      stub_git(repository_readable.merge("rev-parse" => ["", "fatal: Needed a single revision", false]))

      expect { expect(diff_coverage.call).to be_nil }
        .to output(/\ATestReportKit: base branch "main" was not found locally or as origin\/main.*shallow.*\n\z/).to_stderr
      expect(diff_coverage.unavailable_reason)
        .to eq('base branch "main" was not found locally or as origin/main (shallow or single-branch clone?)')
      expect(Open3).to have_received(:capture3).with("git", "rev-parse", "--verify", "main")
      expect(Open3).to have_received(:capture3).with("git", "rev-parse", "--verify", "origin/main")
    end

    it "blames the base branch whatever language git answers in, as long as it can read the repository" do
      stub_git(repository_readable.merge("rev-parse" => ["", "fatal: \u00C8 necessaria una singola revisione", false]))

      expect { diff_coverage.call }.to output(/not found/).to_stderr
      expect(diff_coverage.unavailable_reason)
        .to eq('base branch "main" was not found locally or as origin/main (shallow or single-branch clone?)')
    end

    it "does not blame the base branch when git refuses the repository itself", :aggregate_failures do
      refusal = "fatal: detected dubious ownership in repository at '/app'\n" \
                "To add an exception for this directory, call:\n\n" \
                "\tgit config --global --add safe.directory /app\n"
      stub_git("rev-parse" => ["", refusal, false])

      expect { expect(diff_coverage.call).to be_nil }
        .to output(/\ATestReportKit: git cannot use this repository: fatal: detected dubious ownership[^\n]*\n\z/).to_stderr
      expect(diff_coverage.unavailable_reason)
        .to eq("git cannot use this repository: fatal: detected dubious ownership in repository at '/app'")
      expect(Open3).to have_received(:capture3).with("git", "rev-parse", "--git-dir")
    end

    it "still gives a reason when git refuses the repository without a word" do
      stub_git("rev-parse" => ["", "", false])

      expect { diff_coverage.call }.to output(/git cannot use this repository/).to_stderr
      expect(diff_coverage.unavailable_reason).to eq("git cannot use this repository")
    end

    it "quotes git's fatal line, not a warning or hint printed before it", :aggregate_failures do
      stub_git("rev-parse" => ["abcdef0123456789\n", "", true],
               "diff" => ["", "warning: unable to access '/root/.config/git/attributes'\nhint: check it\n\nfatal: real cause\n", false])

      expect { expect(diff_coverage.call).to be_nil }.to output(/fatal: real cause/).to_stderr
      expect(diff_coverage.unavailable_reason).to eq('git diff against base branch "main" failed: fatal: real cause')
    end

    it "falls back to whatever git printed when no line says fatal or error", :aggregate_failures do
      stub_git("rev-parse" => ["abcdef0123456789\n", "", true],
               "diff" => ["", "\nwarning: only this\n", false])
      expect { diff_coverage.call }.to output.to_stderr
      expect(diff_coverage.unavailable_reason).to eq('git diff against base branch "main" failed: warning: only this')

      stub_git("rev-parse" => ["abcdef0123456789\n", "", true],
               "diff" => ["", "warning: noise\nerrore irreversibile: causa\n", false])
      expect { diff_coverage.call }.to output.to_stderr
      expect(diff_coverage.unavailable_reason)
        .to eq('git diff against base branch "main" failed: errore irreversibile: causa')
    end

    it "explains a failed git diff, quoting git's own message", :aggregate_failures do
      stub_git("rev-parse" => ["abcdef0123456789\n", "", true],
               "diff" => ["", "fatal: abcdef012345...HEAD: no merge base\nhint: more\n", false])

      expect { expect(diff_coverage.call).to be_nil }
        .to output(/\ATestReportKit: git diff against base branch "main" failed.*\n\z/).to_stderr
      expect(diff_coverage.unavailable_reason)
        .to eq('git diff against base branch "main" failed: fatal: abcdef012345...HEAD: no merge base (shallow clone?)')
    end

    it "says so when the working directory is not a git repository" do
      stub_git("rev-parse" => ["", "fatal: not a git repository (or any of the parent directories): .git\n", false])

      expect { diff_coverage.call }.to output(/not a git repository/).to_stderr
      expect(diff_coverage.unavailable_reason).to eq("the working directory is not a git repository")
    end

    it "says so when git is not installed", :aggregate_failures do
      allow(Open3).to receive(:capture3).and_raise(Errno::ENOENT)

      expect { expect(diff_coverage.call).to be_nil }.to output(/\ATestReportKit: git is not installed.*\n\z/).to_stderr
      expect(diff_coverage.unavailable_reason).to eq("git is not installed or not on PATH")
    end

    it "explains an invalid branch name without running git", :aggregate_failures do
      TestReportKit.configure do |c|
        c.project_root = "/app"
        c.diff_base_branch = "main; touch /tmp/pwned"
      end
      subject = described_class.new(coverage_data: coverage_data, config: TestReportKit.configuration)
      allow(Open3).to receive(:capture3)

      expect { expect(subject.call).to be_nil }
        .to output(/\ATestReportKit: diff_base_branch .* is not a usable branch name.*\n\z/).to_stderr
      expect(subject.unavailable_reason).to eq('diff_base_branch "main; touch /tmp/pwned" is not a usable branch name')
      expect(Open3).not_to have_received(:capture3)
    end

    it "still gives a reason when the diff comes back nil without one" do
      allow(diff_coverage).to receive(:run_git_diff).and_return(nil)

      expect { diff_coverage.call }.to output(/TestReportKit: git diff failed/).to_stderr
      expect(diff_coverage.unavailable_reason).to eq("git diff failed")
    end

    it "keeps the reason, and warns again, on a second #call", :aggregate_failures do
      stub_git(repository_readable.merge("rev-parse" => ["", "fatal: Needed a single revision", false]))
      expect { diff_coverage.call }.to output(/not found/).to_stderr

      expect { expect(diff_coverage.call).to be_nil }.to output(/\A[^\n]*not found[^\n]*\n\z/).to_stderr
      expect(diff_coverage.unavailable_reason).to match(/not found/)
    end

    it "clears a previous reason once the diff can be computed" do
      allow(diff_coverage).to receive(:run_git_diff).and_return(nil, "")
      expect { diff_coverage.call }.to output.to_stderr

      diff_coverage.call

      expect(diff_coverage.unavailable_reason).to be_nil
    end
  end

  describe "against a real git repository" do
    let(:repo) { Dir.mktmpdir("trk-diff-") }
    let(:hermetic_env) do
      { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1" }
    end
    let(:repo_config) do
      TestReportKit.configure do |c|
        c.project_root = repo
        c.diff_base_branch = "main"
        c.diff_coverage_threshold = 90
      end
      TestReportKit.configuration
    end
    let(:model_path) { File.join(repo, "app/models/farmacia.rb") }
    let(:repo_coverage) { { model_path => { "lines" => [1, 1, 0, nil, nil] } } }
    let(:repo_diff_coverage) { described_class.new(coverage_data: repo_coverage, config: repo_config) }

    def git!(*args, dir: repo)
      output, status = Open3.capture2e(
        hermetic_env, "git", "-c", "user.name=Spec", "-c", "user.email=spec@example.com",
        "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always", *args, chdir: dir
      )
      raise "git #{args.join(' ')} failed: #{output}" unless status.success?

      output
    end

    before do
      skip "git is not available" unless system("git", "--version", out: File::NULL, err: File::NULL)

      FileUtils.mkdir_p(File.dirname(model_path))
      File.write(model_path, "class Farmacia\nend\n")
      git!("init", "--quiet")
      git!("symbolic-ref", "HEAD", "refs/heads/main") # `init --initial-branch` needs git >= 2.28
      git!("add", "-A")
      git!("commit", "--quiet", "-m", "base")
      git!("checkout", "--quiet", "-b", "feature")
      File.write(model_path, "class Farmacia\n  def aperta?\n    true # \u00E8 aperta perch\u00E9 s\u00EC\n  end\nend\n",
                 encoding: "UTF-8")
      git!("commit", "--quiet", "-am", "feature")
    end

    after { FileUtils.rm_rf(repo) }

    it "computes diff coverage and leaves the reason nil", :aggregate_failures do
      result = Dir.chdir(repo) { repo_diff_coverage.call }

      expect(repo_diff_coverage.unavailable_reason).to be_nil
      expect(result.files.map(&:path)).to eq(["app/models/farmacia.rb"])
      expect(result.files.first.covered_lines).to eq([2])
      expect(result.files.first.uncovered_lines).to eq([3])
    end

    it "reads non-ASCII diffs and sources when the locale is not UTF-8", :aggregate_failures do
      result = with_default_external(Encoding::US_ASCII) { Dir.chdir(repo) { repo_diff_coverage.call } }

      uncovered = result.files.first.uncovered_content.find { |entry| entry[:type] == :uncovered }
      expect(uncovered[:content]).to eq("    true # \u00E8 aperta perch\u00E9 s\u00EC")
      expect(uncovered[:content].encoding).to eq(Encoding::UTF_8)
      expect(repo_diff_coverage.unavailable_reason).to be_nil
    end

    it "reports a missing base branch instead of looking like an empty diff", :aggregate_failures do
      repo_config.diff_base_branch = "release"

      expect { expect(Dir.chdir(repo) { repo_diff_coverage.call }).to be_nil }
        .to output(/base branch "release" was not found/).to_stderr
      expect(repo_diff_coverage.unavailable_reason).to match(/base branch "release" was not found locally or as origin\/release/)
    end

    it "reports a shallow single-branch clone, where the base branch does not exist", :aggregate_failures do
      shallow = Dir.mktmpdir("trk-shallow-")
      git!("clone", "--quiet", "--depth", "1", "--branch", "feature", "file://#{repo}", shallow, dir: Dir.tmpdir)
      repo_config.project_root = shallow

      expect { expect(Dir.chdir(shallow) { repo_diff_coverage.call }).to be_nil }.to output(/shallow/).to_stderr
      expect(repo_diff_coverage.unavailable_reason).to match(/base branch "main" was not found/)
    ensure
      FileUtils.rm_rf(shallow) if shallow
    end

    it "reports a base branch that shares no history with HEAD", :aggregate_failures do
      git!("checkout", "--quiet", "--orphan", "unrelated")
      git!("commit", "--quiet", "-m", "unrelated root")

      expect { expect(Dir.chdir(repo) { repo_diff_coverage.call }).to be_nil }.to output(/git diff against/).to_stderr
      expect(repo_diff_coverage.unavailable_reason).to match(/\Agit diff against base branch "main" failed/)
    end

    it "reports a directory that is not a git repository", :aggregate_failures do
      outside = Dir.mktmpdir("trk-norepo-")
      repo_config.project_root = outside
      # Stops git from discovering a repository above the temp dir, if there is one.
      original_ceiling = ENV["GIT_CEILING_DIRECTORIES"]
      ENV["GIT_CEILING_DIRECTORIES"] = File.dirname(File.realpath(outside))

      expect { expect(Dir.chdir(outside) { repo_diff_coverage.call }).to be_nil }
        .to output(/\ATestReportKit: [^\n]+ \u2014 skipping diff coverage\n\z/).to_stderr
      # The exact wording depends on git's (localisable) message.
      expect(repo_diff_coverage.unavailable_reason).to be_a(String)
    ensure
      ENV["GIT_CEILING_DIRECTORIES"] = original_ceiling
      FileUtils.rm_rf(outside) if outside
    end

    it "reports a repository git refuses to use, rather than a missing base branch", :aggregate_failures do
      # What a bind-mounted checkout owned by another user looks like to git.
      original = ENV["GIT_TEST_ASSUME_DIFFERENT_OWNER"]
      ENV["GIT_TEST_ASSUME_DIFFERENT_OWNER"] = "1"
      skip "this git does not check repository ownership" if system("git", "rev-parse", "--git-dir", chdir: repo,
                                                                    out: File::NULL, err: File::NULL)

      expect { expect(Dir.chdir(repo) { repo_diff_coverage.call }).to be_nil }
        .to output(/\ATestReportKit: git cannot use this repository: [^\n]+\n\z/).to_stderr
      expect(repo_diff_coverage.unavailable_reason).to start_with("git cannot use this repository: ")
      expect(repo_diff_coverage.unavailable_reason).not_to match(/not found|shallow/)
    ensure
      ENV["GIT_TEST_ASSUME_DIFFERENT_OWNER"] = original
    end

    it "is not thrown off by a git config that changes the diff prefixes", :aggregate_failures do
      # With diff.noprefix the header reads `diff --git app/... app/...`; no file
      # would be recognised and the run would look like "no changes".
      git!("config", "diff.noprefix", "true")
      git!("config", "diff.mnemonicPrefix", "true")

      result = Dir.chdir(repo) { repo_diff_coverage.call }

      expect(result).not_to be_nil
      expect(result.files.map(&:path)).to eq(["app/models/farmacia.rb"])
    end

    it "counts only the changed lines when the git config widens hunks (diff.interHunkContext)" do
      # With inter-hunk context git fuses nearby hunks, and the fused hunk's line
      # count includes the unchanged lines in between.
      hours_path = File.join(repo, "app/models/orario.rb")
      git!("checkout", "--quiet", "main")
      File.write(hours_path, (1..10).map { |n| "# riga #{n}\n" }.join)
      git!("add", "-A")
      git!("commit", "--quiet", "-m", "orario")
      git!("checkout", "--quiet", "feature")
      git!("merge", "--quiet", "-m", "merge main", "main")
      File.write(hours_path, (1..10).map { |n| [2, 8].include?(n) ? "# riga #{n} cambiata\n" : "# riga #{n}\n" }.join)
      git!("commit", "--quiet", "-am", "due righe")
      git!("config", "diff.interHunkContext", "10")

      result = Dir.chdir(repo) { repo_diff_coverage.call }

      expect(result.files.find { |file| file.path == "app/models/orario.rb" }.changed_lines).to eq([2, 8])
    end

    it "resolves the base through origin/ on a detached merge commit, as a pull_request CI checkout is", :aggregate_failures do
      git!("checkout", "--quiet", "main")
      File.write(File.join(repo, "README.md"), "moved on\n")
      git!("add", "-A")
      git!("commit", "--quiet", "-m", "main moves on")
      checkout = Dir.mktmpdir("trk-ci-")
      git!("clone", "--quiet", "file://#{repo}", checkout, dir: Dir.tmpdir)
      git!("checkout", "--quiet", "--detach", "origin/main", dir: checkout)
      git!("merge", "--quiet", "--no-ff", "-m", "Merge feature into main", "origin/feature", dir: checkout)
      git!("branch", "--quiet", "-D", "main", dir: checkout)
      repo_config.project_root = checkout
      checkout_coverage = { File.join(checkout, "app/models/farmacia.rb") => { "lines" => [1, 1, 0, nil, nil] } }
      subject = described_class.new(coverage_data: checkout_coverage, config: repo_config)

      result = nil
      expect { result = Dir.chdir(checkout) { subject.call } }.not_to output.to_stderr

      expect(subject.unavailable_reason).to be_nil
      expect(result.files.map(&:path)).to eq(["app/models/farmacia.rb"])
      expect(result.files.first.uncovered_lines).to eq([3])
      expect(result.diff_coverage_pct).to eq(50.0)
    ensure
      FileUtils.rm_rf(checkout) if checkout
    end

    # By default (core.quotePath) git writes a path that has non-ASCII bytes as a
    # quoted, octal-escaped string: `diff --git "a/app/models/caff\303\250.rb" ...`.
    context "with file names that are not plain ASCII words" do
      let(:accented_path) { File.join(repo, "app/models/caffè.rb") }
      let(:spaced_path) { File.join(repo, "app/models/orario apertura.rb") }
      let(:city_source) { "class Citta\n  def nome\n    'Roma'\n  end\n\n  def cap\n    '00100'\n  end\nend\n" }
      let(:repo_coverage) do
        {
          accented_path => { "lines" => [1, 1, 0, nil, nil] },
          spaced_path => { "lines" => [1, nil] },
          File.join(repo, "app/models/citta.rb") => { "lines" => [1, 1, 1, nil, nil, 1, 0, nil, nil] }
        }
      end
      let(:result) { Dir.chdir(repo) { repo_diff_coverage.call } }
      let(:files_by_path) { result.files.to_h { |file| [file.path, file] } }

      before do
        # Set in the repository so the examples mean the same whatever the git
        # configuration of the machine running them says.
        git!("config", "core.quotePath", "true")

        git!("checkout", "--quiet", "main")
        File.write(File.join(repo, "app/models/città.rb"), city_source, encoding: "UTF-8")
        git!("add", "-A")
        git!("commit", "--quiet", "-m", "base with a non-ASCII file name")

        git!("checkout", "--quiet", "-B", "feature", "main")
        File.write(accented_path, "class Caffe\n  def ristretto?\n    false\n  end\nend\n", encoding: "UTF-8")
        File.write(spaced_path, "class OrarioApertura\nend\n", encoding: "UTF-8")
        # Renamed to an ASCII name: only the old side of the header is quoted.
        git!("mv", "app/models/città.rb", "app/models/citta.rb")
        File.write(File.join(repo, "app/models/citta.rb"), city_source.sub("00100", "00199"), encoding: "UTF-8")
        git!("add", "-A")
        git!("commit", "--quiet", "-m", "feature with non-ASCII, spaced and renamed files")
      end

      it "counts a changed file whose name has non-ASCII characters", :aggregate_failures do
        accented = files_by_path.fetch("app/models/caffè.rb")

        expect(accented.not_loaded).to be false
        expect(accented.covered_lines).to eq([1, 2])
        expect(accented.uncovered_lines).to eq([3])
        expect(accented.uncovered_content).to include({ type: :uncovered, line: 3, content: "    false" })
        expect(repo_diff_coverage.unavailable_reason).to be_nil
      end

      it "counts it when the locale is not UTF-8 too", :aggregate_failures do
        accented = with_default_external(Encoding::US_ASCII) { files_by_path.fetch("app/models/caffè.rb") }

        expect(accented.path.encoding).to eq(Encoding::UTF_8)
        expect(accented.not_loaded).to be false
        expect(accented.covered_lines).to eq([1, 2])
        expect(accented.uncovered_lines).to eq([3])
      end

      it "counts a file renamed from a non-ASCII name under its new name", :aggregate_failures do
        renamed = files_by_path.fetch("app/models/citta.rb")

        expect(renamed.changed_lines).to eq([7])
        expect(renamed.uncovered_lines).to eq([7])
        expect(files_by_path).not_to have_key("app/models/città.rb")
      end

      it "keeps counting a file whose name has a space", :aggregate_failures do
        expect(files_by_path.fetch("app/models/orario apertura.rb").covered_lines).to eq([1])
        expect(files_by_path.keys).to contain_exactly(
          "app/models/caffè.rb", "app/models/citta.rb", "app/models/orario apertura.rb"
        )
        expect(result.diff_coverage_pct).to eq(60.0)
      end

      context "next to files whose names git quotes whatever core.quotePath says" do
        before do
          # In diff order the first comes right after citta.rb and the second after
          # every file under app/.
          File.write(File.join(repo, "app/models/orario \"ridotto\".rb"), "class OrarioRidotto\n  APERTO = false\nend\n")
          FileUtils.mkdir_p(File.join(repo, "docs"))
          File.write(File.join(repo, "docs/note \\urgenti.md"), "uno\ndue\ntre\n")
          git!("add", "-A")
          git!("commit", "--quiet", "-m", "feature with a double quote and a backslash in file names")
        end

        it "does not add their changed lines to the file before them", :aggregate_failures do
          expect(files_by_path.fetch("app/models/citta.rb").changed_lines).to eq([7])
          expect(files_by_path.fetch("app/models/orario apertura.rb").changed_lines).to eq([1, 2])
          expect(files_by_path.keys).to contain_exactly(
            "app/models/caffè.rb", "app/models/citta.rb", "app/models/orario apertura.rb"
          )
          expect(result.diff_coverage_pct).to eq(60.0)
        end
      end
    end
  end

  describe "encoding" do
    let(:project) { Dir.mktmpdir("trk-enc-") }
    let(:project_config) do
      TestReportKit.configure do |c|
        c.project_root = project
        c.diff_base_branch = "main"
      end
      TestReportKit.configuration
    end
    let(:source_path) { File.join(project, "app/models/farmacia.rb") }
    let(:project_coverage) { { source_path => { "lines" => [1, 0, 0, nil] } } }
    let(:project_diff_coverage) { described_class.new(coverage_data: project_coverage, config: project_config) }
    let(:uncovered_lines) do
      project_diff_coverage.call.files.first.uncovered_content
                           .select { |entry| entry[:type] == :uncovered }.map { |entry| entry[:content] }
    end

    def write_source(bytes)
      FileUtils.mkdir_p(File.dirname(source_path))
      File.binwrite(source_path, bytes)
    end

    def stub_diff(diff_text)
      allow(Open3).to receive(:capture3) do |_git, *arguments|
        [without_git_options(arguments).first == "diff" ? diff_text : "abcdef0123456789\n", "", git_status(true)]
      end
    end

    around { |example| with_default_external(Encoding::US_ASCII) { example.run } }
    after { FileUtils.rm_rf(project) }

    it "treats git output as UTF-8 instead of raising on non-ASCII diff lines", :aggregate_failures do
      write_source("class Farmacia\n  NOME = 'Citt\xC3\xA0'\n  ALTRO = 1\nend\n".b)
      stub_diff("diff --git a/app/models/farmacia.rb b/app/models/farmacia.rb\n@@ -1,0 +2,2 @@\n+  NOME = 'Citt\xC3\xA0'\n+  ALTRO = 1\n"
        .b.force_encoding(Encoding::US_ASCII))

      expect(uncovered_lines).to eq(["  NOME = 'Citt\u00E0'", "  ALTRO = 1"])
      expect(uncovered_lines.map(&:encoding).uniq).to eq([Encoding::UTF_8])
    end

    it "replaces bytes that are not valid UTF-8 in a source file", :aggregate_failures do
      write_source("class Farmacia\n  NOME = 'Citt\xE0'\n  ALTRO = 1\nend\n".b) # ISO-8859-1
      stub_diff("diff --git a/app/models/farmacia.rb b/app/models/farmacia.rb\n@@ -1,0 +2,2 @@\n+x\n+y\n")

      expect(uncovered_lines).to eq(["  NOME = 'Citt\uFFFD'", "  ALTRO = 1"])
      expect(uncovered_lines).to all(be_valid_encoding)
    end

    it "replaces invalid bytes in the diff itself" do
      result = project_diff_coverage.parse_git_diff(
        "diff --git a/app/models/farmacia.rb b/app/models/farmacia.rb\n@@ -1,0 +2,1 @@\n+  X = '\xFF\xFE'\n".b
      )

      expect(result).to eq("app/models/farmacia.rb" => [2])
    end

    it "strips a UTF-8 byte order mark from the first source line" do
      write_source("\xEF\xBB\xBFclass Farmacia\n  A = 1\n  B = 2\nend\n".b)
      stub_diff("diff --git a/app/models/farmacia.rb b/app/models/farmacia.rb\n@@ -1,0 +2,1 @@\n+x\n")

      context_line = project_diff_coverage.call.files.first.uncovered_content.find { |entry| entry[:type] == :context }
      expect(context_line[:content]).to eq("class Farmacia")
    end
  end
end
