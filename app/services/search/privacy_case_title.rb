# frozen_string_literal: true

module Search
  module PrivacyCaseTitle
    PRIVACY_CASE = /\AECLI:BE:(?:GBAPD|COPRIV):\d{4}:(?:AVIS|DEC)\./
    HEADING = %r{\A(?:Advies|Avis|Beslissing(?:\s+ten\s+gronde)?|Décision(?:\s+quant\s+au\s+fond)?)
                   \s+(?:(?:nr\.?|n[°ºo]\.?)\s*)?\d+\s*/\s*\d{4}
                   (?:\s+(?:van|du)\s+\d{1,2}(?:er)?\s+[[:alpha:]]+\s+\d{4})?\.?\z}ix
    SUBJECT = /\A(?:Betreft|Onderwerp|Objet)\s*:\s*/i
    KEYWORDS = /\A(?:Trefwoorden|Mots[- ]clés)\s*:/i

    # The source has no title column. Fetch just the opening of qualifying
    # documents already selected for this page; the count and sort do not
    # have to read the decision text of every search match.
    def self.add_to_results(db, rows)
      documents = rows.select { |row| PRIVACY_CASE.match?(row[:case_number]) }
      return if documents.empty?

      columns = db.execute('PRAGMA table_info(cases)').map { |column| column[1] }
      return unless columns.include?('full_text')

      # Match the record page's choice of public, pseudonymized text.
      primary_text = columns.include?('pseudonymized_text') ? 'COALESCE(c.pseudonymized_text, c.full_text)' : 'c.full_text'
      documents.group_by { |row| row[:document_language_id] }.each do |language, group|
        by_id = group.index_by { |row| row[:id] }
        source = 'cases c'
        source += " JOIN case_documents d ON d.case_number = c.case_number AND d.language_id = ? AND d.status = 'published'" if language
        placeholders = Array.new(by_id.size, '?').join(', ')
        sql = "SELECT c.id, substr(#{language ? 'd.full_text' : primary_text}, 1, 3000) FROM #{source} WHERE c.id IN (#{placeholders})"
        db.execute(sql, [*Array(language), *by_id.keys]).each do |id, opening|
          by_id[id][:title] = from_opening(opening)
        end
      end
    end

    def self.from_opening(opening)
      lines = opening.to_s.lines.first(12).map(&:strip)
      heading = lines.first(6).find { |line| HEADING.match?(line) }
      subject_line = lines.index { |line| SUBJECT.match?(line) }
      if subject_line
        # A PDF may wrap the subject across lines. Continue only up to a
        # labelled keywords section, never into the free text of the opinion.
        subject_lines = lines.drop(subject_line)
        keyword_line = subject_lines.index { |line| KEYWORDS.match?(line) }
        subject = subject_lines.first(keyword_line || 1).join(' ').sub(SUBJECT, '').squish
      end
      [heading, subject].compact_blank.join(' – ').presence
    end
  end
end
