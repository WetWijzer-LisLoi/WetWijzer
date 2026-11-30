# frozen_string_literal: true

# The parliamentary documents whose type as a reader sees it is not their stored document_type: the type their own
# page and the result lists show (ParliamentaryHelper#parliamentary_document_type). The type filter of the search and
# its counts select by that type, before pagination (Sol 2026-11-28 19:04:02Z and 22:08:27Z: document 85755,
# "Voorstel van resolutie betreffende ... Beliris", stored "wetsontwerp", was found under Wetsontwerp and never under
# Voorstel van resolutie; Sol 2026-11-29 06:45:15Z: documents 112801 and 112811, stored "resolutie", were found under
# Resolutie and never under Voorstel van resolutie).
#
# Only a dossier's document 001 can read otherwise: by the helper's title rule when it was stored with a type that rule
# reads past (ParliamentaryHelper::TITLE_RETYPED_TYPES), by its own heading when it is a Chamber document stored
# "resolutie" (ParliamentaryHelper::OWN_TYPE_HEADING), or by a correction by number, whatever type it was stored
# with, since the helper reads a correction first. Measured on production on 2026-11-28: 12,664 document 001 rows
# stored as a bill, 1,535 of them read as another type (419 as a proposal for a resolution); reading them took 2.7 s
# and classifying them 0.5 s. The map is therefore kept per corpus file, as the year list is, and the search binds
# it; the condition took 8 ms at most on the whole corpus, through SQLite's multi-index OR.
module ParliamentaryEffectiveTypes
  RETYPED_ROWS = "WHERE document_number = '001' AND document_type IN " \
                 "(#{(['?'] * ParliamentaryHelper::TITLE_RETYPED_TYPES.size).join(', ')})".freeze
  # With the opening of the rows the own-heading rule can apply to (ParliamentaryHelper::OWN_HEADING_SQL): a Chamber
  # document 001 stored "resolutie", 702 rows on production on 2026-11-29.
  ROWS = 'SELECT id, parliament, legislature, dossier_number, document_number, document_type, title, ' \
         "#{ParliamentaryHelper::OWN_HEADING_SQL} FROM documents #{RETYPED_ROWS}".freeze
  # A corpus without the legislature column (older test fixtures): no correction by number can apply.
  ROWS_WITHOUT_LEGISLATURE =
    'SELECT id, parliament, NULL, dossier_number, document_number, document_type, title, ' \
    "#{ParliamentaryHelper::OWN_HEADING_SQL} FROM documents #{RETYPED_ROWS}".freeze
  # The row a correction by number names, through the unique index, its dossier number stored padded or not. A
  # correction is read before any rule, so its row needs no opening.
  CORRECTED_ROW = 'SELECT id, parliament, legislature, dossier_number, document_number, document_type, title, NULL ' \
                  'FROM documents WHERE parliament = ? AND legislature = ? AND dossier_number IN (?, ?) AND document_number = ?'
  # The files of the rule's code, whose digest is in the cache key. The map is the rule's, and a deploy does not clear
  # the cache (2026-11-29: 1,650 of production's cache folders were last written before 06:30Z, ahead of that
  # morning's 06:37Z deploy, and the corpus had last changed the day before), so a deploy that changes the rule must
  # not go on serving the old rule's map until the corpus next changes. Not the deployed REVISION: the hook writes it
  # after Puma has restarted on the new code (deploy/post-receive-production). The rule reads no other file: the
  # title cleaner's one call outside it, ParliamentaryRelations.document_language, is made only when a document is
  # passed along with a placeholder title, which the map never does.
  RULE_FILES = %w[app/helpers/parliamentary_helper.rb app/services/parliamentary_effective_types.rb].freeze

  module_function

  # { id => effective type } of every document whose effective type is not its stored one; '' for no type.
  def overrides(db, path)
    return compute(db) unless File.file?(path.to_s)

    key = ['parliamentary-effective-types', rule_digest, path.to_s, File.mtime(path).to_i]
    Rails.cache.fetch(key, expires_in: 1.day, race_condition_ttl: 30.seconds) { compute(db) }
  end

  def compute(db)
    columns = db.execute('PRAGMA table_info(documents)').map { |row| row[1] }
    with_legislature = columns.include?('legislature')
    rows = db.execute(with_legislature ? ROWS : ROWS_WITHOUT_LEGISLATURE, ParliamentaryHelper::TITLE_RETYPED_TYPES)
    rows += corrected_rows(db) if with_legislature
    helpers = ApplicationController.helpers
    rows.uniq(&:first).each_with_object({}) do |row, map|
      id, parliament, legislature, dossier, number, type, title, opening = row
      document = { parliament: parliament, legislature: legislature, dossier_number: dossier, document_number: number,
                   document_type: type, title: title, opening: opening }
      effective = helpers.parliamentary_document_type(document)
      map[id] = effective unless effective == type
    end
  end

  # The rows the corrections by number name, whatever type they were stored with (56K1920001 is stored "resolutie").
  def corrected_rows(db)
    ParliamentaryHelper::DOCUMENT_TYPE_CORRECTIONS.keys.flat_map do |parliament, legislature, dossier, number|
      db.execute(CORRECTED_ROW, [parliament, legislature, dossier.to_s, format('%04d', dossier), number])
    end
  end

  # The digest of the rule's code (RULE_FILES), once per process: a process runs the code it loaded.
  def rule_digest
    @rule_digest ||= Digest::SHA256.hexdigest(RULE_FILES.map { |file| Rails.root.join(file).binread }.join("\0"))[0, 16]
  end
end
