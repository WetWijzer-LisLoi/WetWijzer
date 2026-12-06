# frozen_string_literal: true

module Search
  # The public reader displays a decision's primary text or one published translation.
  # Select the matching edition before counting or paging, keeping one row per case.
  class CaseDocumentMatches
    # summary: the SQL of an edition's summary over a case `c` and its chosen document `d` (NULL for the primary
    # text), for a caller that reads the rows of one page itself (JurisprudenceSearchService#index_listing).
    Scope = Data.define(:cte, :binds, :summary)
    DOCUMENT_FIELDS = %w[summary full_text].freeze

    def self.build(db, expression:, fields:, primary_sql:, primary_binds:, language_ids: [],
                   alternate_filter: nil, alternate_binds: [], rank_limit: nil)
      fields = DOCUMENT_FIELDS & fields
      return if fields.empty? || expression.blank?
      return unless db.get_first_value("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'case_documents_fts'")

      lang_filter = language_ids.any? ? "AND d.language_id IN (#{(['?'] * language_ids.size).join(', ')})" : ''
      alternate_query = "{#{fields.join(' ')}} : (#{expression})"
      alternate_sql = <<~SQL
        SELECT c.id, d.id AS document_id FROM case_documents_fts
        JOIN case_documents d ON d.id = case_documents_fts.rowid
        JOIN cases c ON c.case_number = d.case_number
        WHERE case_documents_fts MATCH ? AND d.status = 'published'
          AND d.language_id IN (1, 2, 3)
          AND d.language_id != CASE WHEN c.language_id IN (1, 2, 3) THEN c.language_id ELSE 1 END
          AND c.case_number NOT GLOB 'RVSADV:*:NL' AND c.case_number NOT GLOB 'RVSADV:*:FR'
          #{lang_filter}
      SQL
      alternate_sql += " AND (#{alternate_filter})" if alternate_filter.present?
      alternate_params = [alternate_query, *language_ids, *alternate_binds]
      # Use the original primary-only plan when this section and language have no eligible alternate.
      return unless db.get_first_value("SELECT 1 FROM (#{alternate_sql}) LIMIT 1", alternate_params)

      alternate_sql += ' ORDER BY case_documents_fts.rank LIMIT ?' if rank_limit
      # Some older importers stored neither subject nor appellant. A hit in a newly
      # installed document index must still work on those primary schemas.
      columns = db.execute('PRAGMA table_info(cases)').map { |column| column[1] }
      subject, appellant, primary_summary = %w[subject_matter appellant summary].map do |field|
        columns.include?(field) ? "c.#{field}" : 'NULL'
      end
      summary = <<~SQL.squish
        CASE WHEN d.id IS NULL THEN #{primary_summary}
             WHEN trim(d.summary, char(9, 10, 11, 12, 13, 32, 160)) != '' THEN d.summary
             ELSE substr(d.full_text, 1, 480) END
      SQL
      # A primary hit wins a tie. Group only the alternate hits, so a common word
      # need not group tens of thousands of distinct primary IDs on every page.
      cte = <<~SQL
        WITH primary_hits AS MATERIALIZED (#{primary_sql}), selected_editions AS MATERIALIZED (
          SELECT id, NULL AS document_id FROM primary_hits
          UNION ALL SELECT id, MIN(document_id) AS document_id FROM (#{alternate_sql})
          WHERE id NOT IN (SELECT id FROM primary_hits) GROUP BY id
        ), matching_cases AS (
          SELECT c.id, c.case_number, c.court, c.decision_date, #{subject} AS subject_matter, #{appellant} AS appellant,
                 COALESCE(d.language_id, c.language_id) AS language_id, d.language_id AS document_language_id,
                 #{summary} AS summary
          FROM selected_editions h JOIN cases c ON c.id = h.id LEFT JOIN case_documents d ON d.id = h.document_id
        )
      SQL
      Scope.new(cte, [*primary_binds, *alternate_params, *Array(rank_limit)], summary)
    end
  end
end
