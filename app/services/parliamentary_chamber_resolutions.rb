# frozen_string_literal: true

# An adopted Chamber piece can also be found as a resolution. The generic
# adoption label stays on the document itself. Committee and plenary pieces
# often share their dossier's proposal title, so only the piece's cover counts.
module ParliamentaryChamberResolutions
  ADOPTED_TYPES = ['aangenomen tekst', 'Aangenomen tekst', 'texte adopté', 'Texte adopté', 'tekst_plenaire',
                   'Tekst aangenomen in plenaire vergadering', 'Texte adopté en séance plénière'].freeze
  COLUMNS = %w[id parliament language document_number document_type content].freeze
  COVER_LENGTH = 1600
  # Read only the cover, stopping before the party glossary or resolution body.
  COVER_END = /^ *(?:N-VA\b|\(?PLEN *:|De Kamer van volksvertegenwoordigers,|La Chambre des représentants,)/i
  PLENARY = {
    'nl' => /^ *tekst\s+aangenomen\s+(?:door\s+de|in(?:\s+de)?)\s+plenaire\s+vergadering *$/i,
    'fr' => /^ *texte\s+adopt[ée]\s+(?:par\s+la|en)\s+s[ée]ance\s+pl[ée]ni[èe]re *$/i
  }.freeze
  RESOLUTION = { 'nl' => /^ *RESOLUTIE *$/, 'fr' => /^ *R[ÉE]SOLUTION *$/ }.freeze
  OTHER_HEADING = /^ *(?:WETSONTWERP|WETSVOORSTEL|VOORSTEL VAN RESOLUTIE|PROJET DE LOI|PROPOSITION DE (?:LOI|R[ÉE]SOLUTION)) *$/
  COMMITTEE = /^ *(?:tekst\s+aangenomen\s+(?:door\s+de|in(?:\s+de)?)\s+commissie|texte\s+adopt[ée]\s+(?:par\s+la|en)\s+commission)(?: +[^.\n]*)?$/i
  PROPOSAL_PREFIX = /(?:voorstel\s+van|proposition\s+de)\s*\z/i
  FTS_TERMS = 'content:(resolutie OR résolution OR resolution) AND content:(plenaire OR plénière OR pleniere)'
  RULE_DIGEST = Digest::SHA256.file(__FILE__).hexdigest[0, 16].freeze

  module_function

  def ids(db, path)
    return compute(db) unless File.file?(path.to_s)

    # A weekly import may still be in the WAL when readers request this filter.
    stamps = [path.to_s, "#{path}-wal"].map do |file|
      stat = File.stat(file)
      [stat.size, stat.mtime.to_i, stat.mtime.nsec, stat.ino] if stat.size.positive?
    rescue Errno::ENOENT
      nil
    end
    key = ['chamber-plenary-resolutions', RULE_DIGEST, ParliamentaryEffectiveTypes.rule_digest, path.to_s]
    Rails.cache.fetch(key, version: stamps.inspect, expires_in: 1.day) { compute(db) }
  end

  def compute(db)
    columns = db.execute('PRAGMA table_info(documents)').map { |column| column[1] }
    return [] unless (COLUMNS - columns).empty?

    binds = ADOPTED_TYPES.dup
    sql = <<~SQL
      SELECT id, language, substr(content, 1, #{COVER_LENGTH}) FROM documents
      WHERE +parliament = 'chamber' AND document_type IN (#{binds.map { '?' }.join(', ')})
        AND document_number GLOB '[0-9][0-9][0-9]' AND document_number > '001'
    SQL
    # An index hit only makes a candidate. The same cover rule decides it on
    # older databases without searchable full text.
    if db.execute('PRAGMA table_info(documents_fts)').any? { |column| column[1] == 'content' }
      sql += ' AND id IN (SELECT rowid FROM documents_fts WHERE documents_fts MATCH ?)'
      binds << FTS_TERMS
    end
    db.execute(sql, binds).filter_map { |id, language, cover| id if plenary_resolution?(cover, language) }
  end

  def plenary_resolution?(opening, language)
    return false unless PLENARY.key?(language)

    cover = opening.to_s.tr("\r", "\n").gsub(/[[:blank:]]+/, ' ').split(COVER_END, 2).first.to_s
    own = ->(pattern) { ParliamentaryHelper.own_headings(cover, pattern) }
    return false if own.call(PLENARY.fetch(language)).empty? || own.call(COMMITTEE).any?

    # Some covers reproduce the proposal again after the adopted text's title.
    different_heading = own.call(OTHER_HEADING).first
    own.call(RESOLUTION.fetch(language)).any? do |heading|
      (!different_heading || different_heading.begin(0) > heading.begin(0)) && !heading.pre_match.match?(PROPOSAL_PREFIX)
    end
  end
end
