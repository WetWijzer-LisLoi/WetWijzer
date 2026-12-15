# frozen_string_literal: true

module LegalChatbot
  # DBRC decisions are available to the reader only. Match the stored key even
  # when its suffix is malformed. A citation in a different case is harmless.
  module JurisprudenceEligibility
    DBRC_PREFIXES = %w[RVVB MHHC HHC RVERKB RSTVB].freeze
    DBRC_KEY = /\A\s*#{Regexp.union(DBRC_PREFIXES)}\s*:/

    # Apply before LIMIT so a batch of excluded rows cannot hide eligible ones.
    # Match the bridge's ASCII trim on both sides of the first token.
    PREFIX_SQL = "substr(CAST(case_number AS TEXT), 1, instr(CAST(case_number AS TEXT), ':') - 1)"
    ELIGIBLE_SQL = "(upper(trim(#{PREFIX_SQL}, char(9,10,11,12,13,32))) IN ('#{DBRC_PREFIXES.join("', '")}') IS NOT TRUE)".freeze
    COUNT_SQL = "SELECT COUNT(*) FROM cases WHERE #{ELIGIBLE_SQL}".freeze

    def self.excluded?(key)
      DBRC_KEY.match?(key.to_s.upcase(:ascii))
    end

    def self.excluded_row?(row)
      key = row.respond_to?(:case_number) ? row.case_number : row[:case_number] || row['case_number']
      excluded?(key)
    end

    def self.eligible_cases(cases)
      (cases || []).reject { |row| excluded_row?(row) }
    end
  end
end
