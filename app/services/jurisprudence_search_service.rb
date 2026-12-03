# frozen_string_literal: true

# Searches the jurisprudence SQLite database for case law matching user criteria.
# Extracted from LawsFiltering concern to follow the same service pattern as
# LawSearchService and FisconetSearchService.
#
# Uses FTS5 when available, falls back to LIKE queries.
#
# @example
#   JurisprudenceSearchService.search(query: "discrimination", court: "Cass", year: "2024", locale: :fr)
class JurisprudenceSearchService
  DEFAULT_PER_PAGE = 20
  SEARCH_FIELDS = %w[case_number court summary subject_matter appellant full_text].freeze
  METADATA_FIELDS = (SEARCH_FIELDS - ['full_text']).freeze
  SearchResult = Struct.new(:results, :total_count, :error, keyword_init: true)

  class << self
    def selected_fields(params)
      return SEARCH_FIELDS & Array(params[:juris_fields]) if params.key?(:juris_fields_present) || params.key?(:juris_fields)

      # Older bookmarks only had a decision-text checkbox. Without its marker all fields were searched.
      params[:juris_scope_present].present? && params[:juris_search_body] != '1' ? METADATA_FIELDS : SEARCH_FIELDS
    end

    # @param query [String, nil] Free-text search query
    # @param court [String, nil] Court name filter
    # @param year [String, nil] Year filter (YYYY)
    # @param locale [Symbol] :nl or :fr - determines language filter
    # @param page [Integer] Current page (1-indexed)
    # @param per_page [Integer] Results per page
    # @param sort [String] Sort order: date_desc, date_asc
    # @param source [Symbol] :all for the combined corpus, :jurisprudence or :opinions for a search section
    # @return [SearchResult] Struct with :results array and :total_count
    def search(query: nil, court: nil, year: nil, subject: nil, locale: (I18n.locale == :fr ? :fr : :nl),
               search_body: true, date_from: nil, date_to: nil, metadata_only: false, fields: nil, search_mode: nil,
               page: 1, per_page: DEFAULT_PER_PAGE, sort: 'date_desc', source: :all)
      return SearchResult.new(results: [], error: :unavailable) unless db_path_exists?

      fields ||= search_body && !metadata_only ? SEARCH_FIELDS : METADATA_FIELDS
      fields = SEARCH_FIELDS & Array(fields)
      return SearchResult.new(results: [], total_count: 0) if query.present? && fields.empty?

      db = connection
      words, word_binds = query.present? ? term_conditions(db, query, fields, exact: search_mode.to_s == 'exact') : [[], []]
      languages, language_binds = language_conditions(locale)
      primary_conditions = words.dup
      primary_conditions << "(#{languages.join(' OR ')})" if languages.any?
      scope = if words.any?
                Search::CaseDocumentMatches.build(
                  db,
                  expression: fts_expression(query, exact: search_mode.to_s == 'exact'), fields: fields,
                  primary_sql: "SELECT id FROM cases WHERE #{primary_conditions.join(' AND ')}",
                  primary_binds: word_binds + language_binds, language_ids: language_binds.grep(Integer)
                )
              end
      source_table = scope ? 'matching_cases AS cases' : 'cases'
      conditions, bind_params = build_conditions(db, court, year, subject: subject, date_from: date_from, date_to: date_to)
      unless scope
        conditions = words + conditions
        bind_params = word_binds + bind_params
      end
      opinion = Search::OpinionClassification.sql('cases.case_number')
      order = sort.to_s == 'date_asc' ? 'decision_date ASC, id ASC' : 'decision_date DESC, id ASC'

      if !scope && conditions.empty? && %i[jurisprudence opinions].include?(source)
        count_from, page_scope = browse_scopes(db, languages, source, opinion, order)
      else
        conditions << "(#{languages.join(' OR ')})" if !scope && languages.any?
        conditions << opinion if source == :opinions
        conditions << "NOT (#{opinion})" if source == :jurisprudence
        where_clause = "WHERE #{conditions.join(' AND ')}" if conditions.any?
        count_from = "#{source_table} #{where_clause}"
        page_scope = "#{where_clause} ORDER BY #{order} LIMIT ? OFFSET ?"
      end
      bind_params = (scope&.binds || []) + bind_params + (scope ? [] : language_binds)
      total = db.get_first_value("#{scope&.cte} SELECT COUNT(*) FROM #{count_from}", bind_params).to_i

      # Pagination
      safe_page = [page.to_i, 1].max
      # Keep SQL offsets and the search page's Pager aligned for its 250-row
      # choice and for legacy links up to the controller's 500-row limit.
      safe_per_page = per_page.to_i.clamp(1, 500)
      offset = (safe_page - 1) * safe_per_page

      sql = <<~SQL
        #{scope&.cte}
        SELECT id, case_number, court, decision_date, summary, language_id, #{scope ? 'document_language_id' : 'NULL'}
        FROM #{source_table} #{page_scope}
      SQL

      # The raw SQLite reader binds the values to a prepared SELECT and closes the cursor after the block.
      rows = db.query(sql, [*bind_params, safe_per_page, offset]) do |cursor|
        cursor.map do |row|
          { id: row[0], case_number: row[1], court: row[2], decision_date: row[3], summary: row[4],
            language_id: row[5], document_language_id: row[6], source: source == :opinions ? :opinions : :jurisprudence }
        end
      end
      Search::PrivacyCaseTitle.add_to_results(db, rows)

      SearchResult.new(results: rows, total_count: total)
    rescue StandardError => e
      Rails.logger.error("[JurisprudenceSearch] source unavailable (#{e.class})")
      SearchResult.new(results: [], error: :unavailable)
    end

    def fts_expression(query, exact:)
      exact ? Search::QueryTerms.fts_phrase(query) : Search::QueryTerms.tokens(query).map { |token| %("#{token}") }.join(' ')
    end

    # Shared by the dedicated and combined forms, including the fallback for older indexes.
    def query_condition(db, query, fields, exact:)
      term_conditions(db, query, SEARCH_FIELDS & Array(fields), exact: exact)
    end

    private

    def db_path
      @db_path ||= ENV.fetch('JURISPRUDENCE_SOURCE_DB') { Rails.root.join('storage', 'jurisprudence.db').to_s }
    end

    def db_path_exists?
      File.file?(db_path)
    end

    def connection
      @connection ||= begin
        db = SQLite3::Database.new(db_path, readonly: true)
        db.busy_timeout = 2_000
        db
      end
    end

    def term_conditions(db, query, fields, exact:)
      return [[], []] if query.blank?

      fts_query = fts_expression(query, exact: exact)
      indexed = db.execute('PRAGMA table_info(cases_fts)').map { |row| row[1] }
      if fts_query.present? && (fields - indexed).empty?
        expression = "{#{fields.join(' ')}} : (#{fts_query})"
        return [['cases.id IN (SELECT rowid FROM cases_fts WHERE cases_fts MATCH ?)'], [expression]]
      end

      # An older or unindexed corpus can still search its stored columns. Never
      # let a missing column broaden the selection or invalidate the other ones.
      stored = fields & db.execute('PRAGMA table_info(cases)').map { |row| row[1] }
      return [['0 = 1'], []] if stored.empty?

      condition, binds = Search::QueryTerms.like_condition(stored, query, exact: exact)
      [[condition], binds]
    end

    def build_conditions(db, court, year, subject: nil, date_from: nil, date_to: nil)
      conditions = []
      bind_params = []

      if court.present?
        clause, values = Search::JurisprudenceFilters.court(court, db: db)
        conditions << clause
        bind_params.concat(values)
      end

      if year.present?
        conditions << 'decision_date LIKE ?'
        bind_params << "#{year}-%"
      end

      # decision_date is ISO text, so a normalised ISO bound compares directly.
      # An unparseable date is dropped rather than passed through, which would
      # silently match nothing.
      if (from_iso = Search::DateInput.iso(date_from))
        conditions << 'decision_date >= ?'
        bind_params << from_iso
      end

      if (to_iso = Search::DateInput.iso(date_to))
        conditions << 'decision_date <= ?'
        bind_params << to_iso
      end

      if subject.present?
        clause, values = Search::JurisprudenceFilters.subject(subject)
        conditions << clause
        bind_params.concat(values)
      end

      [conditions, bind_params]
    end

    def language_conditions(locale)
      case locale.to_sym
      when :all
        [[], []]
      when :de
        [['language_id = ?'], [3]]
      when :de_fr # the German site's default: German and French, as its dedicated page lists them
        [['language_id IN (?, ?)', 'case_number LIKE ?'], [3, 2, '%-FR']]
      when :fr
        [['language_id = ?', 'case_number LIKE ?'], [2, '%-FR']]
      else
        [['language_id = ?', 'case_number LIKE ?'], [1, '%-NL']]
      end
    end

    # Each arm reads only IDs from the language or case-number index. Combining
    # the predicates on a single row would scan cases with their full decisions.
    def browse_matching_ids(languages, source, opinion)
      opinion_ids = "SELECT id FROM cases WHERE #{opinion}"
      if languages.empty?
        return source == :opinions ? opinion_ids : "SELECT id FROM cases WHERE NOT #{opinion}"
      end

      language, suffix = languages
      language_ids = "SELECT id FROM cases WHERE #{language}"
      if suffix
        # Materialize suffix matches separately so SQLite can read the case-number
        # index without walking full decision rows in id order for the UNION.
        language_ids += " UNION SELECT id FROM (WITH suffix_ids AS MATERIALIZED (SELECT id FROM cases WHERE #{suffix}) " \
                        'SELECT id FROM suffix_ids)'
      end
      membership = source == :opinions ? 'INTERSECT' : 'EXCEPT'
      "#{language_ids} #{membership} #{opinion_ids}"
    end

    def browse_scopes(db, languages, source, opinion, order)
      # Some older copies lack the date index. Where available, walk it in page
      # order and fetch the wide records only for the IDs on the requested page.
      matching_ids = browse_matching_ids(languages, source, opinion)
      date_index = db.get_first_value("SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_date' AND tbl_name = 'cases'")
      cases_by_date = date_index ? 'cases INDEXED BY idx_date' : 'cases'
      page_ids = "SELECT id FROM #{cases_by_date} WHERE id IN (#{matching_ids}) ORDER BY #{order} LIMIT ? OFFSET ?"
      ["(#{matching_ids})", "WHERE id IN (#{page_ids}) ORDER BY #{order}"]
    end
  end
end
