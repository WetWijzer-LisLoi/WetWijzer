# frozen_string_literal: true

require 'json'
require 'sqlite3'

# Read-only access to the Belgian guidance corpus (open item 67): official guidance such as administrative
# instructions, which explains how an authority applies the law but is not law itself. The database is built and
# verified offline by lib/wetwijzer_updater/build_guidance_db.py and only ever opened read-only here.
#
# Each work (one source document, e.g. an RSZ instruction page) has one edition per language and publisher edition
# (e.g. the RSZ quarter 2026-3); the newest edition of a work in a language is "current", older ones "archived".
class GuidanceCorpus
  APPLICATION_ID = 0x47554931
  SCHEMA_VERSION = 1
  LANGUAGES = %w[nl fr de].freeze
  PER_PAGE = 20
  MAX_PAGE = 50
  MAX_TERMS = 12
  SOURCE = /\A[a-z][a-z0-9_]{0,31}\z/
  WORK_KEY = %r{\A[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+){0,15}\z}
  EDITION = /\A\d{4}-[1-4]\z/
  # snippet() marks hits with these control characters; the view escapes the text first, then turns them into <mark>.
  HIT_START = "\u0002"
  HIT_END = "\u0003"

  class Unavailable < StandardError; end

  # Production keeps the artifact outside the release, like the EU corpus (/var/lib/wetwijzer/eu-corpus), so a
  # deploy never needs to link it; publishing a new build is an atomic rename into that directory.
  PRODUCTION_PATH = '/var/lib/wetwijzer/guidance/guidance.sqlite3'

  def self.path
    ENV['GUIDANCE_DB_PATH'].presence ||
      (Rails.env.production? ? PRODUCTION_PATH : Rails.root.join('storage', 'guidance.sqlite3').to_s)
  end

  # Opens the corpus for one block and always closes it.
  def self.open(path = self.path)
    corpus = new(path)
    yield corpus
  ensure
    corpus&.close
  end

  def initialize(path = self.class.path)
    raise Unavailable, 'guidance corpus not installed' unless File.file?(path)

    @db = SQLite3::Database.new(path, readonly: true)
    @db.results_as_hash = true
    @db.busy_timeout = 2000
    application_id = @db.get_first_value('PRAGMA application_id')
    version = @db.get_first_value('PRAGMA user_version')
    return if application_id == APPLICATION_ID && version == SCHEMA_VERSION

    close
    raise Unavailable, "unexpected guidance corpus (application_id #{application_id}, version #{version})"
  rescue SQLite3::Exception => e
    close
    raise Unavailable, e.message
  end

  def close
    @db&.close unless @db&.closed?
  end

  def sources(language)
    @db.execute(<<~SQL, [language]).map { |row| source_row(row, language) }
      SELECT s.*, count(DISTINCT w.id) AS works, max(e.edition_key) AS latest_edition
      FROM sources s
      JOIN works w ON w.source = s.source
      JOIN editions e ON e.work_id = w.id AND e.language = ?
      GROUP BY s.source
      ORDER BY s.source
    SQL
  end

  def edition_keys(source, language)
    return [] unless SOURCE.match?(source.to_s) && LANGUAGES.include?(language)

    @db.execute(<<~SQL, [source, language]).map { |row| row['edition_key'] }
      SELECT DISTINCT e.edition_key FROM editions e JOIN works w ON w.id = e.work_id
      WHERE w.source = ? AND e.language = ? ORDER BY e.edition_key DESC
    SQL
  end

  # Full-text search, best matches first. Without an edition only current editions are searched, unless archived is
  # set. Returns [rows, total].
  def search(query:, language:, source: nil, edition: nil, archived: false, page: 1)
    match = self.class.fts_query(query)
    return [[], 0] if match.nil? || !LANGUAGES.include?(language)

    where, binds = filters(language: language, source: source, edition: edition, archived: archived)
    # The FTS table drives the join (CROSS JOIN fixes the order), so the search runs once.
    from = 'FROM editions_fts CROSS JOIN editions e ON e.id = editions_fts.rowid JOIN works w ON w.id = e.work_id ' \
           "WHERE editions_fts MATCH ? AND #{where}"
    total = @db.get_first_value("SELECT count(*) #{from}", [match, *binds])
    page = page.to_i.clamp(1, MAX_PAGE)
    rows = @db.execute(<<~SQL, [HIT_START, HIT_END, match, *binds, PER_PAGE, (page - 1) * PER_PAGE])
      SELECT w.source, w.work_key, e.language, e.edition_key, e.edition_label, e.status, e.title, e.breadcrumb,
             snippet(editions_fts, 1, ?, ?, ' … ', 28) AS snippet
      #{from}
      ORDER BY bm25(editions_fts, 8.0, 1.0), e.edition_key DESC
      LIMIT ? OFFSET ?
    SQL
    [rows.map { |row| edition_row(row) }, total]
  rescue SQLite3::Exception => e
    Rails.logger.warn("GuidanceCorpus search failed: #{e.class}: #{e.message}")
    [[], 0]
  end

  # The works of one source in one language and edition, in source order, for browsing.
  def browse(source:, language:, edition: nil)
    return [] unless SOURCE.match?(source.to_s) && LANGUAGES.include?(language)

    where, binds = filters(language: language, source: source, edition: edition, archived: false)
    @db.execute(<<~SQL, binds).map { |row| edition_row(row) }
      SELECT w.source, w.work_key, e.language, e.edition_key, e.edition_label, e.status, e.title, e.breadcrumb
      FROM editions e JOIN works w ON w.id = e.work_id
      WHERE #{where}
      ORDER BY w.work_key
    SQL
  end

  # One edition of a work with its source, plus every edition of the work in every language. Without an edition the
  # current one in the language; a work the publisher no longer carries has no current edition, and then its newest
  # archived edition in the language comes back marked 'last_available'. nil when the work has no such edition.
  def find(source:, work_key:, language:, edition: nil)
    return unless SOURCE.match?(source.to_s) && WORK_KEY.match?(work_key.to_s) && LANGUAGES.include?(language)
    return if edition.present? && !EDITION.match?(edition)

    row = if edition.present?
            edition_of(source, work_key, language, 'e.edition_key = ?', [edition])
          else
            edition_of(source, work_key, language, "e.status = 'current'", []) ||
              edition_of(source, work_key, language, '1 = 1', []).tap { |r| r&.store('last_available', true) }
          end
    return unless row

    document = edition_row(row).merge(
      'source_url' => row['source_url'], 'body_html' => row['body_html'], 'observed_at' => row['observed_at'],
      'text_sha256' => row['text_sha256'], 'doc_type' => row['doc_type'], 'last_available' => row['last_available'] == true
    )
    document['editions'] = editions_of(row['work_id'])
    document['source_info'] = sources(language).find { |s| s['source'] == source }
    document
  end

  # The languages that hold a work in the given edition, or, without one, in their current edition (any edition when
  # the work has no current one), for a reader who asked for a language it lacks.
  def languages_of(source:, work_key:, edition: nil)
    return [] unless SOURCE.match?(source.to_s) && WORK_KEY.match?(work_key.to_s)
    return [] if edition.present? && !EDITION.match?(edition)

    scope = edition.present? ? 'e.edition_key = ?' : "e.status = 'current'"
    languages = work_languages(source, work_key, scope, [edition.presence].compact)
    return languages if languages.any? || edition.present?

    work_languages(source, work_key, '1 = 1', [])
  end

  # The editions a work has in one language, newest first.
  def editions_in(source:, work_key:, language:)
    return [] unless SOURCE.match?(source.to_s) && WORK_KEY.match?(work_key.to_s) && LANGUAGES.include?(language)

    @db.execute(<<~SQL, [source, work_key, language]).map { |row| row.to_h.slice('edition_key', 'edition_label', 'status') }
      SELECT e.edition_key, e.edition_label, e.status FROM works w JOIN editions e ON e.work_id = w.id
      WHERE w.source = ? AND w.work_key = ? AND e.language = ? ORDER BY e.edition_key DESC
    SQL
  end

  # Quoted terms joined by AND; the last term also matches as a prefix. nil when nothing searchable is left.
  def self.fts_query(query)
    terms = query.to_s.unicode_normalize(:nfkc).scan(/[\p{L}\p{N}]+/).first(MAX_TERMS)
    return if terms.empty?

    quoted = terms.map { |term| %("#{term}") }
    quoted[-1] = "#{quoted[-1]}*" if terms.last.length >= 3
    quoted.join(' ')
  end

  private

  def edition_of(source, work_key, language, condition, binds)
    @db.get_first_row(<<~SQL, [source, work_key, language, *binds])
      SELECT w.id AS work_id, w.source, w.work_key, w.doc_type, e.language, e.edition_key, e.edition_label, e.status,
             e.title, e.breadcrumb, e.source_url, e.body_html, e.text_sha256, e.observed_at
      FROM works w JOIN editions e ON e.work_id = w.id
      WHERE w.source = ? AND w.work_key = ? AND e.language = ? AND #{condition}
      ORDER BY e.edition_key DESC LIMIT 1
    SQL
  end

  def work_languages(source, work_key, condition, binds)
    @db.execute(<<~SQL, [source, work_key, *binds]).map { |row| row['language'] }
      SELECT DISTINCT e.language FROM works w JOIN editions e ON e.work_id = w.id
      WHERE w.source = ? AND w.work_key = ? AND #{condition} ORDER BY e.language
    SQL
  end

  def filters(language:, source:, edition:, archived:)
    clauses = ['e.language = ?']
    binds = [language]
    if SOURCE.match?(source.to_s)
      clauses << 'w.source = ?'
      binds << source
    end
    if EDITION.match?(edition.to_s)
      clauses << 'e.edition_key = ?'
      binds << edition
    elsif !archived
      clauses << "e.status = 'current'"
    end
    [clauses.join(' AND '), binds]
  end

  def editions_of(work_id)
    @db.execute(<<~SQL, [work_id])
      SELECT language, edition_key, edition_label, status FROM editions WHERE work_id = ?
      ORDER BY edition_key DESC, language
    SQL
  end

  def edition_row(row)
    row.to_h.slice('source', 'work_key', 'language', 'edition_key', 'edition_label', 'status', 'title', 'snippet')
       .merge('breadcrumb' => parse_breadcrumb(row['breadcrumb']))
  end

  def source_row(row, language)
    {
      'source' => row['source'], 'issuer' => row["issuer_#{language}"], 'name' => row["name_#{language}"],
      'doc_type' => row['doc_type'], 'home_url' => row['home_url'], 'works' => row['works'],
      'latest_edition' => row['latest_edition']
    }
  end

  def parse_breadcrumb(value)
    list = JSON.parse(value.to_s)
    list.is_a?(Array) ? list.grep(String) : []
  rescue JSON::ParserError
    []
  end
end
