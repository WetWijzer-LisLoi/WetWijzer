# frozen_string_literal: true

module Search
  module QueryTerms
    module_function

    def tokens(query)
      query.to_s.unicode_normalize(:nfc).scan(/[\p{L}\p{N}][\p{L}\p{M}\p{N}]*/)
    end

    # Dropping delimiters before quoting keeps FTS operators and punctuation out
    # of MATCH syntax. unicode61 sees hyphens and apostrophes as word breaks.
    def fts_phrase(query)
      words = tokens(query)
      words.empty? ? '' : %("#{words.join(' ')}")
    end

    # Used only for corpora that lack the requested FTS columns. SQLite LIKE
    # matches literal substrings with its native ASCII case folding; it has no
    # Unicode tokenizer. Preserve punctuation, including literal % and _.
    def like_condition(fields, query, exact:)
      columns = Array(fields).uniq
      raise ArgumentError, 'Expected SQL column names' unless columns.all? { |f| /\A(?:[a-zA-Z_]\w*\.)?[a-zA-Z_]\w*\z/.match?(f) }

      words = query.to_s.split(/[[:space:]]+/).reject(&:empty?)
      return ['0 = 1', []] if columns.empty? || words.empty?

      parts = exact ? [words.join(' ')] : words.uniq
      any_field = columns.map { |field| "#{field} LIKE ? ESCAPE '\\'" }.join(' OR ')
      clauses = parts.map { "(#{any_field})" }
      bindings = parts.flat_map do |part|
        literal = part.gsub(/[%_\\]/) { |char| "\\#{char}" }
        Array.new(columns.length, "%#{literal}%")
      end
      ["(#{clauses.join(' AND ')})", bindings]
    end
  end
end
