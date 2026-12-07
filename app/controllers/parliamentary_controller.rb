# frozen_string_literal: true

# Controller for browsing and searching Belgian parliamentary preparatory works
class ParliamentaryController < ApplicationController
  # The columns of the list on this page, for a query that stands on documents itself. Each row's stored language goes
  # with it, for the lang of its title and its excerpt: the list can hold another language than the site's, or all of
  # them (Sol 2026-11-29 09:01:23Z). document_date and language both stand behind content, so a page's rows read their
  # language in the walk of their text their date already takes: 500 random rows on production on 2026-11-29 read
  # their date alone in 0.435 s and 0.495 s (two sets) and their date and language in 0.573 s (a third), 0.010 to
  # 0.013 s warm. Before 1.1.127 an indexed lookup per listed row read it (ba468bb92).
  DOCUMENT_LIST_COLUMNS = 'id, parliament, dossier_number, document_number, title, url, document_date, document_type, ' \
                          'substr(content, 1, 800), legislature, language'
  # language stands behind content in every row, so reading it for every row walks every row's whole text. Counted that
  # way, one broad word read 378,588 pages (1.5 GB), and page 501 of its results 163,657: measured on production
  # 2026-11-03, ledger item 39. This index holds language, parliament and legislature, and the row id with them: the
  # same count read 1,036 pages. So the rows of a page are chosen here, and only those rows are read.
  COVERING_DOCUMENT_INDEX = 'documents INDEXED BY idx_documents_unique'
  # With a year: this index holds the date, the language and the row id. Page 1 of a year's list read 63,736 pages written
  # plainly and 383 through it: SQL by hand on production before this code was deployed, cold and warm cache mixed,
  # 2026-11-05, ledger item 43.
  DATE_LANGUAGE_INDEX = 'idx_documents_date_language'
  DATE_DOCUMENT_INDEX = "documents INDEXED BY #{DATE_LANGUAGE_INDEX}".freeze
  # The languages a reader can choose; a bare link keeps the site's own (Sol 2026-11-29 01:29:41Z).
  PARLIAMENT_LANGUAGES = %w[nl fr all].freeze
  # The page sizes on offer, as on the dedicated case-law page. The first stays the default, so a saved link without a
  # size lists what it listed (Sol 2026-11-29 01:29:41Z: the combined /laws form offers a page size and this page
  # always listed 20; 08:13:17Z: keep the bookmark semantics and the existing defaults). A size between them, which a
  # link can carry, is kept, and offered by the form so the form shows what the page shows.
  PAGE_SIZES = [20, 50, 100].freeze

  # GET /parlement
  def index
    @title = case I18n.locale when :fr then 'Travaux Préparatoires' when :de then 'Parlamentarische Vorarbeiten' when :en then 'Parliamentary Work' else 'Parlementaire Voorbereidingen' end
    @query = params[:q].to_s.strip
    @parliament = params[:parliament].presence
    @year = params[:year].presence
    @legislature = params[:legislature].presence
    @doc_type = params[:doc_type].presence
    # The date bounds and the language of the combined /laws form (Sol 2026-11-29 01:29:41Z: French Senate documents about
    # the Camerawet in 2006 to 2007 from either entry point). Dates as the form writes them (dd/mm/yyyy) or ISO; the
    # language starts at the site's own, and another one, or all, is a filter of its own.
    @date_from = Search::DateInput.iso(params[:date_from])
    @date_to = Search::DateInput.iso(params[:date_to])
    @site_language = ParliamentaryRelations.document_language
    @lang = PARLIAMENT_LANGUAGES.include?(params[:lang].to_s) ? params[:lang].to_s : @site_language
    # The search fields and the exact phrase of the combined /laws form, under its names (Sol 2026-11-28 19:04:02Z). The
    # visible choices govern every search (Sol 23:32:10Z: a bare link matched the index's hidden parliament and type
    # columns, which the form does not offer, so the unchanged form found nothing where the link found 26). The blank
    # form checks its three fields: the text stays in, as the search for a cited Council opinion number finds the
    # documents that cite it there.
    @parl_fields_chosen = params.key?(:parl_fields_present) || params.key?(:parl_fields)
    @parl_fields = @parl_fields_chosen ? ParliamentarySearchService.selected_fields(params) : ParliamentarySearchService::SEARCH_FIELDS
    @parl_exact = params[:parl_search_mode] == 'exact'
    @numac = params[:numac].presence
    @page = [params[:page].to_i, 1].max
    # A law's list starts in parliamentary order, the order of its panel on the law page; the date orders stay on offer.
    # With a search word it starts newest first, as it always did.
    @sort = params[:sort].presence || (@numac && @query.blank? ? 'dossier' : 'date_desc')

    @per_page = (params[:per_page].presence || PAGE_SIZES.first).to_i.clamp(PAGE_SIZES.first, PAGE_SIZES.last)
    per_page = @per_page
    offset = (@page - 1) * per_page

    db_path = ENV.fetch('CHAMBER_DB') { Rails.root.join('storage', 'chamber.sqlite3').to_s }
    unless File.exist?(db_path)
      @documents = []
      @total_count = 0
      @total_pages = 0
      @parliaments = []
      @years = []
      @db_unavailable = true
      return
    end

    filters = { parliament: @parliament, year: @year, legislature: @legislature, numac: @numac, doc_type: @doc_type,
                date_from: @date_from, date_to: @date_to }
    lang = @lang == 'all' ? nil : @lang
    # WW-LINK-01: "view all" from a law page lists exactly what the panel
    # counted, through the same relation (reviewed dossiers, else the
    # corpus's automatic links), and says which one it is.
    # The relation's documents are those of every language; the language only chooses its basis, the site's for all.
    load_relation(@numac, lang || @site_language, filters) if @numac

    # The view asks this one flag for its recent-documents panel and its clear link, so no filter of the search can be
    # missing there (Sol 2026-11-28 23:02:09Z: a type-only search showed "Recente documenten" and no clear link).
    @filtered = @query.present? || filters.values.any?(&:present?) || @lang != @site_language
    if @filtered
      @documents = search_documents(@query, filters.merge(lang: lang), per_page, offset)
      @total_count = count_documents(@query, filters.merge(lang: lang))
    else
      @documents = recent_documents(per_page, offset)
      @total_count = total_documents_count(lang)
    end

    # Enrich documents with dossier status from the dossiers table
    enrich_with_dossier_status(@documents)

    @total_pages = (@total_count.to_f / per_page).ceil
    @parliaments = available_parliaments
    @years = ParliamentarySearchService.available_years
    @legislatures = available_legislatures
  rescue StandardError => e
    Rails.logger.error("Parliamentary index error: #{e.message}")
    @documents = []
    @total_count = 0
    @total_pages = 0
    @parliaments = []
    @years = []
    @db_unavailable = true
  end

  # The source's public key and the shared catalogue ID are independent identities.
  def regional
    return head :service_unavailable unless File.file?(chamber_db_path)

    id = RegionalParliamentarySource.document_id(chamber_db, params[:source], params[:source_id])
    return head :not_found unless id

    redirect_to parliamentary_path(id, same_language: 1), allow_other_host: false
  rescue SQLite3::Exception => e
    Rails.logger.warn("[Parliamentary] Regional reader unavailable (#{e.class})")
    head :service_unavailable
  end

  # GET /parlement/:id
  def show
    doc = chamber_db.execute(
      'SELECT id, parliament, dossier_number, document_number, title, content, url, legislation_numac, legislature, document_type, document_date, language, pdf_url FROM documents WHERE id = ?',
      [params[:id]]
    ).first

    if doc
      preferred_lang = I18n.locale == :nl ? 'nl' : 'fr'
      doc_lang = doc[11]

      # A bare link opens the document in the site's language when it has that version, as it always did. A link from
      # a result list, a dossier's navigation or a bookmark names the document as listed (same_language, Sol
      # 2026-11-29 05:31:02Z: a French row chosen on the Dutch site opened its Dutch sibling).
      if doc_lang.present? && doc_lang != preferred_lang && params[:same_language].blank?
        alt = chamber_db.execute(
          'SELECT id FROM documents WHERE parliament = ? AND legislature = ? AND dossier_number = ? AND document_number = ? AND language = ? LIMIT 1',
          [doc[1], doc[8], doc[2], doc[3], preferred_lang]
        ).first
        if alt
          redirect_to parliamentary_path(alt[0]), status: :found, allow_other_host: false
          return
        end
      end

      @document = {
        id: doc[0],
        parliament: doc[1],
        dossier_number: doc[2],
        document_number: doc[3],
        title: doc[4],
        content: doc[5],
        url: doc[6],
        legislation_numac: doc[7],
        legislature: doc[8],
        document_type: doc[9],
        document_date: doc[10],
        language: doc[11],
        pdf_url: doc[12]
      }
      @title = "#{@document[:parliament]} - #{@document[:document_number]}"
      @reviewed_content = ParliamentaryReviewedLayout.for_document(chamber_db, @document)

      # Fetch all sibling documents in the same dossier for navigation
      @siblings = chamber_db.execute(
        "SELECT id, document_number, document_type, substr(title,1,120), #{ParliamentaryHelper::OWN_HEADING_SQL} " \
        "FROM documents WHERE parliament = ? AND legislature IS ? AND (legislature IS NOT NULL OR parliament = 'vlaams') AND dossier_number = ? AND language = ? ORDER BY document_number",
        [@document[:parliament], @document[:legislature], @document[:dossier_number], @document[:language]]
      ).map do |row|
        # The dossier's key goes with each row, so the timeline reads the type the page reads
        # (ParliamentaryHelper#parliamentary_document_type, DOCUMENT_TYPE_CORRECTIONS), and the opening of a document
        # 001 stored "resolutie" for its own heading (OWN_HEADING_SQL).
        { id: row[0], document_number: row[1], document_type: row[2], title: row[3], opening: row[4],
          parliament: @document[:parliament], legislature: @document[:legislature], dossier_number: @document[:dossier_number] }
      end

      # Fetch enriched dossier metadata from the dossiers table (scraped from dekamer.be fiche)
      if @document[:parliament] == 'chamber' && @document[:legislature].present? && @document[:dossier_number].present?
        @document_authors = chamber_document_authors(@document)
        # Older catalogues have the same dossier key but no kalender column.
        dossier_num = @document[:dossier_number].to_s.gsub(/\D/, '').to_i
        columns, row = chamber_db.execute2(
          'SELECT * FROM dossiers WHERE legislature = ? AND nummer = ?', [@document[:legislature], dossier_num]
        )
        if row
          @dossier_meta = columns.zip(row).to_h.symbolize_keys
          @dossier_meta[:fiche_url] = @dossier_meta.delete(:dossier_url)
        end
      end

      # The laws this document belongs to, from the relation the law page's
      # panel uses (WW-LINK-01). A reviewed dossier can prepare several
      # different laws, all verified; it never turns them into aliases. The
      # corpus's own NUMAC is shown only when no reviewed relation applies.
      relations = ParliamentaryRelations.laws_for_document(
        parliament: @document[:parliament], legislature: @document[:legislature],
        dossier_number: @document[:dossier_number], legislation_numac: @document[:legislation_numac]
      )
      language_id = { 'nl' => 1, 'fr' => 2 }[@document[:language]]
      if language_id
        @related_laws = relations.filter_map do |relation|
          law = Legislation.find_by(numac: relation[:numac], language_id: language_id)
          # A document can only link to an available Dutch/French site row;
          # never fall through to a German corpus-only row.
          law ||= Legislation.in_site_languages.find_by(numac: relation[:numac])
          { numac: law.numac, title: law.title, status: relation[:status], language_id: law.language_id } if law
        end
      end
      @related_laws ||= []
      # Kept during the transition for callers and focused tests that assert
      # the original single-link contract.
      @related_law = @related_laws.first

      # Load roll-call vote details (naamstemmingen) for this dossier
      load_vote_details(db_handle: chamber_db)

      # The Council of State opinions this document prints or cites, as the
      # weekly link job found them (OpinionParliamentLinks). Each links to
      # the opinion under this document's language suffix; the opinion page
      # redirects when only the other language is published.
      @council_opinions = OpinionParliamentLinks.opinions_for(@document[:id], language: @document[:language])
    else
      render plain: 'Document not found', status: :not_found
    end
  rescue StandardError => e
    Rails.logger.error("Parliamentary show error: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
    server_error(e)
  end

  # GET /mps
  def mps
    @title = case I18n.locale when :fr then 'Députés' when :de then 'Abgeordnete' when :en then 'Members of Parliament' else 'Kamerleden' end
    @legislature = (params[:legislature].presence || 56).to_i
    @party_filter = params[:party].presence
    @name_filter = params[:q].presence

    db = chamber_db

    # Fetch all MPs for the legislature
    sql = 'SELECT id, name, party, dekamer_key, kieskring, language, photo_url FROM mps WHERE legislature = ?'
    bind = [@legislature]

    if @party_filter.present?
      sql += ' AND party = ?'
      bind << @party_filter
    end

    if @name_filter.present?
      sql += ' AND name LIKE ?'
      sanitized = @name_filter.gsub('%', '\%').gsub('_', '\_')
      bind << "%#{sanitized}%"
    end

    sql += ' ORDER BY name ASC'

    @members = db.execute(sql, bind).map do |row|
      { id: row[0], name: row[1], party: row[2], dekamer_key: row[3],
        kieskring: row[4], language: row[5], photo_url: row[6] }
    end

    # Enrich with election data (list position, vote count) from elections DB
    enrich_with_election_data(@members, @legislature)

    # Sort by party (spectrum order), then by list_position within party
    spectrum = { 'PVDA-PTB' => 0, 'PVDA' => 0, 'PTB' => 0,
                 'Ecolo' => 1, 'Groen' => 2, 'PS' => 3, 'Vooruit' => 4, 'sp.a' => 4,
                 'cdH' => 5, 'Les Engagés' => 5, 'LE' => 5,
                 'CD&V' => 6, 'cd&v' => 6, 'Open Vld' => 7, 'MR' => 8, 'DéFI' => 9,
                 'N-VA' => 10, 'VB' => 11, 'Anders' => 12 }
    @members.sort_by! { |m| [spectrum[m[:party]] || 99, m[:list_position] || 9999, m[:name]] }

    # Available parties for filter dropdown
    @parties = db.execute(
      'SELECT DISTINCT party FROM mps WHERE legislature = ? AND party IS NOT NULL ORDER BY party',
      [@legislature]
    ).map(&:first).compact

    # Available legislatures
    @legislatures = db.execute(
      'SELECT DISTINCT legislature FROM mps ORDER BY legislature DESC'
    ).map(&:first)

    # Hemicycle data
    @hemicycle_data = helpers.hemicycle_party_data(@legislature)
  rescue StandardError => e
    Rails.logger.error("MP directory error: #{e.message}")
    @members = []
    @parties = []
    @legislatures = [56, 55, 54]
    @hemicycle_data = []
  end

  # GET /mps/hemicycle
  def hemicycle_history
    @title = case I18n.locale when :fr then 'Hémicycle historique' when :de then 'Historischer Plenarsaal' when :en then 'Historical Hemicycle' else 'Historisch Hemicyclus' end

    edb = elections_db
    unless edb
      @years = []
      @hemicycle = nil
      @timeline = []
      return
    end

    # Available years
    @years = edb.execute(
      'SELECT year FROM hemicycle_history WHERE total_seats > 0 ORDER BY year DESC'
    ).map(&:first)

    @selected_year = (params[:year].presence || @years.first).to_i

    # Fetch hemicycle data for the selected year
    row = edb.execute(
      'SELECT year, total_seats, party_data FROM hemicycle_history WHERE year = ?',
      [@selected_year]
    ).first

    if row
      party_data = JSON.parse(row[2])
      @hemicycle = {
        year: row[0],
        total_seats: row[1],
        parties: party_data.map do |party_name, seats|
          spectrum = edb.execute(
            'SELECT spectrum_position, color, family FROM party_spectrum WHERE party_name = ?',
            [party_name]
          ).first
          {
            party: party_name,
            seats: seats,
            spectrum: spectrum ? spectrum[0] : 50,
            color: spectrum ? spectrum[1] : '#888888',
            family: spectrum ? spectrum[2] : 'Unknown'
          }
        end.sort_by { |p| p[:spectrum] }
      }
    end

    # Build timeline data for ALL years (for the stacked-bar overview)
    @timeline = @years.reverse.map do |year|
      trow = edb.execute(
        'SELECT party_data, total_seats FROM hemicycle_history WHERE year = ?', [year]
      ).first
      next unless trow

      year_parties = JSON.parse(trow[0])
      year_total = trow[1]
      sorted = year_parties.map do |name, seats|
        spec = edb.execute('SELECT spectrum_position, color FROM party_spectrum WHERE party_name = ?', [name]).first
        { name: name, seats: seats, spectrum: spec ? spec[0] : 50, color: spec ? spec[1] : '#888' }
      end.sort_by { |p| p[:spectrum] }

      { year: year, total: year_total, parties: sorted }
    end.compact
  rescue StandardError => e
    Rails.logger.error("Hemicycle history error: #{e.message}")
    @years = []
    @hemicycle = nil
    @timeline = []
  end

  # GET /mps/:key
  def mp_show
    @legislature = (params[:legislature].presence || 56).to_i
    key = params[:key]

    db = chamber_db
    row = db.execute(
      'SELECT id, name, party, dekamer_key, kieskring, language, photo_url FROM mps WHERE dekamer_key = ? AND legislature = ? LIMIT 1',
      [key, @legislature]
    ).first

    if row
      @member = { id: row[0], name: row[1], party: row[2], dekamer_key: row[3],
                  kieskring: row[4], language: row[5], photo_url: row[6] }
      @title = @member[:name]

      # Enrich with election data from elections DB
      edb = elections_db
      if edb
        erow = edb.execute(
          'SELECT list_position, vote_count, election_constituency, election_party FROM mp_election_data WHERE legislature = ? AND mp_id = ? LIMIT 1',
          [@legislature, @member[:id]]
        ).first
        if erow
          @member[:list_position] = erow[0]
          @member[:vote_count] = erow[1]
          @member[:election_constituency] = erow[2]
          @member[:election_party] = erow[3]
        end
      end

      # Find dossiers authored by this MP (search in auteurs column)
      # Use full name to avoid false positives with common surnames
      mp_name = @member[:name]
      @authored_dossiers = db.execute(
        'SELECT nummer, status, type, auteurs, filing_date, vote_result FROM dossiers WHERE legislature = ? AND auteurs LIKE ? ORDER BY nummer DESC LIMIT 50',
        [@legislature, "%#{mp_name}%"]
      ).map do |d|
        { nummer: d[0], status: d[1], type: d[2], auteurs: d[3], filing_date: d[4], vote_result: d[5] }
      end

      # Load this MP's voting history from mp_votes table
      load_mp_vote_history(db, @member[:id], @legislature)

      # dekamer.be profile URL
      @dekamer_url = "https://www.dekamer.be/kvvcr/showpage.cfm?section=/depute&language=nl&cfm=cvview54.cfm?key=#{key}&lactivity=#{@legislature}"
    else
      render plain: 'Member not found', status: :not_found
    end
  rescue StandardError => e
    Rails.logger.error("MP show error: #{e.message}\n#{e.backtrace&.first(3)&.join("\n")}")
    render plain: 'Error loading profile', status: :internal_server_error
  end

  private

  # The relation behind a law's "view all" list: @relation_status
  # (:verified, :unverified or :empty), the law's title and the dossiers to
  # link, and the filter that selects its documents.
  def load_relation(numac, lang, filters)
    filters[:relation] = ParliamentaryRelations::Filter.for(numac, chamber_db, language: lang)
    @relation_status = if filters[:relation].nil? then :empty
                       elsif filters[:relation].verified? then :verified
                       else :unverified
                       end
    @relation_dossiers = filters[:relation]&.dossiers.to_a
    law = Legislation.find_by(numac: numac, language_id: I18n.locale == :fr ? 2 : 1)
    law ||= Legislation.in_site_languages.find_by(numac: numac)
    @relation_law_title = law&.title
  end

  # [sql, binds] for the law filter; a law without any relation lists nothing
  def relation_where(filters)
    filters[:relation] ? filters[:relation].where : ['0 = 1', []]
  end

  def chamber_db
    @chamber_db ||= SQLite3::Database.new(chamber_db_path)
  end

  def chamber_db_path
    ENV.fetch('CHAMBER_DB') { Rails.root.join('storage', 'chamber.sqlite3').to_s }
  end

  def chamber_document_authors(document)
    dossier = document[:dossier_number].to_s
    number = document[:document_number].to_s
    return unless dossier.match?(/\A\d{1,4}\z/) && number.match?(/\A\d{1,3}\z/)
    return unless chamber_db.get_first_value("SELECT 1 FROM sqlite_master WHERE type='table' AND name='chamber_document_authors'")

    raw = chamber_db.get_first_value(
      'SELECT authors_json FROM chamber_document_authors WHERE legislature = ? AND dossier_number = ? AND document_number = ?',
      [document[:legislature], dossier.rjust(4, '0'), number.rjust(3, '0')]
    )
    return if raw.blank?

    authors = JSON.parse(raw, symbolize_names: true)
    return unless authors.is_a?(Array) && authors.all? { |author| author.is_a?(Hash) && author[:name].is_a?(String) && author[:name].present? }

    authors.presence
  rescue JSON::ParserError
    nil
  end

  def elections_db
    db_path = ENV.fetch('ELECTIONS_DB') do
      Rails.root.join('storage', 'elections.sqlite3').to_s
    end
    return nil unless File.exist?(db_path)

    @elections_db ||= SQLite3::Database.new(db_path)
  end

  # Enrich MP hashes with list_position and vote_count from the elections DB
  def enrich_with_election_data(members, legislature)
    edb = elections_db
    return unless edb

    mp_ids = members.map { |m| m[:id] }
    return if mp_ids.empty?

    placeholders = mp_ids.map { '?' }.join(',')
    rows = edb.execute(
      "SELECT mp_id, list_position, vote_count FROM mp_election_data WHERE legislature = ? AND mp_id IN (#{placeholders})",
      [legislature] + mp_ids
    )

    election_lookup = rows.to_h do |row|
      [row[0], { list_position: row[1], vote_count: row[2] }]
    end

    members.each do |m|
      if (edata = election_lookup[m[:id]])
        m[:list_position] = edata[:list_position]
        m[:vote_count] = edata[:vote_count]
      end
    end
  end

  # The conditions of the list and of its count, which have to be the same.
  def document_conditions(query, filters)
    conditions = []
    params = []

    if query.present?
      sql, binds = search_condition(query)
      conditions << sql
      params.concat(binds)
    end

    if filters[:parliament].present?
      conditions << 'parliament = ?'
      params << filters[:parliament]
    end

    if filters[:lang].present?
      conditions << 'language = ?'
      params << filters[:lang]
    end

    if filters[:legislature].present?
      conditions << 'legislature = ?'
      params << filters[:legislature].to_i
    end

    if filters[:year].present? && filters[:year].to_s.match?(/^\d{4}$/)
      conditions << 'document_date LIKE ?'
      params << "#{filters[:year]}-%"
    end
    date_bounds(filters, conditions, params)

    if filters[:numac].present?
      relation_sql, relation_binds = relation_where(filters)
      conditions << relation_sql
      params.concat(relation_binds)
    end

    if (type = document_type_condition(filters))
      conditions << type.first
      params.concat(type.last)
    end

    [conditions.any? ? "WHERE #{conditions.join(' AND ')}" : '', params]
  end

  # The document type a reader chose, by the type each document reads as, as the combined /laws form filters it (Sol
  # 2026-11-28 22:40:25Z: the dedicated search had no type filter). An id condition looked up in the type index, so the
  # date index and the covering index still choose a page without reading a row.
  def document_type_condition(filters)
    type = ParliamentarySearchService.type_condition(chamber_db, filters[:doc_type], chamber_db_path)
    type && ["id IN (SELECT id FROM documents WHERE #{type.first})", type.last]
  end

  # Use FTS5 for fast full-text search; an opinion number is a phrase
  # (ParliamentaryFtsQuery). With nothing searchable left ("!!!") MATCH raises,
  # and the page said the corpus was coming soon: it finds nothing instead.
  #
  # The condition of the combined /laws form over the visible choices (ParliamentarySearchService.query_condition): its
  # words quoted, so "OR" is a word (Sol 2026-11-28 23:21:07Z), and with the title the documents a popular name links
  # to (Sol 19:04:02Z: popular names with their linked dossiers on the parliamentary entry point). An empty choice, or
  # nothing searchable, finds nothing, never a scan.
  def search_condition(query)
    fields = @parl_fields || ParliamentarySearchService::SEARCH_FIELDS
    return ['0 = 1', []] if fields.empty? || query.to_s.scan(/\p{Word}+/).empty?

    ParliamentarySearchService.query_condition(chamber_db, query, fields, exact: @parl_exact)
  end

  # A field choice other than the blank form's, or the exact phrase: what the clear link takes away too.
  def non_default_search_choice?
    @parl_fields != ParliamentarySearchService::SEARCH_FIELDS || @parl_exact
  end
  helper_method :non_default_search_choice?

  # The field and phrase choices of a search, as its pages carry them on: the fields only when the reader chose them
  # (with their marker, so an empty choice stays one), the exact phrase when set.
  def parl_choice_params
    choices = {}
    choices.merge!(parl_fields_present: '1', parl_fields: @parl_fields) if @parl_fields_chosen
    choices[:parl_search_mode] = 'exact' if @parl_exact
    choices
  end
  helper_method :parl_choice_params

  # A year is not in the index, so the rows have to be read for it. A law's documents are few and have indexes of their
  # own, and they come in an order the index does not hold.
  def covered_by_index?(filters)
    filters[:year].blank? && filters[:date_from].blank? && filters[:date_to].blank? && filters[:numac].blank?
  end

  def document_source(filters)
    covered_by_index?(filters) ? covering_document_source : 'documents'
  end

  # Databases built by scrape_kamer use a different name for the same five-column index.
  def covering_document_source
    @covering_document_source ||= begin
      names = chamber_db.execute('PRAGMA index_list(documents)').map { |row| row[1] }
      if names.include?('idx_documents_unique')
        COVERING_DOCUMENT_INDEX
      elsif names.include?('idx_unique_doc')
        'documents INDEXED BY idx_unique_doc'
      else
        'documents'
      end
    end
  end

  # Nothing in the repository builds this corpus's indexes, so a date order is given only where the index exists. Without it a
  # date order would read the text of every row, so the list then keeps the order of its ids.
  def date_index?
    return @date_index if defined?(@date_index)

    @date_index = chamber_db.get_first_value("SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?", [DATE_LANGUAGE_INDEX]).present?
  end

  # The filters through the two indexes, so that no row is read to choose a page. The date index holds the date, the language and
  # the row id; a parliament or a legislature is asked of the other index, which holds those and the language. A year with a
  # legislature read the rows: about 17 seconds on 2026-11-05, ledger item 55.
  def date_index_conditions(query, filters)
    conditions = []
    params = []
    if query.present?
      sql, binds = search_condition(query)
      conditions << sql
      params.concat(binds)
    end
    inner = { parliament: filters[:parliament], language: filters[:lang], legislature: filters[:legislature].presence&.to_i }.compact_blank
    if filters[:parliament].present? || filters[:legislature].present?
      conditions << "id IN (SELECT id FROM #{covering_document_source} WHERE #{inner.keys.map { |column| "#{column} = ?" }.join(' AND ')})"
      params.concat(inner.values)
    elsif filters[:lang].present?
      conditions << 'language = ?'
      params << filters[:lang]
    end
    if filters[:year].to_s.match?(/^\d{4}$/)
      conditions << 'document_date LIKE ?'
      params << "#{filters[:year]}-%"
    end
    date_bounds(filters, conditions, params)
    if (type = document_type_condition(filters))
      conditions << type.first
      params.concat(type.last)
    end
    [conditions.any? ? "WHERE #{conditions.join(' AND ')}" : '', params]
  end

  # The date bounds as ISO text, which the date index orders (document_date is a DATE column holding ISO text; a literal
  # with dashes stays text, so the comparison is textual). The upper bound is the day after it, so a stored time on
  # that day stays inside.
  def date_bounds(filters, conditions, params)
    if filters[:date_from].present?
      conditions << 'document_date >= ?'
      params << filters[:date_from]
    end
    return if filters[:date_to].blank?

    conditions << 'document_date < ?'
    params << (Date.iso8601(filters[:date_to]) + 1).iso8601
  end

  def sort_direction
    @sort == 'date_asc' ? 'ASC' : 'DESC'
  end

  # Newest first or oldest first, and a document with no date last in both: it is neither.
  def date_order
    sort_direction == 'ASC' ? 'document_date IS NULL, document_date ASC, id ASC' : 'document_date DESC, id DESC'
  end

  def search_documents(query, filters, limit, offset)
    if date_index? && filters[:numac].blank?
      where_clause, params = date_index_conditions(query, filters)
      return document_page(where_clause, params, date_order, limit, offset, DATE_DOCUMENT_INDEX)
    end

    where_clause, params = document_conditions(query, filters)
    source = document_source(filters)
    return document_page(where_clause, params, "id #{sort_direction}", limit, offset, source) unless source == 'documents'

    # A law's documents in parliamentary order by default, so its first page starts with the rows the law page's panel
    # previews; by date when the reader asks for it. Sol, on live 1.1.16: both date choices gave the parliamentary order.
    order = if filters[:numac].blank?
              "id #{sort_direction}"
            elsif @sort == 'dossier'
              ParliamentaryRelations::Filter::ORDER
            else
              date_order
            end
    sql = "SELECT #{DOCUMENT_LIST_COLUMNS} FROM documents #{where_clause} ORDER BY #{order} LIMIT ? OFFSET ?"
    chamber_db.execute(sql, params + [limit, offset]).map { |row| document_list_row(row) }
  end

  def count_documents(query, filters)
    if date_index? && filters[:numac].blank? && (filters[:year].present? || filters[:date_from].present? || filters[:date_to].present?)
      where_clause, params = date_index_conditions(query, filters)
      return chamber_db.execute("SELECT COUNT(*) FROM #{DATE_DOCUMENT_INDEX} #{where_clause}", params).first[0]
    end

    where_clause, params = document_conditions(query, filters)
    chamber_db.execute("SELECT COUNT(*) FROM #{document_source(filters)} #{where_clause}", params).first[0]
  end

  def recent_documents(limit, offset)
    lang = I18n.locale == :nl ? 'nl' : 'fr'
    return document_page('WHERE language = ?', [lang], date_order, limit, offset, DATE_DOCUMENT_INDEX) if date_index?

    document_page('WHERE language = ?', [lang], "id #{sort_direction}", limit, offset)
  end

  # order is ours, built from fixed words, never the reader's text.
  def document_page(where_clause, params, order, limit, offset, source = covering_document_source)
    sql = <<~SQL.squish
      WITH page_ids AS MATERIALIZED (
        SELECT id FROM #{source} #{where_clause} ORDER BY #{order} LIMIT ? OFFSET ?
      )
      SELECT #{DOCUMENT_LIST_COLUMNS} FROM documents WHERE id IN (SELECT id FROM page_ids) ORDER BY #{order}
    SQL
    chamber_db.execute(sql, params + [limit, offset]).map { |row| document_list_row(row) }
  end

  def document_list_row(row)
    { id: row[0], parliament: row[1], dossier_number: row[2], document_number: row[3], title: row[4], url: row[5], date: row[6],
      document_type: row[7], description: row[8], legislature: row[9], language: row[10] }
  end

  def total_documents_count(lang = nil)
    if lang
      chamber_db.execute('SELECT COUNT(*) FROM documents WHERE language = ?', [lang]).first[0]
    else
      chamber_db.execute('SELECT COUNT(*) FROM documents').first[0]
    end
  end

  def available_parliaments
    # Resolve the regional registry by its primary key so its first published row appears
    # immediately, even when the ordinary catalogue list was cached earlier today.
    cached = Rails.cache.fetch(['parliamentary_available_parliaments', chamber_db_path], expires_in: 24.hours, race_condition_ttl: 30.seconds) do
      chamber_db.execute('SELECT DISTINCT parliament FROM documents WHERE parliament IS NOT NULL ORDER BY parliament').map(&:first)
    end
    return cached unless RegionalParliamentarySource.available?(chamber_db)

    recovered = RegionalParliamentarySource::PARLIAMENTS.select do |source|
      chamber_db.get_first_value('SELECT 1 FROM regional_parliamentary_sources WHERE parliament=? LIMIT 1', [source])
    end
    (cached | recovered).sort
  end

  # The list the combined /laws form offers too, kept per corpus file.
  def available_legislatures
    ParliamentarySearchService.available_legislatures
  end

  def enrich_with_dossier_status(documents)
    return if documents.blank?

    # Dossier metadata and roll-call votes come from the federal Chamber's fiches.
    documents = documents.reject { |doc| RegionalParliamentarySource::PARLIAMENTS.include?(doc[:parliament]) }
    # Build lookup: collect unique (legislature, dossier_nummer) pairs from documents
    doc_keys = documents.filter_map do |doc|
      next unless doc[:dossier_number].present?

      num = doc[:dossier_number].to_s.gsub(/\D/, '').to_i
      leg = doc[:legislature] || doc[:dossier_number].to_s[/^(\d+)/, 1]&.to_i
      [leg, num] if leg && num.positive?
    end.uniq

    return if doc_keys.empty?

    # Batch load dossier metadata
    status_map = {}
    doc_keys.each_slice(50) do |keys|
      placeholders = keys.map { '(?, ?)' }.join(', ')
      flat_params = keys.flatten
      rows = chamber_db.execute(
        "SELECT legislature, nummer, status, vote_result FROM dossiers WHERE (legislature, nummer) IN (#{placeholders})",
        flat_params
      )
      rows.each { |r| status_map[[r[0], r[1]]] = { status: r[2], vote_result: r[3] } }
    end

    # Attach status to each document
    documents.each do |doc|
      num = doc[:dossier_number].to_s.gsub(/\D/, '').to_i
      leg = doc[:legislature] || doc[:dossier_number].to_s[/^(\d+)/, 1]&.to_i
      meta = status_map[[leg, num]]
      if meta
        doc[:dossier_status] = meta[:status]
        doc[:dossier_vote_result] = meta[:vote_result]
      end
    end
  end

  # Load roll-call vote details for a dossier (used in show action)
  def load_vote_details(db_handle:)
    @vote_details = []
    return unless @document && @document[:parliament] == 'chamber' && @document[:dossier_number].present? && @document[:legislature].present?

    dossier_num = @document[:dossier_number].to_s.gsub(/\D/, '').to_i
    legislature = @document[:legislature].to_i
    return if dossier_num.zero?

    # Find plenary votes linked to this dossier
    votes = db_handle.execute(
      'SELECT id, meeting_id, topic_id, topic_title_nl, topic_title_fr, vote_date, yes_count, no_count, abstention_count, passed FROM plenary_votes WHERE legislature = ? AND dossier_nummer = ? ORDER BY vote_date DESC, meeting_id DESC',
      [legislature, dossier_num]
    )

    votes.each do |v|
      vote_id = v[0]
      title = I18n.locale == :nl ? (v[3].presence || v[4]) : (v[4].presence || v[3])

      # Fetch individual MP votes with MP details
      mp_rows = db_handle.execute(
        'SELECT mv.choice, m.id, m.name, m.party, m.dekamer_key FROM mp_votes mv JOIN mps m ON m.id = mv.mp_id WHERE mv.plenary_vote_id = ? ORDER BY m.party, m.name',
        [vote_id]
      )

      voters = { 'yes' => [], 'no' => [], 'abstention' => [] }
      mp_rows.each do |row|
        voters[row[0]] << { id: row[1], name: row[2], party: row[3], dekamer_key: row[4] }
      end

      # Group by party within each choice
      voters_by_party = {}
      voters.each do |choice, mps|
        voters_by_party[choice] = mps.group_by { |m| m[:party] || 'Onbekend' }
      end

      @vote_details << {
        id: vote_id,
        meeting_id: v[1],
        topic_id: v[2],
        title: title,
        vote_date: v[5],
        yes_count: v[6],
        no_count: v[7],
        abstention_count: v[8],
        passed: v[9],
        voters: voters,
        voters_by_party: voters_by_party
      }
    end
  rescue StandardError => e
    Rails.logger.error("Vote details error: #{e.message}")
    @vote_details = []
  end

  # Load an MP's voting history (used in mp_show action)
  def load_mp_vote_history(db, mp_id, legislature)
    @vote_history = db.execute(
      'SELECT mv.choice, pv.topic_title_nl, pv.topic_title_fr, pv.vote_date, pv.dossier_nummer, pv.passed, pv.yes_count, pv.no_count, pv.abstention_count FROM mp_votes mv JOIN plenary_votes pv ON pv.id = mv.plenary_vote_id WHERE mv.mp_id = ? AND pv.legislature = ? ORDER BY pv.vote_date DESC LIMIT 100',
      [mp_id, legislature]
    ).map do |row|
      title = I18n.locale == :nl ? (row[1].presence || row[2]) : (row[2].presence || row[1])
      {
        choice: row[0],
        title: title,
        vote_date: row[3],
        dossier_nummer: row[4],
        passed: row[5],
        yes_count: row[6],
        no_count: row[7],
        abstention_count: row[8]
      }
    end

    # Compute summary stats
    @vote_stats = {
      total: @vote_history.size,
      yes: @vote_history.count { |v| v[:choice] == 'yes' },
      no: @vote_history.count { |v| v[:choice] == 'no' },
      abstention: @vote_history.count { |v| v[:choice] == 'abstention' }
    }
  rescue StandardError => e
    Rails.logger.error("MP vote history error: #{e.message}")
    @vote_history = []
    @vote_stats = { total: 0, yes: 0, no: 0, abstention: 0 }
  end
end
