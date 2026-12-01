# frozen_string_literal: true

module LegalChatbot
  # A sentence of the answer that says the withdrawal right, or an exception to it, does not depend on how or where the
  # goods were bought goes; the rest of the answer stays, and nothing is sent to a provider.
  #
  # Sol 2026-12-01 01:57:13Z, turn 5 of the live replay on 1.1.132 ("Geldt die termijn ook voor maatwerk?" after an
  # online purchase): the answer quoted and cited Art. VI.53, 3deg, then added "de bron maakt geen onderscheid op basis
  # van de wijze waarop u ze hebt gekocht", which "broadens the scope beyond the online scenario". The rendered table of
  # contents of the Economic Law Code (2013A11134) places VI.53 in book VI, chapter 2, section 2, on distance contracts
  # (Art. VI.44/4 to VI.53).
  #
  # The claim is read on the answer's own prose: inline emphasis counts as plain text, a quotation does not count, and a
  # blockquote line stays as it is. It goes when its sentence names the withdrawal right, or when it names no subject of
  # its own and the sentence before it names the withdrawal right ("... geen herroepingsrecht volgens Art. VI.53. De
  # bron maakt geen onderscheid ..."). It stays when its sentence names the distance channel and offers no shop as another
  # way of buying ("ongeacht of u online of telefonisch bestelde" keeps its scope; "online of in een fysieke winkel" does
  # not), or a subject that does not turn on the channel: the legal guarantee, conformity, defects, unfair terms or price
  # indication. A line or list item that held only the claim goes whole.
  module WithdrawalChannelScope
    WITHDRAWAL = ConsumerWithdrawalGrounding::WITHDRAWAL_PATTERN
    EMPHASIS = ConsumerWithdrawalGrounding::EMPHASIS_PATTERN
    BLOCKQUOTE_LINE = ConsumerWithdrawalGrounding::BLOCKQUOTE_LINE

    BOUGHT_NL = '(?:gekocht|aangekocht|besteld|koopt|bestelt|kocht|bestelde|aankoopt|aankocht)'
    BOUGHT_FR = '(?:achet|command)\p{L}*'
    BOUGHT_DE = '(?:gekauft|bestellt|erworben|kaufen|bestellen|kauften|bestellten)'
    BOUGHT_EN = '(?:bought|purchased|ordered|acquired|buy|order|purchase)'
    CLAIMS = [
      # Dutch
      /\b(?:maakt|maken)\s+geen\s+(?:onderscheid|verschil)\b[^.!?\n]{0,80}?\b(?:wijze|manier|plaats|kanaal|hoe|waar)\b
       [^.!?\n]{0,60}?\b#{BOUGHT_NL}\b/ix,
      /\b(?:wordt|worden)\s+geen\s+(?:onderscheid|verschil)\s+gemaakt\b[^.!?\n]{0,80}?\b(?:wijze|manier|plaats|kanaal|hoe|waar)\b
       [^.!?\n]{0,60}?\b#{BOUGHT_NL}\b/ix,
      /\bongeacht\s+(?:hoe|waar|de\s+(?:wijze|manier|plaats)\s+waarop)\b[^.!?\n]{0,80}?\b#{BOUGHT_NL}\b/ix,
      /\bmaakt\s+(?:het\s+)?niet\s+uit\s+(?:hoe|waar)\b[^.!?\n]{0,60}?\b#{BOUGHT_NL}\b/ix,
      # French
      /\bne\s+(?:fai[ts]|font|[ée]tablit|op[èe]re)\s+pas\s+de\s+(?:distinction|diff[ée]rence)\b[^.!?\n]{0,80}?
       \b(?:mani[èe]re|fa[çc]on|mode|lieu|endroit|canal|comment|o[ùu])\b[^.!?\n]{0,60}?\b#{BOUGHT_FR}/ix,
      /\bne\s+distingue\s+pas\b[^.!?\n]{0,80}?\b(?:mani[èe]re|fa[çc]on|mode|lieu|endroit|canal|comment|o[ùu])\b[^.!?\n]{0,60}?
       \b#{BOUGHT_FR}/ix,
      /\bquel(?:le)?s?\s+que\s+soi(?:t|ent)\s+(?:la\s+mani[èe]re|la\s+fa[çc]on|le\s+mode|le\s+lieu|l['’]endroit)\b[^.!?\n]{0,80}?
       \b#{BOUGHT_FR}/ix,
      /\b(?:peu\s+importe|ind[ée]pendamment\s+de)\s+(?:comment|o[ùu]|la\s+mani[èe]re|la\s+fa[çc]on|l['’]endroit)\b[^.!?\n]{0,60}?
       \b#{BOUGHT_FR}/ix,
      # German
      /\b(?:macht|machen)\s+keinen\s+Unterschied\b[^.!?\n]{0,80}?\b(?:wie|wo|Art|Weise)\b[^.!?\n]{0,60}?\b#{BOUGHT_DE}\b/ix,
      /\bunabh[äa]ngig\s+davon,?\s+(?:wie|wo|auf\s+welche\s+(?:Art|Weise))\b[^.!?\n]{0,80}?\b#{BOUGHT_DE}\b/ix,
      /\bspielt\s+keine\s+Rolle,?\s+(?:wie|wo)\b[^.!?\n]{0,60}?\b#{BOUGHT_DE}\b/ix,
      # English
      /\b(?:makes?|draws?)\s+no\s+(?:distinction|difference)\b[^.!?\n]{0,80}?\b(?:how|where|way|channel)\b[^.!?\n]{0,60}?
       \b#{BOUGHT_EN}\b/ix,
      /\bregardless\s+of\s+(?:how|where)\b[^.!?\n]{0,80}?\b#{BOUGHT_EN}\b/ix,
      /\b(?:it\s+(?:does\s+not|doesn['’]t)\s+matter|no\s+matter)\s+(?:how|where)\b[^.!?\n]{0,60}?\b#{BOUGHT_EN}\b/ix
    ].freeze
    # A sentence that names the distance channel keeps its scope.
    DISTANCE_CHANNEL = /\b(?:op\s+afstand|online|internet|webshop|webwinkel|website|e-?shop|telefonisch|per\s+(?:post|telefoon)|
                         postorder|[àa]\s+distance|en\s+ligne|par\s+t[ée]l[ée]phone|par\s+correspondance|Fernabsatz\p{L}*|
                         im\s+Internet|Onlineshop|telefonisch|at\s+a\s+distance|distance|by\s+(?:phone|telephone|post|mail))\b/ix
    # A shop offered as another way of buying, beside the distance channel, takes the distance scope away (Sol 2026-12-01
    # 06:43:18Z: "Het herroepingsrecht geldt ongeacht waar u het product kocht, online of in een fysieke winkel."): "of in
    # een fysieke winkel", "in de winkel of online", "zowel online als in de winkel". A shop that is excluded ("online
    # sloot en niet in een fysieke winkel"), one where an online order is collected ("vervolgens in een fysieke winkel
    # afhaalt"), and a contract concluded outside the trader's premises leave the scope as it is (Sol 06:51:51Z).
    SHOP_PLACE = '(?:in\s+(?:een|de)\s+(?:fysieke\s+)?(?:winkel|verkoopruimte)|in\s+de\s+zaak|en\s+(?:magasin|boutique)|' \
                 'dans\s+(?:un|une|le|la)\s+(?:magasin|boutique)|im\s+(?:Geschäft|Laden|Ladengeschäft)|' \
                 'in\s+(?:einem|einer|der|dem)\s+(?:Geschäft|Laden|Filiale)|in[-\s]store|in\s+(?:a|the)\s+(?:physical\s+)?(?:shop|store))'
    COLLECTED = '(?:af\s*haalt|afhalen|ophaalt|ophalen|op\s+te\s+halen|af\s+te\s+halen|retir\p{L}*|retrait|abhol\p{L}*|abzuholen|' \
                'collect\p{L}*|pick(?:s|ed)?\s+(?:it\s+|them\s+)?up)'
    DISTANCE_WORD = '(?:online|internet|en\s+ligne|im\s+Internet|telefonisch|par\s+t[ée]l[ée]phone|by\s+phone|op\s+afstand|' \
                    '[àa]\s+distance|at\s+a\s+distance)'
    MIXED_CHANNEL = /\b(?:of|en|als(?:\s+ook)?|or|and|ou|et|qu['’]|oder|und|als\s+auch)\s*#{SHOP_PLACE}\b
                     (?![^.!?\n]{0,40}?\b#{COLLECTED})|
                     \b#{SHOP_PLACE}\b\s*,?\s*(?:of|en|or|and|ou|et|oder|und)\s+(?:via\s+|par\s+|per\s+|über\s+)?#{DISTANCE_WORD}/ix
    # Subjects that do not turn on the channel: a claim about one of them is not about the withdrawal right.
    OTHER_SUBJECT = /\b(?:garantie\p{L}*|waarborg\p{L}*|conformiteit\p{L}*|non-?conformit\p{L}*|conformit[ée]|gebrek\p{L}*|
                      vices?\s+cach[ée]s?|Gew[äa]hrleistung\p{L}*|M[äa]ngel\p{L}*|Mangel\p{L}*|guarantee\p{L}*|warrant(?:y|ies)|
                      defect\p{L}*|d[ée]faut\p{L}*|oneerlijk\p{L}*\s+beding\p{L}*|clauses?\s+abusives?|unfair\s+(?:contract\s+)?terms?|
                      missbr[äa]uchlich\p{L}*\s+Klausel\p{L}*|prijsaanduiding\p{L}*|indication\s+du\s+prix|Preisangabe\p{L}*|
                      price\s+indication)\b/ix
    QUOTED = /"[^"\n]*"|“[^”\n]*”|„[^“\n]*“|«[^»\n]*»|‘[^’\n]*’/
    # A list marker at the start of a line is not a sentence of its own.
    MARKER = /\A[ \t]*(?:[-*+•]|\d{1,2}[.)])[ \t]+/
    # A sentence ends at . ! or ? before a space and an upper-case start, not after an abbreviation ("Art. VI.53",
    # "nr. 53/2020", "bv.", "o.a.", "cf.", "p.").
    SENTENCE_BREAK = /(?<=[.!?])(?<![Aa]rt\.)(?<![Nn]r\.)(?<!bv\.)(?<!vb\.)(?<!o\.a\.)(?<!cf\.)(?<!\bp\.)(?<!pp\.)(?<!resp\.)
                      \s+(?=[[:upper:]«"“„(\[*])/x

    module_function

    # The answer without the sentences that make the claim; any other answer is returned as it was.
    def strip(answer)
      text = answer.to_s
      plain = text.gsub(EMPHASIS, '\2')
      return answer unless plain.match?(WITHDRAWAL) && CLAIMS.any? { |claim| plain.match?(claim) }

      previous = nil
      lines = text.split("\n", -1).filter_map do |line|
        next line if line.strip.empty?

        if line.match?(BLOCKQUOTE_LINE)
          previous = line
          next line
        end
        marker = line[MARKER].to_s
        sentences = line.delete_prefix(marker).split(SENTENCE_BREAK)
        kept = sentences.reject do |sentence|
          claim = claim?(sentence, previous)
          previous = sentence unless claim
          claim
        end
        next line if kept.size == sentences.size
        next if kept.empty?

        marker + kept.join(' ')
      end
      result = lines.join("\n")
      result == text ? answer : result.gsub(/\n{3,}/, "\n\n").strip
    end

    # Whether the sentence says the withdrawal right does not depend on how or where the goods were bought: in its own
    # words, or as the next sentence after one about the withdrawal right.
    def claim?(sentence, previous)
      prose = sentence.gsub(EMPHASIS, '\2').gsub(QUOTED, ' ')
      return false unless CLAIMS.any? { |claim| prose.match?(claim) }
      return false if (prose.match?(DISTANCE_CHANNEL) && !prose.match?(MIXED_CHANNEL)) || prose.match?(OTHER_SUBJECT)
      return true if prose.match?(WITHDRAWAL)

      context = previous.to_s.gsub(EMPHASIS, '\2')
      context.match?(WITHDRAWAL) && !context.match?(OTHER_SUBJECT)
    end
  end
end
