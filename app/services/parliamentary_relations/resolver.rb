# frozen_string_literal: true

module ParliamentaryRelations
  # A law's preparatory works for the related-sources panel: the federal
  # documents of the Chamber corpus, found through Filter, and, counted apart,
  # the documents the Flemish Parliament's own records link to a decree. A
  # store that is missing or does not answer makes its part :unavailable,
  # never an empty list.
  class Resolver
    # status:   :verified (a reviewed relation), :unverified (the corpus's
    #           automatic links), :empty or :unavailable
    # count:    the documents the filter selects in the site's document language
    # dossiers: the reviewed or referenced dossiers, for their official pages
    Result = Data.define(:status, :basis, :items, :count, :dossiers, :vlaams) do
      def verified? = status == :verified
      def unavailable? = status == :unavailable || vlaams&.status == :unavailable
    end

    # status: :linked or :unavailable; nil stands for no Vlaams documents
    Vlaams = Data.define(:status, :items, :count)

    # The Vlaams store is asked by NUMAC on every view of a law's panel, and nearly every law has no document there.
    # Its writer keeps idx_docs_numac for that (lib/tasks/scrape_vlaams_parlement.py): numac stands after content in
    # a row, so a statement that cannot use the index reads the text of every document. The count and the listing
    # compare the bare column, and the listing reads only columns that stand before content. A store that does not
    # have the index yet is first asked for the list of its NUMACs, which is kept (VlaamsNumacs): the statements
    # below then run only for a law on that list.
    VLAAMS_COUNT_SQL = 'SELECT COUNT(*) FROM documents WHERE numac = ?'
    VLAAMS_FIELDS = 'id, titel, document_type, nummer, zittingsjaar, pdf_url FROM documents WHERE numac = ? ' \
                    'ORDER BY zittingsjaar, CAST(nummer AS INTEGER), id LIMIT ?'
    VLAAMS_SQL = "SELECT NULL, #{VLAAMS_FIELDS}".freeze
    VLAAMS_WITH_SOURCE_SQL = "SELECT api_id, #{VLAAMS_FIELDS}".freeze

    def initialize(numac, locale: I18n.locale)
      @numac = numac.to_s
      @language = ParliamentaryRelations.document_language(locale)
    end

    def call
      Result.new(**federal, vlaams: vlaams)
    end

    private

    def federal
      path = ParliamentaryRelations.chamber_db_path
      return unavailable('the Chamber corpus is missing') unless File.exist?(path)

      db = ParliamentaryRelations.chamber_db(path)
      filter = Filter.for(@numac, db, language: @language)
      return { status: :empty, basis: nil, items: [], count: nil, dossiers: [] } unless filter

      items = filter.preview(db, language: @language)
      items = filter.dossier_summaries(db) if items.empty? && filter.basis == :dossier_refs
      { status: filter.verified? ? :verified : :unverified, basis: filter.basis, items: items,
        count: filter.count(db, language: @language), dossiers: filter.dossiers }
    rescue SQLite3::Exception, ActiveRecord::ActiveRecordError => e
      unavailable(e.message)
    end

    def unavailable(reason)
      Rails.logger.warn("[ParliamentaryRelations] #{@numac}: #{reason}")
      { status: :unavailable, basis: nil, items: [], count: nil, dossiers: [] }
    end

    def vlaams
      path = ParliamentaryRelations.vlaams_db_path
      unless File.exist?(path)
        # Deployments without the optional Vlaams corpus may omit it. An
        # explicitly configured source that disappeared is a read failure,
        # so callers report it and do not cache the incomplete panel.
        return unless ENV.key?('VLAAMSE_CODEX_DB')

        return unavailable_vlaams('the configured corpus is missing')
      end

      db = SQLite3::Database.new(path, readonly: true)
      db.busy_timeout = 5000
      return if VlaamsNumacs.none_for?(db, path, @numac)

      count = db.execute(VLAAMS_COUNT_SQL, [@numac]).first.first.to_i
      return if count.zero?

      # Older source stores already support external PDF links but do not carry the
      # publisher's stable api_id. Only point into the reader for a catalogued source.
      has_source_ids = db.execute('PRAGMA table_info(documents)').any? { |column| column[1] == 'api_id' }
      rows = db.execute(has_source_ids ? VLAAMS_WITH_SOURCE_SQL : VLAAMS_SQL, [@numac, PREVIEW_LIMIT])
      mapped_ids = catalogued_flemish_ids(rows.map(&:first).compact)
      items = rows.map do |source_id, id, title, type, number, session, pdf|
        item = { id: id, title: title, document_type: type, label: [session, number].compact_blank.join(' nr. '), pdf_url: pdf.presence }
        item[:source_id] = source_id if mapped_ids.include?(source_id)
        item
      end
      Vlaams.new(status: :linked, items: items, count: count)
    rescue SQLite3::Exception => e
      unavailable_vlaams(e.message)
    ensure
      db&.close
    end

    def catalogued_flemish_ids(ids)
      return [] if ids.empty? || !File.file?(ParliamentaryRelations.chamber_db_path)

      db = ParliamentaryRelations.chamber_db
      return [] unless RegionalParliamentarySource.available?(db)

      db.execute(<<~SQL, [ids.to_json]).flatten
        SELECT r.source_id FROM regional_parliamentary_sources r JOIN documents d ON d.id=r.document_id AND d.parliament=r.parliament
        WHERE r.parliament='vlaams' AND r.source_id IN (SELECT value FROM json_each(?))
      SQL
    rescue SQLite3::Exception
      [] # The independently available source PDF remains usable.
    end

    def unavailable_vlaams(reason)
      Rails.logger.warn("[ParliamentaryRelations] #{@numac}: Vlaams store: #{reason}")
      Vlaams.new(status: :unavailable, items: [], count: nil)
    end
  end
end
