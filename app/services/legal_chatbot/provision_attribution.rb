# frozen_string_literal: true

module LegalChatbot
  # 1.1.144 (Sol 2026-12-02 10:24:41Z, 14:26:03Z): on live 1.1.142 and 1.1.143 the answer to "Wat zijn mijn rechten bij
  # een huurcontract?" had art. 3.1 of the Vlaamse Codex Wonen van 2021 as a card (2020A43545, the elementary safety,
  # health and dwelling-quality requirements every dwelling must meet), explained those Flemish quality requirements
  # twice, and cited only art. 12 of the Woninghuurdecreet beside them.
  #
  # A sentence that affirms such a statutory requirement for a dwelling in Flanders now gets the provision's own
  # citation at its end, when this turn retrieved that provision and the sentence's line does not link that exact
  # article yet. Sol 15:19:57Z: only an affirmative statement of the requirement counts, never its denial ("In
  # Vlaanderen gelden er geen woningkwaliteitsnormen"), an uncertainty ("Ik kan niet zeggen welke ..."), a question or
  # a private agreement; the plain-language form ("veilig, gezond en bewoonbaar") counts too; a link to another article
  # of the Codex stays beside it; a blockquote (quoted source text) and a table row are left as they are; a heading
  # deeper than a region's heading keeps that region. The link guard that follows judges the added link like any other.
  module ProvisionAttribution
    Rule = Data.define(:numac, :article, :claim, :generic, :region, :labels)

    # A dwelling named in the sentence, and the words that make it only another noun's complement ("het schilderwerk
    # van de huurwoning", "l'entretien du logement", "the paint of the house").
    DWELLING = /(?<![[:alpha:]])(?:\p{L}*woning\p{L}*|huis|huizen|appartement\p{L}*|studio's|studio|pand|logements?|
                habitations?|maisons?|dwellings?|homes?|houses?|flats?|apartments?|wohnung\p{L}*)(?![[:alpha:]])/xi
    DWELLING_COMPLEMENT = /(?<![[:alpha:]])(?:van|du|des|of|von)\s+(?:(?:de|het|een|la|le|les|l'|the|a|der|dem|des|einer|eines)\s*)?
                           (?:\p{L}+\s+)?\z/xi
    # A blockquote line, also inside a list item, and a list item; a lazy continuation of a quote is the plain line
    # that follows it without a blank line (CommonMark), quoted text too (Sol 15:30:43Z).
    QUOTE_LINE = /\A[ \t]*(?:(?:[-*+]|\d+[.)])[ \t]+)?>/
    LIST_ITEM = /\A[ \t]*(?:[-*+]|\d+[.)])[ \t]/
    # Where the quote guard took out a quote it could not verify, it leaves this sentence
    # (AnswerGuards#missing_quote_message): the quote's lazy continuation after it is quoted text too (Sol 15:38:24Z).
    QUOTE_WITHHELD = Regexp.union(
      'Een citaat is weggelaten', 'Une citation a été omise', 'Ein Zitat wurde weggelassen', 'A quotation was omitted'
    ).then { |sentence| /\A[ \t>]*#{sentence}/ }

    FLANDERS = /(?<![[:alpha:]])(?:vlaanderen|vlaams\p{L}*|flandre|flamand\p{L}*|flanders|flemish|flandern|fl[aä]misch\p{L}*)/i
    OTHER_REGIONS = /(?<![[:alpha:]])(?:brussel\p{L}*|bruxell\p{L}*|brüssel|brussels|walloni\p{L}*|wallon\p{L}*|walloon)/i
    # A Markdown heading ("## Vlaanderen") with its depth, or a line that is only a bold label ("**Vlaanderen:**"),
    # taken as the deepest heading.
    MARKDOWN_HEADING = /\A[ \t]*(?<hashes>\#{1,6})[ \t]/
    BOLD_LABEL = /\A[ \t]*\*\*[^*\n]+\*\*:?[ \t]*\z/
    # Quoted source text, also inside a list item ("- > ..."), and any table row, with or without its outer pipes, are
    # not prose to cite into (Sol 15:25:19Z).
    UNTOUCHED_LINE = /\A[ \t]*(?:(?:[-*+]|\d+[.)])[ \t]+)?>|\|/
    # A Markdown link's target.
    LINK_TARGET = /\]\(\s*<?(?<url>[^)\s>]+)>?(?:\s+"[^"]*")?\s*\)/
    # A sentence: up to a full stop, question or exclamation mark followed by a capital, a bracket, markup or the end
    # of the line, so "art. 12" does not end one.
    SENTENCE = /\S.*?(?:[.!?](?=[ \t]+[[:upper:]*(\["'„“]|[ \t]*\z)|\z)/m
    # Something must hold: the requirement words of the four languages ("moet", "dient", "voldoen", "gelden", "doit",
    # "satisfaire", "must", "muss" ...).
    REQUIREMENT = /(?<![[:alpha:]])(?:moet\p{L}*|dien(?:t|en)|verplicht\p{L}*|voldo\p{L}*|beantwoord\p{L}*|geld(?:t|en)|
                   doi(?:t|vent)|tenu\p{L}*|obligatoire\p{L}*|satisf\p{L}*|répond\p{L}*|s'appliqu\p{L}*|
                   must|ha(?:s|ve)\s+to|shall|required|apply|applies|
                   muss\p{L}*|erfüll\p{L}*|gelt\p{L}*)(?![[:alpha:]])/xi
    # A denial, a doubt, a private agreement or a contract's own term is no statement of the statutory requirement
    # (a standalone "contract", not the "huurcontract" of the question).
    NOT_AN_AFFIRMATION = /(?<![[:alpha:]])(?:geen|niet|nooit|noch|zonder|misschien|mogelijk\p{L}*|onduidelijk\p{L}*|
                          afspr\p{L}*|afspraak|overeen\p{L}*|onderling|contract\p{L}*|
                          ne|n'|pas|aucun\p{L}*|jamais|sans|peut-être|conv\p{L}*|accord\p{L}*|contrat\p{L}*|
                          no|not|never|without|cannot|maybe|perhaps|unclear|agree\p{L}*|
                          kein\p{L}*|nicht|nie|ohne|vielleicht|vereinbar\p{L}*|vertrag\p{L}*)(?![[:alpha:]])/xi

    RULES = [
      Rule.new(
        numac: '2020A43545', article: '3-1',
        # Art. 3.1 § 1: "de elementaire veiligheids-, gezondheids- en woonkwaliteitsvereisten" (FR "les exigences de base
        # en matière de sécurité, de santé et de qualité du logement"), and their plain-language form: words that name a
        # dwelling's own quality, which count as they are (Sol 15:25:19Z, 15:30:43Z).
        claim: /(?<![[:alpha:]])(?:
          (?:woon|woning|huisvestings)kwaliteit\p{L}* | veilig,?\s+gezond\s+en\s+(?:be)?woonbaar | qualité\s+du\s+logement
          | s[ûu]r,?\s+(?:sain|salubre),?\s+et\s+habitable
          | (?:housing|dwelling)\s+quality | safe,?\s+healthy\s+and\s+habitable | wohn(?:ungs)?qualität\p{L}*
        )/xi,
        # Generic standards, which any subject can have (drinking water, toys, a lease's paintwork), count only in a
        # sentence that names a dwelling as more than another noun's complement (DWELLING, DWELLING_COMPLEMENT).
        generic: /(?<![[:alpha:]])(?:
          kwaliteitsnorm\p{L}* | kwaliteitsvereist\p{L}* | minimumnorm\p{L}* | veiligheidsnorm\p{L}*
          | veiligheids-?,?\s+gezondheids\p{L}*
          | normes?\s+(?:minimales?\s+)?de\s+(?:qualité|sécurité) | exigences?\s+(?:minimales?\s+)?de\s+qualité
          | exigences?\s+(?:de\s+base\s+|élémentaires\s+)?en\s+matière\s+de\s+sécurité
          | (?:quality|minimum|safety)\s+(?:standards?|requirements?)
          | qualitätsnorm\p{L}* | qualitätsanforderung\p{L}* | mindestanforderung\p{L}* | sicherheitsanforderung\p{L}*
        )/xi,
        region: FLANDERS,
        labels: { 'nl' => 'art. 3.1 Vlaamse Codex Wonen van 2021', 'fr' => 'art. 3.1 du Code flamand du Logement de 2021',
                  'de' => 'Art. 3.1 Flämischer Wohnungskodex 2021', 'en' => 'art. 3.1 Flemish Housing Code 2021' }
      )
    ].freeze

    module_function

    # @param answer [String] the answer, after its links were checked
    # @param sources [Array<Array(String, String, String, String)>] [numac, article number as the link guard reads it,
    #   href, supplied text] of every provision this turn retrieved; the text is ProvisionStatement's
    # @param language [String] the answer's language, for the citation's label
    def attribute(answer, sources:, language:)
      return answer if answer.blank?

      RULES.reduce(answer) do |text, rule|
        source = sources.find { |numac, article, _| numac == rule.numac && article == rule.article }
        source ? cite(text, rule, source[2], rule.labels.fetch(language.to_s, rule.labels['nl'])) : text
      end
    end

    def cite(text, rule, href, label)
      headings = [] # [depth, region] of the headings the line stands under, outermost first
      quoted = false # inside a blockquote, its lazy continuation included
      text.split("\n", -1).map do |line|
        depth = heading_depth(line)
        quoted = false if line.strip.empty? || depth || (line.match?(LIST_ITEM) && !line.match?(QUOTE_LINE))
        quoted = true if line.match?(QUOTE_LINE) || line.match?(QUOTE_WITHHELD)
        if depth
          headings.pop while headings.any? && headings.last.first >= depth
          headings << [depth, region_of(line, rule) || headings.last&.last]
          next line
        end
        next line if quoted || line.match?(UNTOUCHED_LINE) || links_to?(line, href)

        with_citation(line, rule, headings.last&.last, label, href)
      end.join("\n")
    end

    # Whether a Markdown link of the line opens this very provision: the same law page, whatever its query or host,
    # and the same whole fragment, so a link to art. 3.10 is not one to art. 3.1 (Sol 15:25:19Z).
    def links_to?(line, href)
      wanted = link_identity(href)
      line.scan(LINK_TARGET).any? { |(url)| link_identity(url) == wanted }
    end

    def link_identity(url)
      path, _, fragment = url.to_s.partition('#')
      path = path.sub(%r{\A[a-z][a-z0-9+.-]*://[^/]+}i, '').split('?').first.to_s.chomp('/')
      [path.downcase, fragment.downcase]
    end

    def heading_depth(line)
      hashes = line[MARKDOWN_HEADING, :hashes]
      return hashes.length if hashes

      7 if line.match?(BOLD_LABEL)
    end

    # :rule for a heading of the rule's region alone, :other for one naming another region, nil for one naming none.
    def region_of(line, rule)
      return :other if line.match?(OTHER_REGIONS)

      :rule if line.match?(rule.region)
    end

    # The citation after the first sentence of the line that affirms the rule's claim in the rule's region, before
    # that sentence's closing punctuation; the line as it was when none does.
    def with_citation(line, rule, region, label, href)
      line.to_enum(:scan, SENTENCE).each do
        match = Regexp.last_match
        next unless affirms?(match[0], rule, region)

        close = match[0].match?(/[.!?]\z/) ? match.end(0) - 1 : match.end(0)
        return "#{line[0...close]} ([#{label}](#{href}))#{line[close..]}"
      end
      line
    end

    def affirms?(sentence, rule, region)
      return false unless claims?(sentence, rule) && sentence.match?(REQUIREMENT)
      return false if sentence.match?(NOT_AN_AFFIRMATION) || sentence.rstrip.end_with?('?')
      return false if sentence.match?(OTHER_REGIONS) || region == :other

      sentence.match?(rule.region) || region == :rule
    end

    # A dwelling's own quality, or generic standards in a sentence that names a dwelling in its own right, in whatever
    # word order ("tout logement doit répondre aux normes de qualité", "moet elke huurwoning aan de kwaliteitsnormen
    # voldoen"), never as another noun's complement.
    def claims?(sentence, rule)
      return true if sentence.match?(rule.claim)
      return false unless sentence.match?(rule.generic)

      sentence.to_enum(:scan, DWELLING).any? do
        !sentence[0...Regexp.last_match.begin(0)].match?(DWELLING_COMPLEMENT)
      end
    end
  end
end
