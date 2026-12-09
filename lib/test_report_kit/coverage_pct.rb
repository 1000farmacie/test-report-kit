# frozen_string_literal: true

module TestReportKit
  # The one way a coverage percentage is rounded.
  module CoveragePct
    module_function

    # `covered` of `total` as a percentage with one decimal, which never reads
    # 100.0 while a line is uncovered: 2500 of 2501 lines is 99.9, not 100.0.
    # The gates compare the figure the report shows, so a threshold of 100
    # passes only when everything is covered.
    def of(covered, total)
      pct = (covered.to_f / total * 100).round(1)
      pct >= 100.0 && covered < total ? 99.9 : pct
    end
  end
end
