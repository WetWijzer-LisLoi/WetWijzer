# frozen_string_literal: true

module LegalChatbot
  # Searches case law (jurisprudence) via FAISS vector search
  # against the jurisprudence embeddings database.
  #
  # Sources: Belgian court decisions (Cass, RvS, Grondwettelijk Hof,
  # Hoven van Beroep, etc.) indexed via ECLI numbers.
  #
  # Architecture:
  #   FAISS service (port 8765) returns [case_id, similarity] pairs
  #   Source DB lookup for case metadata (court, date, text)
  class JurisprudenceSearch
    include TextProcessing

    # CHATBOT_JURISPRUDENCE_DB, deliberately NOT the JURISPRUDENCE_SOURCE_DB
    # name the website paths read: the site needs storage/jurisprudence.db
    # while this resolver needs the compact DB whose ids the FAISS index is
    # keyed on - the two id spaces differ, so one shared variable set for
    # either consumer's benefit silently made the other cite WRONG cases.
    # Default is the canonical volume path, not the retired
    # HC_Volume_104299669 symlink chain it used to depend on.
    JURISPRUDENCE_SOURCE_DB = ENV.fetch(
      'CHATBOT_JURISPRUDENCE_DB',
      '/mnt/HC_Volume_105488593/embeddings/jurisprudence_compact.db'
    )

    # Minimum similarity threshold for jurisprudence to be considered relevant
    # 0.40 allows general questions to get case mentions, 0.55 was too strict
    SIMILARITY_THRESHOLD = 0.40
    # Hydrate and validate a bounded pool BEFORE taking the answer budget.
    # Orphaned ids and unsuitable neighbours must not consume that budget.
    MAX_CANDIDATES = 200
    # A decision the question names is fetched by its own identity, before any vector hit (Sol 2026-11-23 03:45:46Z:
    # with the exact ECLI of Constitutional Court judgment 46/2019 in the question, the answer came from other
    # judgments; measured the same day, the decision was in this database all along, but nothing looked it up and
    # the vector search did not return it). Named: a Belgian ECLI, or a number/year beside the Constitutional Court's
    # name ("arrest nr. 46/2019 van het Grondwettelijk Hof", "arrêt n° 41/2009 de la Cour constitutionnelle",
    # "GwH 140/2018"), which is that court's ECLI. case_number is unique in the database, so the lookup is one index
    # search. A question that names its decision gets that decision alone: a vector neighbour beside it was read as
    # if it were the decision asked for.
    NAMED_ECLI_PATTERN = /(?<![[:alnum:]])ECLI:BE:[A-Z0-9]{2,12}:(?:19|20)\d{2}:[A-Z0-9]+(?:\.[A-Z0-9]+)*/i
    CONSTITUTIONAL_COURT_PATTERN = /(?<![[:alpha:]])(?:grondwettelijk\s+hof|cour\s+constitutionnelle|verfassungsgerichtshof|
      constitutional\s+court|arbitragehof|cour\s+d.arbitrage|GwH|C\.\s?const\.)(?![[:alpha:]])/iux
    # A Constitutional Court judgment named by its number. Sol 2026-11-23 10:08:33Z: "Wat zegt het Grondwettelijk Hof
    # over Verordening 44/2001?" names no judgment 44/2001, so a number/year counts only right after a judgment word
    # ("arrest nr. 41/2009", "arrêt n° 140/2018", "judgment 41/2009", "Entscheid Nr. 46/2019"), in a question that names
    # the Court, or right after the Court's own name or abbreviation ("GwH 41/2009", "Grondwettelijk Hof, arrest
    # 41/2009", "C.C. 140/2018").
    JUDGMENT_WORD = '(?:arrest(?:en)?|arr\.|arr[êe]ts?|judgments?|rulings?|urteil\p{L}*|entscheid\p{L}*)'
    NUMBER_MARK = '(?:(?:nrs?\.?|n[°º]s?\.?|nos?\.?)\s*)?'
    COURT_NAME = '(?:GwH|Grondwettelijk\s+Hof|Cour\s+constitutionnelle|Verfassungsgerichtshof|Constitutional\s+Court|Arbitragehof|' \
                 'Cour\s+d.arbitrage|C\.\s?C\.|C\.\s?const\.)'
    JUDGMENT_NUMBER = '(\d{1,3})/((?:19|20)\d{2})(?![\d/])'
    BY_JUDGMENT_WORD = /(?<![[:alnum:]])#{JUDGMENT_WORD}\s+#{NUMBER_MARK}#{JUDGMENT_NUMBER}/iu
    BY_COURT_NAME = /(?<![[:alnum:]])#{COURT_NAME}[,:]?\s+(?:#{JUDGMENT_WORD}\s+)?#{NUMBER_MARK}#{JUDGMENT_NUMBER}/iu
    # A consideration label in a question, "B.7" or "b.7" alike (SourcePassageExcerpt reads the same labels).
    QUESTION_LABEL = /(?<![[:alnum:].])([AaBb]\.\d{1,2}(?:\.\d{1,2}){0,3})(?![[:alnum:]]|\.\d)/
    # What may stand between a label and the decision named right after it for the label to be that decision's: "B.7
    # uit GwH 41/2009", "B.1.8 van arrest 140/2018", "B.7 de l'arrêt 41/2009", and other labels joined by "en", "et",
    # "and" or "und" ("B.1.7 en B.5.3 uit GwH 46/2019"), which references_labels takes out first.
    LABEL_TO_FOLLOWING = /\A[\s,;]*(?:(?:van|uit|in|of|de|du|des|la|le|het|the|from|aus|dem|der|im|vom|en|et|and|und|&)[\s,;]+|[ld]['’])*\z/i
    # Sol 2026-11-23 14:42:44Z: in "GwH 41/2009, B.7 en GwH 46/2019, B.5.3" the decision comes first and B.7 is
    # 41/2009's. What may stand between a decision and a label right after it for the label to be that decision's, and
    # the connecting words alone that join such a label to what follows without making it the next decision's.
    LABEL_AFTER_PRECEDING = /\A[\s,;:]*(?:(?:en|et|and|und|&|onder|sous|unter|at|r\.\s?o\.|overwegingen|overweging|consid[ée]rants?|paragraphs?|punt|point|rn\.|randnummer\p{L}*)[\s,;:]*)*\z/i
    CONJUNCTION_ONLY = /\A[\s,;]*(?:(?:en|et|and|und|&)[\s,;]+)*\z/i
    MAX_NAMED_CASES = 3
    CASE_COLUMNS = 'id, case_number, court, decision_date, summary, full_text, url, language_id'

    # Staff-specific railway employment/safety material is not a rule for
    # an office employee who happens to work during a train commute. Require
    # a positively identified railway employment relationship, not "train",
    # NMBS, a union or an ordinary employer mentioned somewhere in the text.
    RAILWAY_STAFF_SUBJECT_PATTERN = /
      \b(?:spoorwegpersoneel|spoorwegwerknemer\p{L}*|treinpersoneel|treinbesturingspersoneel|treinbestuurder\p{L}*|treinbegeleider\p{L}*|
          railway\s+(?:staff|workers?|employees?|drivers?)|train\s+(?:crew|drivers?)|
          personnel\s+ferroviaire|cheminot\p{L}*|conducteurs?\s+de\s+train|
          Bahnpersonal\p{L}*|Eisenbahnpersonal\p{L}*|Eisenbahner\p{L}*|Lokführer\p{L}*|Zugpersonal\p{L}*|Zugbegleiter\p{L}*|
          personeel.{0,100}(?:tewerkgesteld|werkzaam).{0,80}(?:Belgische\s+)?spoorwegen|
          personeel.{0,100}(?:Belgische\s+)?spoorwegen.{0,60}(?:tewerkgesteld|werkzaam)|
          (?:mobiele\s+werknemers|mobile\s+workers?|travailleurs?\s+mobiles).{0,100}(?:spoorweg\p{L}*|railway\p{L}*|ferroviaire\p{L}*)|
          personnel.{0,100}(?:employé|occupé|employe|occupe).{0,80}(?:chemins?\s+de\s+fer|SNCB)|
          (?:staff|employees?).{0,100}(?:employed|working).{0,80}(?:Belgian\s+Railways|railway\s+(?:companies|undertakings))|
          Personal.{0,100}(?:beschäftigt|angestellt).{0,80}(?:Eisenbahn|Belgischen\s+Bahnen))\b
    /ixmu
    RAILWAY_STAFF_RULE_PATTERN = /\b(?:arbeidsduur|arbeidstijd\p{L}*|werktijd\p{L}*|werkuren|rusttijd\p{L}*|arbeidsvoorwaarden|ontslag\p{L}*|opzeggingstermijn\p{L}*|veiligheid\p{L}*|working\s+(?:time|hours|conditions)|rest\s+(?:time|periods?)|dismissal|resignation|notice\s+period\p{L}*|safety|durée\s+du\s+travail|temps\s+de\s+travail|repos|conditions\s+de\s+travail|licenciement\p{L}*|démission\p{L}*|préavis|sécurité|Arbeitszeit\p{L}*|Ruhezeit\p{L}*|Arbeitsbedingungen|Kündigung\p{L}*|Sicherheit\p{L}*)\b/iu

    def self.railway_staff_rules?(text)
      text.to_s.match?(RAILWAY_STAFF_SUBJECT_PATTERN) && text.to_s.match?(RAILWAY_STAFF_RULE_PATTERN)
    end

    INCOME_TAX_SUBJECT_PATTERN = /\b(?:inkomstenbelasting\p{L}*|personenbelasting\p{L}*|imp[oô]ts?\s+(?:sur\s+les?\s+revenus?|des?\s+personnes\s+physiques)|income\s+tax\p{L}*|Einkommensteuer\p{L}*)\b/iu
    DIRECT_TAX_SOURCE_PATTERN = /\b(?:directe\s+belastingen|imp[oô]ts?\s+directs?|direct\s+taxes?|direkte\s+Steuern)\b/iu
    INCOME_SOURCE_PATTERN = /\b(?:inkomsten|revenus?|income|Einkünfte\p{L}*|Einkommen)\b/iu
    TAX_ARREARS_PROCEDURE_PATTERN = /\b(?:nalatigheidsinterest\p{L}*|nalatigheidsintrest\p{L}*|verwijlint\p{L}*|kwijtschelding\p{L}*|belastingschuld\p{L}*|belastingachterstand\p{L}*|int[ée]r[êe]ts?\s+de\s+retard|remise\s+(?:des?\s+)?(?:int[ée]r[êe]ts?|imp[oô]ts?|majorations)|late[\s-]+(?:payment\s+)?interest|tax\s+arrears|interest\s+waiver|waiver\s+of\s+(?:tax|interest)|Verzugszinsen|Säumniszuschlag\p{L}*|Steuererlass|Erlass\s+(?:der?\s+)?(?:Steuer\p{L}*|Zinsen))\b/iu
    MARITAL_PROPERTY_SUBJECT_PATTERN = /\b(?:huwelijksgemeenschap\p{L}*|huwelijksvermogen\p{L}*|huwelijksvermogensstelsel\p{L}*|huwelijkscontract\p{L}*|huwelijksovereenkomst\p{L}*|gemeenschap\s+van\s+(?:goederen|vermogen)|r[ée]gime\s+matrimonial|communaut[ée]\s+(?:matrimoniale|de\s+biens)|contrat\s+de\s+mariage|marital\s+(?:community|property|regime)|community\s+(?:property|of\s+property)|marriage\s+(?:contract|agreement)|Gütergemeinschaft\p{L}*|Güterstand\p{L}*|Ehevertrag\p{L}*)\b/iu
    SURVIVING_SPOUSE_SUBJECT_PATTERN = /\b(?:(?:langstlevende|overlevende)\s+(?:echtgeno(?:ot|te)\p{L}*|huwelijkspartner\p{L}*)|conjoint\p{L}*\s+survivant\p{L}*|[ée]pou[xs]\p{L}*\s+survivant\p{L}*|surviving\s+(?:spouse|husband|wife)|überlebend\p{L}*\s+(?:Ehegatte\p{L}*|Ehepartner\p{L}*))\b/iu
    UNEQUAL_MARITAL_PARTITION_PATTERN = /\b(?:beding\s+van\s+ongelijke\s+verdeling|ongelijk\p{L}*\s+(?:verdeling|toebedeling)|verblijvingsbeding\p{L}*|clause\s+de\s+partage\s+in[ée]gal|partage\s+in[ée]gal|unequal\s+(?:partition|division|distribution)|Ungleich\p{L}*\s+(?:Teilung|Aufteilung)|ungleiche\s+Verteilung)\b/iu
    RECEIVABLE_SUBJECT_PATTERN = /\b(?:schuldvordering\p{L}*|cr[ée]ances?|receivables?|debt\s+claims?|Forderung\p{L}*)\b/iu
    RECEIVABLE_VALUATION_PATTERN = /\b(?:verkoopwaarde|nominaal\s+bedrag|nominale\s+waarde|waard(?:eer|er)\p{L}*|gewaard\p{L}*|waardevermindering\p{L}*|taxatie\p{L}*|valeur\s+(?:v[ée]nale|nominale)|[ée]valu\p{L}*|d[ée]pr[ée]ciation\p{L}*|valuation\p{L}*|valuing|nominal\s+(?:value|amount)|market\s+value|depreciation|Bewert\p{L}*|Nennwert\p{L}*|Verkehrswert\p{L}*|Wertminderung\p{L}*)\b/iu
    RECEIVABLE_VALUATION_QUERY_PATTERN = Regexp.union(
      RECEIVABLE_VALUATION_PATTERN,
      /\A(?=.*#{RECEIVABLE_SUBJECT_PATTERN.source})(?=.*\b(?:waarde|value|valeur|Wert)\b).*\z/imxu
    ).freeze
    DEBTOR_INSOLVENCY_PATTERN = /\b(?:onvermogen|onvermogend\p{L}*|insolv\p{L}*|faill\p{L}*|bankrupt\p{L}*|unable\s+to\s+pay|Zahlungsunf[äa]higkeit|zahlungsunf[äa]hig\p{L}*)\b/iu
    RECEIVABLE_DISPUTE_PATTERN = Regexp.union(
      DEBTOR_INSOLVENCY_PATTERN,
      /\b(?:hoger\s+beroep|vonnis\p{L}*|gerechtelijk\p{L}*|invorder\p{L}*|jugement\p{L}*|recouvrement|appel|judgments?|court\s+(?:order|ruling|debt)|recovery|collection|Urteil\p{L}*|gerichtlich\p{L}*|Berufung|Beitreibung)\b/iu
    ).freeze
    JUDGMENT_DEBT_QUERY_PATTERN = /\b(?:schuld\p{L}*|cr[ée]ances?|receivables?|debt\p{L}*|Forderung\p{L}*)\b.{0,100}\b(?:vonnis\p{L}*|gerechtelijk\p{L}*|jugement\p{L}*|judgments?|court|Urteil\p{L}*|gerichtlich\p{L}*)\b|\b(?:vonnis\p{L}*|gerechtelijk\p{L}*|jugement\p{L}*|judgments?|court|Urteil\p{L}*|gerichtlich\p{L}*)\b.{0,100}\b(?:schuld\p{L}*|cr[ée]ances?|receivables?|debt\p{L}*|Forderung\p{L}*)\b/imu

    # A deceased litigant or an estate paying costs does not turn an ordinary
    # income-tax document into inheritance-tax evidence. Likewise, a
    # wife receiving a foreign cousin's money is not the deceased's spouse.
    # These are positive specialist families, not a whitelist of tax cases.
    def self.foreign_succession_source_relevant?(text, question, source_subject: nil)
      return true unless question.to_s.match?(LegislationSearch::FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN)

      # Prefer the title/summary subject: an incidental income-tax citation
      # in an inheritance-tax judgment does not identify its main subject.
      subject = source_subject.presence || text
      arrears = text.match?(TAX_ARREARS_PROCEDURE_PATTERN)
      income_tax = subject.match?(INCOME_TAX_SUBJECT_PATTERN) ||
                   (text.match?(DIRECT_TAX_SOURCE_PATTERN) && text.match?(INCOME_SOURCE_PATTERN) && arrears)
      if income_tax && !question.match?(INCOME_TAX_SUBJECT_PATTERN) &&
         !(arrears && question.match?(TAX_ARREARS_PROCEDURE_PATTERN))
        return false
      end

      disputed_receivable_valuation = text.match?(RECEIVABLE_SUBJECT_PATTERN) &&
                                      text.match?(RECEIVABLE_VALUATION_PATTERN) && text.match?(RECEIVABLE_DISPUTE_PATTERN)
      if disputed_receivable_valuation &&
         !question.match?(RECEIVABLE_VALUATION_QUERY_PATTERN) && !question.match?(DEBTOR_INSOLVENCY_PATTERN) &&
         !question.match?(JUDGMENT_DEBT_QUERY_PATTERN)
        return false
      end

      marital_partition = text.match?(UNEQUAL_MARITAL_PARTITION_PATTERN) &&
                          (text.match?(MARITAL_PROPERTY_SUBJECT_PATTERN) || text.match?(SURVIVING_SPOUSE_SUBJECT_PATTERN))
      spouse_fiscal_estate = text.match?(SURVIVING_SPOUSE_SUBJECT_PATTERN) &&
                             text.match?(LegislationSearch::FOREIGN_SUCCESSION_TAX_SUBJECT_PATTERN)
      if (marital_partition || spouse_fiscal_estate) &&
         !question.match?(MARITAL_PROPERTY_SUBJECT_PATTERN) && !question.match?(SURVIVING_SPOUSE_SUBJECT_PATTERN)
        return false
      end

      true
    end

    COURT_NAME_MAP = {
      'CASS' => 'Hof van Cassatie', 'RVSCE' => 'Raad van State',
      'RvS' => 'Raad van State', 'GHCC' => 'Grondwettelijk Hof',
      'CABRL' => 'Hof van Beroep Brussel', 'CALIE' => 'Hof van Beroep Luik',
      'CAMON' => 'Hof van Beroep Bergen', 'AHANT' => 'Hof van Beroep Antwerpen',
      'AHGNT' => 'Hof van Beroep Gent', 'CTBRL' => 'Arbeidsrechtbank Brussel',
      'HBANT' => 'Handelsrechtbank Antwerpen', 'HBGNT' => 'Handelsrechtbank Gent',
      'HBBRL' => 'Handelsrechtbank Brussel',
      'COHSAV' => 'Commissie voor de Bescherming van de Persoonlijke Levenssfeer'
    }.freeze

    def initialize(embedding_service:, language: 'nl')
      @language = language
      @language_id = %w[fr de].include?(language) ? 2 : 1
      @embedding_service = embedding_service
      @jurisprudence_source_db = nil
    end

    # nil after a search the FAISS service answered, 'semantic_unavailable'
    # when it did not. Read by the fan-out right after #search returns.
    attr_reader :retrieval_degradation

    # The ECLIs the last question named that this database does not hold: such a decision is missing from the index,
    # which is another thing than a held decision whose passage was not chosen.
    attr_reader :missing_references

    # The ECLIs a question names, in upper case as the database stores them, in the order the question names them.
    def self.named_eclis(question) = named_references(question).map(&:first)

    # [[ecli, labels], ...]: the decisions a question names, in its order, each with the consideration labels that are
    # its own (Sol 2026-11-23 10:08:33Z: "Vergelijk B.7 uit GwH 41/2009 met B.1.8 uit ECLI:BE:GHCC:2018:ARR.140" asks
    # B.7 of the one and B.1.8 of the other). With one decision named, every label is its own.
    def self.named_references(question)
      text = question.to_s
      found = text.to_enum(:scan, NAMED_ECLI_PATTERN).map { [Regexp.last_match.begin(0), Regexp.last_match.end(0), Regexp.last_match[0].upcase] }
      court_named = text.match?(CONSTITUTIONAL_COURT_PATTERN)
      [BY_COURT_NAME, (BY_JUDGMENT_WORD if court_named)].compact.each do |pattern|
        text.to_enum(:scan, pattern).each do
          match = Regexp.last_match
          ecli = format('ECLI:BE:GHCC:%<year>s:ARR.%<number>03d', year: match[2], number: match[1].to_i)
          found << [match.begin(0), match.end(0), ecli]
        end
      end
      references = found.sort_by(&:first).uniq(&:last).first(MAX_NAMED_CASES)
      labels = references_labels(text, references)
      references.each_with_index.map { |(_start, _finish, ecli), index| [ecli, labels.fetch(index)] }
    end

    # Each label goes to the decision named right after it when only connecting words and other labels stand between
    # them, else to the decision named last before it, else to the first one named. Sol 2026-11-23 11:08:38Z: in
    # "Vergelijk B.7 uit GwH 41/2009 met B.1.7 en B.5.3 uit GwH 46/2019" both B.1.7 and B.5.3 are 46/2019's. Sol
    # 2026-11-23 14:42:44Z: a label that follows its decision ("GwH 41/2009, B.7") stays that decision's when only a
    # connecting word leads on to the next label or decision ("GwH 41/2009, B.7 en GwH 46/2019, B.5.3").
    def self.references_labels(text, references)
      labels = references.map { [] }
      return labels if references.empty?

      starts = text.to_enum(:scan, QUESTION_LABEL).map { Regexp.last_match.begin(0) }
      text.to_enum(:scan, QUESTION_LABEL).each do
        match = Regexp.last_match
        label = match[1].sub(/\A[ab]/, &:upcase)
        following = references.index { |start, _finish, _ecli| start >= match.end(0) }
        preceding = references.rindex { |_start, finish, _ecli| finish <= match.begin(0) }
        gap = following && text[match.end(0)...references[following].first].gsub(QUESTION_LABEL, ' ')
        before = preceding && text[references[preceding][1]...match.begin(0)].gsub(QUESTION_LABEL, ' ')
        upcoming = [starts.find { |start| start >= match.end(0) }, following && references[following].first].compact.min
        index = if before&.match?(LABEL_AFTER_PRECEDING) && text[match.end(0)...(upcoming || text.length)].match?(CONJUNCTION_ONLY)
                  preceding
                elsif gap&.match?(LABEL_TO_FOLLOWING)
                  following
                else
                  preceding || 0
                end
        labels[index] << label unless labels[index].include?(label)
      end
      labels
    end

    # Find similar jurisprudence cases using FAISS vector search
    # viewed: the judgment the reader asks about from its page (ViewedDocument, read by viewed_case_for). It comes first,
    # as a decision the question names: with the decisions the question also names, without vector neighbours (Sol
    # 2026-11-30 04:01:06Z).
    def search(question_embedding, limit: 5, question: nil, viewed: nil)
      # Reset first: one service instance can serve more than one ask.
      @retrieval_degradation = nil
      @missing_references = []
      limit = limit.to_i.clamp(0, MAX_CANDIDATES)
      return [] if limit.zero?

      source_db = jurisprudence_source_db
      named = named_cases(question, source_db)
      named = [viewed, *named].uniq { |row| row[:case_number] } if viewed
      return JurisprudenceEligibility.eligible_cases(named).first(limit) if named.any?

      # FAISS service (fast path) - request more to filter by threshold
      candidate_limit = [limit * 8, 32].max.clamp(1, MAX_CANDIDATES)
      top_cases = search_faiss(question_embedding, candidate_limit)
      # nil is "the service did not answer", which the [] below would make
      # indistinguishable from "no case is close enough". The 30 s read equals
      # the fan-out deadline, so a cold index surfaces there as a timeout; this
      # catches the fast failures (connection refused during a unit restart or
      # its warm-up scan, HTTP 5xx).
      @retrieval_degradation = 'semantic_unavailable' if top_cases.nil?
      top_cases ||= [] # FAISS unavailable - return empty rather than degraded random results

      # Keep rank order, but do not truncate before DB hydration/relevance.
      top_cases = top_cases.first(candidate_limit).select { |_, sim| sim.to_f >= SIMILARITY_THRESHOLD }
                           .uniq { |case_id, _| case_id.to_s }
      Rails.logger.info("Jurisprudence: #{top_cases.length} cases above threshold #{SIMILARITY_THRESHOLD}")

      # Fetch case details
      selected = []
      top_cases.each do |case_id, similarity|
        case_data = source_db.execute("SELECT #{CASE_COLUMNS} FROM cases WHERE id = ?", [case_id]).first

        next unless case_data
        next if JurisprudenceEligibility.excluded?(case_data[1])

        candidate = case_candidate(case_data, similarity)
        begin
          next unless secondary_source_relevant?(candidate, question)
        rescue Regexp::TimeoutError
          # An unclassifiable source is not relevant by default. Keep healthy
          # neighbours, but report the incomplete validation so the response
          # pipeline still displays its degradation/refund signal.
          @retrieval_degradation ||= 'source_validation_unavailable'
          Rails.logger.warn('[Jurisprudence relevance] candidate skipped: Regexp::TimeoutError')
          next
        end

        selected << candidate
        break if selected.length >= limit
      end
      selected
    end

    # The corpus contains opinions and administrative decisions as well as
    # judgments. Preserve that distinction without inferring a judgment from
    # a free-text court name (or inventing an effective date from its date).
    def self.source_metadata(case_number:, court: nil)
      number = case_number.to_s
      kind = if AdvisoryOpinions.advisory?(number)
               'legislative_opinion'
             elsif number.match?(/:AVIS[.:]/i)
               'advisory_opinion'
             elsif number.match?(/:(?:ARR|JUG)[.:]/i)
               'judgment'
             elsif number.match?(/:ORD[.:]/i)
               'order'
             elsif number.match?(/:DEC[.:]/i)
               'decision'
             end
      { source_kind: 'jurisprudence', judicial_kind: kind,
        authority_kind: kind&.end_with?('opinion') ? 'advisory' : 'case_law_collection',
        authority: court, jurisdiction: 'BE' }
    end

    # Build jurisprudence context from external DB results
    def build_context(cases, question: nil, max_chars: 2000)
      JurisprudenceEligibility.eligible_cases(cases).map.with_index do |c, index|
        lang_label = { 1 => 'NL', 2 => 'FR', 3 => 'DE' }[c[:language_id].to_i] || 'unknown'
        text = SourcePassageExcerpt.excerpt(c[:full_text], question, max_chars: max_chars, summary: c[:summary],
                                                                     court: c[:court], labels: c[:considerations])
        metadata = self.class.source_metadata(case_number: c[:case_number], court: c[:court])
        kind_notice = "Source kind: #{metadata[:judicial_kind] || 'unclassified case-law collection record'}"
        kind_notice += '; advice, not a judgment or binding legislation.' if metadata[:authority_kind] == 'advisory'

        if AdvisoryOpinions.advisory?(c[:case_number])
          header = AdvisoryOpinions.context_header(c[:case_number], c[:court], @language)
          <<~CONTEXT
            [Bron #{index + 1} - #{AdvisoryOpinions.source_label(@language)} (#{lang_label})]
            #{header.join("\n")}
            Datum: #{c[:decision_date]}
            #{kind_notice}

            #{text}
          CONTEXT
        else
          source_label = if metadata[:authority_kind] == 'advisory'
                           { 'fr' => 'AVIS CONSULTATIF', 'en' => 'ADVISORY OPINION', 'de' => 'GUTACHTEN' }.fetch(@language, 'ADVIES')
                         else
                           @language == 'fr' ? 'JURISPRUDENCE' : 'RECHTSPRAAK'
                         end
          <<~CONTEXT
            [Bron #{index + 1} - #{source_label} (#{lang_label})]
            ECLI: #{c[:case_number]}
            Hof: #{c[:court]}
            Datum: #{c[:decision_date]}
            #{kind_notice}

            #{text}
          CONTEXT
        end
      end.join("\n---\n")
    end

    # Format jurisprudence sources from external DB results
    def format_sources(cases)
      JurisprudenceEligibility.eligible_cases(cases).map do |c|
        # Build WetWijzer URL using ECLI case_number, fallback to JuPortal URL if available
        wetwijzer_url = c[:case_number] ? "https://wetwijzer.be#{self.class.page_path(c[:case_number], c[:page_language_id])}" : nil
        juportal_url = c[:url].presence

        # Extract court code from ECLI and map to readable name
        court_name = c[:court]
        if court_name.nil? || court_name == 'Unknown'
          ecli = c[:case_number].to_s
          if ecli.start_with?('ECLI:BE:')
            court_code = ecli.split(':')[2]
            court_name = COURT_NAME_MAP[court_code] || court_code
          elsif ecli.start_with?('RvS-')
            court_name = 'Raad van State'
          end
        end

        {
          type: self.class.source_metadata(case_number: c[:case_number])[:authority_kind] == 'advisory' ? 'ADVIES' : 'RECHTSPRAAK',
          ecli: c[:case_number],
          court: court_name,
          date: c[:decision_date],
          url: wetwijzer_url || juportal_url,
          language: { 1 => 'NL', 2 => 'FR', 3 => 'DE' }[c[:language_id].to_i],
          relevance: c[:similarity]&.round(2)
        }.merge(self.class.source_metadata(case_number: c[:case_number], court: court_name))
      end
    end

    # The judgment of the page the reader asks from, as that page shows it (JurisprudenceController#set_case and
    # #apply_requested_language), read in the site's case-law database the page reads, not in this compact one: the
    # stored row by its key, its pseudonymised text before the full text; for another language than the stored text's,
    # the published document of that language when the case has one, with its own summary or none, and that language
    # as page_language_id, so its card and its links open that version (Sol 2026-12-01 02:22:23Z). In the shape of a
    # decision the question names. nil when the database does not hold the key.
    def viewed_case_for(viewed, db: nil, include_text: true)
      return nil if JurisprudenceEligibility.excluded?(viewed.reference)

      own = db.nil?
      db ||= SQLite3::Database.new(self.class.site_cases_db_path, readonly: true)
      db.busy_timeout = 3000
      columns = db.execute('PRAGMA table_info(cases)').map { |column| column[1] }
      text = columns.include?('pseudonymized_text') ? 'COALESCE(pseudonymized_text, full_text)' : 'full_text'
      # The chat-launch banner needs only the public identity, including through sign-in and 2FA.
      fields = include_text ? "summary, #{text}" : 'NULL, NULL'
      row = db.execute("SELECT id, case_number, court, decision_date, #{fields}, url, language_id FROM cases " \
                       'WHERE case_number = ? LIMIT 1', [viewed.reference]).first
      return nil unless row

      stored_language_id = row[7].to_i
      row = shown_language_row(db, row, viewed.language_id, include_text: include_text)
      # The browser sends the language actually displayed, including on a page that fell back
      # to its primary text. A stale request for an unavailable translation identifies no such text.
      return nil unless row[7].to_i == viewed.language_id

      candidate = case_candidate(row, 1.0).merge(explicit_reference: true, viewed_document: true)
      candidate[:page_language_id] = row[7] unless row[7].to_i == stored_language_id
      candidate
    ensure
      db&.close if own
    end

    def self.site_cases_db_path
      ENV.fetch('JURISPRUDENCE_SOURCE_DB') { Rails.root.join('storage', 'jurisprudence.db').to_s }
    end

    # The page of a decision; for a version in another language than its stored text, that version's page.
    def self.page_path(case_number, page_language_id = nil)
      path = "/jurisprudence/#{case_number}"
      page_language_id ? "#{path}?language_id=#{page_language_id.to_i}" : path
    end

    private

    # Call FAISS service for fast similarity search
    def search_faiss(question_embedding, limit)
      require 'net/http'
      require 'json'

      faiss_url = ENV.fetch('FAISS_SERVICE_URL', 'http://127.0.0.1:8765')
      uri = URI("#{faiss_url}/search")

      request = Net::HTTP::Post.new(uri, 'Content-Type' => 'application/json')
      request.body = { embedding: question_embedding, limit: limit }.to_json

      response = Net::HTTP.start(uri.hostname, uri.port, open_timeout: 5, read_timeout: 30) do |http|
        http.request(request)
      end

      if response.is_a?(Net::HTTPSuccess)
        data = JSON.parse(response.body)
        Rails.logger.info("FAISS search completed in #{data['search_time_ms']&.round(1)}ms")

        # Convert to [case_id, similarity] format
        # FAISS service returns 'id' (not 'case_id') - maps to cases.id in source DB
        data['results'].map { |r| [r['id'], r['similarity']] }
      else
        Rails.logger.error("FAISS service error: #{response.code} #{response.message}")
        nil
      end
    rescue StandardError => e
      # Class only: a JSON::ParserError message can echo response-body text.
      # A warning, like its parliamentary and regional siblings: at debug a
      # failed semantic search is invisible in production.
      Rails.logger.warn("[Jurisprudence FAISS] unavailable: #{e.class}")
      nil
    end

    def jurisprudence_source_db
      @jurisprudence_source_db ||= SQLite3::Database.new(JURISPRUDENCE_SOURCE_DB)
    end

    # The decisions the question names, each by its ECLI, in the order it names them, each with the consideration
    # labels that are its own (considerations: SourcePassageExcerpt gives those whole); the ones the database does not
    # hold go to @missing_references. A named decision is the question's own choice: no similarity threshold and no
    # topic gate applies to it.
    def named_cases(question, source_db)
      self.class.named_references(question).filter_map do |ecli, labels|
        case_data = source_db.execute("SELECT #{CASE_COLUMNS} FROM cases WHERE case_number = ? LIMIT 1", [ecli]).first
        next case_candidate(case_data, 1.0).merge(explicit_reference: true, considerations: labels) if case_data

        @missing_references << ecli
        nil
      end
    end

    # The row with the text of the language the page shows: the published document of that language when it is not the
    # stored text's and the case has one; an advisory opinion's other language is a row of its own, reached by its own key.
    def shown_language_row(db, row, language_id, include_text: true)
      return row if language_id == row[7].to_i || JurisprudenceController::ADVISORY_KEY.match?(row[1].to_s)

      columns = db.execute('PRAGMA table_info(case_documents)').map { |column| column[1] }
      return row unless (JurisprudenceController::CASE_DOCUMENT_REQUIRED - columns).empty?

      summary = include_text && columns.include?('summary') ? 'summary' : 'NULL'
      url = columns.include?('url') ? 'url' : 'NULL'
      text = include_text ? 'full_text' : 'NULL'
      document = db.execute(
        "SELECT #{text}, #{summary}, #{url} FROM case_documents WHERE case_number = ? AND language_id = ? " \
        "AND status = ? AND #{JurisprudenceController::CASE_DOCUMENT_HAS_TEXT} LIMIT 1",
        [row[1], language_id, JurisprudenceController::CASE_DOCUMENT_PUBLIC_STATUS]
      ).first
      return row unless document

      [row[0], row[1], row[2], row[3], document[1].presence, document[0], document[2], language_id]
    end

    # A row of the cases table (CASE_COLUMNS) as the candidate the chatbot works with.
    def case_candidate(case_data, similarity)
      {
        id: case_data[0],
        case_number: case_data[1],
        court: case_data[2],
        decision_date: case_data[3],
        summary: case_data[4],
        full_text: case_data[5],
        url: case_data[6],
        language_id: case_data[7],
        source_language: { 1 => 'nl', 2 => 'fr', 3 => 'de' }[case_data[7].to_i],
        similarity: similarity
      }.merge(self.class.source_metadata(case_number: case_data[1], court: case_data[2]))
    end

    # Case-law neighbours can be useful analogies, but should still concern
    # the legal relationship in the question. This rejects a semantically
    # nearby case that only shares a product/repair word before it is included
    # in the prompt or displayed as a source. It deliberately leaves ordinary
    # questions fail-open and preserves an explicitly requested ECLI.
    def secondary_source_relevant?(case_record, question)
      return true if question.blank? || explicit_reference?(case_record, question)

      return false unless MunicipalSanctionsSourceScope.source_relevant?(case_record, question: question)
      return false unless VehicleHeadlightGlareSourceScope.source_relevant?(case_record, question)
      return false unless CommercialWebsiteIntent.secondary_source_relevant?(case_record, question)
      return false unless PlatformModerationSourceScope.source_relevant?(case_record, question)
      return false unless MarketplaceCivilClaimIntent.secondary_source_relevant?(case_record, question)

      text = [case_record[:summary], case_record[:full_text], case_record[:case_number], case_record[:court]].compact.join("\n")
      # "Raad voor Vergunningsbetwistingen?" showed 1998 Council of State rulings, from before the council
      # existed (Sol 2026-11-20 10:13:42Z, #2065): a case-law card must name the council.
      return false if question.match?(LegislationSearch::PERMIT_COUNCIL_PATTERN) && !text.match?(LegislationSearch::PERMIT_COUNCIL_PATTERN)
      return false unless self.class.foreign_succession_source_relevant?(text, question, source_subject: case_record[:summary])

      if question.match?(LegislationSearch::OFFICE_COMMUTE_WORK_PATTERN)
        # PDF soft-wrap normalization is only relevant to this occupational
        # classifier. Never regex-scan an unrelated complete judgment (e.g.
        # GDPR) merely to discover the question is outside that scope.
        occupational_text = [case_record[:summary], case_record[:full_text]].map do |source_part|
          LegislationSearch.normalize_occupational_source_layout(source_part)
        end.join("\n")
        return false unless LegislationSearch.office_commute_specialist_source_relevant?(
          occupational_text, question, source_subject: case_record[:summary]
        )
        return false if self.class.railway_staff_rules?(text)
      end
      return text.match?(consumer_remedy_evidence_pattern) if consumer_repair_damage_question?(question)

      return true unless residential_tenancy_question?(question)

      text.match?(residential_tenancy_evidence_pattern)
    end

    def explicit_reference?(case_record, question)
      case_number = case_record[:case_number].to_s
      return true if case_number.present? && question.to_s.downcase.include?(case_number.downcase)
      return false unless AdvisoryOpinions.advisory?(case_number)

      # Readers normally name an opinion as "advies 78.678/16", not by the
      # corpus's RVSADV language key. An unrelated amount is not a reference.
      number = Regexp.escape(AdvisoryOpinions.number(case_number))
      question.to_s.match?(%r{\b(?:advies|avis|advice|opinion|Gutachten|Stellungnahme)\s*(?:(?:nr\.?|no\.?|n[°º])\s*)?#{number}(?:/\d+)?(?![\d.])}iu)
    end

    def consumer_repair_damage_question?(question)
      question.match?(LegalChatbot::LegislationSearch::CONSUMER_GOODS_WARRANTY_PATTERN) ||
        (question.match?(LegalChatbot::LegislationSearch::CONSUMER_GOODS_DISPUTE_PATTERN) &&
          (question.match?(LegalChatbot::LegislationSearch::REPAIR_NEW_DAMAGE_RELATION_PATTERN) ||
            question.match?(/(?:garantie|warrant\w*|conform(?:iteit|ity|ité)?|gewährleistung)/i)))
    end

    def residential_tenancy_question?(question)
      question.match?(LegalChatbot::LegislationSearch::REGIONAL_HOUSING_SUBJECT_PATTERN)
    end

    def consumer_remedy_evidence_pattern
      /\b(?:garantie|warrant\w*|conform(?:iteit|ity|ité)?|aansprak\w*|responsab\w*|liabilit\w*|schade|damage\w*|vergoeding\w*|compensat\w*|indemni[st]\w*|refund\w*|terugbetal\w*|rembours\w*|vervang\w*|replacement\w*|remplace\w*|ontbind\w*|résili\w*|prijsverminder\w*|reduction\s+du\s+prix)\b/i
    end

    def residential_tenancy_evidence_pattern
      /\b(?:woninghuur|huurcontract|huurovereenkomst|huurder|verhuurder|huurprijs|huurwaarborg|huur|lease|tenan\w*|landlord|rent\w*|rental|bail(?:leur)?|locataire|logement|habitation|residential|miet\w*|wohnung)\b/i
    end
  end
end
