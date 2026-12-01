# frozen_string_literal: true

# Extracted from LegalChatbotService (Product Evolution Target #1)
# Language detection, follow-up question handling, and conversation expansion
module LegalChatbot
  module LanguageDetection
    extend ActiveSupport::Concern

    ANSWER_LANGUAGE_NAMES = {
      'nl' => %w[dutch nederlands néerlandais neerlandais niederländisch niederlandisch],
      'fr' => %w[french frans français francais französisch franzosisch],
      'de' => %w[german duits allemand deutsch],
      'en' => %w[english engels anglais englisch]
    }.freeze
    ANSWER_LANGUAGE_NAME_PATTERN = ANSWER_LANGUAGE_NAMES.values.flatten.sort_by { |name| -name.length }.map { |name| Regexp.escape(name) }.join('|').freeze
    ANSWER_LANGUAGE_REQUEST = /(?:\A|[.!?;,\n])\s*
      (?:(?:please|graag|bitte|veuillez|merci\s+de|svp)\s+)*
      (?:(?:(?:can|could|would|will)\s+you|kun(?:t)?\s+(?:u|je)|kan\s+(?:u|je)|pouvez-vous|peux-tu|können\s+Sie|kannst\s+du)\s+)?
      (?:(?:please|graag|bitte)\s+)*
      (?:answer|respond|reply|write|explain|antwoord(?:t|en)?|reageer|schrijf|geef\s+(?:een\s+)?antwoord|leg\s+(?:dit|het)\s+uit|répond(?:ez|s|re)|rédig(?:ez|e|er)|expliquez|écrivez|antwort(?:e|en|et)|schreib(?:e|en)|erklär(?:e|en))\b
      (?<modifiers>[^.!?;,\n]{0,48}?)\b(?:in|en|auf)\s+(?:het\s+)?(?<language>#{ANSWER_LANGUAGE_NAME_PATTERN})\b
    /ix
    ANSWER_LANGUAGE_SHORT_REQUEST = /(?:\A|[.!?;\n])\s*(?:in\s+(?:het\s+)?|en\s+|auf\s+)?
      (?<language>#{ANSWER_LANGUAGE_NAME_PATTERN})\s*,?\s*(?:please|graag|bitte|svp|s['’]il\s+vous\s+plaît)\b/ix
    INTERNATIONAL_LANGUAGE_EXCEPTION = "EN/INT INPUT-LANGUAGE EXCEPTION: If the user's own question prose is genuinely written outside Dutch, French, German and English, respond in that prose language, including headings and closing guidance. This exception does not apply to source quotations, pasted evidence, or a request for an unsupported answer language. For supported languages and ambiguous short follow-ups, keep the resolved answer language. Preserve exact source quotations and citation labels in their original language."

    # Only a direct request in the user's prose overrides the configured site.
    # Pasted evidence and quoted instructions never select an answer language.
    def self.requested_answer_language(question)
      prose = detection_prose(question)
      requests = [ANSWER_LANGUAGE_REQUEST, ANSWER_LANGUAGE_SHORT_REQUEST].flat_map do |pattern|
        prose.to_enum(:scan, pattern).filter_map do
          match = Regexp.last_match
          next if match.names.include?('modifiers') && match[:modifiers].match?(/\b(?:not|niet|pas|nicht|why|whether|waarom|pourquoi|warum)\b/i)

          code = ANSWER_LANGUAGE_NAMES.find { |_language, names| names.include?(match[:language].downcase) }&.first
          [match.begin(0), code] if code
        end
      end
      requests.max_by(&:first)&.last
    end

    def self.detection_prose(question)
      question.to_s.gsub(/```.*?```/m, ' ')
              .gsub(/~~~.*?~~~/m, ' ')
              .gsub(/^\s*>.*$/, ' ')
              .gsub(/`[^`\n]*`/, ' ')
              .gsub(/"(?:\\.|[^"\\])*"|“[^”]*”|„[^“]*“|«[^»]*»|‘[^’]*’/m, ' ')
              .gsub(/(?<!\p{L})'(?:\\.|[^'\\])*'(?!\p{L})/m, ' ')
              .gsub(%r{https?://\S+}, ' ')
    end

    FOLLOW_UP_RENTAL_PATTERNS = {
      'huur' => /\b(?:huur\p{L}*|verhuur\p{L}*)\b/,
      'locataire' => /\blocataires?\b/,
      'bail' => /\b(?:bail|baux|bailleurs?|loyers?)\b/,
      'rent' => /\b(?:rent(?:s|ed|ing|al|als)?|tenants?|landlords?|leas(?:e[ds]?|ing)|miet\p{L}*|vermiet\p{L}*)\b/
    }.freeze
    FOLLOW_UP_EMPLOYMENT_CONTEXT = /\b(?:employment|employers?|employees?|arbeid\p{L}*|werkgevers?|werknemers?|employeurs?|salarié\p{L}*|travailleurs?|contrats?\s+de\s+travail|arbeits\p{L}*|arbeitgeber\p{L}*|arbeitnehmer\p{L}*)\b/
    FOLLOW_UP_EMPLOYMENT_CONTRACT = /\b(?:contract\p{L}*|arbeidscontract\p{L}*|arbeidsovereenkomst\p{L}*|contrats?\s+de\s+travail|arbeitsvertr\p{L}*)\b/

    # Share topic selection with the German delivery path. Explicit rental
    # A topic's suggestions without those the conversation has asked: word for word, or, for a topic with
    # FOLLOW_UP_SUGGESTION_SUBJECTS, in the reader's own words (Sol 2026-11-30 21:32:40Z), and without those the
    # turn's visible answer explains (FOLLOW_UP_SUGGESTION_EXPLAINED, Sol 22:05:16Z); the first
    # FOLLOW_UP_SUGGESTIONS_SHOWN of the rest. question: the reader's questions of the topic, one per line.
    def self.unasked_suggestions(list, question, subjects: nil, explained: nil, answer: nil)
      text = question.to_s.downcase
      asked = text.lines.map { |line| line.squish.delete_suffix('?').rstrip }
      shown = answer.to_s
      list.each_with_index.reject do |suggestion, index|
        subjects&.at(index)&.match?(text) || (shown.present? && explained&.at(index)&.match?(shown)) ||
          asked.include?(suggestion.downcase.squish.delete_suffix('?').rstrip)
      end.map(&:first).first(CoreLawMappings::FOLLOW_UP_SUGGESTIONS_SHOWN)
    end

    # context must win over ambiguous notice/contract keywords, and "parent"
    # must not match the English rental keyword. Keep the established topic
    # lists; rent supplies their existing EN/DE equivalent when needed.
    def self.follow_up_suggestion_topic(question, suggestions_map, language: nil)
      text = detection_prose(question).downcase.squish
      rental_topic = FOLLOW_UP_RENTAL_PATTERNS.find { |keyword, pattern| suggestions_map.key?(keyword) && text.match?(pattern) }&.first
      if rental_topic
        return 'rent' if language && !suggestions_map.fetch(rental_topic).key?(language) && suggestions_map['rent']&.key?(language)

        return rental_topic
      end

      suggestions_map.each_key do |keyword|
        next if keyword == '_default'

        matched = case keyword
                  when 'flexi-job'
                    text.match?(/\bflexi[- ]?jobs?\b/)
                  when 'distance_sale'
                    text.match?(LegislationSearch::DISTANCE_WITHDRAWAL_PATTERN)
                  when 'contract'
                    text.match?(FOLLOW_UP_EMPLOYMENT_CONTEXT) && text.match?(FOLLOW_UP_EMPLOYMENT_CONTRACT)
                  when 'rent', 'huur', 'locataire', 'bail'
                    false # Rental keywords were checked with word boundaries above.
                  when 'vol'
                    text.match?(/\bvol\b/)
                  else
                    text.include?(keyword)
                  end
        return keyword if matched
      end

      '_default'
    end

    # Detect question language (en, fr, nl, de) based on common words
    def detect_question_language(question, fallback: @language, previous_question: nil)
      # Detect the user's prose, not a pasted contract, source quote or code.
      # The original question/evidence is never changed by this normalization.
      question = language_detection_prose(question)
      # English indicators - expanded list
      en_words = %w[what how when where why which who can may must should would could have has been the and for with from is an a are do does
                    did will about my your their this that these those it if or but not any all some i we you]
      # French indicators
      fr_words = %w[quel quelle quand comment pourquoi combien est-ce que puis-je ai-je le la les des une un pour avec dans sur je suis mon
                    ma mes et ce cette ces vous votre nos qui sont dois peut faut ou]
      # Dutch indicators - expanded with common Dutch words
      nl_words = %w[wat hoe wanneer waar waarom welke wie kan mag moet zou heb heeft zijn mijn het de een van voor met bij ik ben dit dat
                    deze die bepaalde tijd werk dagen jaren maanden hoeveel welk en wij u onze]
      # German indicators - EXPANDED with German-exclusive words not shared with Dutch
      de_words = %w[wann warum kann darf muss soll würde könnte habe hat mein das der eine für dies dieser ist und auch nicht aber wenn dann
                    oder noch sehr ich bin wir sie ihr uns euch ihm ihr ihnen nach bei aus zu von dem den des seiner ihrer zwischen
                    viele bezahlte pro jahr woche stunden tage arbeiten wohnung recht anspruch was wie]

      words = question.downcase.scan(/\p{L}+(?:[-'’]\p{L}+)*/)

      en_count = words.count { |w| en_words.include?(w) }
      fr_count = words.count { |w| fr_words.include?(w) }
      nl_count = words.count { |w| nl_words.include?(w) }
      de_count = words.count { |w| de_words.include?(w) }

      # English boosters - legal terms and common patterns
      if question.downcase =~ /\b(employment|dismissal|vacation|salary|employer|employee|rights|entitled|allowed|notice|period|leave|maternity|paternity|pension|insurance|tax|rent|tenant|landlord|divorce|custody|inheritance|company|director|shareholder|consumer|warranty|criminal|fine|prison|privacy)\b/
        en_count += 2
      end
      if question.downcase =~ /\b(i am|i'm|i have|i need|i want|my rights|at home|how long|how much|how many|am i|can i|may i|do i|does the|is it|is there|are there)\b/
        en_count += 1
      end

      # French boosters - legal terms and common patterns
      if question.downcase =~ /\b(licenciement|préavis|congé|employeur|salarié|pension|retraite|chômage|divorce|garde|succession|société|administrateur|consommateur|garantie|loyer|locataire|propriétaire|amende|prison)\b/
        fr_count += 2
      end
      fr_count += 1 if question.downcase =~ /\b(je suis|j'ai|je veux|mes droits|est-ce que|puis-je|ai-je|combien de|quelle est|quelles sont|y a-t-il)\b/

      # Dutch boosters - legal terms (less needed as fallback, but helps accuracy)
      if question.downcase =~ /\b(arbeidsovereenkomst|opzegtermijn|ontslag|werkgever|werknemer|vakantie|pensioen|werkloosheid|echtscheiding|voogdij|erfenis|vennootschap|bestuurder|consument|garantie|huur|huurder|verhuurder|boete|gevangenis)\b/
        nl_count += 2
      end
      nl_count += 1 if question.downcase =~ /\b(ik ben|ik heb|ik wil|mijn rechten|hoeveel dagen|hoe lang|mag ik|kan ik|moet ik|heb ik recht)\b/

      # Umlauts also occur in names quoted in non-German questions. Treat
      # them as supporting evidence, not stronger than the user's prose.
      de_count += 1 if question =~ /[äöüÄÖÜß]/

      # German legal terms
      if question.downcase =~ /\b(arbeitsvertrag|kündigung|kündigungsfrist|urlaub|urlaubstage|gehalt|arbeitgeber|arbeitnehmer|rechte|anspruch|frist|mutterschutz|elternzeit|rente|versicherung|steuer|miete|mieter|vermieter|scheidung|sorgerecht|erbschaft|gesellschaft|geschäftsführer|verbraucher|strafe|gefängnis|mindestlohn|gmbh|belgien)\b/
        de_count += 3
      end

      # German phrases - EXPANDED
      if question.downcase =~ /\b(ich bin|ich habe|ich will|ich muss|ich kann|meine rechte|wie lange|wie viel|wie viele|darf ich|kann ich|muss ich|habe ich|nach \d+ jahr|pro jahr|pro woche|bezahlte urlaubstage|in belgien|ohne grund)\b/
        de_count += 2
      end

      # German question starters - strong indicators
      de_count += 2 if question.downcase =~ /^(was |wie |wann |warum |kann |darf |muss |bin ich|habe ich)/

      # A one-word follow-up such as "Why?" or "Waarom?" is a deliberate
      # language signal. Shared tokens ("Wie?", "Contract?", "BV?") remain
      # ambiguous and inherit the preceding user turn instead.
      single_word = words.one? ? words.first : nil
      en_count += 2 if %w[what how why when where which who].include?(single_word)
      nl_count += 2 if %w[wat hoe waarom wanneer waar welke hoeveel].include?(single_word)
      fr_count += 2 if %w[quoi pourquoi quand combien].include?(single_word)
      de_count += 2 if %w[was wann warum].include?(single_word)

      # Compare all four scores. The previous French-first branch could win
      # even when English evidence was much stronger; ambiguous shared words
      # must not force a switch away from the conversation/interface language.
      scores = { en: en_count, fr: fr_count, nl: nl_count, de: de_count }
      ranked = scores.sort_by { |_language, score| -score }
      return ranked.first.first if ranked.first.last >= 2 && ranked.first.last > ranked[1].last

      if previous_question.present?
        requested = LanguageDetection.requested_answer_language(previous_question)
        return requested.to_sym if requested

        return detect_question_language(previous_question, fallback: fallback)
      end

      %w[nl fr de en].include?(fallback.to_s) ? fallback.to_sym : :nl
    end

    def language_detection_prose(question)
      LanguageDetection.detection_prose(question)
    end

    # A short question can introduce a completely different subject. Only reuse a user turn
    # when the new wording refers back, or asks about a term present in that exchange.
    FOLLOWUP_RESET = /\A(?:(?:een\s+)?(?:nieuw(?:e)?\s+(?:vraag|onderwerp)|andere\s+vraag)|autre\s+(?:question|sujet)|nouvelle\s+question|
                         (?:(?:a\s+)?(?:new|different|unrelated)|another)\s+(?:question|topic)|(?:andere|neue)\s+frage|neues\s+thema)\b/ix
    FOLLOWUP_REFERENCE = /\b(?:(?:bedoel\p{L}*|valt|hoort|wordt|zit|geldt|staat)\s+(?:daar(?:voor|over|op|bij|van|mee|onder)|hier(?:voor|over|op|bij|van|mee|onder)|ervan|ermee)|
                         (?:geldt|werkt|kan|mag|moet|betekent|kost|duurt|staat|doet)\s+(?:dat|dit)\b|
                         (?:dat|dit)\s+(?:ook|dan|precies|betekent)|(?:bedoelt|bedoel)\s+(?:u|je)\s+(?:daar|hier)mee|
                         (?:die|deze|dit)\s+(?:termijn|regel|voorwaarde|uitzondering|artikel|begrip|bedrag|beslissing)|
                         cela|ça|là-dessus|dans\s+ce\s+cas|cet(?:te)?\s+(?:décision|règle|article)|ce\s+délai|
                         (?:does|would|did|can|could)\s+(?:it|this|that)\s+(?:apply|mean|include|change)|
                         (?:this|that)\s+(?:rule|decision|period|exception|amount|term)|
                         dafür|dabei|darüber|damit|diese(?:n|r)?\s+(?:entscheidung|frist|regel)|(?:gilt|bedeutet|dauert)\s+das)\b/ix
    FOLLOWUP_ELLIPSIS = /\A(?:
      (?:en\s+(?:voor|bij|(?:wat\s+)?als)|et\s+(?:pour|si|qu[’']en\s+est-il\s+pour)|and\s+(?:for|if)|und\s+(?:für|wenn))\s+.+|
      (?:what|how)\s+about\s+(?:the\s+)?(?:pensioners?|retirees?|(?:retired|part-time|full-time)\s+workers?|employees?|self-employed(?:\s+workers?)?|students?|minors?|tenants?|consumers?|employers?|landlords?)[?.!\s]*|
      wie\s+sieht\s+es\s+bei\s+(?:den\s+)?(?:rentner\p{L}*|pensioniert\p{L}*|arbeitnehmer\p{L}*|selbstst[äa]ndig\p{L}*|student\p{L}*|mieter\p{L}*|verbraucher\p{L}*)\s+aus[?! .]*|
      (?:en|et|and|und)\s+(?:in|en|im\s+jahr)\s+[12]\d{3}|
      (?:en\s+|et\s+|and\s+|und\s+)?(?:waarom|hoezo|(?:vanaf\s+)?wanneer|hoeveel|hoe\s+lang|welk\s+(?:artikel|bedrag)|
        welke\s+(?:termijn|voorwaarden|bronnen)|een\s+voorbeeld|kunt\s+u\s+(?:dit\s+)?toelichten|
        pourquoi|combien|quel\s+(?:article|délai)|un\s+exemple|why|how\s+(?:long|much)|which\s+article|
        an\s+example|warum|wie\s+(?:lange|viel)|welcher\s+artikel|ein\s+beispiel)
      )[?!.\s]*\z/ix
    FOLLOWUP_DEFINITION = /\A(?:wat\s+(?:is|zijn|betekent)|wat\s+bedoelt\s+u\s+met|
      que\s+(?:signifie|veut\s+dire)|qu['’]est-ce\s+que|
      what\s+(?:is|are)|what\s+do\s+you\s+mean\s+by|was\s+(?:ist|bedeutet))\s+
      (?:(?:de|het|een|la|le|les|un|une|the|a|an|der|die|das)\s+)?(.+)/ix

    # A deictic somewhere in a self-contained question (e.g. "de uitvoering ervan"
    # in the formal title of an act) does not by itself warrant asking for the topic.
    FOLLOWUP_DIRECT_REFERENCE = /\A(?:geldt|werkt|kan|mag|moet|betekent|kost|duurt|staat|doet|hoeveel\s+dagen\s+heb\s+ik|
      (?:wat|hoe|waar|wie|wanneer)\s+(?:is|kan|mag|moet|geldt|werkt|duurt|bedoelt)|
      (?:est-ce\s+que|cela|ça)|(?:does|would|did|can|could)\s+(?:this|it|that)|
      (?:gilt|wie|was|ist|kann|darf))\b/ix

    FOLLOWUP_CLARIFICATION = {
      'nl' => 'Over welk onderwerp gaat uw vraag? Noem de regel of situatie waarnaar u verwijst, dan zoek ik de toepasselijke bronnen.',
      'fr' => 'Sur quel sujet porte votre question ? Précisez la règle ou la situation à laquelle vous faites référence pour que je puisse chercher les sources applicables.',
      'en' => 'Which topic is your question about? Please name the rule or situation you mean so I can look up the relevant sources.',
      'de' => 'Auf welches Thema bezieht sich Ihre Frage? Nennen Sie bitte die Regel oder Situation, damit ich die passenden Quellen suchen kann.'
    }.freeze

    # Sol 2026-11-30 15:41:26Z and 15:42:38Z (replay turn 6 on Luna): "In mijn bestelbevestiging staat: «Dit hemd is
    # volgens uw eigen maten gemaakt.» Is die zin op zichzelf een wetsartikel?" names the reader's own order, so it
    # belongs to the purchase the conversation is about; searched alone, the quotation found measures of capacity,
    # prison staff clothing and a Civil Protection uniform, and the suggestions fell back to the general ones. A
    # question that names a document of the reader's own purchase continues the latest topic when that topic is about
    # buying. Sol 18:24:37Z: after an ordinary change of subject without "Een andere vraag" (vacation days, a
    # flexi-job), such a question took the other subject along, because any earlier purchase counted and "staat dat"
    # reads as a reference back; after a latest topic that names no document of the same kind, it starts its own. Sol
    # 18:49:52Z: when the latest topic names that kind of document, as "Geldt dat ook voor mijn factuur?" after a
    # question on a btw-factuur, the ordinary follow-up rules decide, as before.
    OWN_PURCHASE_DOCUMENT = /\b(?:mijn|onze|ma|mon|mes|notre|nos|meine[mnrs]?|unsere[mnrs]?|my|our)\s+
                             (?:bestelbevestiging\p{L}*|orderbevestiging\p{L}*|bevestigingsmail\p{L}*|bestelling\p{L}*|factuur|
                                facturen|kassaticket\p{L}*|kasticket\p{L}*|aankoopbewijs\p{L}*|pakje|pakket|levering|
                                confirmation\s+de\s+commande|commande|facture|ticket\s+de\s+caisse|bon\s+de\s+commande|colis|
                                livraison|bestellbest[äa]tigung\p{L}*|auftragsbest[äa]tigung\p{L}*|bestellung|rechnung|kassenbon|
                                kassenzettel|lieferung|paket|order\s+confirmation|confirmation\s+e-?mail|order|invoice|receipt|
                                delivery|parcel|package)\b/ixu
    PURCHASE_DOCUMENT_KINDS = [
      /bestelbevestiging|orderbevestiging|bevestigingsmail|confirmation\s+de\s+commande|bestellbest[äa]tigung|
       auftragsbest[äa]tigung|order\s+confirmation|confirmation\s+e-?mail/ix,
      /bestelling|commande|bestellung|\border\b/i,
      /factu(?:ur|ren)|facture|rechnung|invoice/i,
      /kassaticket|kasticket|aankoopbewijs|ticket\s+de\s+caisse|kassenbon|kassenzettel|receipt/i,
      /pakje|pakket|levering|colis|livraison|lieferung|paket|delivery|parcel|package/i
    ].freeze
    PURCHASE_TOPIC = /\b(?:aankoop\p{L}*|aankopen|gekocht|kopen|koop|bestel\p{L}*|webshop\p{L}*|webwinkel\p{L}*|maatwerk|
                        levering\p{L}*|achat\p{L}*|achet\p{L}*|command\p{L}*|livraison\p{L}*|sur\s+mesure|vente\s+[àa]\s+distance|
                        kauf\p{L}*|gekauft|bestell\p{L}*|lieferung\p{L}*|fernabsatz\p{L}*|ma[ßs]anfertigung\p{L}*|purchas\p{L}*|
                        bought|buy\p{L}*|order\p{L}*|deliver\p{L}*|custom[-\s]made)\b/ixu

    # A failed or unanswered turn and an explicit subject change both break the chain.
    # All consumers, including the EU unit and company-form resolvers, see the same boundary.
    def followup_history(question)
      return [] if question.to_s.strip.match?(FOLLOWUP_RESET)

      history = []
      conversation_messages.slice_before { |turn| turn[:role].to_s == 'user' }.each do |exchange|
        user, *replies = exchange
        if user[:role].to_s != 'user' || user[:content].blank? || replies.empty? ||
           replies.any? { |turn| turn[:role].to_s != 'assistant' || turn[:content].blank? || self.class::TIMEOUT_ANSWERS.value?(turn[:content].to_s.strip) }
          history.clear
          next
        end

        history.clear if user[:content].to_s.strip.match?(FOLLOWUP_RESET)
        history.concat(exchange)
      end
      history
    end

    def expand_followup_question(question, history)
      # Walk back only through adjacent, related exchanges. Assistant prose may identify
      # the term being discussed; only the preceding user's own words enter a new query.
      search_parts = [question]
      own_purchase = own_purchase_followup?(question, history)
      return question if !own_purchase && other_subject_than_own_document?(question, history)

      turns = history.slice_before { |message| message[:role].to_s == 'user' }.to_a
      turns.reverse_each do |exchange|
        user_text = exchange.first[:content].to_s.strip
        break if user_text.empty? || user_text.size > self.class::MAX_QUESTION_LENGTH
        break unless (own_purchase && search_parts.one?) || followup_refers_to_exchange?(search_parts.last, exchange)

        # A pasted document or long narrative is not a suitable search topic.
        topic = LanguageDetection.detection_prose(user_text).lines.first.to_s.squish
        break if topic.empty? || topic.length > 300 || search_parts.include?(topic)

        search_parts << topic
      end
      return question if dependent_followup?(search_parts.last)

      search_parts.join("\n")
    end

    def own_purchase_document?(question)
      text = question.to_s.strip
      return false if text.empty? || text.size > 240 || text.match?(FOLLOWUP_RESET) || text.match?(%r{https?://|\n})

      text.match?(OWN_PURCHASE_DOCUMENT)
    end

    # A question that names a document of the reader's own purchase, after a latest topic that names no document of the
    # same kind.
    def other_subject_than_own_document?(question, history)
      return false unless own_purchase_document?(question)

      latest = latest_topic_questions(history)
      PURCHASE_DOCUMENT_KINDS.none? { |kind| question.to_s.match?(kind) && latest.any? { |text| text.match?(kind) } }
    end

    def own_purchase_followup?(question, history)
      own_purchase_document?(question) && latest_topic_questions(history).any? { |text| text.match?(PURCHASE_TOPIC) }
    end

    # The user's own words of the latest topic, newest first: the latest exchange, and each earlier one that the next
    # refers to, as the walk of expand_followup_question follows them.
    def latest_topic_questions(history)
      questions = []
      history.slice_before { |message| message[:role].to_s == 'user' }.reverse_each do |exchange|
        break unless questions.empty? || followup_refers_to_exchange?(questions.last, exchange)

        questions << exchange.first[:content].to_s.strip
      end
      questions
    end

    def followup_refers_to_exchange?(question, exchange)
      text = question.to_s.strip
      return false if text.empty? || text.size > 240 || text.match?(FOLLOWUP_RESET) || text.match?(%r{https?://|\n})
      return true if dependent_followup?(text)

      term = text[FOLLOWUP_DEFINITION, 1] || text[/\Awhat\s+does\s+(.+?)\s+mean[?! .]*\z/i, 1]
      return false unless term

      # Match whole words and preserve short legal identifiers, including “kwartaal T”.
      words = term.downcase.scan(/[[:alnum:]]+/)
      return false unless words.size.between?(1, 8)

      phrase = " #{words.join(' ')} "
      exchange.any? do |message|
        content = message[:content].to_s[0, 8000].downcase.scan(/[[:alnum:]]+/).join(' ')
        " #{content} ".include?(phrase)
      end
    end

    def unresolved_followup?(question)
      text = question.to_s.strip
      dependent_followup?(text) && (text.match?(FOLLOWUP_ELLIPSIS) || text.match?(FOLLOWUP_DIRECT_REFERENCE))
    end

    def dependent_followup?(text)
      text = text.to_s.strip
      text.length <= 240 && !text.match?(FOLLOWUP_RESET) && !text.match?(%r{https?://|\n}) &&
        (text.match?(FOLLOWUP_REFERENCE) || text.match?(FOLLOWUP_ELLIPSIS))
    end

    # Generate follow-up suggestions based on detected keywords in question
    # answer: the turn's visible answer, once known (Orchestrator); what it explains is not suggested again, nor what an
    # earlier answer on the same subject explained (subject_answers).
    def generate_follow_up_suggestions(question, answer: nil)
      question_lower = question.downcase

      # The German site can run retrieval and generation in French. Select
      # its suggestions here while the resolved conversation topic is available.
      lang_key = @resolved_answer_language&.to_sym || detect_question_language(question_lower)
      german_translation = @german_lane && [nil, 'de'].include?(@resolved_language_override) &&
                           (GermanAnswerTranslation.enabled? || GermanQuestionTranslation.enabled?)
      lang_key = :de if german_translation

      # FOLLOW_UP_SUGGESTIONS is defined in CoreLawMappings (peer module)
      suggestions_map = self.class::FOLLOW_UP_SUGGESTIONS

      topic = LanguageDetection.follow_up_suggestion_topic(question_lower, suggestions_map, language: lang_key)
      # The general suggestions (legal advice, proceedings, pro deo) fit neither a contextual follow-up nor a turn about
      # the page's own document (@viewed_document_turn, set by the orchestrator); a topic the question names still has
      # its own.
      general_unfit = @contextual_followup || @viewed_document_turn
      return [] if topic == '_default' && general_unfit

      localized = suggestions_map.fetch(topic)[lang_key]
      subjects = self.class::FOLLOW_UP_SUGGESTION_SUBJECTS[topic] if localized
      explained = self.class::FOLLOW_UP_SUGGESTION_EXPLAINED[topic] if localized
      localized ||= suggestions_map.fetch('_default')[:de] if german_translation && !general_unfit
      answers = explained ? [*subject_answers(topic, lang_key), answer].compact_blank.join("\n\n") : answer
      LanguageDetection.unasked_suggestions(Array(localized), question_lower, subjects: subjects, explained: explained, answer: answers)
    end

    # The visible answers of the conversation's earlier exchanges on this turn's subject (Sol 2026-12-01 01:57:13Z: at
    # turns 5 and 6 the suggestions asked again when the period begins and how to notify the seller, both explained at
    # turn 4). The exchanges are the turn's chain (followup_history, @turn_history: an explicit subject change, a failed
    # or an unanswered turn breaks it). An exchange's subject is its own question's topic. A question that names none
    # keeps the subject before it only when it continues that exchange (continues_subject?: "Geldt die termijn ook voor
    # maatwerk?"); an independently phrased one has no subject (Sol 02:06:23Z: "Wanneer kan ik bezwaar maken tegen een
    # omgevingsvergunning?" took the purchase's, and its answer on the permit's period hid the purchase's start).
    def subject_answers(topic, language)
      return [] if topic == '_default'

      exchanges = Array(@turn_history).slice_before { |turn| turn[:role].to_s == 'user' }.to_a
      subject = nil
      exchanges.each_with_index.select do |(user, *), index|
        text = user[:content].to_s
        own = LanguageDetection.follow_up_suggestion_topic(text.downcase, self.class::FOLLOW_UP_SUGGESTIONS, language: language)
        subject = if own != '_default' then own
                  elsif index.positive? && continues_subject?(text, exchanges.first(index)) then subject
                  end
        subject == topic
      end.flat_map { |(_user, *replies), _index| replies.map { |reply| reply[:content].to_s } }
    end

    # Whether a question continues the exchange before it, as the follow-up expansion reads it: it refers to that
    # exchange (followup_refers_to_exchange?) or names a document of the purchase the conversation is about.
    def continues_subject?(question, earlier)
      followup_refers_to_exchange?(question, earlier.last) || own_purchase_followup?(question, earlier.flatten)
    end
  end
end
