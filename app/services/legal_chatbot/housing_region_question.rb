# frozen_string_literal: true

module LegalChatbot
  # 1.1.142 (Sol 2026-12-02 08:14:04Z, the single replay of 1.1.141): the housing coverage task tells the model to ask
  # where the dwelling is, and the answer to "Wat zijn mijn rechten bij een huurcontract?" named the three regions and
  # said that the location matters, but never asked, nor did its suggestions. An answer on a residential, student or
  # social lease whose question names no region now ends with that one short question, unless the answer already asks
  # it. Added in code, after the guards and before the German translation, so it is never a sentence the prompt tells
  # the model to copy.
  module HousingRegionQuestion
    TEXT = {
      'nl' => ['In welk gewest ligt de woning: in Vlaanderen, in Brussel of in Wallonië?',
               'Dan kan ik u de regels van dat gewest geven.'],
      'fr' => ['Dans quelle région se trouve le logement : en Flandre, à Bruxelles ou en Wallonie ?',
               'Je pourrai alors vous donner les règles de cette région.'],
      'de' => ['In welcher Region liegt die Wohnung: in Flandern, in Brüssel oder in der Wallonie?',
               'Dann kann ich Ihnen die Regeln dieser Region nennen.'],
      'en' => ['In which region is the dwelling: Flanders, Brussels or Wallonia?',
               'I can then give you the rules of that region.']
    }.freeze
    REGIMES = %i[residential student social].freeze
    # A question the answer itself asks (a sentence that ends in "?") about where the reader's dwelling is: which
    # region, with a location verb or the reader addressed; where, beside a dwelling; or a choice of regions put to the
    # reader. Not a heading that names a region ("**Welke regels gelden in Vlaanderen?**"), nor the French "ou" (or) of
    # "Louez-vous une maison ou un appartement ?" (Sol 2026-12-02 08:51:31Z).
    # The municipality counts as the place too (Sol 08:55:02Z: "In welke gemeente ligt de huurwoning?", "Waar huurt u
    # precies?").
    QUESTION_SENTENCE = /[^.!?\n]*\?/
    WHICH_REGION = /(?<![[:alpha:]])(?:welk(?:e)?\s+(?:gewest|regio|gemeente|stad)|quelle\s+(?:r[ée]gion|commune|ville)|
                    welche[rnms]?\s+(?:region|gemeinde|stadt)|(?:which|what)\s+(?:region|municipality|town|city))(?![[:alpha:]])/xi
    WHERE = /(?<![[:alpha:]])(?:waar|où|wo|where)(?![[:alpha:]])/i
    LOCATED = /(?<![[:alpha:]])(?:ligt|liggen|gelegen|woont|woon|bevindt|trouve|situ[ée]e?s?|habitez|habites|liegt|befindet|
               wohnen|wohnst|located|live|lives|is\s+the\s+(?:dwelling|property|home|house|flat))(?![[:alpha:]])/xi
    RENTS = /(?<![[:alpha:]])(?:huurt|huur|huren|louez|loues|loue|mieten|mietest|rent|renting)(?![[:alpha:]])/i
    READER = /(?<![[:alpha:]])(?:uw|u|je|jouw|jij|votre|vos|vous|tu|ton|ta|your|you|ihre?|ihrer|dein\w*|du)(?![[:alpha:]])/i
    # Compounds too ("huurwoning", "Mietwohnung").
    DWELLING_WORD = /(?:woning|huis|appartement|logement|maison|wohnung|dwelling|property|apartment|(?<![[:alpha:]])(?:pand|
                     bien|haus|home|house|flat)(?![[:alpha:]]))/xi

    module_function

    def applies?(question)
      text = question.to_s
      return false unless RegionalSearch.unknown_housing_region?(text)
      return false unless text.match?(LegislationSearch::RENTAL_RIGHTS_LEASE_PATTERN) ||
                          text.match?(LegislationSearch::RENTAL_DWELLING_PATTERN)

      REGIMES.include?(LegislationSearch.rental_regime(text))
    end

    def asks_region?(answer)
      answer.to_s.scan(QUESTION_SENTENCE).any? do |sentence|
        to_reader = sentence.match?(LOCATED) || sentence.match?(READER)
        regions = RegionalSearch::REGION_PATTERNS.values.count { |pattern| sentence.match?(pattern) }
        where = sentence.match?(WHERE) && (sentence.match?(DWELLING_WORD) || sentence.match?(RENTS) || sentence.match?(LOCATED))
        (sentence.match?(WHICH_REGION) && to_reader) || where || (regions >= 2 && to_reader)
      end
    end

    # The answer, with the region question as its last paragraph where it applies.
    def append(answer, question:, language:)
      return answer if answer.blank? || !applies?(question) || asks_region?(answer)

      asked, follow = TEXT.fetch(language.to_s.downcase, TEXT.fetch('nl'))
      "#{answer.rstrip}\n\n**#{asked}** #{follow}"
    end
  end
end
