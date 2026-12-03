# frozen_string_literal: true

class UnifiedSearchController < ApplicationController
  JURISPRUDENCE_DATE_INDEX = 'idx_date'
  SOURCES = %i[legislation jurisprudence opinions parliamentary].freeze

  def index
    @title = case I18n.locale when :fr then 'Recherche unifiée' when :de then 'Einheitliche Suche' when :en then 'Unified search' else 'Gecombineerd zoeken' end
    @query = params[:q].to_s.strip
    @sources = parse_sources(params[:sources])
    # Do not turn arbitrary nested values or unbounded digit strings into an
    # SQL offset. Actual corpus counts bound it further before any fetch.
    raw_page = params[:page]
    @page = raw_page.is_a?(String) && raw_page.bytesize <= 9 && raw_page.match?(/\A[1-9][0-9]{0,8}\z/) ? raw_page.to_i : 1

    @per_page = 20
    @active_tab = (%w[all] + @sources.map(&:to_s)).include?(params[:tab]) ? params[:tab] : 'all'

    # Require >= 3 chars: a 1-2 char query is a non-sargable full-table LIKE scan
    # with almost no selectivity, an unauthenticated DoS lever.
    if @query.length >= 3 && @sources.any?
      @results = search_all_sources(@query, @sources, @per_page, @page)
      @total_count = @results.sum { |_, items| items[:total] }
    else
      @results = {}
      @total_count = 0
    end

    @available_sources = available_sources
    page_total = if @active_tab == 'all'
                   @results.values.map { |data| data[:total] }.max.to_i
                 else
                   @results.dig(@active_tab.to_sym, :total).to_i
                 end
    @total_pages = [(page_total.to_f / @per_page).ceil, 1].max
    return unless @page > @total_pages

    @page = @total_pages
    @results = search_all_sources(@query, @sources, @per_page, @page) if @total_count.positive?
  end

  private

  def parse_sources(sources_param)
    return SOURCES if sources_param.blank?

    Array(sources_param).filter_map do |value|
      next unless value.is_a?(String) && SOURCES.map(&:to_s).include?(value)

      value.to_sym
    end.uniq
  end

  def search_all_sources(query, sources, per_page, page)
    results = {}
    offset = (page - 1) * per_page

    sources.each do |source|
      case source
      when :legislation
        results[:legislation] = search_legislation(query, per_page, offset)
      when :jurisprudence, :opinions
        results[source] = search_jurisprudence(query, per_page, offset, source)
      when :parliamentary
        results[:parliamentary] = search_parliamentary(query, per_page, offset)
      end
    end

    results
  end

  def search_legislation(query, limit, offset)
    sanitized = ActiveRecord::Base.sanitize_sql_like(query)
    like_query = "%#{sanitized}%"

    available = served_legislation.where(language_id: legislation_language_ids)
    scope = available.where('title LIKE ? OR numac LIKE ?', like_query, like_query)
    common_numacs = LawCommonNames.numacs_for(query)
    if common_numacs.any?
      scope = scope.or(available.where(numac: common_numacs))
      scope = scope.in_order_of(:numac, common_numacs, filter: false)
    end
    total = scope.count
    return { items: [], total: total } if offset >= total

    items = scope.order(date: :desc, id: :asc)
                 .offset(offset)
                 .limit(limit)
                 .map do |law|
      {
        id: law.numac,
        title: law.title,
        subtitle: legislation_subtitle(law),
        url: law_path(numac: law.numac, language_id: law.language_id),
        language_id: law.language_id,
        source: :legislation
      }
    end

    { items: items, total: total }
  rescue StandardError => e
    Rails.logger.error("Unified search legislation error: #{e.message}")
    { items: [], total: 0 }
  end

  def search_jurisprudence(query, limit, offset, category)
    return { items: [], total: 0 } unless File.exist?(jurisprudence_db_path)

    db = @_jurisprudence_db ||= SQLite3::Database.new(jurisprudence_db_path)
    fts_query = query.gsub(/[^\p{L}\p{N}\s]/, ' ').squish
    return { items: [], total: 0 } if fts_query.empty?

    primary_hits = 'SELECT rowid AS id FROM cases_fts WHERE cases_fts MATCH ?'
    editions = Search::CaseDocumentMatches.build(
      db,
      expression: fts_query, fields: Search::CaseDocumentMatches::DOCUMENT_FIELDS,
      primary_sql: primary_hits, primary_binds: [fts_query]
    )
    bindings = editions ? editions.binds : [fts_query]
    hit_ids = editions ? 'SELECT id FROM selected_editions' : primary_hits
    source = jurisprudence_source(db)
    # Select by indexed case number in a separate id set, so the date-index
    # scan can still count and page without reading the decisions' full text.
    opinion_ids = "SELECT id FROM cases WHERE #{Search::OpinionClassification.sql('case_number')}"
    membership = category == :opinions ? 'IN' : 'NOT IN'
    matches = "id IN (#{hit_ids}) AND id #{membership} (#{opinion_ids})"

    total = db.get_first_value("#{editions&.cte} SELECT COUNT(*) FROM #{source} WHERE #{matches}", bindings)
    return { items: [], total: total } if offset >= total

    with_page = editions ? "#{editions.cte}," : 'WITH'
    result_source = editions ? 'matching_cases' : 'cases'
    rows = db.execute(<<~SQL, [*bindings, limit, offset])
      #{with_page} page_ids AS MATERIALIZED (
        SELECT id FROM #{source} WHERE #{matches}
        ORDER BY decision_date DESC, id ASC LIMIT ? OFFSET ?
      )
      SELECT id, case_number, court, decision_date, language_id
      FROM #{result_source} WHERE id IN (SELECT id FROM page_ids)
      ORDER BY decision_date DESC, id ASC
    SQL

    items = rows.map do |row|
      lang_id = [2, 3].include?(row[4].to_i) ? row[4].to_i : 1
      kind = I18n.t('search_sources.decision') if Search::OpinionClassification.privacy_decision?(row[1])
      {
        id: row[0],
        title: row[1],
        subtitle: [kind, row[2], row[3]].compact_blank.join(' - '),
        url: jurisprudence_path(row[1], language_id: lang_id),
        language_id: lang_id,
        source: category
      }
    end

    { items: items, total: total }
  rescue StandardError => e
    Rails.logger.error("Unified search jurisprudence error: #{e.message}")
    { items: [], total: 0 }
  end

  # decision_date stands behind full_text in a row, so sorting on it walks the text of every hit. For `wet`, 115,411 judgments, the list
  # read 608,535 pages and the count 210,349; through this index, which holds the date and the row id, 2,148 and 3,688, hits and misses
  # together: SQL by hand on production on 2026-11-05 before this code, a warm cache, ledger item 53. Separately, the whole page took about
  # 90 seconds on some requests; how much of that this was is not shown. A rare word pays for it: 3 judgments, 150 pages plainly, 1,853
  # through the index. Only where the index exists, as in a fixture.
  def jurisprudence_source(db)
    index = db.get_first_value("SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?", [JURISPRUDENCE_DATE_INDEX])
    index ? "cases INDEXED BY #{JURISPRUDENCE_DATE_INDEX}" : 'cases'
  end

  def search_parliamentary(query, limit, offset)
    return { items: [], total: 0 } unless File.exist?(chamber_db_path)

    db = @_chamber_db ||= SQLite3::Database.new(chamber_db_path)
    fts_query = ParliamentaryFtsQuery.build(query)
    bindings = { query: fts_query }
    matches = 'id IN (SELECT rowid FROM documents_fts WHERE documents_fts MATCH :query)'
    order = 'id DESC'
    related_ids = Search::ParliamentaryLawMatches.document_ids(query, db: db)
    if related_ids.any?
      linked = 'id IN (SELECT value FROM json_each(:related_ids))'
      bindings[:related_ids] = related_ids.to_json
      matches = "(#{matches} OR #{linked})"
      order = "#{linked} DESC, #{order}"
    end

    total = db.get_first_value("SELECT COUNT(*) FROM documents WHERE #{matches}", bindings)
    return { items: [], total: total } if offset >= total

    rows = db.execute(
      'SELECT id, title, parliament, dossier_number, document_date, language, document_type, document_number FROM documents ' \
      "WHERE #{matches} ORDER BY #{order} LIMIT :limit OFFSET :offset",
      bindings.merge(limit: limit, offset: offset)
    )

    { items: rows.map { |row| parliamentary_item(row) }, total: total }
  rescue StandardError => e
    Rails.logger.error("Unified search parliamentary error: #{e.message}")
    { items: [], total: 0 }
  end

  # Sol, on live 1.1.16 (/search?q=arbitrage): a document with no stored title had an empty heading, and its line ended
  # in a separator for a date it does not have. Its type, dossier and number name it instead; nothing is invented.
  def parliamentary_item(row)
    id, title, parliament, dossier, date, language, type, number = row
    lang_id = language.to_s.upcase.start_with?('F') ? 2 : 1
    {
      id: id,
      title: title.presence || parliamentary_untitled(type, dossier, number),
      subtitle: [parliament_label(parliament), dossier, date].compact_blank.join(' - '),
      url: parliamentary_path(id: id, language_id: lang_id),
      language_id: lang_id,
      source: :parliamentary
    }
  end

  def parliamentary_untitled(type, dossier, number)
    label = type.to_s.tr('_', ' ').capitalize.presence || 'Document'
    [label, [dossier, number].compact_blank.join('/')].compact_blank.join(' ')
  end

  def current_language_id
    case I18n.locale
    when :fr, :de then 2
    else 1
    end
  end

  # The legislation languages searched: the site's own, and on the German site
  # the German texts with the French ones it falls back to (phase B of
  # docs/ops/german-corpus-plan-2026-09-27.md).
  def legislation_language_ids
    german_site? ? [HasLanguage::GERMAN_LANGUAGE_ID, 2] : [current_language_id]
  end

  # The date, and on the German site, which lists German and French rows of
  # one NUMAC side by side, the language of the row.
  def legislation_subtitle(law)
    return law.date.to_s unless german_site?

    [law.date.to_s, JurisprudenceHelper::CASE_LANGUAGE_LABELS[law.language_id]].compact_blank.join(' · ')
  end

  def jurisprudence_db_path
    ENV.fetch('JURISPRUDENCE_SOURCE_DB') do
      Rails.root.join('storage', 'jurisprudence.db').to_s
    end
  end

  def chamber_db_path
    ENV.fetch('CHAMBER_DB') do
      Rails.root.join('storage', 'chamber.sqlite3').to_s
    end
  end

  def parliament_label(code)
    case I18n.locale
    when :fr
      case code
      when 'chamber' then 'Chambre'
      when 'senate' then 'Sénat'
      when 'vlaams' then 'Parlement flamand'
      when 'brussels' then 'Parlement bruxellois'
      when 'waals' then 'Parlement wallon'
      else code
      end
    when :de
      case code
      when 'chamber' then 'Kammer'
      when 'senate' then 'Senat'
      when 'vlaams' then 'Flämisches Parlament'
      when 'brussels' then 'Brüsseler Parlament'
      when 'waals' then 'Wallonisches Parlament'
      else code
      end
    when :en
      case code
      when 'chamber' then 'Chamber'
      when 'senate' then 'Senate'
      when 'vlaams' then 'Flemish Parliament'
      when 'brussels' then 'Brussels Parliament'
      when 'waals' then 'Walloon Parliament'
      else code
      end
    else
      case code
      when 'chamber' then 'Kamer'
      when 'senate' then 'Senaat'
      when 'vlaams' then 'Vlaams Parlement'
      when 'brussels' then 'Brussels Parlement'
      when 'waals' then 'Waals Parlement'
      else code
      end
    end
  end

  def available_sources
    [
      { key: :legislation, label: case I18n.locale when :fr then 'Législation' when :de then 'Gesetzgebung' when :en then 'Legislation' else 'Wetgeving' end, icon: 'document' },
      { key: :jurisprudence, label: case I18n.locale when :fr then 'Jurisprudence' when :de then 'Rechtsprechung' when :en then 'Case law' else 'Rechtspraak' end, icon: 'scale' },
      { key: :opinions, label: I18n.t('search_sources.opinions'), icon: 'document' },
      { key: :parliamentary, label: case I18n.locale when :fr then 'Travaux parlementaires' when :de then 'Parlamentarische Arbeit' when :en then 'Parliamentary work' else 'Parlementaire stukken' end, icon: 'building' }
    ]
  end
end
