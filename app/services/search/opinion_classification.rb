# frozen_string_literal: true

module Search
  module OpinionClassification
    # Council legislative opinions use an RVSADV key. JuPortal identifies an
    # advisory document by AVIS in the document-type component of its ECLI.
    def self.sql(column)
      "(#{column} IS NOT NULL AND (#{column} GLOB 'RVSADV:*' OR " \
        "#{column} GLOB 'ECLI:BE:*:[0-9][0-9][0-9][0-9]:AVIS.*'))"
    end

    def self.privacy_decision?(case_number)
      /\AECLI:BE:(?:COPRIV|GBAPD):\d{4}:DEC\./.match?(case_number.to_s)
    end
  end
end
