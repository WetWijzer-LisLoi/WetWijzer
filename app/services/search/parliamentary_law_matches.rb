# frozen_string_literal: true

module Search
  # A catalogue name can refer to a law whose parliamentary documents use only
  # the official title. Follow the same reviewed or automatic relationships as
  # the law page, including the language-specific fallback to dossier references.
  module ParliamentaryLawMatches
    def self.document_ids(query, db:)
      LawCommonNames.numacs_for(query).flat_map do |numac|
        %w[nl fr].flat_map do |language|
          filter = ParliamentaryRelations::Filter.for(numac, db, language: language)
          next [] unless filter

          where, binds = filter.where
          # The language from its index, not from each row (ParliamentaryRelations::Filter.language_condition).
          db.execute("SELECT id FROM documents WHERE #{where} AND #{ParliamentaryRelations::Filter.language_condition(db)}",
                     [*binds, language]).flatten
        end
      end.uniq
    rescue SQLite3::Exception, ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("[ParliamentaryLawMatches] linked documents unavailable: #{e.message}")
      []
    end
  end
end
