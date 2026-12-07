# frozen_string_literal: true

module TestReportKit
  # Text handling shared by everything that reads input the gem does not control:
  # source files, git output, captured test output, paths, environment variables.
  #
  # CI containers often run without a UTF-8 locale. Ruby then tags what it reads as
  # US-ASCII or ASCII-8BIT, and the first non-ASCII byte raises as soon as the string
  # meets a regexp or is joined with UTF-8 text. Everything the report handles is
  # UTF-8 in practice, so it is read as such and whatever is not gets replaced.
  module Text
    module_function

    # `text` as valid UTF-8: the bytes are read as UTF-8 and invalid sequences
    # become U+FFFD. Never mutates its argument, which may be frozen or the caller's.
    def utf8(text)
      string = text.to_s
      string = string.dup.force_encoding(Encoding::UTF_8) unless string.encoding == Encoding::UTF_8
      string.valid_encoding? ? string : string.scrub
    end
  end
end
