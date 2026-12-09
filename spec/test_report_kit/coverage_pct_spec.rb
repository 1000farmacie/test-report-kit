# frozen_string_literal: true

require "test_report_kit/coverage_pct"

RSpec.describe TestReportKit::CoveragePct do
  it "rounds to one decimal", :aggregate_failures do
    expect(described_class.of(12, 19)).to eq(63.2)
    expect(described_class.of(0, 7)).to eq(0.0)
    expect(described_class.of(7, 7)).to eq(100.0)
  end

  # A threshold of 100 is compared with this figure: it must not be reached with
  # a line still uncovered.
  it "never reads 100 while something is uncovered", :aggregate_failures do
    expect(described_class.of(2500, 2501)).to eq(99.9)
    expect(described_class.of(1_999_999, 2_000_000)).to eq(99.9)
    expect(described_class.of(999, 1000)).to eq(99.9)
  end
end
