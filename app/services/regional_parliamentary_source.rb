# frozen_string_literal: true

# Stable publisher identifiers for recovered regional documents in the common parliamentary catalogue.
# The optional registry is created by import_regional_parliamentary_documents.py, independently of Rails.
module RegionalParliamentarySource
  PARLIAMENTS = %w[vlaams waals].freeze

  def self.available?(db)
    db.get_first_value("SELECT 1 FROM sqlite_schema WHERE name='regional_parliamentary_sources' AND type='table'")
  end

  def self.document_id(db, parliament, source_id)
    return unless available?(db)

    db.get_first_value(<<~SQL, [parliament, source_id])
      SELECT d.id FROM regional_parliamentary_sources r JOIN documents d ON d.id=r.document_id AND d.parliament=r.parliament
      WHERE r.parliament=? AND r.source_id=?
    SQL
  end

  # A Flemish stuk has a number within its dossier, for example 1547/1. This small, indexed
  # exact lookup preserves the normal federal query, ordering and checked fields.
  def self.reference_ids(db, query)
    return [] unless query.match?(%r{\A[0-9]{1,9}/[0-9]{1,6}\z}) && available?(db)

    db.execute(<<~SQL, [query]).flatten
      SELECT d.id FROM regional_parliamentary_sources r JOIN documents d ON d.id=r.document_id AND d.parliament=r.parliament
      WHERE r.reference=?
    SQL
  end
end
