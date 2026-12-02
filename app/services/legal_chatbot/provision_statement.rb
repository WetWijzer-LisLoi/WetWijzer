# frozen_string_literal: true

module LegalChatbot
  # 1.1.145 (Sol 2026-12-02 17:44:40Z, 17:58:58Z): on live 1.1.144 the Flemish part of the lease answer on #41347 stated
  # the landlord's duty of art. 12 of the Woninghuurdecreet ("de verhuurder moet de woning in goede staat van onderhoud
  # leveren en de woning moet aan de vereiste conformiteit voldoen") with art. 12, and left art. 3.1 of the Vlaamse
  # Codex Wonen van 2021, retrieved that turn, as a card only: the answer never said what the Flemish quality
  # requirements are.
  #
  # When a sentence affirms that delivery duty for a dwelling in Flanders and the answer cites art. 3.1 nowhere, one
  # sentence follows it: art. 3.1's own requirement, in the words of the text of art. 3.1 this turn supplied, with the
  # provision's link. It is said beside the lease duty ("daarnaast"), never as what the conformity of art. 12 means
  # (art. 1.3, 8°, of the Codex defines conformity more narrowly: no defect of category II or III). Nothing follows a
  # sentence about the conformity certificate, a denial, a question, quoted text, a table row or a sentence of another
  # region; a region's heading scopes "hier" and "in dit gewest" as it scopes any sentence (ProvisionAttribution).
  module ProvisionStatement
    NUMAC = '2020A43545'
    ARTICLE = '3-1'
    # The landlord's delivery duty of art. 12 § 1 of the Woninghuurdecreet, in the four languages (Sol 18:14:18Z: never a
    # tenant's return or upkeep, equipment, or another rented thing). A good state of upkeep counts at a delivery: a
    # delivery verb, active or passive, or the start of the lease. The conformity requirement counts for the dwelling.
    GOOD_STATE = /(?<![[:alpha:]])(?:goede\s+staat\s+van\s+onderhoud | bon\s+état\s+d['’]entretien
                  | good\s+state\s+of\s+(?:repair|upkeep|maintenance) | gute[nm]?\s+(?:Erhaltungs|Instandhaltungs)?zustand)/xi
    CONFORMITY = /(?<![[:alpha:]])(?:vereiste\s+(?:van\s+)?conformiteit | conformiteitsvereist\p{L}* | exigence\s+de\s+conformité
                  | conformity\s+requirements? | Konformitätsanforderung\p{L}*)/xi
    DELIVERY_EVENT = /(?<![[:alpha:]])(?:lever\p{L}* | geleverd | ter\s+beschikking\s+(?:stell\p{L}*|gesteld)
                      | bij\s+(?:het\s+begin|de\s+aanvang|aanvang)\s+van\s+de\s+huur\p{L}*
                      | délivr\p{L}* | mettre\s+à\s+disposition | au\s+début\s+du\s+bail
                      | deliver\p{L}* | hand(?:s|ed)?\s+over | at\s+the\s+start\s+of\s+the\s+(?:lease|tenancy)
                      | übergeb\p{L}* | übergab\p{L}* | überlass\p{L}* | (?:bei|zu)\s+(?:Mietbeginn|Beginn\s+des\s+Mietverhältnisses))/xi
    # A return at the end, or keeping something in good order while the lease runs, is the tenant's side or upkeep.
    RETURN_OR_UPKEEP = /(?<![[:alpha:]])(?:houd(?:en|t)? | onderhoud(?:en|t) | terug\s*(?:te\s+)?geven | teruggeeft | teruggegeven
                        | entreten\p{L}* | entretient | restitu\p{L}* | rendre
                        | return\p{L}* | maintain\p{L}* | keep(?:s|ing)? | kept
                        | zurück\s*(?:zu)?geb\p{L}* | zurückgibt | instand\s*(?:zu\s*)?halten)(?![[:alpha:]])/xi
    LANDLORD = /(?<![[:alpha:]])(?:verhuurder\p{L}* | bailleur\p{L}* | landlords? | lessors? | vermieter\p{L}*)(?![[:alpha:]])/xi
    TENANT = /(?<![[:alpha:]])(?:huurder\p{L}* | locataire\p{L}* | preneur\p{L}* | tenants? | lessees? | mieter\p{L}*)(?![[:alpha:]])/xi
    # The tenant as the one the dwelling is delivered to ("aan de huurder worden geleverd", "au locataire", "to the
    # tenant", "dem Mieter"), not the one who acts (Sol 18:33:53Z).
    TENANT_RECIPIENT = /(?<![[:alpha:]])(?:aan\s+(?:de|uw|zijn|haar|hun) | au | aux | à\s+(?:la|son|sa|leur|votre)
                        | to\s+(?:the|his|her|their|your) | dem | den | an\s+(?:den|die|seinen|ihren))\s+
                        (?:huurder\p{L}* | locataire\p{L}* | preneur\p{L}* | tenants? | lessees? | mieter\p{L}*)(?![[:alpha:]])/xi
    # The rented good as the lease names it, beside the dwelling words of ProvisionAttribution.
    RENTED_GOOD = /(?<![[:alpha:]])(?:gehuurde\s+goed | verhuurde\s+goed | bien\s+lou[ée] | leased\s+(?:property|premises)
                   | rented\s+(?:property|premises) | mietsache | mietobjekt)(?![[:alpha:]])/xi
    # The conformity certificate (art. 3.6 of the Codex): a sentence about it is no statement of the duty itself.
    CERTIFICATE = /conformiteitsattest\p{L}*|attestations?\s+de\s+conformité|conformity\s+certificates?|
                   konformitätsbescheinigung\p{L}*|konformitätsattest\p{L}*/xi
    # The requirement as the supplied text of art. 3.1 § 1 words it (2020A43545, read in the corpus on 2 December 2026:
    # "Elke woning moet op de volgende vlakken voldoen aan de elementaire veiligheids-, gezondheids- en
    # woonkwaliteitsvereisten"; "Chaque logement doit satisfaire aux exigences de base en matière de sécurité, de santé
    # et de qualité du logement").
    SUPPLIED = {
      'nl' => /de\s+elementaire\s+veiligheids-,\s+gezondheids-\s+en\s+woonkwaliteitsvereisten/i,
      'fr' => /aux\s+exigences\s+de\s+base\s+en\s+matière\s+de\s+sécurité,\s+de\s+santé\s+et\s+de\s+qualité\s+du\s+logement/i
    }.freeze
    # The sentence in each language. Dutch and French repeat the supplied words; English and German translate them and
    # are written only when the supplied text holds them in Dutch or French.
    SENTENCES = {
      'nl' => ->(words, citation) { "Daarnaast moet elke woning voldoen aan #{words} #{citation}." },
      'fr' => ->(words, citation) { "En outre, chaque logement doit satisfaire #{words} #{citation}." },
      'en' => ->(_words, citation) { "In addition, every dwelling must meet the basic safety, health and housing-quality requirements #{citation}." },
      'de' => ->(_words, citation) { "Außerdem muss jede Wohnung die grundlegenden Sicherheits-, Gesundheits- und Wohnqualitätsanforderungen erfüllen #{citation}." }
    }.freeze

    module_function

    # @param answer [String] the answer after ProvisionAttribution
    # @param sources [Array<Array(String, String, String, String)>] [numac, article number, href, supplied text] of every
    #   provision this turn retrieved
    # @param language [String] the answer's language
    def state(answer, sources:, language:)
      return answer if answer.blank?

      source = sources.find { |numac, article, _href, _text| numac == NUMAC && article == ARTICLE }
      return answer unless source

      href = source[2]
      return answer if answer.split("\n").any? { |line| ProvisionAttribution.links_to?(line, href) }

      sentence = statement(language.to_s, source[3].to_s, href)
      sentence ? after_first_duty(answer, sentence) : answer
    end

    def statement(language, text, href)
      build = SENTENCES[language]
      return unless build

      words = if SUPPLIED.key?(language)
                text[SUPPLIED[language]]
              elsif SUPPLIED.values.any? { |pattern| text.match?(pattern) }
                ''
              end
      return unless words

      label = ProvisionAttribution::RULES.find { |rule| rule.numac == NUMAC }.labels.fetch(language)
      build.call(words, "([#{label}](#{href}))")
    end

    # The statement after the first sentence that affirms the duty in Flanders; the answer as it was when none does.
    def after_first_duty(answer, sentence)
      rule = ProvisionAttribution::RULES.find { |candidate| candidate.numac == NUMAC }
      headings = []
      quoted = false
      lines = answer.split("\n", -1)
      lines.each_with_index do |line, index|
        depth = ProvisionAttribution.heading_depth(line)
        quoted = false if line.strip.empty? || depth || (line.match?(ProvisionAttribution::LIST_ITEM) &&
                                                         !line.match?(ProvisionAttribution::QUOTE_LINE))
        quoted = true if line.match?(ProvisionAttribution::QUOTE_LINE) || line.match?(ProvisionAttribution::QUOTE_WITHHELD)
        if depth
          headings.pop while headings.any? && headings.last.first >= depth
          headings << [depth, ProvisionAttribution.region_of(line, rule) || headings.last&.last]
          next
        end
        next if quoted || line.match?(ProvisionAttribution::UNTOUCHED_LINE)

        stated = with_statement(line, sentence, rule, headings.last&.last)
        next if stated.equal?(line)

        lines[index] = stated
        return lines.join("\n")
      end
      answer
    end

    def with_statement(line, sentence, rule, region)
      line.to_enum(:scan, ProvisionAttribution::SENTENCE).each do
        match = Regexp.last_match
        next unless duty?(match[0], rule, region)

        return "#{line[0...match.end(0)]} #{sentence}#{line[match.end(0)..]}"
      end
      line
    end

    def duty?(sentence, rule, region)
      return false unless landlord_delivery?(sentence) && sentence.match?(ProvisionAttribution::REQUIREMENT)
      return false if sentence.match?(CERTIFICATE) || sentence.match?(ProvisionAttribution::NOT_AN_AFFIRMATION)
      return false if sentence.rstrip.end_with?('?')
      return false if sentence.match?(ProvisionAttribution::OTHER_REGIONS) || region == :other

      sentence.match?(rule.region) || region == :rule
    end

    # The landlord's delivery duty for the dwelling itself: the dwelling (or the rented good) named in its own right,
    # then a good state of upkeep at a delivery or the conformity requirement; never a return or upkeep while the lease
    # runs, and never a duty the tenant alone is named for.
    def landlord_delivery?(sentence)
      return false unless dwelling_itself?(sentence)
      return false if sentence.match?(RETURN_OR_UPKEEP)
      return false if sentence.gsub(TENANT_RECIPIENT, ' ').match?(TENANT) && !sentence.match?(LANDLORD)

      (sentence.match?(GOOD_STATE) && sentence.match?(DELIVERY_EVENT)) || sentence.match?(CONFORMITY)
    end

    def dwelling_itself?(sentence)
      return true if sentence.match?(RENTED_GOOD)

      sentence.to_enum(:scan, ProvisionAttribution::DWELLING).any? do
        !sentence[0...Regexp.last_match.begin(0)].match?(ProvisionAttribution::DWELLING_COMPLEMENT)
      end
    end
  end
end
