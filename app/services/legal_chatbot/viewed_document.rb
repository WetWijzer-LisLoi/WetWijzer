# frozen_string_literal: true

module LegalChatbot
  # The document a reader asks about from its own page (Sol 2026-11-30 04:01:06Z: launched from a judgment or a
  # parliamentary record, the chat offered "Geef me de kern van deze zaak!" or "Vat dit document voor mij samen!", but
  # the request carried only a law page's NUMAC, and the parliamentary search took semantic neighbours of the dossier).
  #
  # The page's chatbot-context meta names the kind, the exact reference and the language of the text shown; the browser
  # sends them as page_context (chatbot_page_context.js), and only these shapes are accepted:
  #   jurisprudence  the key of the judgment page, /jurisprudence/<key>: a Belgian ECLI, a Council of State advisory
  #                  opinion (RVSADV:<number>:NL|FR) or a key of the historical Cassation collections (ARRCASS:, PAS:),
  #                  the four forms the case-law corpus holds (2026-12-01)
  #   parliamentary  the row id of the parliamentary page, /parliamentary_work/<id>; a language version or another document
  #                  of the dossier is a row of its own
  #
  # A question asks about the document when it points at it with a demonstrative ("deze zaak", "dit arrest", "dit
  # document", "cette affaire", "ce document", "dieses Urteil", "this ruling" and the like; the toast's own prompts do),
  # or continues a question that did (the follow-up expansion carries that question along). The document is then read
  # by its reference and in the language shown. An explicit request to summarize that page can read the single
  # document when the account has access. Other questions use the reader's selected sources.
  class ViewedDocument
    KINDS = %w[jurisprudence parliamentary].freeze
    LANGUAGES = %w[nl fr de].freeze
    LANGUAGE_IDS = { 'nl' => 1, 'fr' => 2, 'de' => 3 }.freeze
    CASE_REFERENCE = /\A(?:ECLI:BE:[A-Z0-9]{2,12}:\d{4}:[A-Z0-9.:]{1,40}|RVSADV:\d{1,7}(?:\.\d{1,7})*:(?:NL|FR)|
                       (?:ARRCASS|PAS):\d{4}:\d{8}\.\d{1,3})\z/x
    ROW_ID = /\A[1-9]\d{0,9}\z/

    POINTERS = {
      'jurisprudence' => /(?<![[:alnum:]])(?:
        (?:deze|dit)\s+(?:zaak|arrest|vonnis|uitspraak|beslissing|beschikking|advies)|
        (?:cette|cet|ce)\s+(?:affaire|arr[êe]t|jugement|d[ée]cision|ordonnance|avis)|
        diese[nmrs]?\s+(?:Fall(?:e?s)?|Urteils?|Entscheidung|Beschlusses|Beschluss|Gutachtens?|Rechtssache|Sache)|
        this\s+(?:ruling|judge?ment|decision|opinion)|(?<!in\s)this\s+case
      )(?![[:alnum:]])/ix,
      'parliamentary' => /(?<![[:alnum:]])(?:
        (?:dit|deze)\s+(?:document|stuk|parlementair\s+stuk|wetsvoorstel|wetsontwerp|voorstel|ontwerp|verslag|amendement|
                         advies|resolutie)|
        (?:ce|cette|cet)\s+(?:document|proposition|projet|rapport|amendement|avis|r[ée]solution)|
        diese[nmrs]?\s+(?:Dokuments?|Vorlage|Gesetzesvorschlags?|Gesetzentwurfs?|Entwurfs?|Vorschlags?|Berichts?|Antrags?)|
        this\s+(?:document|bill|proposal|draft|report|amendment|resolution)
      )(?![[:alnum:]])/ix
    }.freeze
    PLAIN_SUMMARY_FORMS = {
      'nl' => /\A(?:vat @document(?: voor mij)?(?: kort)? samen|(?:geef (?:me |mij )?)?(?:de kern|een (?:korte )?samenvatting) van @document)\z/i,
      'fr' => /\A(?:r[ée]sume(?:z)? @document(?: pour moi)?|donnez-moi l['’]essentiel de @document)\z/i,
      'de' => /\A(?:fass(?:e|en Sie)? @document(?: für mich)?(?: kurz)? zusammen|geben Sie mir das Wesentliche @document)\z/i,
      'en' => /\A(?:summari[sz]e @document(?: for me)?|give me the (?:gist|brass tacks) of @document)\z/i
    }.freeze
    GENERIC_DOCUMENT = /(?:dit document|deze tekst|ce (?:document|texte)|dieses Dokument|diesen Text|this (?:document|text))/i
    LAW_POINTER = /(?:deze\s+(?:wet|ordonnantie)|dit\s+(?:wetboek|(?:koninklijk\s+)?besluit|decreet)|cette\s+(?:loi|ordonnance)|
                   ce\s+(?:code|décret)|cet\s+arrêté(?:\s+royal)?|dieses\s+Gesetz(?:buch)?|diese\s+Verordnung|dieses\s+Dekret|
                   this\s+(?:law|act|decree|code|ordinance))/ix

    # Extracts answer a stand-alone request for the gist. A request specifying a comparison,
    # translation or another task keeps the ordinary answer path.
    def self.plain_summary?(question, kind:, language: nil)
      pointer = kind.to_s == 'legislation' ? LAW_POINTER : POINTERS[kind.to_s]
      return false unless pointer

      request = question.to_s.squish.sub(/\s*[.!?]\z/, '')
      return false unless request.sub!(Regexp.union(pointer, GENERIC_DOCUMENT), '@document')
      return PLAIN_SUMMARY_FORMS.values.any? { |form| form.match?(request) } if language.nil?

      PLAIN_SUMMARY_FORMS[language.to_s]&.match?(request) == true
    end

    # A question that continues a conversation about the document without a demonstrative asks what happened in it, in
    # the past tense of a decision or of the procedure ("Wie moest de proceskosten betalen?", "En wat besliste het Hof
    # over de kosten?", "Wanneer werd het aangenomen?"), or names the document itself (DOCUMENT_ITSELF). An institution
    # alone does not: "Mag de politie mijn auto doorzoeken zonder toestemming van de rechter?" and "Hoe wordt de regering
    # in België gevormd?" are questions of their own (Sol 2026-12-01 02:31:15Z). Nor does a past tense beside another
    # decision or law the question names, unless it names the document too, as a comparison does (Sol 02:36:03Z: "Wat
    # besliste het Grondwettelijk Hof in ECLI:BE:GHCC:2020:ARR.053 over flexi-jobs?", "Wanneer werd de Belgische Grondwet
    # aangenomen?").
    PAST_EVENT = {
      'jurisprudence' => /(?<![[:alnum:]])(?:
        besliste|beslisten|besloot|besloten|oordeelde|oordeelden|verwierp|verwierpen|vernietigde|vernietigden|veroordeelde|
        veroordeelden|moest|moesten|kreeg|kregen|won|wonnen|verloor|aanvaardde|aanvaardden|motiveerde|
        (?:heeft|hebben)\s+(?:\p{L}+\s+){0,4}(?:beslist|geoordeeld|verworpen|vernietigd|veroordeeld|gemotiveerd|afgewezen|gekregen)|
        d[ée]cidé|d[ée]cida|jugé|jugea|rejeté|rejeta|annulé|annula|condamné|condamna|devait|devaient|(?:a|ont)\s+d[ûu]|
        obtenu|obtint|estimé|estima|motivé|motiva|
        entschied|entschieden|urteilte|geurteilt|abgewiesen|verurteilte|verurteilt|musste|mussten|bekam|begr[üu]ndete|
        decided|held|ruled|rejected|dismissed|annulled|quashed|ordered|had\s+to|awarded|reasoned
      )(?![[:alnum:]])/ix,
      'parliamentary' => /(?<![[:alnum:]])(?:
        stelde|stelden|voorgesteld|diende|dienden|ingediend|aangenomen|goedgekeurd|keurde|keurden|stemde|stemden|gestemd|
        wijzigde|wijzigden|geamendeerd|verworpen|
        proposé|proposa|d[ée]posé|d[ée]posa|adopté|adopta|amendé|voté|vota|approuvé|approuva|
        vorgeschlagen|schlug|eingereicht|reichte|angenommen|abgestimmt|stimmte|ge[äa]ndert|
        proposed|tabled|introduced|adopted|passed|amended|voted|approved
      )(?![[:alnum:]])/ix
    }.freeze
    DOCUMENT_ITSELF = {
      'jurisprudence' => /(?<![[:alnum:]])(?:
        het\s+(?:arrest|vonnis)|de\s+uitspraak|l['’]arr[êe]t|le\s+jugement|das\s+Urteil|die\s+Entscheidung|
        the\s+(?:ruling|judge?ment|decision)
      )(?![[:alnum:]])/ix,
      'parliamentary' => /(?<![[:alnum:]])(?:
        het\s+(?:voorstel|wetsvoorstel|ontwerp|wetsontwerp|verslag|amendement)|de\s+(?:memorie\s+van\s+toelichting|toelichting|indieners?)|
        la\s+proposition|le\s+projet|le\s+rapport|l['’]expos[ée]\s+des\s+motifs|les\s+auteurs|
        die\s+Vorlage|der\s+(?:Entwurf|Gesetzentwurf|Bericht)|die\s+Begr[üu]ndung|
        the\s+(?:bill|proposal|draft|report|explanatory\s+memorandum|authors?)
      )(?![[:alnum:]])/ix
    }.freeze
    # Another act the question names: the Constitution, a code, a law by its date or its name ("Camerawet").
    OTHER_LAW = /(?<![[:alnum:]])(?:grondwet|constitution|verfassung|grundgesetz|\p{L}*wetboek|\p{L}*gesetzbuch|
                 code\s+(?:civil|p[ée]nal|judiciaire|des\s+\p{L}+|du\s+\p{L}+|de\s+(?:droit\s+)?\p{L}+)|\p{L}{3,}wet|\p{L}{3,}gesetz|
                 (?:wet|loi|gesetz|decreet|d[ée]cret|ordonnantie|ordonnance|besluit|arr[êe]t[ée]|law|act)\s+(?:van|du|vom|of)\s+\d)
                 (?![[:alnum:]])/ix
    # A request for the gist of the document itself (the toast's prompts and the like): answered from the document
    # alone, so nothing that merely resembles the request's words is read beside it.
    SUMMARY_REQUEST = /(?<![[:alnum:]])(?:kern|samenvat\p{L}*|vat\b[^.?!\n]{0,40}\bsamen|waar\s+gaat\b[^.?!\n]{0,30}\bover|
                       essentiel|r[ée]sum\p{L}*|de\s+quoi\s+(?:parle|traite)|Wesentliche\p{L}*|zusammenfass\p{L}*|
                       fass\p{L}*\b[^.?!\n]{0,40}\bzusammen|worum\s+geht|brass\s+tacks|summar\p{L}*|gist)(?![[:alnum:]])/ix
    # A request that also compares the document, or asks about other law or other decisions, is not one for the
    # document alone: the other selected sources stay (Sol 2026-12-01 02:22:23Z: "Vat dit wetsvoorstel samen en vergelijk
    # het met de huidige Camerawet."). A document's own kind ("projet de loi") is no other law.
    BEYOND_DOCUMENT = /(?<![[:alnum:]])(?:vergelijk\p{L}*|vergeleken|verschil\p{L}*|compar\p{L}*|diff[ée]ren\p{L}*|vergleich\p{L}*|
                       Unterschied\p{L}*|versus|art\.|artikel\p{L}*|articles?|wet(?:ten|boek\p{L}*|geving)?|lois?|codes?|
                       Gesetz(?:e|es|buch\p{L}*|gebung)?|laws?|statutes?|legislation|l[ée]gislation|rechtspraak|jurisprudence|
                       Rechtsprechung|case\s+law|ander[es]?|autres?|other|weitere[nmrs]?)(?![[:alnum:]])/ix
    OWN_KIND = /(?:projet|proposition)\s+de\s+loi/i
    # The reader's own situation: a possessive of the first person, the first person with a verb of what the reader
    # may, must or did do, or "for me". Such a question still reads the other selected sources beside the document.
    READER_SITUATION = /(?<![[:alnum:]])(?:
      mijn|mijne|ons|onze|voor\s+mij|
      (?:kan|kon|moet|moest|mag|mocht|heb|had|ben|was|zou|wil|word|krijg)\s+ik|
      ik\s+(?:kan|kon|moet|moest|mag|mocht|heb|had|ben|was|zou|wil|word|krijg)|
      mon|ma|mes|notre|nos|pour\s+moi|j['’]ai|(?:puis|dois|ai|suis|peux|pourrais|devrais|aurais)-je|
      je\s+(?:peux|dois|suis|pourrais|devrais|vais|veux)|
      mein(?:e[mnrs]?)?|unser(?:e[mnrs]?)?|f[üu]r\s+mich|
      (?:kann|muss|darf|habe|bin|soll|sollte|k[öo]nnte|m[üu]sste|werde)\s+ich|
      ich\s+(?:kann|muss|darf|habe|bin|soll|sollte|k[öo]nnte|m[üu]sste|werde)|
      my|our|for\s+me|(?:can|could|must|should|may|might|do|did|am|have|would|will)\s+I|
      I\s+(?:can|could|must|should|may|might|do|did|am|have|would|will|need|want)
    )(?![[:alnum:]])/ix
    # The "for me" of a request for the gist ("Vat dit document voor mij samen!", the toast's prompt) names who reads the
    # summary, not the reader's own situation: it is excused inside the clause that asks for the gist, with no other
    # clause between the summary verb and it. "Vat dit arrest samen en leg uit wat het voor mij betekent." asks about
    # the reader as well (Sol 2026-12-01 10:11:12Z).
    FOR_ME = /(?<![[:alnum:]])(?:voor\s+mij|pour\s+moi|f[üu]r\s+mich|for\s+me)(?![[:alnum:]])/i
    GIST_FOR_ME = /(?<![[:alnum:]])(?:vat(?![[:alnum:]])|samenvat\p{L}*|kern|r[ée]sum\p{L}*|essentiel|fass\p{L}*|
                   zusammenfass\p{L}*|Wesentliche\p{L}*|summar\p{L}*|gist)
                   (?:(?!\s(?:en|et|and|und|of|ou|or|oder)\s)[^.?!\n,;]){0,60}?#{FOR_ME.source}/ix
    # The article words of BEYOND_DOCUMENT. A question about the document's own article ("Hoe heeft de commissie gestemd
    # over artikel 2 van dit verslag?") stays with the document (Sol 2026-12-01 09:48:26Z); an article of another act
    # still goes beyond it through the act the question names (names_other_target?: a code, a named law, a law by its
    # date).
    ARTICLE_WORDS = /(?<![[:alnum:]])(?:art\.|artikel\p{L}*|articles?)(?![[:alnum:]])/i
    # How the document relates to something else ("Hoe verhoudt het zich tot de Camerawet?") goes beyond it, as a
    # comparison does.
    RELATION = /(?<![[:alnum:]])(?:verhoud\p{L}*|verh[äa]lt|Verh[äa]ltnis\p{L}*|relat(?:e|es|ed|ion|ions|ionship))(?![[:alnum:]])/i
    # The document's own committee or plenary, bare: with the definite article and no name or qualifier after it, in
    # each language's own way (Sol 2026-12-01 19:58:11Z: "de commissie Landbouw", "la Commission européenne" and "the
    # Committee on Agriculture" are bodies of their own). Dutch "de commissie de tekst" is an object, so "de" qualifies
    # only the French body.
    OWN_BODY = /(?<![[:alnum:]])(?:
      [Dd]e\s+(?:[Cc]ommissie|[Pp]lenaire(?:\s+[Vv]ergadering)?)(?![[:alnum:]])(?!\s+(?:voor|van|\p{Lu}))|
      [Ll]a\s+(?:[Cc]ommission|[Ss][ée]ance\s+[Pp]l[ée]ni[èe]re|[Pp]l[ée]ni[èe]re)(?![[:alnum:]])
        (?!\s+(?:des?|du|d['’]|europ\p{L}*|sp[ée]ciale|parlementaire|\p{Lu}))|
      (?:[Dd]er|[Dd]en|[Dd]em)\s+Ausschuss(?![[:alnum:]])(?!\s+(?:f[üu]r|des|der|\p{Lu}))|[Dd]ie\s+Plenarsitzung|[Dd]as\s+Plenum|
      [Tt]he\s+(?:[Cc]ommittee|[Pp]lenary)(?![[:alnum:]])(?!\s+(?:on|of|for|\p{Lu}))
    )/x
    # A vote of it, by a verb (the bare body's vote, Sol 19:58:11Z: tie the bare reference to the vote verb).
    VOTE_VERB = /(?<![[:alnum:]])(?:gestemd|stemde|stemden|aangenomen|goedgekeurd|verworpen|vot[ée]|vota|votèrent|adopt[ée]|
                adopta|rejet[ée]|rejeta|approuv[ée]|abgestimmt|stimmte|stimmten|angenommen|abgelehnt|voted|adopted|rejected|
                approved|passed)(?![[:alnum:]])/ix
    # English asks the past with "did" and the bare verb: "How did the committee vote?"
    ENGLISH_PROCEEDINGS_QUESTION = /(?<![[:alnum:]])did\s+the\s+(?:committee|plenary)\s+(?:vote|adopt|approve|pass|reject|amend)(?![[:alnum:]])/i
    # The vote of the bare committee or plenary as a noun, which names its own event without a verb: "de stemming in de
    # commissie", "le vote en commission", "die Abstimmung im Ausschuss", "the committee vote". A vote without it ("Hoe
    # verloopt een stemming in de Kamer?") is not.
    COMMITTEE_VOTE = /(?<![[:alnum:]])(?:
      (?:[Ss]temming|[Vv]ote|Abstimmung)\s+(?:in|en|im|of|in\s+the)\s+(?:(?:de|la|der|des|the)\s+)?
        (?:[Cc]ommissie|[Cc]ommission|Ausschuss|[Cc]ommittee|[Pp]lenaire(?:\s+vergadering)?|[Pp]l[ée]ni[èe]re|Plenum|[Pp]lenary)
        (?![[:alnum:]])(?!\s+(?:voor|van|des?|du|d['’]|europ\p{L}*|f[üu]r|on|of|for|\p{Lu}))|
      [Tt]he\s+(?:[Cc]ommittee|[Pp]lenary)(?:['’]s)?\s+vote(?![[:alnum:]])
    )/x
    COMPARISON = /(?<![[:alnum:]])(?:vergelijk\p{L}*|vergeleken|verschil\p{L}*|tegenover|compar\p{L}*|diff[ée]ren\p{L}*|
                  par\s+rapport\s+[àa]|vergleich\p{L}*|Unterschied\p{L}*|versus)(?![[:alnum:]])/ix

    # The sources' names as the chatbot's settings show them (chatbot/_settings_panel.html.erb).
    SOURCE_NAMES = {
      'jurisprudence' => { 'nl' => 'Rechtspraak', 'fr' => 'Jurisprudence', 'de' => 'Rechtsprechung', 'en' => 'Case law' },
      'parliamentary' => { 'nl' => 'Parlementaire voorbereidingen', 'fr' => 'Travaux préparatoires',
                           'de' => 'Parlamentarische Vorarbeiten', 'en' => 'Parliamentary work' }
    }.freeze
    # Why the document cannot be read for this question. Fixed texts, so the German answer path pairs them exactly
    # (GermanAnswerTranslation.code_built_messages).
    MESSAGES = {
      'jurisprudence' => {
        'nl' => { subject: 'U vraagt naar de beslissing die u op deze pagina bekijkt.',
                  not_selected: 'Die staat in de bron %<source>s, die voor deze vraag niet is aangevinkt. Vink %<source>s aan bij de ' \
                                'bronnen en stel uw vraag opnieuw.',
                  missing: 'Ik vind ze niet in de rechtspraak die ik kan lezen.',
                  instead: 'Ik beantwoord de vraag niet uit andere bronnen in plaats van deze beslissing.' },
        'fr' => { subject: 'Vous posez une question sur la décision que vous consultez sur cette page.',
                  not_selected: 'Elle se trouve dans la source %<source>s, qui n’est pas cochée pour cette question. Cochez ' \
                                '%<source>s parmi les sources et posez à nouveau votre question.',
                  missing: 'Je ne la trouve pas dans la jurisprudence que je peux lire.',
                  instead: 'Je ne réponds pas à la question à partir d’autres sources à la place de cette décision.' },
        'de' => { subject: 'Sie fragen nach der Entscheidung, die Sie auf dieser Seite ansehen.',
                  not_selected: 'Sie steht in der Quelle %<source>s, die für diese Frage nicht ausgewählt ist. Wählen Sie ' \
                                '%<source>s bei den Quellen aus und stellen Sie Ihre Frage erneut.',
                  missing: 'Ich finde sie nicht in der Rechtsprechung, die ich lesen kann.',
                  instead: 'Ich beantworte die Frage nicht aus anderen Quellen an Stelle dieser Entscheidung.' },
        'en' => { subject: 'You are asking about the decision you are viewing on this page.',
                  not_selected: 'It is in the %<source>s source, which is not selected for this question. Select %<source>s ' \
                                'among the sources and ask your question again.',
                  missing: 'I cannot find it in the case law I can read.',
                  instead: 'I do not answer the question from other sources in place of this decision.' }
      },
      'parliamentary' => {
        'nl' => { subject: 'U vraagt naar het parlementaire stuk dat u op deze pagina bekijkt.',
                  not_selected: 'Het staat in de bron %<source>s, die voor deze vraag niet is aangevinkt. Vink %<source>s aan ' \
                                'bij de bronnen en stel uw vraag opnieuw.',
                  missing: 'Ik vind het niet in de parlementaire stukken die ik kan lezen.',
                  instead: 'Ik beantwoord de vraag niet uit andere bronnen in plaats van dit stuk.' },
        'fr' => { subject: 'Vous posez une question sur le document parlementaire que vous consultez sur cette page.',
                  not_selected: 'Il se trouve dans la source %<source>s, qui n’est pas cochée pour cette question. Cochez ' \
                                '%<source>s parmi les sources et posez à nouveau votre question.',
                  missing: 'Je ne le trouve pas dans les documents parlementaires que je peux lire.',
                  instead: 'Je ne réponds pas à la question à partir d’autres sources à la place de ce document.' },
        'de' => { subject: 'Sie fragen nach dem parlamentarischen Dokument, das Sie auf dieser Seite ansehen.',
                  not_selected: 'Es steht in der Quelle %<source>s, die für diese Frage nicht ausgewählt ist. Wählen Sie ' \
                                '%<source>s bei den Quellen aus und stellen Sie Ihre Frage erneut.',
                  missing: 'Ich finde es nicht in den parlamentarischen Dokumenten, die ich lesen kann.',
                  instead: 'Ich beantworte die Frage nicht aus anderen Quellen an Stelle dieses Dokuments.' },
        'en' => { subject: 'You are asking about the parliamentary document you are viewing on this page.',
                  not_selected: 'It is in the %<source>s source, which is not selected for this question. Select %<source>s ' \
                                'among the sources and ask your question again.',
                  missing: 'I cannot find it in the parliamentary documents I can read.',
                  instead: 'I do not answer the question from other sources in place of this document.' }
      }
    }.freeze
    REASONS = %i[not_selected pro_only missing].freeze

    attr_reader :kind, :reference, :language

    # The page_context of an ask, or nil for anything but the accepted shapes. entitled_sources: the sources the account
    # may use through the chatbot (User#can_access_source?), nil for all (signed service traffic), for the reason an
    # answer gives when the document's source is not selected.
    def self.from_params(raw, entitled_sources: nil)
      values = raw.is_a?(Hash) ? raw.stringify_keys : nil
      return nil unless values

      kind, reference, language = values.values_at('kind', 'reference', 'language')
      return nil unless [kind, reference, language].all?(String)
      return nil unless KINDS.include?(kind) && LANGUAGES.include?(language)
      return nil unless reference.match?(kind == 'jurisprudence' ? CASE_REFERENCE : ROW_ID)

      entitled = entitled_sources.nil? || Array(entitled_sources).map(&:to_sym).include?(kind.to_sym)
      new(kind: kind, reference: reference, language: language, entitled: entitled)
    end

    # The answer for a document that cannot be read for this question, in the answer's language (nl, fr, de, en).
    def self.message(kind, reason, language)
      raise ArgumentError, "unknown reason #{reason}" unless REASONS.include?(reason)

      language = MESSAGES.fetch(kind).key?(language.to_s) ? language.to_s : 'nl'
      texts = MESSAGES.fetch(kind).fetch(language)
      cause = case reason
              when :pro_only then I18n.t("chatbot.#{kind}_paid_only", locale: language)
              when :missing then texts.fetch(:missing)
              else format(texts.fetch(:not_selected), source: SOURCE_NAMES.fetch(kind).fetch(language))
              end
      [texts.fetch(:subject), cause, texts.fetch(:instead)].join(' ')
    end

    def initialize(kind:, reference:, language:, entitled: true)
      @kind = kind
      @reference = reference
      @language = language
      @entitled = entitled
    end

    # The chatbot source that holds the document.
    def source = kind.to_sym

    def entitled? = @entitled

    def language_id = LANGUAGE_IDS.fetch(language)

    # Whether the question points at the document (the retrieval question: a follow-up carries the question it
    # continues), in the reader's own words: a pointer only inside a quotation, pasted text or a link does not count
    # (Sol 2026-12-01 02:22:23Z: "Mijn e-mail zegt: «Vat dit document samen.» Is die zin een geldige opzegging?").
    def asked_in?(question)
      prose = LanguageDetection.detection_prose(question)
      points_at_document?(prose) || proceedings_asked?(prose)
    end

    # On a parliamentary document's page, a question about its own proceedings refers to that document although it does
    # not point at it: the committee, the plenary or the vote, with the definite article, and a past tense of the
    # procedure (PAST_EVENT), as "Hoe heeft de commissie gestemd?" (Sol 2026-12-01 19:49:15Z: asked first in a fresh
    # widget with parliamentary sources off, it got unrelated law cards instead of the cue to select them). Not when it
    # names another act or decision, nor the reader's own situation; an institution alone stays a question of its own.
    def proceedings_asked?(prose)
      return false unless kind == 'parliamentary'
      return false if prose.match?(READER_SITUATION)

      own_vote = prose.match?(COMMITTEE_VOTE) || prose.match?(ENGLISH_PROCEEDINGS_QUESTION) ||
                 (prose.match?(OWN_BODY) && prose.match?(VOTE_VERB))
      return false unless own_vote

      # Another act or decision the question names keeps the page in it only in a comparison or relation, which
      # document_only? then answers from the page beside the other sources (Sol 19:57:48Z: "Hoe verhoudt de stemming in
      # de commissie zich tot de Camerawet?").
      !names_other_target?(prose) || prose.match?(RELATION) || prose.match?(COMPARISON)
    end

    # Whether the question continues a conversation about the document (follow_up?), and so does every question of the
    # chain back to one that pointed at it. history: the turn's chain (followup_history: an explicit subject change, a
    # failed or an unanswered turn breaks it).
    def continued_in?(question, history)
      return false unless follow_up?(question)

      Array(history).select { |turn| turn[:role].to_s == 'user' }.reverse_each do |turn|
        return true if asked_in?(turn[:content])
        return false unless follow_up?(turn[:content])
      end
      false
    end

    # Whether the reader asks for the gist of the document itself, and for nothing beyond it.
    def summary_request?(question)
      prose = LanguageDetection.detection_prose(question)
      points_at_document?(prose) && prose.match?(SUMMARY_REQUEST) && !prose.gsub(OWN_KIND, ' ').match?(BEYOND_DOCUMENT)
    end

    # Whether a question that asks about the document (asked_in? or continued_in?) asks about it alone: its gist, or
    # what it says or decided, with no comparison or relation, no other law, decision or source, and not the reader's
    # own situation. Only the document's own source is then searched (Sol 2026-12-01 06:43:18Z: "suppress unrelated
    # cards for a document-only question, retaining mixed sources when the user explicitly asks for a comparison").
    # A request for the gist is held to the same checks (Sol 09:48:26Z: "Vat dit verslag samen. Hoe verhoudt het zich
    # tot de Camerawet?"); it excuses only the "for me" of its own clause (GIST_FOR_ME).
    def document_only?(question)
      prose = LanguageDetection.detection_prose(question)
      return false if prose.gsub(OWN_KIND, ' ').gsub(ARTICLE_WORDS, ' ').match?(BEYOND_DOCUMENT) || prose.match?(RELATION)
      return false if names_other_target?(prose)

      !prose.gsub(GIST_FOR_ME) { |clause| clause.sub(FOR_ME, ' ') }.match?(READER_SITUATION)
    end

    def direct_summary?(question)
      summary_request?(question) && document_only?(question)
    end

    def unavailable_reason(sources, question:)
      return :pro_only unless entitled?
      return if Array(sources).map(&:to_sym).include?(source) || direct_summary?(question)

      :not_selected
    end

    private

    def points_at_document?(prose)
      return true if POINTERS.fetch(kind).match?(prose)

      # On a judgment page the same reader can call the decision “this document” in a summary request.
      kind == 'jurisprudence' && SUMMARY_REQUEST.match?(prose) &&
        /(?<![[:alnum:]])#{GENERIC_DOCUMENT}(?![[:alnum:]])/i.match?(prose) &&
        (!competing_decision?(prose) || COMPARISON.match?(prose))
    end

    # A question that asks what happened in the document or names it (PAST_EVENT, DOCUMENT_ITSELF), and does not turn to
    # another decision or act in its place. "Het arrest" beside the ECLI of another decision names that decision (Sol
    # 2026-12-01 02:40:24Z: "Vat het arrest ECLI:BE:GHCC:2020:ARR.053 samen."), unless the question compares the two.
    def follow_up?(text)
      prose = LanguageDetection.detection_prose(text)
      return !competing_decision?(prose) || prose.match?(COMPARISON) if prose.match?(DOCUMENT_ITSELF.fetch(kind))

      prose.match?(PAST_EVENT.fetch(kind)) && !names_other_target?(prose)
    end

    # Another decision than the one viewed, by its ECLI or its Constitutional Court number.
    def competing_decision?(prose)
      kind == 'jurisprudence' && (JurisprudenceSearch.named_eclis(prose) - [reference]).any?
    end

    # Another decision (by its ECLI or its Constitutional Court number) or another act the question names.
    def names_other_target?(prose)
      return true if prose.match?(OTHER_LAW)

      named = JurisprudenceSearch.named_eclis(prose)
      named -= [reference] if kind == 'jurisprudence'
      named.any?
    end
  end
end
