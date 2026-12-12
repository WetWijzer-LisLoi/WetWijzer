# frozen_string_literal: true

module LegalChatbot
  # Handles legal reference data loading, section matching,
  # and imperative fact extraction for LLM context injection.
  #
  # Belgian facts are sourced from the DB via LegalFactProvider. Narrow EU
  # topics may use sealed excerpts of the official EUR-Lex text when that
  # legislation is absent from the Belgian corpus.
  class ReferenceSheets
    # Maps question keywords to topic keys for lookup.
    # Topic keys match FACT_SOURCES in LegalFactProvider.
    SECTION_KEYWORD_MAP = {
      'proeftijd' => ['proeftijd', 'proefperiode', 'proefbeding', "période d'essai", 'trial period', 'probation'],
      'carensdag' => ['carensdag', 'jour de carence'],
      'eenheidsstatuut' => ['eenheidsstatuut', 'arbeider', 'bediende', 'statut unique', 'ouvrier', 'employé'],
      'bv_kapitaal' => ['bv', 'besloten vennootschap', 'srl', 'société à responsabilité', 'kapitaal', 'capital'],
      'puntensysteem' => ['puntensysteem', 'puntenrijbewijs', 'points system', 'permis à points'],
      'erfrecht' => %w[erfrecht erfenis reserve nalatenschap succession héritage erben erbrecht],
      'feestdagen' => ['feestdag', 'feestdagen', 'jours fériés', 'public holiday', 'feiertag'],
      # Compounds listed explicitly: the word-boundary matcher cannot see
      # 'boete' inside 'snelheidsboete'. Safe to broaden because the
      # contextually_applicable? gate limits this pack to criminal context.
      'opdeciemen' => %w[opdeciemen décimes geldboete amende boete snelheidsboete verkeersboete],
      'vakantiedagen' => ['vakantie', 'vakantiedagen', 'jaarlijkse vakantie', 'congé', 'vacances', 'verlof', 'urlaub'],
      'arbeidsduur' => ['arbeidsduur', 'werkweek', '38 uur', 'arbeidsuren', 'durée du travail', 'heures de travail'],
      'klein_verlet' => ['klein verlet', 'kort verzuim', 'huwelijk verlof', 'overlijden verlof', 'congé de circonstance', 'rouwverlof'],
      'moederschapsverlof' => ['moederschapsverlof', 'zwangerschapsverlof', 'congé de maternité', 'maternity', 'moederschap', 'bevalling'],
      'vaderschapsverlof' => ['vaderschapsverlof', 'geboorteverlof', 'congé de paternité', 'congé de naissance', 'paternity', 'geboorte vader'],
      'ouderschapsverlof' => ['ouderschapsverlof', 'congé parental', 'parental leave'],
      'opzegtermijn' => ['opzegtermijn', 'opzeg', 'préavis', 'notice period', 'kündigung', 'ontslagen', 'ontslag'],
      'leefloon' => ['leefloon', 'ocmw', 'cpas', "revenu d'intégration", 'sociaal tarief'],
      'minimumloon' => ['minimumloon', 'ggmmi', 'salaire minimum', 'minimum wage', 'mindestlohn'],
      'werkloosheid' => %w[werkloosheid werkloosheidsuitkering chômage unemployment arbeitslosigkeit rva onem],
      'ziekte_uitkering' => ['ziekte-uitkering', 'ziekteverlof', 'arbeidsongeschikt', 'gewaarborgd loon', 'indemnité maladie', 'mutualiteit'],
      'pensioenleeftijd' => %w[pensioenleeftijd pension pensionering retraite retirement rente],
      'vervroegd_pensioen' => ['vervroegd pensioen', 'prepensie', 'retraite anticipée', 'early retirement'],
      'minimumpensioen' => ['minimumpensioen', 'pension minimum', 'minimum pension'],
      # Family benefits are regionalized. Do not inject the obsolete federal
      # employee scheme without knowing the user's region; regional retrieval
      # supplies the applicable Groeipakket/Walloon/Brussels rules instead.
      'bijzondere_bijdrage' => ['bijzondere bijdrage', 'cotisation spéciale'],
      # 'tarief' was removed: it is the generic Dutch word for any rate, and it
      # injected income-tax brackets into btw-tarief questions with override
      # authority (2026-07-29 spot check, wrong-pack family).
      'belastingschijven' => ['belastingschijven', 'personenbelasting', 'impôt des personnes', 'tax brackets', 'einkommensteuer'],
      'btw' => %w[btw tva vat mehrwertsteuer],
      'vennootschapsbelasting' => ['vennootschapsbelasting', 'isoc', 'corporate tax', 'körperschaftsteuer'],
      'roerende_voorheffing' => ['roerende voorheffing', 'dividenden', 'précompte mobilier', 'withholding tax', 'vvprbis'],
      'pensioensparen' => ['pensioensparen', 'épargne-pension', 'pension savings'],
      # keyword_pattern takes a plural ending only at the end: the French plural ("Les chèques-repas sont-ils imposables ?")
      # missed the pack and its art. 19bis until 10 December 2026, and the statute's own term is titre-repas.
      'maaltijdcheques' => ['maaltijdcheque', 'chèque-repas', 'chèques-repas', 'titre-repas', 'titres-repas', 'meal voucher'],
      'aandelenopties' => ['warrant', 'aandelenoptie', 'stock option', 'option sur actions', 'options sur actions',
                           'inschrijvingsrecht', 'droit de souscription', 'droits de souscription', 'aktienoption'],
      # The employer's contribution to commuting (contextually_applicable? keeps tax questions and other costs out).
      'woonwerk_openbaar_vervoer' => ['verplaatsingskosten', 'verplaatsingsvergoeding', 'vervoerkosten', 'vervoerskosten',
                                      'woon-werkverkeer', 'woon-werkvergoeding', 'treinabonnement', 'frais de déplacement',
                                      'frais de transport', 'domicile-travail', 'abonnement de train', 'commuting',
                                      'fahrtkosten', 'arbeitsweg'],
      'woonwerk_fiets' => ['fietsvergoeding', 'kilometervergoeding', 'verplaatsingskosten', 'verplaatsingsvergoeding',
                           'woon-werkverkeer', 'woon-werkvergoeding', 'indemnité vélo', 'indemnité kilométrique',
                           'frais de déplacement', 'domicile-travail', 'bicycle allowance', 'commuting', 'arbeitsweg'],
      # 'wettelijke rente' is what lay users actually type; its absence sent
      # interest-rate questions to the pension pack via the bare 'rente'
      # keyword there (2026-07-29 spot check).
      'wettelijke_interest' => ['wettelijke interest', 'wettelijke rente', 'verwijlinterest', 'verwijlintrest',
                                'nalatigheidsinterest', 'intérêt légal', 'intérêt de retard', 'legal interest', 'interestvoet'],
      'registratierechten' => ['registratierecht', "droits d'enregistrement", 'registration fee', 'grunderwerbsteuer'],
      'erfbelasting' => ['erfbelasting', 'successierecht', 'droits de succession', 'inheritance tax', 'erbschaftsteuer'],
      # Gift tax in every region (contextually_applicable? asks for a tax word beside a bare "schenking").
      'schenkbelasting_vlaanderen' => ['schenkbelasting', 'schenkingsrecht', 'schenkingsbelasting', 'schenking',
                                       'droit de donation', 'droits de donation', 'donation', 'gift tax',
                                       'schenkungsteuer', 'schenkung'],
      'schenkingsrechten_gewesten' => ['schenkbelasting', 'schenkingsrecht', 'schenkingsbelasting', 'schenking',
                                       'droit de donation', 'droits de donation', 'donation', 'gift tax',
                                       'schenkungsteuer', 'schenkung'],
      'garantie' => ['garantie', 'warranty', 'gewährleistung', 'wettelijke garantie'],
      'herroepingsrecht' => ['herroepingsrecht', 'herroeping', 'rétractation', 'withdrawal right', 'widerruf'],
      # 'arrest' was removed: in Dutch it is primarily a COURT JUDGMENT
      # (arrest van het Hof), and it injected pre-trial detention limits into
      # ordinary case-law questions (2026-07-29 spot check). It was also the
      # list's only ENGLISH coverage, so the review (2026-08-03) added the
      # unambiguous phrases and inflections instead of the bare token.
      'voorlopige_hechtenis' => ['voorlopige hechtenis', 'aanhouding', 'détention préventive', 'hechtenis',
                                 'onder arrest', 'arrestatie', 'gearresteerd', 'arrestation', 'arrested',
                                 'under arrest', 'pre-trial detention', 'police custody', 'untersuchungshaft'],
      'meerderjarigheid' => %w[meerderjarig minderjarig majorité mineur majeur majority],
      'verjaring' => %w[verjaring prescription limitation verjaringstermijn],
      'orgaandonatie' => ['orgaandonatie', 'orgaan donor', "don d'organes", 'organ donation'],
      # 'dronken'/'gedronken' added for colloquial phrasings; safe to broaden
      # because the gate requires an alcohol term AND a driving term together.
      'alcohol_rijden' => ['alcohol', 'rijden', 'promille', 'dronken', 'gedronken', 'alcool volant', 'drunk driving'],
      'huur' => %w[huur huurder verhuurder huurcontract huurwaarborg loyer bail locataire bailleur miete],
      'naturalisatie' => %w[naturalisatie nationaliteit nationaliteitsverklaring naturalisation nationality staatsbürgerschaft],
      'gezinshereniging' => ['gezinshereniging', 'regroupement familial', 'family reunification', 'familiennachzug'],
      'verblijfskaart' => ['verblijfsvergunning', 'verblijfskaart', 'a-kaart', 'b-kaart', 'f-kaart', 'titre de séjour', 'residence permit', 'aufenthaltstitel'],
      'single_permit' => ['single permit', 'gecombineerde vergunning', 'permis unique', 'arbeidsvergunning'],
      'asiel' => ['asiel', 'vluchtelingen', 'internationale bescherming', 'asile', 'réfugié', 'asylum', 'refugee', 'cgvs', 'fedasil'],
      'inburgering' => ['inburgering', 'integratie', "parcours d'intégration", 'integration'],
      'omgevingsvergunning' => ['omgevingsvergunning', 'bouwvergunning', 'stedenbouwkundig', "permis d'environnement", "permis d'urbanisme", 'building permit'],
      'epc' => ['epc', 'energieprestatiecertificaat', 'energielabel', 'peb', 'energy performance', 'renovatie verplichting'],
      'asbest' => %w[asbest amiante asbestos asbestattest],
      'bodemattest' => ['bodemattest', 'bodemverontreiniging', 'bodemsanering', 'ovam', 'attestation de sol'],
      'geluid' => ['geluid', 'geluidsnorm', 'nachtlawaai', 'geluidsoverlast', 'bruit', 'nuisance sonore', 'noise', 'vlarem', 'decibel'],
      'kapvergunning' => ['kapvergunning', 'boom kappen', 'bomen kappen', 'ontbossing', 'abattage', 'felling permit'],
      'zonnepanelen' => ['zonnepanelen', 'zonnepaneel', 'solar panel', 'panneau solaire', 'prosument', 'terugdraaiende teller'],
      'loonbescherming' => ['loonbescherming', 'loonbeslag', 'loonoverdracht', 'saisie sur salaire', 'wage protection'],
      'gdpr_processor' => ['verwerker', 'verwerkersovereenkomst', 'gegevensverwerker', 'subverwerker',
                           'processor', 'data processor', 'sous-traitant', 'auftragsverarbeiter'],
      'gdpr_retention' => ['bewaartermijn', 'opslagbeperking', 'sollicitatiegegevens', 'cv bewaren',
                           'retention period', 'storage limitation', 'applicant data',
                           'durée de conservation', 'limitation de conservation',
                           'speicherdauer', 'speicherbegrenzung', 'bewerberdaten'],
      'gdpr_direct_marketing' => ['spam calls', 'cold calls', 'unsolicited calls', 'telemarketing',
                                  'ongevraagde telefoontjes', 'reclameoproepen',
                                  'démarchage téléphonique', 'appels non sollicités',
                                  'werbeanrufe', 'telefonwerbung']
    }.freeze

    # The words a stock-option or warrant question carries beside "warrant" (contextually_applicable?): shares, a
    # company, tax, an option, a subscription, an employer or a benefit. An arrest warrant carries none of them.
    SHARE_OPTION_CONTEXT = /aandel|\bactions?\b|\bshares?\b|\bstock|aktie|vennootschap|soci[ée]t[ée]|company|fiscal|fiscaal|belast|
                            impos|\btax|steuer|\bopties?\b|\boptions?\b|inschrijv|souscri|werkgever|employ|bonus|voordeel|
                            avantage|benefit/ix

    # The commuting packs (contextually_applicable?). They hold the employer's contribution, not the tax rules, which
    # are Fisconet's: a question on deduction or taxation gets neither. "Verplaatsingskosten" and "frais de
    # déplacement" are also a bailiff's, a witness's or a doctor's, so a question without a commuting word of its own
    # needs work in it. The bicycle pack stays out when another means of transport is named and the bicycle is not, the
    # public-transport pack when only the bicycle is named.
    COMMUTE_TAX_CONTEXT = /aftrek|fisca|belast|d[ée]ducti|imp[ôo]t|imposable|deduct|\btax|steuer|absetz/i
    # A gift question is about gift tax only with a tax word: "Kan een schenking herroepen worden?" is civil law.
    GIFT_TAX_PACKS = %w[schenkbelasting_vlaanderen schenkingsrechten_gewesten].freeze
    GIFT_TAX_CONTEXT = /schenkbelasting|schenkingsrecht|schenkingsbelasting|belast|tarief|heff|fisca|registratierecht|
                        droits?\s+de\s+donation|droits?\s+d.enregistrement|imp[ôo]t|tax|steuer|abgabe/xi
    COMMUTE_OWN_WORD = /woon-?werk|fietsvergoeding|treinabonnement|domicile[-\s]travail|indemnit[ée]\s+v[ée]lo|commut|
                        arbeitsweg|bicycle\s+allowance/ix
    COMMUTE_WORK_CONTEXT = /\bwerk|\bloon|\bbaas\b|\bjob\b|arbeid|travail|employeur|salari[ée]|\bwork|employ|arbeit/i
    BICYCLE_CONTEXT = /fiets|v[ée]lo|bicycl|\bbike|fahrrad|speed\s?pedelec/i
    MILEAGE_ALLOWANCE = /kilometervergoeding|indemnit[ée]s?\s+kilom[ée]trique/i
    OTHER_TRANSPORT_CONTEXT = /\bauto|\bwagen|\btrein|\bbus\b|\btram|\bmetro|openbaar\s+vervoer|voiture|\btrain\b|
                               transports?\s+en\s+commun|\bcar\b|public\s+transport|\bzug\b|\bbahn/ix

    # ── Semantic topic matching ──
    # Cosine similarity against precomputed topic embeddings supplements the
    # keyword layer: it matches phrasings the hardcoded lists can never
    # enumerate (synonyms, inflections, paraphrases in any language).
    # Facts override retrieved sources, so the threshold is conservative and
    # at most SEMANTIC_TOP_K semantic topics are admitted per question.
    #
    # Threshold calibrated against real embeddings on staging (July 2026):
    # off-topic questions top out ~0.21; correct-topic paraphrases reach
    # 0.46+ ("betaalde rust per jaar" -> vakantiedagen 0.46); but the
    # 0.30-0.42 band contains WRONG topics (vacation question -> carensdag
    # 0.389). 0.45 admits only strong correct matches; do not lower it
    # without re-running the calibration in scripts/ against real vectors.
    SEMANTIC_SIMILARITY_THRESHOLD = 0.45
    SEMANTIC_TOP_K = 2
    # Deep-analysis prompts (question+answer+instructions) are not questions;
    # don't burn embedding tokens on them; the keyword layer still applies.
    SEMANTIC_MAX_QUESTION_LENGTH = 500
    TOPIC_EMBEDDINGS_TTL = 7.days
    SEMANTIC_CACHE_SCHEMA_VERSION = 1

    # These fact blocks contain one region's legislation. They may only
    # override retrieval when the question names that region; otherwise the
    # regional retriever must compare/ask for the applicable regime.
    REGION_SCOPED_FACT_KEYS = {
      'huur' => :flanders,
      'registratierechten' => :flanders,
      'erfbelasting' => :flanders,
      'omgevingsvergunning' => :flanders,
      'epc' => :flanders,
      'asbest' => :flanders,
      'bodemattest' => :flanders,
      'geluid' => :flanders,
      'kapvergunning' => :flanders,
      'zonnepanelen' => :flanders,
      'inburgering' => :brussels
    }.freeze

    # These terms identify a Flemish instrument even when the user does not
    # redundantly name the region. Broader terms (PEB, asbestos, soil
    # contamination) remain region-gated.
    IMPLICIT_FLANDERS_TOPIC_PATTERNS = {
      'epc' => /(?<![[:alnum:]])(?:epc|energieprestatiecertificaat)(?![[:alnum:]])/iu,
      'asbest' => /(?<![[:alnum:]])asbest(?:inventaris)?attest(?![[:alnum:]])/iu,
      'bodemattest' => /(?<![[:alnum:]])(?:bodemattest|ovam)(?![[:alnum:]])/iu
    }.freeze

    REGION_PATTERNS = {
      flanders: RegionalSearch::REGION_PATTERNS.fetch('vlaamse_codex'),
      brussels: RegionalSearch::REGION_PATTERNS.fetch('brussels')
    }.freeze

    # The domains that share the word "notice" (opzeg, préavis, Kündigung)
    # with the employment ladder: leases, insurance, subscriptions, utilities.
    # Whole word families only: the "leas" prefix also matched "at least" (root 21:38:13).
    # A sale at a distance named beside an off-premises one (the distance sheet stays then). Sol 2026-11-23 15:53:08Z:
    # the channel of contracting counts, not a product's name ("een internetabonnement" sold at the door).
    DISTANCE_SALE_CONTEXT = /(?<![[:alnum:]])(?:online(?![-[:alnum:]])|webshop\p{L}*|webwinkel\p{L}*|(?:via|op|over)\s+(?:het\s+)?internet|
                              op\s+afstand|[àa]\s+distance|en\s+ligne|(?:par|sur)\s+internet|fernabsatz\p{L}*|im\s+internet|
                              (?:on|over)\s+the\s+internet|distance\s+(?:contracts?|sales?|selling))(?![[:alnum:]])/iux
    NOTICE_NON_EMPLOYMENT_CONTEXT = /\b(?:(?:woninghuur|handelshuur|huurcontract|huur|huurder|verhuurder|bail|locataire|
      bailleur|verzekering|assurance|abonnement|telecom|energiecontract|lease|leasing|tenan|landlord|insurance|subscription|
      miet|vermiet|versicherung)\w*|rent|rental|rentals|renting|rented|renter|renters)\b/ix
    # Employment as the subject of the question: the contract or the
    # relationship, a dismissal or resignation, seniority. A worker noun on
    # its own ("I am an employee", werknemer, travailleur, a job) names the
    # asker, not the subject, and does not override a lease, insurance or
    # subscription question (root 2026-10-19 21:27:45).
    NOTICE_EMPLOYMENT_CONTEXT = /\b(?:(?:arbeidsovereenkomst|arbeidscontract|arbeidsrelatie|ontslag|licenci|démission|employment|
      dismiss|redundan|resign|arbeitsvertr|arbeitsverh|entlass|anciennet|seniorit|betriebszugeh)\w*|anci[eë]nniteit|fired|
      contrat\s+de\s+travail)\b/ix

    def initialize(language: 'nl', embedding_service: nil)
      @language = language
      @fact_provider = LegalFactProvider.new(language: language)
      @embedding_service = embedding_service || EmbeddingService.new(language: language)
    end

    def self.semantic_cache_state
      new.semantic_cache_state
    end

    # Secret-free state seal used by quality provenance. Missing or malformed
    # topic vectors are reported as not ready (rather than silently looking
    # like a valid empty generation), and every valid generation binds the
    # descriptor set to the exact embedding configuration and vector bytes.
    def semantic_cache_state
      payload = Rails.cache.read(topic_embeddings_cache_key)
      ready = valid_topic_embeddings_payload?(payload)
      embeddings = payload.is_a?(Hash) ? payload_value(payload, :embeddings) : nil
      generation = if ready
                     payload_value(payload, :generation)
                   elsif payload.nil?
                     'missing'
                   else
                     Digest::SHA256.hexdigest(Marshal.dump(payload))
                   end

      {
        ready: ready,
        generation: generation,
        descriptor_digest: topic_descriptors_digest,
        embedding_config_digest: embedding_identity.fetch(:config_digest),
        expected_topic_count: SECTION_KEYWORD_MAP.size,
        topic_count: embeddings.respond_to?(:size) ? embeddings.size : 0,
        cache_key_sha256: Digest::SHA256.hexdigest(topic_embeddings_cache_key)
      }
    rescue StandardError => e
      raise "semantic reference cache state is unavailable: #{e.class}"
    end

    # Match question to topics (keyword layer + semantic layer), then fetch
    # facts from DB. Returns array of text sections.
    def select_relevant_sections(question, article_topics: [], documents: [])
      return [] if question.blank?
      return [@fact_provider.dismissal_notice_note(documents)].compact if article_topics.include?(LegalFactProvider::DISMISSAL)

      keyword_keys = keyword_matched_keys(question.downcase).select do |key|
        contextually_applicable?(key, question)
      end
      semantic_keys = (semantic_matched_keys(question) - keyword_keys).select do |key|
        contextually_applicable?(key, question)
      end
      matched_keys = keyword_keys + semantic_keys

      return [] if matched_keys.empty?

      matched_sections = []
      missing_sections = 0

      matched_keys.each do |key|
        db_fact = if article_topics.include?(key)
                    pack = LegalFactProvider::FACT_SOURCES.fetch(key)
                    next if pack[:rule_note].blank?

                    "[#{pack.fetch(:label)}]\n#{pack.fetch(:rule_note)}"
                  else
                    @fact_provider.fetch_facts(key, question: question)
                  end
        if db_fact.present?
          matched_sections << db_fact
        else
          missing_sections += 1
        end
      end

      Rails.logger.info(
        "[REFSHEET] matched=#{matched_sections.size} missing=#{missing_sections} " \
        "keyword=#{keyword_keys.size} semantic=#{semantic_keys.size}"
      )

      matched_sections.uniq
    end

    def standalone_warrant_sources
      @fact_provider.standalone_warrant_sources
    end

    def standalone_dismissal_sources
      @fact_provider.standalone_dismissal_sources
    end

    # Deterministic, keyword-gated official source records for the
    # orchestrator. Semantic matching is intentionally excluded here: these
    # records become citation authority, so a fuzzy neighbour must never be
    # enough to admit them.
    def select_authoritative_sources(question)
      return [] if question.blank?

      official = keyword_matched_keys(question.downcase).select do |key|
        contextually_applicable?(key, question)
      end.flat_map { |key| @fact_provider.authoritative_sources_for(key) }
      # Art. 4's points 7 (controller) and 8 (processor) share one article URL: keep each by its title.
      (official + MortgageFinanceSources.sources_for(question) + CivilClaimGuidanceSources.sources_for(question))
        .uniq { |source| [source[:url], source[:article_title]] }
    rescue StandardError => e
      Rails.logger.warn("[REFSHEET] Official source selection failed: #{e.class}")
      []
    end

    # Precompute and cache embeddings for every topic descriptor.
    # Called synchronously as a deploy prerequisite (and again by the broader
    # background cache warmup) so an activated release always has the complete
    # current generation. Requests only read this cache and safely skip the
    # semantic layer when it is absent outside the managed deploy path.
    def warm_topic_embeddings!
      embeddings = SECTION_KEYWORD_MAP.filter_map do |key, keywords|
        vector = @embedding_service.generate(topic_descriptor(key, keywords))
        [key, vector] if valid_topic_vector?(vector)
      end.to_h
      return 0 unless embeddings.size == SECTION_KEYWORD_MAP.size

      generation = topic_embeddings_generation(embeddings)
      payload = {
        schema_version: SEMANTIC_CACHE_SCHEMA_VERSION,
        descriptor_digest: topic_descriptors_digest,
        embedding_config_digest: embedding_identity.fetch(:config_digest),
        generation: generation,
        embeddings: embeddings
      }
      Rails.cache.write(topic_embeddings_cache_key, payload, expires_in: TOPIC_EMBEDDINGS_TTL)
      embeddings.size
    end

    # Extract key facts from DB-sourced section text.
    # DB-sourced sections start with [Label] format.
    def extract_imperative_facts(sections)
      facts = []
      sections.each do |section_text|
        next unless section_text.start_with?('[')

        label = section_text.lines.first&.strip&.gsub(/[\[\]]/, '') || ''
        content_lines = section_text.lines.drop(1)
        content_lines.each do |line|
          line = line.strip
          next if line.blank?

          # r47: a long statutory fact line is kept whole, never dropped
          # silently; the whole block is counted against the statutory
          # allowance before generation (LlmClient#reference_facts_block).
          facts << "#{label}: #{line}"
        end
      end
      facts
    end

    def log_usage(question, answer)
      return unless answer && question

      Rails.logger.debug(
        "[REFSHEET] usage question_length=#{question.to_s.length} answer_length=#{answer.to_s.length}"
      )
    end

    private

    def contextually_applicable?(key, question)
      q = question.to_s.downcase

      return LegalFactProvider.gdpr_processor_question?(question) if key == LegalFactProvider::GDPR_PROCESSOR_TOPIC_KEY
      return LegalFactProvider.gdpr_retention_question?(question) if key == LegalFactProvider::GDPR_RETENTION_TOPIC_KEY
      return LegalFactProvider.gdpr_direct_marketing_question?(question) if key == LegalFactProvider::GDPR_DIRECT_MARKETING_TOPIC_KEY
      return CommercialWebsiteIntent.topic?(question) if key == LegalFactProvider::GDPR_COMMERCIAL_WEBSITE_TOPIC_KEY
      return LegalFactProvider.gdpr_breach_question?(question) if key == LegalFactProvider::GDPR_BREACH_TOPIC_KEY
      return LegalFactProvider.gdpr_controller_question?(question) if key == LegalFactProvider::GDPR_CONTROLLER_TOPIC_KEY

      # "opzeg(termijn)" is shared by employment, leases, insurance, telecom,
      # and subscriptions. Do not inject the employment ladder into a
      # non-employment cancellation question merely because the same noun is
      # present.
      # r47 (root 2026-10-19 21:24:13): the same gate in English and German,
      # where "Notice period for 9-year lease?" got the employment ladder. An
      # employer named in a lease, insurance or subscription question is a
      # party, not an employment context ("My employer terminated my lease",
      # root 22:00:50); a dismissal or an employment contract is, even beside
      # a rented flat. Questions without a competing domain are not gated.
      if key == 'opzegtermijn'
        non_employment = q.match?(NOTICE_NON_EMPLOYMENT_CONTEXT)
        return false if non_employment && !q.match?(NOTICE_EMPLOYMENT_CONTEXT)
      end

      # Sol 2026-11-23 15:08:27Z (live 1.1.95): an off-premises contract is no distance contract, yet the distance
      # sheet (arts. VI.47 to VI.53) gave its rules and cards to "Een handelaar komt op 3 maart 2026 bij mij thuis,
      # buiten zijn verkoopruimte. [...]". It stays beside the off-premises sheet only when the question also names a
      # sale at a distance.
      if key == 'herroepingsrecht' && question.to_s.match?(LegislationSearch::OFF_PREMISES_PATTERN) && !q.match?(DISTANCE_SALE_CONTEXT)
        return false
      end

      # A warrant is also an arrest warrant: the option pack needs shares, a company or tax in the question.
      return q.match?(SHARE_OPTION_CONTEXT) if key == 'aandelenopties'

      return q.match?(GIFT_TAX_CONTEXT) if GIFT_TAX_PACKS.include?(key)

      if %w[woonwerk_openbaar_vervoer woonwerk_fiets].include?(key)
        return false if q.match?(COMMUTE_TAX_CONTEXT)

        bicycle = q.match?(BICYCLE_CONTEXT)
        other = q.match?(OTHER_TRANSPORT_CONTEXT)
        commuting = q.match?(COMMUTE_OWN_WORD) || q.match?(COMMUTE_WORK_CONTEXT)
        return commuting && (other || !bicycle) if key == 'woonwerk_openbaar_vervoer'
        # A mileage allowance is the bicycle's only when the bicycle is named: without it, it is mostly a car's.
        return bicycle if q.match?(MILEAGE_ALLOWANCE)

        return (commuting || bicycle) && (bicycle || !other)
      end

      # The gates below exist because facts are injected with override
      # authority, so a wrong pack is worse than no pack (2026-07-29 spot
      # check, wrong-pack/regime-conflation families; details and exemplar
      # keys in docs/ops/legal-merit-fixes-2026-08-03.md). Each follows the
      # opzegtermijn pattern above: reject only when the question is clearly
      # about the colliding domain and shows none of this pack's own context.

      # 'pension' is also FR child support (pension alimentaire), and 'rente'
      # is everyday Dutch for INTEREST while being everyday German for
      # PENSION. Keep both keywords for FR/DE recall, gate the collisions.
      if key == 'pensioenleeftijd'
        # Child-support detection must stay a phrase or an exact NL term:
        # the earlier \balimentati\w*\b also matched FR 'alimentation' (the
        # food industry) and hard-rejected genuine pension questions from
        # food-sector workers (review finding, 2026-08-03).
        return false if q.match?(/\b(?:pension|pensioen)s?\s+alimentaires?\b|\bonderhoudsgeld\b|\bonderhoudsbijdrage\w*\b|\balimentatie(?:geld|plicht|regeling|bedrag)?\b/i)

        # 'wettelijke rente'/'rentevoet' mark the interest reading directly:
        # terse questions like "Wat is de wettelijke rente?" contain no
        # payment word, and the gate missed them (review finding, 2026-08-03).
        interest_context = q.match?(/\b(?:factuur|facture|invoice|betaling|paiement|lening|prêt|krediet|crédit|intrest|interest|intérêt|verwijl|nalatigheids)\w*\b/i) ||
                           q.match?(/\bwettelijke\s+rente\b|\brentevoet\w*\b/i)
        pension_context = q.match?(/\b(?:pensioen|pension|pensionering|retraite|retirement|ruhestand|rentenalter|altersrente)\w*\b/i)
        return false if interest_context && !pension_context
      end

      # Bare 'verlof'/'congé' must not answer a SPECIFIC leave question with
      # the annual-vacation pack. Two triggers, deliberately narrow after the
      # first version over-rejected (review findings, 2026-08-03):
      # - a COMPETING leave pack's own keywords fired, so the right pack
      #   exists and conflation is the real risk (ouderschapsverlof etc.);
      # - the question names a klein-verlet EVENT (marriage, bereavement)
      #   whose pack keywords are too phrase-bound to fire on natural word
      #   order, where a miss (plain retrieval) still beats the wrong pack.
      # Sickness deliberately does NOT reject: vacation accrual and retention
      # during illness IS annual-vacation law (2024 reform) and has no
      # competing pack, so those questions must keep this one.
      if key == 'vakantiedagen'
        competing_pack = %w[moederschapsverlof vaderschapsverlof ouderschapsverlof klein_verlet].any? do |pack|
          pack_keyword_fired?(pack, q)
        end
        event_leave = q.match?(/\b(?:huwelijk|trouwen|mariage|wedding|overlijden|begrafenis|uitvaart|deuil|fun[eé]railles)\w*\b/i)
        return false if competing_pack || event_leave
      end

      # Drunk-driving facts need BOTH families present: bare 'rijden' fired on
      # every driving question, bare 'alcohol' on every alcohol question.
      # Legal-measurement terms (promille, breathalyser) are sufficient ALONE:
      # "Hoeveel promille mag ik hebben?" needs no driving word to be a
      # drunk-driving question, and the first gate version rejected it along
      # with "twee glazen wijn ... rijden" phrasings (review, 2026-08-03).
      if key == 'alcohol_rijden'
        legal_measure = q.match?(/\b(?:promille|bloedalcohol|ademtest|alcoholgehalte|alcoholcontrole|alcoholslot)\w*\b/i)
        alcohol = legal_measure ||
                  q.match?(/\b(?:alcohol|alcool|dronken|drunk|betrunken|gedronken|drinken|wijn|vin|bier|bi[eè]re|glas|glazen|pintje)\w*\b/i)
        driving = q.match?(/\b(?:rijden|rijd|reed|rijbewijs|sturen|stuur|steuer|auto|wagen|voiture|conduire|conduite|volant|driving|drive|fahren|verkeer)\w*\b/i)
        return false unless legal_measure || (alcohol && driving)
      end

      # 'reserve' is also the corporate legal reserve; inheritance facts do
      # not belong in company-law questions. 'kapitaal'/'capital' were removed
      # from the corporate markers: families give away capital too ("vader
      # heeft zijn kapitaal weggeschonken ... mijn reserve?") and the word
      # alone mis-classified genuine hereditary-reserve questions (review,
      # 2026-08-03). Family and gift words now count as inheritance context.
      if key == 'erfrecht'
        corporate = q.match?(/\b(?:vennootschap|bv|nv|srl|aandeelhouder|shareholder|société|company|dividend|balans|boekhouding)\w*\b/i)
        inheritance = q.match?(/\b(?:erf|erfenis|erven|nalatenschap|overlijden|overleden|succession|héritage|hériter|erben|testament|legaat|reservatair|schenking|geschonken|weggeschonken|erfgenaam|erfdeel|vader|moeder|ouders|kinderen)\w*\b/i)
        return false if corporate && !inheritance
      end

      # 'majority'/'majorité' are also voting thresholds, and FR 'majeure'
      # appears in force majeure; the age-of-majority pack needs age context
      # whenever those other readings are on the table.
      if key == 'meerderjarigheid'
        # No bare 'jaar'/'ans'/'18' here: any duration ("bail de 9 ans")
        # counted as age context and defeated the force-majeure rejection
        # (review finding, 2026-08-03). Age words must actually be about age.
        age_context = q.match?(/\b(?:leeftijd|âge|minderjarig|mineur|meerderjarig|volljährig|minderjährig|kind)\w*\b|\b18\s*(?:jaar|ans|jahre|years?)\b/i)
        return false if q.match?(/\bforce\s+majeure\b|\bovermacht\b/i) && !age_context

        corporate_vote = q.match?(/\b(?:aandeelhouder|shareholder|vergadering|assemblée|meeting|stem|vote|voix|statuten|statuts|bestuur|raad)\w*\b/i)
        return false if corporate_vote && !age_context
      end

      # Opdeciemen multiply CRIMINAL fines only; contractual and consumer
      # penalty clauses ('boete' in everyday Dutch) are a different regime.
      # 'flits'/'flash'/'radar' match as SUBSTRINGS on purpose: the standard
      # Dutch participle is 'geflitst', whose ge- prefix defeats a \b anchor,
      # and FR users say 'flashé' (review finding, 2026-08-03). The lay
      # traffic phrasings (rood licht, gsm achter het stuur) are criminal
      # fines and belong in this pack.
      if key == 'opdeciemen'
        explicit = q.match?(/\b(?:opdeciem|décime)\w*\b/i)
        criminal = q.match?(/flits|flash|radar/i) ||
                   q.match?(/\b(?:strafrecht|strafbaar|misdrijf|overtreding|proces-verbaal|rechtbank|rechter|politie|veroordeel|verkeer|snelheid|stuur|gsm|pénal|infraction|tribunal|condamn|vitesse|gerecht)\w*\b/i) ||
                   q.match?(/\broo?de?\s+licht\b|\bfeu\s+rouge\b/i)
        return false unless explicit || criminal
      end

      region = REGION_SCOPED_FACT_KEYS[key]
      return true unless region

      implicit_pattern = IMPLICIT_FLANDERS_TOPIC_PATTERNS[key]
      return true if region == :flanders && implicit_pattern && q.match?(implicit_pattern)

      q.match?(REGION_PATTERNS.fetch(region))
    end

    # Keyword layer: precise word-boundary matching.
    # Substring matching made 'bv' fire on "subvention" and 'minimum' (via
    # bv_kapitaal) fire on minimum-wage questions. [[:alpha:]] lookarounds are
    # Unicode-aware (\b mis-handles accented keywords like "congé").
    # The (?:s|es|en|e|n)? suffix admits NL/FR plurals/inflections while still
    # rejecting compound continuations like "minimumloon".
    def keyword_matched_keys(q_down)
      keys = SECTION_KEYWORD_MAP.select do |_key, keywords|
        keywords.any? { |kw| q_down.match?(keyword_pattern(kw)) }
      end.keys
      # Official EU packs use their bounded, deterministic topic classifiers.
      # Descriptor keywords are not a second admission rule: otherwise normal
      # phrasings such as "mijn bedrijf kan CV's bewaren" could be classified as
      # retention while failing to receive any of its mandatory sources.
      official = LegalFactProvider.required_official_topic_keys(q_down)
      (keys + official + LegalFactProvider.deterministic_topic_keys(q_down)).uniq
    end

    def keyword_pattern(keyword)
      /(?<![[:alpha:]])#{Regexp.escape(keyword.downcase)}(?:s|es|en|e|n)?(?![[:alpha:]])/
    end

    def pack_keyword_fired?(key, q_down)
      SECTION_KEYWORD_MAP.fetch(key, []).any? { |kw| q_down.match?(keyword_pattern(kw)) }
    end

    # Semantic layer: embedding similarity against precomputed topic vectors.
    # Read-only at request time: the request-scoped embedding service reuses
    # the vector generated by the orchestrator moments earlier, while only the
    # code-defined topic vectors live in Rails.cache. User question text,
    # hashes, and vectors are never written there. Any failure degrades
    # silently to keyword-only matching.
    def semantic_matched_keys(question)
      return [] if question.length > SEMANTIC_MAX_QUESTION_LENGTH
      return [] unless defined?(Rails) && Rails.cache

      payload = Rails.cache.read(topic_embeddings_cache_key)
      return [] unless valid_topic_embeddings_payload?(payload)

      topics = payload_value(payload, :embeddings)

      q_embedding = @embedding_service.generate(question)
      return [] if q_embedding.blank?

      scored = topics.filter_map do |key, vector|
        sim = @embedding_service.cosine_similarity(q_embedding, vector)
        [key, sim.round(3)] if sim >= SEMANTIC_SIMILARITY_THRESHOLD
      end

      top = scored.sort_by { |_, sim| -sim }.first(SEMANTIC_TOP_K)
      Rails.logger.info("[REFSHEET] semantic_matches=#{top.size}") if top.any?
      top.map(&:first)
    rescue ModelsConfig::BudgetLimitExceeded
      # An embedding cache miss is billable. Let the controller settle the
      # request as a cap rejection instead of silently continuing to the final
      # answer provider after authoritative budget enforcement said no.
      raise
    rescue StandardError => e
      Rails.logger.debug("[REFSHEET] Semantic matching unavailable: #{e.class}")
      []
    end

    def topic_descriptor(key, keywords)
      "#{key.tr('_', ' ')}: #{keywords.join(', ')}"
    end

    def embedding_identity
      @embedding_identity ||= if @embedding_service.respond_to?(:identity)
                                @embedding_service.identity
                              else
                                EmbeddingService.current_identity
                              end
    end

    def topic_descriptors_digest
      @topic_descriptors_digest ||= Digest::SHA256.hexdigest(
        SECTION_KEYWORD_MAP.map { |key, keywords| topic_descriptor(key, keywords) }.join('|')
      )
    end

    def valid_topic_vector?(vector)
      expected_dimensions = Integer(embedding_identity.fetch(:dimensions))
      vector.is_a?(Array) && vector.length == expected_dimensions && vector.all? do |component|
        component.is_a?(Numeric) && (!component.respond_to?(:finite?) || component.finite?)
      end
    end

    def topic_embeddings_generation(embeddings)
      digest = Digest::SHA256.new
      digest << "semantic-reference-v#{SEMANTIC_CACHE_SCHEMA_VERSION}\0"
      digest << topic_descriptors_digest << "\0"
      digest << embedding_identity.fetch(:config_digest) << "\0"
      embeddings.sort_by { |key, _vector| key.to_s }.each do |key, vector|
        digest << key.to_s << "\0" << [vector.length].pack('N') << vector.map(&:to_f).pack('G*')
      end
      digest.hexdigest
    end

    def valid_topic_embeddings_payload?(payload)
      return false unless payload.is_a?(Hash)
      return false unless payload_value(payload, :schema_version) == SEMANTIC_CACHE_SCHEMA_VERSION
      return false unless payload_value(payload, :descriptor_digest) == topic_descriptors_digest
      return false unless payload_value(payload, :embedding_config_digest) == embedding_identity.fetch(:config_digest)

      embeddings = payload_value(payload, :embeddings)
      return false unless embeddings.is_a?(Hash) && embeddings.keys.map(&:to_s).sort == SECTION_KEYWORD_MAP.keys.sort
      return false unless embeddings.values.all? { |vector| valid_topic_vector?(vector) }

      ActiveSupport::SecurityUtils.secure_compare(
        payload_value(payload, :generation).to_s,
        topic_embeddings_generation(embeddings)
      )
    end

    def payload_value(payload, key)
      payload.key?(key) ? payload[key] : payload[key.to_s]
    end

    # Digest of all descriptors: editing any keyword list automatically
    # invalidates the cached vectors (the warmup writes under the new key).
    def topic_embeddings_cache_key
      @topic_embeddings_cache_key ||=
        "refsheet_topic_embeddings:v#{SEMANTIC_CACHE_SCHEMA_VERSION}:#{topic_descriptors_digest}:#{embedding_identity.fetch(:config_digest)}"
    end
  end
end
