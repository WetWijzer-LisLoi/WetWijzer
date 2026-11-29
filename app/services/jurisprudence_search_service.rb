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
      conditions, bind_params = build_conditions(db, query, court, year, locale, subject: subject,
                                                                                 fields: fields, exact: search_mode.to_s == 'exact',
                                                                                 date_from: date_from, date_to: date_to)

      case source
      when :opinions      then conditions << Search::OpinionClassification.sql('cases.case_number')
      when :jurisprudence then conditions << "NOT (#{Search::OpinionClassification.sql('cases.case_number')})"
      end
      where_clause = "WHERE #{conditions.join(' AND ')}" if conditions.any?

      # Get total count
      count_sql = "SELECT COUNT(*) FROM cases #{where_clause}"
      total = db.get_first_value(count_sql, bind_params).to_i

      # Sorting
      order = case sort.to_s
              when 'date_asc' then 'decision_date ASC'
              else 'decision_date DESC'
              end

      # Pagination
      safe_page = [page.to_i, 1].max
      # Keep SQL offsets and the search page's Pager aligned for its 250-row
      # choice and for legacy links up to the controller's 500-row limit.
      safe_per_page = per_page.to_i.clamp(1, 500)
      offset = (safe_page - 1) * safe_per_page

      sql = <<~SQL
        SELECT id, case_number, court, decision_date, summary, language_id
        FROM cases #{where_clause}
        ORDER BY #{order}, id ASC
        LIMIT #{safe_per_page} OFFSET #{offset}
      SQL

      rows = db.execute(sql, bind_params).map do |row|
        { id: row[0], case_number: row[1], court: row[2], decision_date: row[3], summary: row[4],
          language_id: row[5], source: source == :opinions ? :opinions : :jurisprudence }
      end
      Search::PrivacyCaseTitle.add_to_results(db, rows)

      SearchResult.new(results: rows, total_count: total)
    rescue StandardError => e
      Rails.logger.error("[JurisprudenceSearch] source unavailable (#{e.class})")
      SearchResult.new(results: [], error: :unavailable)
    end

    # The condition of a search word over the chosen fields, with its bound values: an FTS phrase or token match, or the
    # stored columns where the index does not cover them. The dedicated case-law page shares it with /laws, so the same
    # fields and the same exact phrase select the same cases (Sol 2026-11-28 19:04:02Z). [conditions, binds].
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

      fts_query = if exact
                    Search::QueryTerms.fts_phrase(query)
                  else
                    Search::QueryTerms.tokens(query).map { |token| %("#{token}") }.join(' ')
                  end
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

    def build_conditions(db, query, court, year, locale, subject: nil, fields: SEARCH_FIELDS, exact: false, date_from: nil, date_to: nil)
      conditions, bind_params = term_conditions(db, query, fields, exact: exact)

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

      conditions << language_condition(locale) unless locale.to_sym == :all

      [conditions, bind_params]
    end

    def language_condition(locale)
      case locale.to_sym
      when :de
        'language_id = 3'
      when :de_fr # the German site's default: German and French, as its dedicated page lists them
        "(language_id IN (3, 2) OR case_number LIKE '%-FR')"
      when :fr
        "(language_id = 2 OR case_number LIKE '%-FR')"
      else
        "(language_id = 1 OR case_number LIKE '%-NL')"
      end
    end
  end
end
