# frozen_string_literal: true

# Searches the parliamentary SQLite database for documents matching user criteria.
# Extracted from LawsFiltering concern to follow the same service pattern as
# LawSearchService, FisconetSearchService, and JurisprudenceSearchService.
#
# Uses FTS5 when available, falls back to LIKE queries.
#
# @example
#   ParliamentarySearchService.search(query: "klimaat", parliament: "Kamer", year: "2024")
class ParliamentarySearchService
  DEFAULT_PER_PAGE = 20
  SEARCH_FIELDS = %w[title dossier_number content].freeze
  DEFAULT_FIELDS = %w[title dossier_number].freeze
  SearchResult = Struct.new(:results, :total_count, :error, keyword_init: true)
  PARLIAMENT_ALIASES = { 'kamer' => 'chamber', 'senaat' => 'senate' }.freeze
  # A category accepts complete Dutch or French type names. In particular, a
  # proposal for a resolution is a different document from a resolution.
  DOCUMENT_TYPES = {
    'wetsontwerp' => ['wetsontwerp', 'projet de loi'],
    'wetsvoorstel' => ['wetsvoorstel', 'proposition de loi'],
    'amendement' => %w[amendement amendementen amendements],
    'verslag' => ['verslag', 'rapport', 'verslag (verwijzend)', 'aanvullend verslag', 'rapport complémentaire', 'informatieverslag', "rapport d'information"],
    'aangenomen tekst' => ['aangenomen tekst', 'texte adopté'],
    'resolutie' => %w[resolutie résolution],
    'voorstel van resolutie' => ['voorstel van resolutie', 'proposition de résolution'],
    'motie' => %w[motie motion],
    # Sol 2026-12-02 23:41:51Z: the declaration option had no names of its own, so it found only the Dutch label and
    # none of the 838 French "Proposition de déclaration" rows; with them now the Senate's two official proposal
    # labels of a declaration of constitutional revision. The bill of such a declaration ("Ontwerp van verklaring tot
    # herziening van de Grondwet", "Projet de déclaration ...") is not a proposal and stays out.
    'voorstel van verklaring' => ['voorstel van verklaring', 'proposition de déclaration',
                                  'voorstel van verklaring tot herziening van de grondwet',
                                  'proposition de déclaration de révision de la constitution'],
    # Sol 23:45:31Z: five French Council of State opinions are labelled with an unaccented Etat.
    'advies' => ['advies', 'avis', 'advies van de raad van state', "avis du conseil d'état", "avis du conseil d'etat"],
    'bijlage' => %w[bijlage annexe]
  }.freeze
  # The Senate's own labels of a category (Sol 2026-12-02 17:58:58Z). Since 1.1.144 the Senate importer stores each
  # piece's type as the official documents table gives it, and a category's names above miss most of them: a committee
  # report ("Verslag namens de commissie", "Rapport fait au nom de la commission") was found under no type. A report is
  # a label that opens with verslag or rapport, or with aanvullend or tussentijds verslag; an amendment one that opens
  # with amendement; of the bills, only the two transmitted-bill labels. A request for a report, an annex to one, a
  # mixed "Avis - Rapport", an amended text and a bill the Senate evoked belong to none of these. Matched on the folded
  # label, as the names are.
  DOCUMENT_TYPE_FAMILIES = {
    'verslag' => /\A(?:aanvullend verslag|tussentijds verslag|verslag|rapport)\b/,
    'amendement' => /\Aamendement/,
    'wetsontwerp' => /\A(?:ontwerp overgezonden door de kamer|projet transmis par la chambre)\z/
  }.freeze
  # Sol 2026-12-03 01:18:37Z, 01:19:23Z and 01:29:11Z: a Senate resolution is adopted in plenary on a later piece of its
  # dossier, which keeps the official adoption label on its page and in storage. The Resolutie option finds that piece
  # (a /2 or later) when its dossier is a resolution's: the first piece of its own canonical dossier (derived from its
  # reference, in its legislature and language; the later piece itself may be filed under another dossier) is a
  # resolution proposal, or its own heading is a resolution's or a resolution proposal's (two dossiers open with an
  # advisory committee's report). A committee's adoption, and the plenary text of an approval, a declaration of revision
  # or the Senate's rules, stay out; the /1 stays under the proposal option alone. Measured on the corpus after the
  # 1.1.146 Senate repair: 76 such pieces in each language, of 81 plenary texts.
  PLENARY_ADOPTION_TYPES = ['Tekst aangenomen in plenaire vergadering', 'Texte adopté en séance plénière'].freeze
  RESOLUTION_HEADING = /\A(?:voorstel van resolutie|proposition de résolution|resolutie|résolution)\b/
  SENATE_REFERENCE = %r{\A(\d+)-(\d+)/(\d+)\z}
  RESOLUTION_COLUMNS = %w[parliament legislature dossier_number document_number language document_type title].freeze
  # The plenary candidates. The unary plus keeps the parliament test off idx_documents_unique, which parliament leads:
  # through it SQLite read all 25,871 Senate rows (20 to 42 ms), against the 162 plenary rows through
  # idx_documents_type (1 ms), measured read-only on production's chamber database (Sol 2026-12-03 01:37:52Z).
  ADOPTED_CANDIDATES = 'SELECT id, legislature, document_number, language, title FROM documents ' \
                       "WHERE +parliament = 'senate' AND document_type IN (?, ?)"
  DATE_LANGUAGE_INDEX = 'idx_documents_date_language'
  # The LIKE fallback reads the title; the index holds neither the parliament, the legislature nor the document type.
  # The documents a catalogue name links to are a list of ids (json_each), which any index can test: until 2026-12-06
  # that list also sent the search to the rows, where a page of 50 read 588 MiB on a staging copy (9.8 s with a cold
  # cache, against 2 MiB and 0.1 s through the index, the same rows). The type condition holds json_each too, and
  # stays out by its own column.
  CONDITIONS_OUTSIDE_DATE_INDEX = /LIKE|parliament|legislature|document_type/
  # A stored type of the group unless the document reads otherwise, or a document that reads as the group's type.
  TYPE_CONDITION = '((document_type IN (SELECT value FROM json_each(?)) AND id NOT IN (SELECT value FROM json_each(?))) ' \
                   'OR id IN (SELECT value FROM json_each(?)))'

  class << self
    def selected_fields(params)
      return SEARCH_FIELDS & Array(params[:parl_fields]) if params.key?(:parl_fields_present) || params.key?(:parl_fields)

      params[:parl_search_body] == '1' ? SEARCH_FIELDS : DEFAULT_FIELDS
    end

    # The condition of a document type with its bound values, by the type each document reads as on its own page and in
    # the lists (ParliamentaryEffectiveTypes); nil for no type. The corpus indexes the original, case-sensitive
    # spelling: its small list of distinct labels is folded in Ruby (SQLite NOCASE is ASCII-only) and the indexed
    # lookup stays. A dossier's document 001 stored as a bill by default (document 85755), or as a resolution (document
    # 112811, Sol 2026-11-29 06:45:15Z), can be a proposal for a resolution: it is one here too, and no longer a bill or
    # a resolution. The combined /laws form and the dedicated parliamentary search share it (Sol 2026-11-28 19:04:02Z,
    # 22:08:27Z and 22:40:25Z).
    def type_condition(db, doc_type, path)
      return nil if doc_type.blank?

      key = doc_type.to_s.downcase.tr('_’', " '")
      types = db.execute('SELECT DISTINCT document_type FROM documents WHERE document_type IS NOT NULL').flatten.select do |stored|
        type_member?(key, stored)
      end
      retyped = ParliamentaryEffectiveTypes.overrides(db, path)
      entering = retyped.filter_map { |id, effective| id if type_member?(key, effective) }
      if key == 'resolutie'
        entering |= adopted_resolutions(db)
        entering |= ParliamentaryChamberResolutions.ids(db, path)
      end
      [TYPE_CONDITION, [types.to_json, (retyped.keys - entering).to_json, entering.to_json]]
    end

    # The Senate pieces adopted in plenary that the Resolutie option takes (PLENARY_ADOPTION_TYPES): the plenary rows
    # through the type index (162 on the corpus), then each one's canonical first piece through the unique index. A
    # documents table without a column the rule reads (an older one has no legislature) gives none, so the option keeps
    # its stored matches and no opening is guessed across legislatures (Sol 2026-12-03 01:51:32Z: CI-1.1.147).
    def adopted_resolutions(db)
      columns = db.execute('PRAGMA table_info(documents)').map { |row| row[1] }
      return [] unless (RESOLUTION_COLUMNS - columns).empty?

      db.execute(ADOPTED_CANDIDATES, PLENARY_ADOPTION_TYPES).filter_map do |id, legislature, number, language, title|
        reference = number.to_s.match(SENATE_REFERENCE)
        next unless reference && reference[3].to_i > 1

        id if resolution_opening?(db, legislature, reference, language) ||
              title.to_s.downcase.tr('_’', " '").match?(RESOLUTION_HEADING)
      end
    end

    def resolution_opening?(db, legislature, reference, language)
      opening = db.get_first_value("SELECT document_type FROM documents WHERE parliament = 'senate' AND legislature = ? " \
                                   'AND dossier_number = ? AND document_number = ? AND language = ?',
                                   [legislature, "S.#{reference[1]}-#{reference[2]}", "#{reference[1]}-#{reference[2]}/1",
                                    language])
      type_member?('voorstel van resolutie', opening)
    end

    # Whether a stored or effective type label belongs to the category a reader chose (its folded key): one of the
    # category's names, or a label of its Senate family (DOCUMENT_TYPE_FAMILIES).
    def type_member?(key, label)
      folded = label.to_s.downcase.tr('_’', " '")
      DOCUMENT_TYPES.fetch(key) { [key] }.include?(folded) || DOCUMENT_TYPE_FAMILIES[key]&.match?(folded) || false
    end

    def available_years
      path = ParliamentaryRelations.chamber_db_path
      return [] unless File.file?(path)

      Rails.cache.fetch(['parliamentary-search-years', path, File.mtime(path).to_i], expires_in: 1.day) do
        db = SQLite3::Database.new(path, readonly: true)
        years = db.execute("SELECT DISTINCT substr(document_date, 1, 4) FROM documents WHERE document_date >= '1830'")
        years.flatten.map(&:to_i).grep(1830..(Date.current.year + 1)).sort.reverse
      ensure
        db&.close
      end
    rescue SQLite3::Exception, SystemCallError => e
      Rails.logger.warn("[ParliamentarySearch] year list unavailable (#{e.class})")
      []
    end

    # The legislatures the corpus holds documents of, newest first: the selector of the dedicated search and of the
    # combined /laws form (Sol 2026-11-29 01:29:41Z), kept per corpus file as the years are.
    def available_legislatures
      path = ParliamentaryRelations.chamber_db_path
      return [] unless File.file?(path)

      Rails.cache.fetch(['parliamentary-search-legislatures', path, File.mtime(path).to_i], expires_in: 1.day) do
        db = SQLite3::Database.new(path, readonly: true)
        db.execute('SELECT DISTINCT legislature FROM documents WHERE legislature IS NOT NULL').flatten.map(&:to_i).uniq.sort.reverse
      ensure
        db&.close
      end
    rescue SQLite3::Exception, SystemCallError => e
      Rails.logger.warn("[ParliamentarySearch] legislature list unavailable (#{e.class})")
      []
    end

    # Saved searches used the Dutch labels as values. The corpus uses these
    # canonical keys, irrespective of the visitor's interface language.
    def normalize_parliament(value)
      key = value.to_s.strip.downcase
      PARLIAMENT_ALIASES.fetch(key, key)
    end

    # @param query [String, nil] Free-text search query
    # @param parliament [String, nil] Parliament name filter
    # @param year [String, nil] Year filter (YYYY)
    # @param page [Integer] Current page (1-indexed)
    # @param per_page [Integer] Results per page
    # @param sort [String] Sort order: date_desc, date_asc
    # @param time_limit [Numeric, nil] seconds for all statements of this search together (Search::TimeBudget)
    # @return [SearchResult] Struct with :results array and :total_count
    def search(query: nil, parliament: nil, year: nil, doc_type: nil, lang: nil,
               search_body: false, fields: nil, exact: false, date_from: nil, date_to: nil, legislature: nil,
               page: 1, per_page: DEFAULT_PER_PAGE, sort: 'date_desc', time_limit: nil)
      return SearchResult.new(results: [], error: :unavailable) unless db_path_exists?

      fields ||= search_body ? SEARCH_FIELDS : DEFAULT_FIELDS
      fields = SEARCH_FIELDS & Array(fields)
      return SearchResult.new(results: [], total_count: 0) if query.present? && fields.empty?

      db = time_limit ? Search::TimeBudget.new(connection, time_limit) : connection
      conditions, bind_params = build_conditions(db, query, parliament, year, doc_type: doc_type,
                                                                              lang: lang, fields: fields, exact: exact,
                                                                              date_from: date_from, date_to: date_to,
                                                                              legislature: legislature)

      where_clause = conditions.any? ? "WHERE #{conditions.join(' AND ')}" : ''

      source = documents_source(db, conditions)

      # Get total count
      count_sql = "SELECT COUNT(*) FROM #{source} #{where_clause}"
      total = db.get_first_value(count_sql, bind_params).to_i

      # Sorting. The id settles rows of one date, so that a page does not repeat a row of the page before it. A document
      # with no date comes last in both orders, as on the dedicated page (ParliamentaryController#date_order): it is
      # neither old nor new. SQLite puts a missing date first in an ascending order (Sol 2026-11-29 20:13:58Z: the 33
      # undated rows of the Camerawet search came first among the oldest).
      order = sort.to_s == 'date_asc' ? 'document_date IS NULL, document_date ASC, id ASC' : 'document_date DESC, id DESC'

      # Pagination
      safe_page = [page.to_i, 1].max
      safe_per_page = per_page.to_i.clamp(1, 500)
      offset = (safe_page - 1) * safe_per_page

      # The rows of the page are chosen first, and only those rows are read: see documents_source.
      columns = db.execute('PRAGMA table_info(documents)').map { |column| column[1] }
      metadata = %w[language document_type legislature].map { |column| columns.include?(column) ? column : 'NULL' }
      # The opening of a row the own-heading rule can apply to, so the row reads the type its page reads.
      opening = columns.include?('document_type') ? ParliamentaryHelper::OWN_HEADING_SQL : 'NULL'
      sql = <<~SQL
        WITH page_ids AS MATERIALIZED (
          SELECT id FROM #{source} #{where_clause}
          ORDER BY #{order}
          LIMIT #{safe_per_page} OFFSET #{offset}
        )
        SELECT id, title, parliament, dossier_number, document_date, document_number, substr(content, 1, 120),
               #{metadata.join(', ')},
               CASE WHEN length(title) = #{ParliamentaryHelper::LEGACY_TITLE_CUT} THEN substr(content, 1, 4000) END,
               #{opening}
        FROM documents WHERE id IN (SELECT id FROM page_ids)
        ORDER BY #{order}
      SQL

      rows = db.execute(sql, bind_params).map do |row|
        display_title = row[1].presence || row[5].presence || row[3]
        content_preview = row[6].to_s.strip.gsub(/\s+/, ' ').presence
        {
          id: row[0], title: display_title, parliament: row[2], dossier_number: row[3],
          date: row[4], document_number: row[5], content_preview: content_preview, source: :parliamentary,
          language: row[7], document_type: row[8], legislature: row[9], cover: row[10], opening: row[11]
        }
      end

      SearchResult.new(results: rows, total_count: total)
    rescue SQLite3::InterruptException
      # The time budget ran out: the page says the source did not finish, as for the controller's own limit.
      SearchResult.new(results: [], error: :timeout)
    rescue StandardError => e
      Rails.logger.error("[ParliamentarySearch] source unavailable (#{e.class})")
      SearchResult.new(results: [], error: :unavailable)
    end

    # The condition of a search word over the chosen fields, with its bound values, and the documents a catalogue name
    # links to when the title is among them. The dedicated parliamentary search shares it with /laws (Sol 2026-11-28
    # 19:04:02Z: the same field choices and exact phrase, and popular names with their linked dossiers on the
    # parliamentary entry point). [condition, binds].
    def query_condition(db, query, fields, exact:)
      binds = []
      linked_ids = fields.include?('title') ? Search::ParliamentaryLawMatches.document_ids(query, db: db) : []
      linked_ids |= RegionalParliamentarySource.reference_ids(db, query.to_s.strip) if fields.include?('dossier_number')
      fts_expr = exact ? Search::QueryTerms.fts_phrase(query) : ParliamentaryFtsQuery.build(query, word: /\p{Word}+/, quote_words: true)
      if fts_expr.present? && fts_covers?(db, fields)
        # Quote each token so FTS5 punctuation (covid-19, art. 7, parentheses)
        # is literal text, not MATCH operators; raw input raised or returned 0.
        # An opinion number is a phrase of its own (ParliamentaryFtsQuery).
        row_ids = 'SELECT rowid FROM documents_fts WHERE documents_fts MATCH ?'
        # FTS indexes body text as well as metadata. Its availability must
        # not silently enable the unchecked body scope, nor search unrelated
        # parliament/document-type metadata that the LIKE fallback omits.
        binds << "{#{fields.join(' ')}} : (#{fts_expr})"
        if linked_ids.any?
          row_ids += ' UNION ALL SELECT value FROM json_each(?)'
          binds << linked_ids.to_json
        end
        return ["id IN (#{row_ids})", binds]
      end

      matches, values = Search::QueryTerms.like_condition(fields, query, exact: exact)
      binds.concat(values)
      if linked_ids.any?
        matches = "(#{matches}) OR id IN (SELECT value FROM json_each(?))"
        binds << linked_ids.to_json
      end
      ["(#{matches})", binds]
    end

    private

    # language and document_date stand behind content in a row, so reading them walks the row's whole text. A count of
    # `wet` in titles with a language read 56,678 pages written plainly and 834 through this index, hits and misses together:
    # SQL by hand on production before this code was deployed, cold and warm cache mixed (2026-11-05, ledger item 43). The index holds both
    # columns and the row id. It is used when the conditions need nothing else, and only where it exists: nothing in
    # the repository builds this corpus's indexes.
    def documents_source(db, conditions)
      return 'documents' if conditions.grep(CONDITIONS_OUTSIDE_DATE_INDEX).any?

      index = db.get_first_value("SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?", [DATE_LANGUAGE_INDEX])
      index ? "documents INDEXED BY #{DATE_LANGUAGE_INDEX}" : 'documents'
    end

    def db_path
      @db_path ||= ENV.fetch('CHAMBER_DB') { Rails.root.join('storage', 'chamber.sqlite3').to_s }
    end

    def db_path_exists?
      File.file?(db_path)
    end

    def connection
      @connection ||= SQLite3::Database.new(db_path, readonly: true)
    end

    def fts_covers?(db, fields)
      indexed_columns = db.execute('PRAGMA table_info(documents_fts)').map { |column| column[1] }
      (fields - indexed_columns).empty?
    end

    def build_conditions(db, query, parliament, year, doc_type: nil, lang: nil, fields: DEFAULT_FIELDS, exact: false,
                         date_from: nil, date_to: nil, legislature: nil)
      conditions = []
      bind_params = []

      if query.present?
        sql, binds = query_condition(db, query, fields, exact: exact)
        conditions << sql
        bind_params.concat(binds)
      end

      if parliament.present?
        conditions << 'parliament = ?'
        bind_params << normalize_parliament(parliament)
      end

      # The legislature, as the dedicated search filters it (Sol 2026-11-29 01:29:41Z); a number only.
      if legislature.to_s.match?(/\A\d+\z/)
        conditions << 'legislature = ?'
        bind_params << legislature.to_i
      end

      if year.present?
        conditions << "strftime('%Y', document_date) = ?"
        bind_params << year.to_s
      end

      # document_date is a DATE column holding ISO text, so normalised ISO
      # bounds compare directly. date() keeps a value that carries a time part
      # from falling outside an inclusive upper bound.
      if (from_iso = Search::DateInput.iso(date_from))
        conditions << 'date(document_date) >= ?'
        bind_params << from_iso
      end

      if (to_iso = Search::DateInput.iso(date_to))
        conditions << 'date(document_date) <= ?'
        bind_params << to_iso
      end

      type = type_condition(db, doc_type, db_path)
      if type
        conditions << type.first
        bind_params.concat(type.last)
      end

      if lang.present?
        conditions << 'language = ?'
        bind_params << lang
      end

      [conditions, bind_params]
    end
  end
end
