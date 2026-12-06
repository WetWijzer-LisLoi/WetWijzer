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
  # The words of a search, as the full-text index answers them: the condition of the row statements, and the hits
  # as a list of ids.
  WORDS_BY_INDEX = 'cases.id IN (SELECT rowid FROM cases_fts WHERE cases_fts MATCH ?)'
  WORD_HITS = 'SELECT rowid AS id FROM cases_fts WHERE cases_fts MATCH ?'
  # Up to this many hits, each hit's own row is looked up (one page of the table per hit); beyond it whole indexes
  # are intersected, which costs the same for any number of hits (index_listing).
  FEW_HITS = 2_000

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
    # @param time_limit [Numeric, nil] seconds for all statements of this search together (Search::TimeBudget)
    # @return [SearchResult] Struct with :results array and :total_count
    def search(query: nil, court: nil, year: nil, subject: nil, locale: (I18n.locale == :fr ? :fr : :nl),
               search_body: true, date_from: nil, date_to: nil, metadata_only: false, fields: nil, search_mode: nil,
               page: 1, per_page: DEFAULT_PER_PAGE, sort: 'date_desc', source: :all, time_limit: nil)
      return SearchResult.new(results: [], error: :unavailable) unless db_path_exists?

      fields ||= search_body && !metadata_only ? SEARCH_FIELDS : METADATA_FIELDS
      fields = SEARCH_FIELDS & Array(fields)
      return SearchResult.new(results: [], total_count: 0) if query.present? && fields.empty?

      db = time_limit ? Search::TimeBudget.new(connection, time_limit) : connection
      exact = search_mode.to_s == 'exact'
      words, word_binds = query.present? ? term_conditions(db, query, fields, exact: exact) : [[], []]
      languages, language_binds = language_conditions(locale)
      filters, filter_binds = build_conditions(db, court, year, subject: subject, date_from: date_from, date_to: date_to)
      # Keep SQL offsets and the search page's Pager aligned for its 250-row
      # choice and for legacy links up to the controller's 500-row limit.
      safe_per_page = per_page.to_i.clamp(1, 500)
      offset = ([page.to_i, 1].max - 1) * safe_per_page
      listing = { expression: (fts_expression(query, exact: exact) if words.any?), fields: fields, languages: languages,
                  language_binds: language_binds, source: source, descending: sort.to_s != 'date_asc',
                  limit: safe_per_page, offset: offset }

      total, rows = if index_listing?(words, filters)
                      index_listing(db, match: word_binds.first, **listing)
                    else
                      row_listing(db, words: words, word_binds: word_binds, filters: filters, filter_binds: filter_binds, **listing)
                    end
      Search::PrivacyCaseTitle.add_to_results(db, rows)

      SearchResult.new(results: rows, total_count: total)
    rescue SQLite3::InterruptException
      # The time budget ran out: the page says the source did not finish, as for the controller's own limit.
      SearchResult.new(results: [], error: :timeout)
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

    # The listing of the dedicated case-law page (JurisprudenceController#search_cases_with_count) from index entries:
    # its judgments, so without the opinions and the legacy ADB entries, in the languages it lists.
    # - match: the words as the full-text index answers them, nil for a listing by filters alone;
    # - only: its court and date filters, each as [the index of `cases` that holds the column, the condition on that
    #   column, the bound values]; a filter on a column no index holds (the subject) cannot be listed this way.
    # Returns [total, rows]; a row also holds its subject and its appellant, which that page shows.
    #
    # Measured on production on 2026-12-06, before this: /jurisprudence?q= with one law name took 35.6 s, because its
    # statement read the whole row of every hit to count and order them (see index_listing).
    def judgment_listing(db, match:, expression:, fields:, language_ids:, descending:, limit:, offset:, only: [])
      languages = language_ids.any? ? ["language_id IN (#{(['?'] * language_ids.size).join(', ')})"] : []
      index_listing(db, match: match, expression: expression, fields: fields, languages: languages,
                        language_binds: language_ids, source: :judgments, descending: descending, limit: limit,
                        offset: offset, only: only, extra_columns: %w[subject_matter appellant])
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

    # Words that the full-text index answers, and nothing else to filter on.
    def index_listing?(words, filters)
      words == [WORDS_BY_INDEX] && filters.empty?
    end

    # The listing as rows of `cases`, or of the chosen editions: for a search without words, for one with a court,
    # year, date or subject filter, and for a corpus whose index lacks a chosen field. These statements read the rows
    # of every hit; see index_listing for the search with words alone.
    def row_listing(db, words:, word_binds:, filters:, filter_binds:, expression:, fields:, languages:, language_binds:,
                    source:, descending:, limit:, offset:)
      primary_conditions = words.dup
      primary_conditions << "(#{languages.join(' OR ')})" if languages.any?
      scope = if words.any?
                Search::CaseDocumentMatches.build(
                  db,
                  expression: expression, fields: fields,
                  primary_sql: "SELECT id FROM cases WHERE #{primary_conditions.join(' AND ')}",
                  primary_binds: word_binds + language_binds, language_ids: language_binds.grep(Integer)
                )
              end
      source_table = scope ? 'matching_cases AS cases' : 'cases'
      conditions = scope ? filters.dup : words + filters
      bind_params = scope ? filter_binds.dup : word_binds + filter_binds
      opinion = Search::OpinionClassification.sql('cases.case_number')
      order = "decision_date #{descending ? 'DESC' : 'ASC'}, id ASC"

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

      sql = <<~SQL
        #{scope&.cte}
        SELECT id, case_number, court, decision_date, summary, language_id, #{scope ? 'document_language_id' : 'NULL'}
        FROM #{source_table} #{page_scope}
      SQL
      [total, result_rows(db, sql, [*bind_params, limit, offset], source)]
    end

    # A search with words and no other filter, listed from index entries.
    #
    # `cases` stores full_text as its fourth column, before decision_date and language_id, so reading the language or
    # the date of a row walks the whole decision. The row statements do that for every hit of the words: measured on
    # 2026-12-06, one common word read 872 MiB to list 50 of 18,200 decisions on a staging copy (13.4 s with a cold
    # cache), and its search took 37 s live. Here nothing that stands after full_text is read, except for the rows of
    # the requested page:
    # - the hits are FTS rowids;
    # - up to FEW_HITS of them, each hit's own row is looked up for its case number, which stands before full_text,
    #   and its language is a seek in idx_lang;
    # - beyond that, whole indexes are intersected instead (idx_lang, idx_cn), a cost that does not grow with the hits;
    # - the order comes from idx_date.
    # Both ways list the cases the row statements list (the same run: the same count, ids and rows, in 0.3 s cold).
    #
    # The dedicated page's listing (judgment_listing) adds two things. Without words (match nil) the hits are the cases
    # of the listing's languages, as ids from idx_lang. And each of its filters (only) is the list of ids its own index
    # gives, intersected with the hits: a court from idx_court, a year or a period from idx_date.
    def index_listing(db, match:, expression:, fields:, languages:, language_binds:, source:, descending:, limit:, offset:,
                      only: [], extra_columns: [])
      indexes = db.execute("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'cases'").flatten
      few = match.present? &&
            db.get_first_value("SELECT COUNT(*) FROM (#{WORD_HITS} LIMIT ?)", [match, FEW_HITS + 1]).to_i <= FEW_HITS
      hits, hit_binds = if match.blank? then [languages.any? ? language_ids_sql(languages) : all_ids_sql(indexes), language_binds]
                        elsif few then hits_by_row(match, language_binds, indexes)
                        else hits_by_index(match, languages, language_binds, indexes)
                        end
      editions = Search::CaseDocumentMatches.build(
        db,
        expression: expression, fields: fields, primary_sql: hits, primary_binds: hit_binds,
        language_ids: language_binds.grep(Integer)
      )
      filtered = only.map { |index, condition, _values| filter_ids_sql(index, condition, indexes) }
      listed = [listed_sql(hits, editions: editions, few: few, source: source, indexes: indexes), *filtered].join(' INTERSECT ')
      with = editions ? "#{editions.cte.rstrip}, listed AS MATERIALIZED (#{listed})" : "WITH listed AS MATERIALIZED (#{listed})"
      binds = (editions ? editions.binds : hit_binds) + only.flat_map(&:last)
      total = db.get_first_value("#{with} SELECT COUNT(*) FROM listed", binds).to_i
      return [0, []] if total.zero?

      direction = descending ? 'DESC' : 'ASC'
      by_date = indexes.include?('idx_date') ? 'cases INDEXED BY idx_date' : 'cases'
      page_ids = "SELECT id FROM #{by_date} WHERE id IN (SELECT id FROM listed) " \
                 "ORDER BY decision_date #{direction}, id ASC LIMIT ? OFFSET ?"
      page, columns, documents =
        if editions
          ["SELECT id, document_id FROM selected_editions WHERE id IN (#{page_ids})",
           "#{editions.summary}, COALESCE(d.language_id, c.language_id), d.language_id",
           ' LEFT JOIN case_documents d ON d.id = p.document_id']
        else
          [page_ids, 'c.summary, c.language_id, NULL', '']
        end
      columns += extra_columns_sql(db, extra_columns)
      # CROSS JOIN keeps the page first: its rows are the only ones read in full.
      sql = "#{with}, page AS MATERIALIZED (#{page}) SELECT c.id, c.case_number, c.court, c.decision_date, #{columns} " \
            "FROM page p CROSS JOIN cases c ON c.id = p.id#{documents} ORDER BY c.decision_date #{direction}, c.id ASC"
      [total, result_rows(db, sql, [*binds, limit, offset], source, extra_columns)]
    end

    # The ids a filter keeps, from the index that holds its column and is named (see all_ids_sql). A court is told by
    # the labels the corpus uses first, about sixty on production, so that its names are compared with each label
    # once and not with each case; the cases of those labels are then seeks in idx_court. The same cases: a case is
    # kept when its own label passes the condition, and a case without a court passes neither form.
    def filter_ids_sql(index, condition, indexes)
      return "SELECT id FROM cases WHERE #{condition}" unless indexes.include?(index)
      return "SELECT id FROM cases INDEXED BY #{index} WHERE #{condition}" unless index == 'idx_court'

      'SELECT id FROM cases INDEXED BY idx_court WHERE court IN (WITH labels AS MATERIALIZED ' \
        "(SELECT DISTINCT court FROM cases INDEXED BY idx_court) SELECT court FROM labels WHERE #{condition})"
    end

    # More columns of the page's rows, each NULL on a corpus that does not store it (as Search::CaseDocumentMatches).
    def extra_columns_sql(db, names)
      return '' if names.empty?

      stored = db.execute('PRAGMA table_info(cases)').map { |column| column[1] }
      names.map { |name| stored.include?(name) ? ", c.#{name}" : ', NULL' }.join
    end

    # The hits in the listing's languages, each from its own row: `c.case_number` stands before full_text, and the
    # language is a seek in idx_lang (the stored column on a copy without that index).
    def hits_by_row(match, language_binds, indexes)
      conditions = ["c.id IN (#{WORD_HITS})"]
      binds = [match]
      ids = language_binds.grep(Integer)
      suffix = language_binds.grep(String).first
      if ids.any?
        marks = (['?'] * ids.size).join(', ')
        language = if indexes.include?('idx_lang')
                     "EXISTS (SELECT 1 FROM cases l INDEXED BY idx_lang WHERE l.language_id IN (#{marks}) AND l.id = c.id)"
                   else
                     "c.language_id IN (#{marks})"
                   end
        conditions << (suffix ? "(#{language} OR c.case_number LIKE ?)" : language)
        binds.concat(ids)
        binds << suffix if suffix
      end
      ["SELECT c.id FROM cases c WHERE #{conditions.join(' AND ')}", binds]
    end

    # The hits in the listing's languages as an intersection of id lists. An index entry without its case is no hit.
    def hits_by_index(match, languages, language_binds, indexes)
      cases = languages.any? ? language_ids_sql(languages) : all_ids_sql(indexes)
      ["#{WORD_HITS} INTERSECT SELECT id FROM (#{cases})", [match, *language_binds]]
    end

    # The ids of every case, from an index that is named. SQLite 3.54 merges the lists of a set operation in id order,
    # and for a list it has to sort it weighs a walk of the table itself, which is in that order and reads the first
    # page of every row: measured on a staging copy of 175,484 cases on 2026-12-06, the count of one word in every
    # language took 11.8 s and read 1,037 MiB with a cold cache that way. A list from a named index is sorted instead (0.09 s).
    def all_ids_sql(indexes)
      index = (%w[idx_lang idx_cn idx_date idx_court] & indexes).first
      "SELECT id FROM cases#{" INDEXED BY #{index}" if index}"
    end

    # The listed ids: the hits, or the cases of the chosen editions, of the section's kind.
    def listed_sql(hits, editions:, few:, source:, indexes:)
      chosen = editions ? 'SELECT id FROM selected_editions' : hits
      return chosen unless %i[jurisprudence opinions judgments].include?(source)

      unless few
        if source == :judgments
          # The judgments as the dedicated page's own statement selects them, so a case is kept on the same test; from
          # the named index, for the reason given at all_ids_sql.
          by_number = indexes.include?('idx_cn') ? 'cases INDEXED BY idx_cn' : 'cases'
          return "#{chosen} INTERSECT SELECT id FROM #{by_number} WHERE #{kind_sql(source, 'cases.case_number')}"
        end

        opinions = "SELECT id FROM cases WHERE #{Search::OpinionClassification.sql('cases.case_number')}"
        return "#{chosen} #{source == :opinions ? 'INTERSECT' : 'EXCEPT'} #{opinions}"
      end

      kind = kind_sql(source, 'c.case_number')
      editions ? "SELECT s.id FROM selected_editions s CROSS JOIN cases c ON c.id = s.id WHERE #{kind}" : "#{hits} AND #{kind}"
    end

    # A section's kind of case, as a test on its number: the opinions, the cases that are no opinion, or the judgments
    # of the dedicated page, which also leaves out the legacy ADB entries (JurisprudenceController::JUDGMENT_COUNT_SQL).
    def kind_sql(source, column)
      opinion = Search::OpinionClassification.sql(column)
      case source
      when :opinions then opinion
      when :judgments then "(#{column} NOT LIKE 'ADB:%' AND NOT #{opinion})"
      else "NOT #{opinion}"
      end
    end

    # The raw SQLite reader binds the values to a prepared SELECT and closes the cursor after the block.
    def result_rows(db, sql, binds, source, extra_columns = [])
      db.query(sql, binds) do |cursor|
        cursor.map do |row|
          result = { id: row[0], case_number: row[1], court: row[2], decision_date: row[3], summary: row[4],
                     language_id: row[5], document_language_id: row[6], source: source == :opinions ? :opinions : :jurisprudence }
          extra_columns.each_with_index { |name, index| result[name.to_sym] = row[7 + index] }
          result
        end
      end
    end

    def term_conditions(db, query, fields, exact:)
      return [[], []] if query.blank?

      fts_query = fts_expression(query, exact: exact)
      indexed = db.execute('PRAGMA table_info(cases_fts)').map { |row| row[1] }
      if fts_query.present? && (fields - indexed).empty?
        expression = "{#{fields.join(' ')}} : (#{fts_query})"
        return [[WORDS_BY_INDEX], [expression]]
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

      membership = source == :opinions ? 'INTERSECT' : 'EXCEPT'
      "#{language_ids_sql(languages)} #{membership} #{opinion_ids}"
    end

    # The ids of the cases in the listing's languages, read from the language and case-number indexes alone.
    def language_ids_sql(languages)
      language, suffix = languages
      language_ids = "SELECT id FROM cases WHERE #{language}"
      return language_ids unless suffix

      # Materialize suffix matches separately so SQLite can read the case-number
      # index without walking full decision rows in id order for the UNION.
      "#{language_ids} UNION SELECT id FROM (WITH suffix_ids AS MATERIALIZED (SELECT id FROM cases WHERE #{suffix}) " \
        'SELECT id FROM suffix_ids)'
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
