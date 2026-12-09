# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "git_info"
require_relative "text"

module TestReportKit
  class SummaryExporter
    include Text

    # diff_unavailable_reason: why there is no diff coverage result (nil when there
    # is nothing to explain). Untrusted text: it can quote a branch name and git's
    # stderr.
    def initialize(metrics:, diff_coverage:, config: TestReportKit.configuration, diff_unavailable_reason: nil)
      @metrics                 = metrics
      @diff_coverage           = diff_coverage
      @config                  = config
      @diff_unavailable_reason = diff_unavailable_reason
    end

    def export
      output_path = File.join(@config.output_dir, "summary.json")
      FileUtils.mkdir_p(@config.output_dir)

      # Rotate current → previous before building (so delta can be computed)
      previous_path = File.join(@config.output_dir, "previous_summary.json")
      FileUtils.cp(output_path, previous_path) if File.exist?(output_path)

      File.write(output_path, JSON.pretty_generate(json_safe(build_summary)), encoding: "UTF-8")
      output_path
    end

    private

    def build_summary
      cov = @metrics[:overall_coverage]
      rspec = @metrics[:rspec_summary]
      slowest = @metrics[:slowest_tests] || []
      factory = @metrics[:factory_health]
      risks = (@metrics[:risk_scores] || []).first(3)

      previous = load_previous
      delta = compute_delta(cov, previous)

      {
        coverage_pct: cov&.dig(:coverage_pct),
        coverage_delta: delta,
        # null when no branch data was collected -- not the same as 0.0.
        branch_coverage_pct: cov&.dig(:branch_coverage_pct),

        diff_coverage_pct: @diff_coverage&.diff_coverage_pct,
        # true / false / null. null = no verdict (no diff, or no executable line
        # changed); consumers must compare with `== false`, as Runner does.
        diff_coverage_passed: @diff_coverage&.passed,
        # Tells the two null verdicts apart: a String when the diff could not be
        # computed, null when there was nothing to compute (or there is a result).
        diff_coverage_unavailable_reason: diff_unavailable_reason,
        diff_coverage_threshold: @diff_coverage&.threshold || @config.diff_coverage_threshold,
        diff_changed_lines: @diff_coverage&.total_changed_lines,
        diff_executable_lines: @diff_coverage&.executable_changed_lines,
        diff_covered_lines: @diff_coverage&.covered_changed_lines,
        diff_uncovered_lines: @diff_coverage&.uncovered_changed_lines,
        diff_uncovered_files: uncovered_files_summary,

        duration_seconds: rspec&.dig(:duration_seconds),
        duration_formatted: rspec&.dig(:duration_formatted),
        total_examples: rspec&.dig(:example_count),
        failed_examples: rspec&.dig(:failure_count),
        pending_examples: rspec&.dig(:pending_count),
        # "passed" / "failed" / "errored" (RSpec did not finish: an error outside
        # of examples, a killed process, a non-zero exit without failures) /
        # "unknown" (no test results). failed_examples == 0 alone is not a pass.
        test_run_status: @metrics.dig(:test_run, :status)&.to_s,
        errors_outside_of_examples: rspec&.dig(:errors_outside_count),
        rspec_exit_code: @metrics.dig(:test_run, :exit_code),

        slowest_test_name: slowest.first&.dig(:description),
        slowest_test_duration: slowest.first&.dig(:duration),
        slowest_tests: slowest.first(5).map { |t| { description: t[:description], file: t[:file], duration: t[:duration] } },

        total_factory_creates: factory&.dig(:total_count),

        top_risks: risks.map { |r| { file: r[:path], coverage: r[:coverage_pct], churn: r[:churn] } },

        peak_memory_mb: load_resource_field("peak_memory_mb"),
        cpu_user_seconds: load_resource_field("cpu_user_seconds"),

        generated_at: Time.now.iso8601,
        branch: GitInfo.branch,
        sha: GitInfo.sha
      }
    end

    # `value` with every string as valid UTF-8 (bytes are read as UTF-8, invalid
    # sequences become U+FFFD). JSON.generate raises on anything else, and the
    # paths of changed files are whatever bytes `git diff` printed -- in the
    # locale's encoding, ASCII-8BIT or US-ASCII when none is set. A summary with
    # one replaced character beats no summary.json for the CI gate to read.
    # The same goes for a number that is not finite (a rate over zero seconds,
    # say): JSON has no Infinity or NaN and JSON.generate raises on them, so they
    # become null -- unknown, not zero.
    def json_safe(value)
      case value
      when String then utf8(value)
      when Hash then value.transform_values { |item| json_safe(item) }
      when Array then value.map { |item| json_safe(item) }
      when Float then value.finite? ? value : nil
      else value
      end
    end

    # nil unless diff coverage is missing and a reason was given.
    def diff_unavailable_reason
      return nil if @diff_coverage

      reason = utf8(@diff_unavailable_reason).strip
      reason.empty? ? nil : reason
    end

    def uncovered_files_summary
      return [] unless @diff_coverage

      @diff_coverage.files
        .select { |f| f.uncovered_lines.any? }
        .map { |f| { file: f.path, diff_coverage_pct: f.diff_coverage_pct, uncovered_count: f.uncovered_lines.size } }
    end

    def load_resource_field(field)
      resource_usage[field]
    end

    # {} when the file is missing or unusable. Values may be nil: peak memory is
    # null when it could not be measured.
    def resource_usage
      @resource_usage ||= begin
        data = read_json(File.join(@config.output_dir, "resource_usage.json"), "resource usage")
        data.is_a?(Hash) ? data : {}
      end
    end

    def load_previous
      data = read_json(File.join(@config.output_dir, "previous_summary.json"), "previous summary")
      data.is_a?(Hash) ? data : nil
    end

    # Parsed JSON, or nil when the file is missing, unreadable or malformed. The
    # encoding is explicit because the default follows the locale (US-ASCII when
    # LANG is unset).
    def read_json(path, label)
      return nil unless File.file?(path)

      JSON.parse(File.read(path, encoding: "UTF-8"))
    rescue StandardError => e
      warn "TestReportKit: Failed to load #{label}: #{e.message}"
      nil
    end

    def compute_delta(current_cov, previous)
      current = current_cov && current_cov[:coverage_pct]
      before = previous && previous["coverage_pct"]
      return nil unless current.is_a?(Numeric) && before.is_a?(Numeric)

      diff = (current - before).round(1)
      diff >= 0 ? "+#{diff}" : diff.to_s
    end
  end
end
