# frozen_string_literal: true

# The parliamentary documents whose type as a reader sees it is not their stored document_type: the type their own
# page and the result lists show (ParliamentaryHelper#parliamentary_document_type). The type filter of the search and
# its counts select by that type, before pagination (Sol 2026-11-28 19:04:02Z and 22:08:27Z: document 85755,
# "Voorstel van resolutie betreffende ... Beliris", stored "wetsontwerp", was found under Wetsontwerp and never under
# Voorstel van resolutie).
#
# Only a dossier's document 001 stored as a bill by default can read otherwise: that is the helper's title rule, and
# its corrections by number are document 001 rows stored "wetsontwerp" too. Measured on production on 2026-11-28:
# 12,664 such rows, 1,535 of them read as another type (419 as a proposal for a resolution); reading them took 2.7 s
# and classifying them 0.5 s. The map is therefore kept per corpus file, as the year list is, and the search binds
# it; the condition took 8 ms at most on the whole corpus, through SQLite's multi-index OR.
module ParliamentaryEffectiveTypes
  STORED_AS_BILL = "WHERE document_number = '001' AND document_type IN ('wetsontwerp', 'wetsvoorstel')"
  ROWS = "SELECT id, parliament, legislature, dossier_number, document_number, document_type, title FROM documents #{STORED_AS_BILL}".freeze
  # A corpus without the legislature column (older test fixtures): no correction by number can apply.
  ROWS_WITHOUT_LEGISLATURE =
    "SELECT id, parliament, NULL, dossier_number, document_number, document_type, title FROM documents #{STORED_AS_BILL}".freeze

  module_function

  # { id => effective type } of every document whose effective type is not its stored one; '' for no type.
  def overrides(db, path)
    return compute(db) unless File.file?(path.to_s)

    key = ['parliamentary-effective-types', path.to_s, File.mtime(path).to_i]
    Rails.cache.fetch(key, expires_in: 1.day, race_condition_ttl: 30.seconds) { compute(db) }
  end

  def compute(db)
    columns = db.execute('PRAGMA table_info(documents)').map { |row| row[1] }
    helpers = ApplicationController.helpers
    db.execute(columns.include?('legislature') ? ROWS : ROWS_WITHOUT_LEGISLATURE).each_with_object({}) do |row, map|
      id, parliament, legislature, dossier, number, type, title = row
      document = { parliament: parliament, legislature: legislature, dossier_number: dossier, document_number: number,
                   document_type: type, title: title }
      effective = helpers.parliamentary_document_type(document)
      map[id] = effective unless effective == type
    end
  end
end
