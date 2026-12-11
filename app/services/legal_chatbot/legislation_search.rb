# frozen_string_literal: true

module LegalChatbot
  # Searches federal legislation via FAISS vector search + FTS5/LIKE keyword supplement.
  # This is the primary search service - Belgian federal legislation is the core dataset.
  #
  # Search pipeline:
  # 1. FAISS nearest-neighbor search against 2.3M article embeddings (port 8767)
  # 2. Keyword extraction + FTS5 search as supplement
  # 3. Merge results with core law boosting (Burgerlijk Wetboek, AOW, etc.)
  # 4. Quality filters: title relevance, similarity threshold
  # 5. Context building with abolished warnings, exdecs, modifications
  #
  # Dependencies:
  #   - ActiveRecord models: Article, Legislation, Content, Exdec, UpdatedLaw, ArticleModification
  #   - SQLite: search.sqlite3 (FTS5 for keyword supplement)
  #   - FAISS service on port 8767
  #   - CoreLawMappings concern (constants: CORE_LAW_NUMACS, KEYWORD_TO_CORE_LAWS, etc.)
  class LegislationSearch
    CANONICAL_LANGUAGE_IDS = [1, 2].freeze
    include TextProcessing
    include CoreLawMappings

    FAISS_URL = ENV.fetch('FAISS_LARGE_URL', 'http://localhost:8767')
    FAISS_ENABLED_ENV = 'LEGISLATION_FAISS_ENABLED'

    # Known bad or obsolete source identities must never survive semantic
    # retrieval, viewed-law context, or stale configuration. 1994071450 is an
    # election-information order, not the coordinated sickness-insurance law;
    # 1930123150 is the drugs decree repealed by Art. 64 of the current 2017 KB.
    INVALID_LEGISLATION_NUMACS = %w[1994071450 1930123150].to_set.freeze

    # Short law-code keys are abbreviations, not semantic prefixes. Without a
    # right boundary `wer` also matched ordinary words such as `werkt`, causing
    # unrelated Economic Law articles to be injected into health questions.
    # Short keys and one-word offence names must be complete tokens. Without
    # the right boundary, "april" triggers the consumer-credit key "apr" and
    # "volgens" triggers the theft key "vol".
    # Sol 2026-11-24 10:26:43Z (live 1.1.98): Constitution art. 195, on its revision, under the question on judgment
    # 41/2009. The court's name made the Constitution a core law ("grondwet" and "grondwettelijk" both start
    # "Grondwettelijk Hof"); read on production the same day, the injection then added arts. 142, 125 and 195 there and
    # arts. 125, 103 and 118 under the question on judgment 46/2019. So in a question that names a judgment of the Court,
    # the court's name is no reference to the Constitution. The Constitution named, a constitutional right, or the Court
    # in general ("Was prüft der Verfassungsgerichtshof?", 1.1.66) still is one; the court's own article 142 stays
    # pinned (ARTICLE_PINS).
    CONSTITUTION_CORE_KEYS = %w[grondwet grondwettelijk constitution constitutionnel verfassung].to_set.freeze
    CONSTITUTIONAL_COURT_NAME = /(?<![[:alnum:]])(?:grondwettelijke?\s+hof|cour\s+constitutionnelle|verfassungsgerichtshof\p{L}*|
                                 constitutional\s+court)(?![[:alnum:]])/x
    # The core laws whose articles are not injected by shared words: the Constitution. Read on production on 2026-11-24:
    # the injection added arts. 142, 125 and 195 under the question on judgment 41/2009 (still a core law there through
    # "discriminatiegronden", live check of 1.1.100 at 15:08Z), arts. 125, 103 and 118 under 46/2019, and arts. 103, 104
    # and 125 under "Welke artikelen van de Grondwet waarborgen de gelijkheid?". Its articles come from the pins (equality
    # arts. 10 and 11, the Court's art. 142, ...) and the semantic search, whose rows the core-law boost still ranks; the
    # law a reader views is still injected.
    NO_WORD_INJECTION_NUMACS = Set['1994021048'].freeze
    EXACT_CORE_LAW_KEYWORDS = %w[
      apr vol wer wib wib92 ziv vcro vov vzw asbl bv nv btw tva rva onem swt ocmw cpas visa
      cao cct igo rsvz epc jkp taeg avg gdpr dpo rgpd fpc tbs pbm cpbw rup vof cv ipr gmbh vat
    ].to_set.freeze

    # "verblijf" also describes ordinary residence, a hospital stay, and
    # childcare. It denotes the Aliens Act only alongside an immigration
    # signal; a bare occurrence must not inject the immigration corpus.
    AMBIGUOUS_RESIDENCE_KEYS = Set.new(%w[verblijf séjour aufenthalt visa]).freeze
    # "Verfassung" is also a person's condition: "in guter Verfassung", "seine
    # gesundheitliche Verfassung". That sense injects no Constitution.
    PERSONAL_CONDITION_VERFASSUNG = /\b(?:(?:gesundheitlich|k[öo]rperlich|psychisch|geistig|seelisch|k[öo]rperlich-seelisch|
                                        gut|schlecht|best|schlechtest|ausgezeichnet|miserabel|labil|stabil)\p{L}{0,3}\s+Verfassung\b|
                                     \bVerfassung\s+(?:des|der|meines|meiner|seines|seiner|ihres|ihrer)\s+(?:Patient|Kind|Mitarbeiter|Arbeitnehmer|Vater|Mutter|Mann|Frau)\p{L}*)/iux
    IMMIGRATION_CONTEXT_PATTERN = /\b(?:vreemdeling(?:en)?|immigratie|migratie|asiel\w*|visum|verblijfs?(?:vergunning|kaart)|uitwijzing|gezinshereniging|single\s+permit|dublin|étrangers?|immigration|migration|asile|titre\s+de\s+séjour|permis\s+de\s+séjour|aufenthalts(?:titel|erlaubnis)|ausländer\w*|einwanderung|asyl\w*|residence\s+permit|immigrant\w*|foreign\s+national\w*)\b/i.freeze
    # Visa also names a payment card. A bare "Visa" must not inject the
    # Aliens Act; an application/entry/consular phrase establishes that sense.
    IMMIGRATION_VISA_PATTERN = /\b(?:visa.{0,50}(?:aanvraag|aanvragen|visumaanvraag|inreis|consulaat|ambassade|application|apply|entry|consulat|ambassade|demande\w*|entrée|einreise|beantrag\w*|konsulat)|(?:aanvraag|aanvragen|inreis|consulaat|ambassade|application|apply|entry|consulat|demande\w*|entrée|einreise|beantrag\w*|konsulat).{0,50}visa)\b/i.freeze
    VISA_PAYMENT_PATTERN = /\b(?:credit\s+card|debit\s+card|bankkaart|betaalkaart|carte\s+(?:bancaire|de\s+crédit)|kreditkarte|zahlungskarte)\b/i.freeze
    PAYMENT_CARD_CONTEXT_PATTERN = /\b(?:kaart|kaarten|bankkaart|betaalkaart|creditcard|kredietkaart|credit\s+card|debit\s+card|carte\s+(?:bancaire|de\s+crédit)|kreditkarte|zahlungskarte|kaartbetaling|elektronische\s+betaling|paiement\s+(?:par\s+carte|électronique)|kartenzahlung)\b/i.freeze
    HEALTH_INSURANCE_CONTEXT_PATTERN = /\b(?:ziekteverzekering|ziekenfonds|mutualiteit|riziv|inami|assurance\s+maladie|mutuelle|incapaciteit|invaliditeit|invalidité|hospitalisatieverzekering|hospitalisation)\b/i.freeze
    # General coverage overviews need the statute's care/nomenclature framework,
    # not a semantic neighbour about heavy equipment or reimbursement contracts.
    # Keep this rescue separate from claims about a particular treatment, tariff,
    # medicine, copayment, private policy, or income-replacement benefit.
    HEALTH_INSURANCE_OVERVIEW_PATTERN = %r{
      \A
      (?!.*\b(?:
        geneesmiddel\w*|medicijn\w*|farmaceutisch\w*|médicaments?|pharmaceutique\w*|
        medication\w*|medicines?|drugs?|arzneimittel\w*|medikament\w*|
        remgeld|persoonlijk\s+aandeel|ticket\s+modérateur|co[-\s]?pay\w*|zuzahlung\w*|
        maximumfactuur\w*|maf|derdebetaler\w*|tiers\s+payant|
        zware\s+(?:medische\s+)?apparatuur|appareillage\s+lourd|équipement\s+lourd|
        heavy\s+(?:medical\s+)?equipment|medizinische\s+großgeräte|
        arbeidsongeschikt\w*|invaliditeit\w*|invalidité|incapacité|disability|arbeitsunfähigkeit|
        hospitalisatieverzekering|assurance\s+hospitalisation|private\s+health\s+insurance|
        particuliere\s+ziekteverzekering|privéverzekering|privat\w*\s+krankenversicherung|
        tarief\w*|prijzen?|bedrag\w*|hoeveel|tarif\w*|montant\w*|combien|prices?|amount\w*|
        how\s+much|betrag\w*|gebühren|wie\s+viel|nomensoft|nomenclatuurcode\w*|
        mijn|mij|m['’]n|mon|ma|mes|my|mine|meine?\w*|
        kinesitherapie|kinésithérapie|physiotherapy|physiotherapie|implant\w*|dialys\w*|
        tandheelkund\w*|dentair\w*|dentaire\w*|dental|chirurgie|surgery|operation\w*
      )\b)
      (?=.*\b(?:
        verplichte\s+(?:ziekteverzekering|verzekering\s+(?:voor\s+)?geneeskundige\s+verzorging)|ziv|
        assurance\s+(?:maladie\s+obligatoire|obligatoire\s+(?:de\s+)?soins\s+de\s+santé)|
        gesetzliche\w*\s+krankenversicherung|pflichtkrankenversicherung|
        (?:compulsory|mandatory)\s+health\s+insurance
      )\b)
      (?=.*\b(?:
        wat\s+(?:regelt|bepaalt|omvat)|hoe\s+(?:werkt|werken)|welke\b.{0,40}\b(?:regels|soorten|categorieën)|
        que\s+(?:prévoit|règle|couvre)|comment\b.{0,70}\bfonctionne\w*|
        quels?\b.{0,40}\b(?:types|règles)|quelles\b.{0,40}\b(?:règles|catégories)|
        was\s+(?:regelt|umfasst)|wie\b.{0,70}\bfunktioniert|welche\w*\b.{0,40}\b(?:regeln|arten|kategorien)|
        what\b.{0,70}\b(?:regulate\w*|cover\w*|govern\w*)|how\b.{0,90}\b(?:work\w*|operate\w*)|
        which\b.{0,40}\b(?:rules|types|categories)
      )\b)
      (?=.*\b(?:
        terugbetaling|vergoeding|geneeskundige\s+(?:verzorging|verstrekkingen)|zorg|behandelingen?|nomenclatuur|
        remboursement|soins|prestations\s+de\s+santé|traitements?|nomenclature|
        erstattung|gesundheitsversorgung|behandlungen?|nomenklatur|reimbursement|medical\s+(?:care|services)|treatments?|care
      )\b)
      .*\z
    }imx.freeze
    WORKPLACE_CONTEXT_PATTERN = /\b(?:werk|werken|werkgever|werknemer|arbeid|arbeids|emploi|travail|employeur|salari|arbeit|arbeits|arbeitgeber|arbeitnehmer|beruf)\w*\b/i.freeze
    COMPANY_CONTEXT_PATTERN = /\b(?:vennootschap|onderneming|aandeelhouder|bestuurder|oprichten|oprichting|rechtspersoon|corporation|shareholder|director|société|entreprise|actionnaire|gesellschaft|unternehmen|gesellschafter|geschäftsführer)\w*\b/i.freeze
    COMPANY_ACTION_CONTEXT_PATTERN = /\b(?:bedrijf|company)\b.{0,50}\b(?:opricht(?:en|ing)?|vennootschap|aandeelhoud(?:er|ers)|bestuurder|rechtspersoon|vorm|formation|shareholder|director|société|entreprise|gesellschaft|unternehmen)\b|\b(?:opricht(?:en|ing)?|vennootschap|aandeelhoud(?:er|ers)|bestuurder|rechtspersoon|vorm|formation|shareholder|director|société|entreprise|gesellschaft|unternehmen)\b.{0,50}\b(?:bedrijf|company)\b/i.freeze
    COMPANY_DEFINITION_PATTERN = /\A\s*(?:wat\s+is|what\s+is|was\s+ist|qu['’]est-ce\s+qu['’]?(?:un|une)?|quelle\s+est)\s+(?:een\s+)?(?:bv|cv|nv|vzw|asbl|srl|sprl|gmbh|llc)\b/i.freeze
    NON_COMPANY_ABBREVIATION_CONTEXT_PATTERN = /\b(?:cv[-\s]?ketel|(?:goed|mijn)\s+cv\b|cv['’]s\b|résumé|resume|sollicitatie|huur(?:contract|woning)|huurcontract)\b/i.freeze
    # A generic incorporation-deed question needs the common WVV formation
    # provisions before semantic retrieval gets to choose a neighbouring
    # document. Keep the phrase narrow: "akte" alone is used for medical,
    # court and notarial documents outside company law.
    FORMATION_DEED_PATTERN = /\b(?:oprichtings?akte(?:n|s)?|akte(?:n|s)?\s+van\s+oprichting|oprichtings?document(?:en)?|acte(?:s)?\s+(?:constitutifs?|de\s+constitution)|gründungsurkunde(?:n)?)\b/i.freeze
    FORMATION_DEED_FORM_PATTERN = /\b(?:bv(?:ba)?|besloten\s+vennootschap|srl|cv(?:ba)?|coöperatieve\s+vennootschap|société\s+coopérative|coopérative|nv|naamloze\s+vennootschap|société\s+anonyme|vzw|vereniging\s+zonder\s+winstoogmerk|asbl|ivzw|internationale\s+vereniging|aisbl|stichting|fondation|(?-i:SA|SC))\b/i.freeze
    FORMATION_DEED_GENERIC_PATTERN = /\A(?=.*#{FORMATION_DEED_PATTERN.source})(?!.*#{FORMATION_DEED_FORM_PATTERN.source})/i.freeze
    # French "acte constitutif" also names property/security deeds. An
    # explicit mortgage/servitude/usufruct deed is not an entity's formation
    # deed; do not force the WVV unless the question also identifies an entity.
    FORMATION_DEED_NON_ENTITY_PATTERN = /\bacte(?:s)?\s+(?:constitutif(?:s)?|de\s+constitution)\s+(?:d['’](?:(?:un|une)\s+)?|de\s+(?:(?:la|une?)\s+|l['’])?)(?:hypoth[eèé]ques?|servitudes?|usufruit)\b/i.freeze
    FORMATION_DEED_FORM_PATTERNS = {
      bv: /\b(?:bv(?:ba)?|besloten\s+vennootschap|srl)\b/i,
      cv: /\b(?:cv(?:ba)?|coöperatieve\s+vennootschap|société\s+coopérative|coopérative|(?-i:SC))\b/i,
      nv: /\b(?:nv|naamloze\s+vennootschap|société\s+anonyme|(?-i:SA))\b/i,
      vzw: /\b(?:vzw|vereniging\s+zonder\s+winstoogmerk|asbl)\b/i,
      ivzw: /\b(?:ivzw|internationale\s+vereniging|aisbl)\b/i,
      foundation: /\b(?:stichting|fondation)\b/i
    }.freeze
    FORMATION_DEED_DEPENDENCY_PACKS = {
      bv: %w[2:5 2:8 5:1 5:3 5:5 5:8 5:9 5:12],
      cv: %w[2:5 2:8 6:1 6:4 6:6 6:9 6:10 6:13],
      nv: %w[2:5 2:8 7:2 7:4 7:11 7:12 7:14 7:22]
    }.transform_values(&:freeze).freeze
    FORMATION_DEED_FORM_PRIMARY_ARTICLES = {
      bv: %w[2:8 5:12], cv: %w[2:8 6:13], nv: %w[2:8 7:14],
      vzw: %w[2:9 9:2], ivzw: %w[2:10 10:2], foundation: %w[2:11 11:2]
    }.transform_values(&:freeze).freeze
    FORMATION_DEED_DEPENDENCY_ARTICLES = FORMATION_DEED_DEPENDENCY_PACKS.values.flatten.to_set.freeze
    CUSTODY_CONTEXT_PATTERN = /\b(?:kind(?:eren)?|ouder(?:s)?|familie|gezag|voogd|omgang|garde\s+(?:alternée|des\s+enfants)|enfant(?:s)?|parent(?:s)?|autorité|sorgerecht|elter(?:n)?)\b/i.freeze
    POLICE_CUSTODY_CONTEXT_PATTERN = /\b(?:politie|arrestatie|aanhouding|detentie|verhoor|garde\s+[àa]\s+vue|police|arrest|detention|interrogatoire|polize|haft|vernehmung)\w*\b/i.freeze
    MEDICAL_CONTEXT_PATTERN = /\b(?:medisch|medische|geneesmiddel|geneesmiddelen|arts|dokter|pati[eë]nt|recept|voorschrift|médical|médecin|patient|ordonnance|prescription\s+médicale|medizinisch|arzt|rezept|verschreibung)\w*\b/i.freeze
    RENTAL_CONTEXT_PATTERN = /\b(?:huur|huurder|verhuurder|huurcontract|woning|bail|locataire|propriétaire|loyer|location|miet(?:e|er)|vermieter|mietvertrag)\w*\b/i.freeze
    PATIENT_RIGHTS_CONTEXT_PATTERN = /(?=.*\b(?:pati[eë]nt(?:en)?|patient(?:s)?|patients?|patienten)\b)(?=.*\b(?:recht(?:en)?|dossier|toestemming|consent|privacy|inzage|informatie|droits?|dossier\s+médical|consentement|einwilligung|rechte|akte)\b)/i.freeze
    # Refusing a medical treatment or withdrawing consent: the patient rights
    # act, Arts. 8/1 (the right to refuse or withdraw) and 8/2 (a refusal in an
    # advance directive). "Hoe weiger ik een behandeling?" names no patient and
    # no right, so PATIENT_RIGHTS_CONTEXT_PATTERN missed it and the paraphrase
    # went unanswered (Sol 2026-11-20 04:12:53Z). A data-processing or
    # equal-treatment question is not a medical refusal.
    TREATMENT_REFUSAL_PATTERN = /
      \A
      (?!.*(?<![[:alnum:]])(?:gegevens|persoonsgegevens|donn[ée]es|Daten|data|gelijke\s+behandeling|[ée]galit[ée]\s+de\s+traitement|Gleichbehandlung|equal\s+treatment)(?![[:alnum:]]))
      (?=.*(?<![[:alnum:]])(?:behandeling\p{L}*|ingreep|ingrepen|operatie\p{L}*|vaccin\p{L}*|medicatie|bloedtransfusie\p{L}*|reanimatie\p{L}*|chemo\p{L}*|traitements?|soins|op[ée]ration\p{L}*|transfusion\p{L}*|r[ée]animation|Behandlung\p{L}*|Eingriff\p{L}*|Operation\p{L}*|Therapie\p{L}*|Impfung\p{L}*|treatments?|surgery|therapy|vaccination\p{L}*)(?![[:alnum:]]))
      (?=.*(?<![[:alnum:]])(?:weiger\p{L}*|geweigerd|toestemming\s+in(?:trekken|getrokken|te\s+trekken)|refus\p{L}*|retirer\s+(?:mon\s+|son\s+|le\s+)?consentement|lehn\p{L}*|abgelehnt|verweiger\p{L}*|Einwilligung\s+widerruf\p{L}*|declin\p{L}*|withdraw\p{L}*\s+(?:my\s+|the\s+)?consent)(?![[:alnum:]]))
      .*\z
    /imxu.freeze

    # Legal questions often start with a forum introduction or end with a
    # personal opinion. Such scaffolding must not consume the lexical budget
    # or reward an unrelated statute simply because it contains "volgens".
    # Keep compounds (thuiswerk, verblijfsvergunning, ...) intact: only whole
    # conversational tokens are discarded, in all supported query languages.
    # "hoelang" and the "lang" of "hoe lang" ask for a duration; as search
    # terms they found a Flemish gas-network article that says how long its
    # records are kept for "Adoptieverlof hoelang?" (Sol 2026-11-19 11:32:23Z).
    QUERY_STOP_WORDS = Set.new(%w[
                                 wat is de het een op van voor met als in door bij hoe kan mag moet waar wanneer welke welk wie waarom hoeveel
                                 hoelang lang
                                 zijn mijn ik recht hebben rechten onder aan naar tot dit deze die dat jaar jaren er iemand thuis wil willen
                                 weten graag name namelijk rond volgens niet iedere elke zelf bepaalt tijdens gaat valt om nu ook zo nog
                                 kunnen zou wordt worden geeft bestaat bestaan zeggen vraag vragen eigenlijk dus mij uw je jouw onze
                                 le la les un une des du au aux en est sont ce que qui quoi quel quelle quels quelles pour avec dans par sur
                                 sous comment procédure peut peux puis doit dois où quand pourquoi combien mon ma mes votre vos son sa ses
                                 cette ces être avoir quelqu'un quelqu quelquune savoir voudrais souhaite concernant notamment pendant
                                 der das ein eine einer eines den dem und oder zu zum zur im auf von mit für ist sind war
                                 waren sein was wer wo wann warum welche welcher welches kann darf muss soll mein meine ihr ihre
                                 ich jemand wissen möchte während jeweils selbst bezüglich insbesondere
                                 the a an of on for with into from by as are were be been this that these those what which who
                                 where when why how can could may must should do does my your his her their our someone anyone know want
                                 would please about regarding during according whether each every itself myself
                               ]).freeze
    IMPORTANT_SHORT_QUERY_WORDS = (EXACT_CORE_LAW_KEYWORDS | Set.new(%w[rsz bob wet kb mb bw ar])).freeze
    MAX_LEXICAL_TERMS = 12

    # A bounded morphology bridge for FTS5. The production FTS index uses the
    # default tokenizer (no Dutch/French stemmer), so use prefix queries only
    # as a fallback when exact lexical matches are sparse. This avoids a broad
    # stemmer turning ordinary words into noisy search terms.
    FTS_STEM_SUFFIXES = %w[eringen ering ations ation heids heid ement ment ing en er es s e].freeze
    FTS_IRREGULAR_PREFIXES = {
      'belaging' => %w[belaag belag],
      'belaagd' => %w[belaag belag],
      'belagen' => %w[belaag belag]
    }.freeze

    REGIONAL_TAX_NUMACS = Set.new(%w[2013036154 1936033102 1939113002]).freeze
    FLANDERS_TAX_NUMACS = Set.new(%w[2013036154]).freeze
    REGIONAL_TAX_SUBJECT_PATTERN = /\b(?:erfbelasting|erfenisbelasting|successierecht|schenkbelasting|schenkingsrecht|registratiebelasting|registratierecht(?:en)?|verkooprecht|verdeelrecht|onroerende\s+voorheffing|droits?\s+(?:(?:de\s+)?(?:succession|donation|enregistrement|vente)|d['’]enregistrement)|precompte\s+immobilier|précompte\s+immobilier|erbschafts?steuer|schenkungs?steuer|registrierungssteuer|inheritance\s+tax|gift\s+tax|registration\s+tax|property\s+tax)\b/i
    REGIONAL_TAX_GIFT_TERM_PATTERN = /(?<![[:alnum:]])(?:schenking|donation|schenkung|gift)(?![[:alnum:]])/iu
    REGIONAL_TAX_EXPRESSION_PATTERN = /(?<![[:alnum:]])(?:belasting(?:en)?|belast[[:alpha:]]*|rechten?|tax[[:alpha:]]*|imp[oô]t|impos[[:alpha:]]*|fisc[[:alpha:]]*|steuer[[:alpha:]]*|besteuer[[:alpha:]]*|versteuer[[:alpha:]]*)(?![[:alnum:]])/iu
    REGIONAL_TAX_GIFT_CONTEXT_PATTERN = Regexp.union(
      /#{REGIONAL_TAX_GIFT_TERM_PATTERN.source}.{0,40}#{REGIONAL_TAX_EXPRESSION_PATTERN.source}/iu,
      /#{REGIONAL_TAX_EXPRESSION_PATTERN.source}.{0,40}#{REGIONAL_TAX_GIFT_TERM_PATTERN.source}/iu
    )
    REGIONAL_TAX_SUCCESSION_TERM_PATTERN = /(?<![[:alnum:]])(?:erfenis|nalatenschap|successie|héritage|heritage|succession|inheritance|erbschaft)(?![[:alnum:]])/iu
    REGIONAL_TAX_SUCCESSION_CONTEXT_PATTERN = Regexp.union(
      /#{REGIONAL_TAX_SUCCESSION_TERM_PATTERN.source}.{0,40}#{REGIONAL_TAX_EXPRESSION_PATTERN.source}/iu,
      /#{REGIONAL_TAX_EXPRESSION_PATTERN.source}.{0,40}#{REGIONAL_TAX_SUCCESSION_TERM_PATTERN.source}/iu
    )
    SUCCESSION_TAX_PATTERN = /\b(?:erfbelasting|erfenisbelasting|successierecht|erfenis|nalatenschap|successie|droits?\s+(?:de\s+)?succession|héritage|heritage|succession|erbschaft|erbschafts?steuer|inheritance|inheritance\s+tax)\b/i
    REGISTRATION_TAX_PATTERN = /\b(?:schenkbelasting|schenkingsrecht|schenking|registratiebelasting|registratierecht(?:en)?|verkooprecht|verdeelrecht|droits?\s+(?:(?:de\s+)?(?:donation|enregistrement|vente)|d['’]enregistrement)|donation|schenkung|schenkungs?steuer|registrierungssteuer|gift|gift\s+tax|registration\s+tax)\b/i
    # The taxes for which art. 4, § 1 of the special financing act gives the regions the
    # rate, the taxable base and the exemptions: art. 3, first paragraph, 1° to 4° and 6° to
    # 9°, which covers succession duties (4°) and the registration duties (6° to 8°).
    #
    # Deliberately NOT REGIONAL_TAX_SUBJECT_PATTERN. That constant also carries onroerende
    # voorheffing / précompte immobilier / property tax, which is art. 3, 5° and is governed
    # by art. 4, § 2 with its own carve-out forbidding the regions to change the federal
    # kadastraal inkomen. Reusing it would cite the wrong legal basis for a quarter of what
    # it matches.
    REGIONAL_TAX_COMPETENCE_PATTERN =
      Regexp.union(SUCCESSION_TAX_PATTERN, REGISTRATION_TAX_PATTERN).freeze
    # A gift with a tax word beside it (the gate of ReferenceSheets::GIFT_TAX_PACKS): the Flemish gift-tax rates,
    # VCF art. 2.8.4.1.1, become a retrieved source. The fact pack shows them to the model but does not make them
    # citable, and an answer citing them was withheld (evaluation of 11 December 2026). Brussels and Wallonia keep
    # W.Reg. art. 131 and 131bis, which only Fisconet holds.
    GIFT_TAX_RATE_PATTERN = /
      (?=.*\b(?:schenk\p{L}*|droits?\s+de\s+donation|donations?|gifts?)\b)
      (?=.*(?:belast|tarief|heff|fisca|registratierecht|droits?\s+(?:de\s+donation|d['’]enregistrement)|
             imp[ôo]t|tax|steuer|abgabe))
    /ixu
    FLANDERS_REGION_PATTERN = RegionalSearch::REGION_PATTERNS.fetch('vlaamse_codex')
    WALLONIA_REGION_PATTERN = RegionalSearch::REGION_PATTERNS.fetch('wallex')
    BRUSSELS_REGION_PATTERN = RegionalSearch::REGION_PATTERNS.fetch('brussels')
    BRUSSELS_WALLONIA_REGION_PATTERN = Regexp.union(WALLONIA_REGION_PATTERN, BRUSSELS_REGION_PATTERN)
    FOREIGN_SUCCESSION_TAX_SUBJECT_PATTERN = /\b(?:erfbelasting\w*|erfenisbelasting\w*|successierecht\w*|droits?\s+(?:de\s+)?succession|inheritance\s+tax\w*|estate\s+tax\w*|Erbschafts?steuer\w*)\b/iu.freeze
    FOREIGN_SUCCESSION_COUNTRY_PATTERN = /\b(?:USA|(?-i:U\.?S\.?A?\.?|VS)|Verenigde\s+Staten|United\s+States|[ÉE]tats[-\s]+Unis|Vereinigte\w*\s+Staaten|buitenland|abroad|[ée]tranger|Ausland|Canada|Zwitserland|Suisse|Switzerland|Schweiz|Frankrijk|France|Frankreich|Duitsland|Germany|Deutschland|Nederland|Netherlands|Pays[-\s]+Bas|Niederlande|Spanje|Spain|Espagne|Spanien|Italië|Italia|Italie|Italy|Italien|Portugal|Australië|Australia|Australie|Australien|Engeland|England|Royaume[-\s]+Uni|United\s+Kingdom|Verenigd\s+Koninkrijk|Großbritannien)\b/iu.freeze
    FOREIGN_SUCCESSION_RESIDENCE_PATTERN = %r{
      \b(?:woon\w*|wonen|woont|woonde|woonden|verblijft|verbleef|résid\p{L}*|habit\p{L}*|vivait|lived?|living|resid\w*|wohn\w*|lebt\w*)\b[^\n.!?;]{0,65}#{FOREIGN_SUCCESSION_COUNTRY_PATTERN.source}|
      #{FOREIGN_SUCCESSION_COUNTRY_PATTERN.source}[^\n.!?;]{0,45}\b(?:woon\w*|wonen|woont|woonde|woonden|résid\p{L}*|habit\p{L}*|vivait|lived?|living|resid\w*|wohn\w*|lebt\w*)\b
    }ixu.freeze
    FOREIGN_SUCCESSION_DEATH_PATTERN = /\b(?:overled\w*|gestorven|décéd\p{L}*|mort\w*|died|dead|deceased|verstorben|gestorben)\b/iu.freeze
    FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN = %r{
      \A
      (?=.*#{FOREIGN_SUCCESSION_TAX_SUBJECT_PATTERN.source})
      (?=.*(?:
        \b(?:erflater\w*|overleden\w*|défunt\p{L}*|deceased|testator\w*|Verstorbene\w*|Erblasser\w*)\b[^\n.!?;]{0,100}(?:#{FOREIGN_SUCCESSION_RESIDENCE_PATTERN.source})|
        \b(?:achternicht\w*|achterneef\w*|tante\w*|oom\w*|nicht\w*|neef\w*|familielid\w*|moeder|vader|cousin\w*|aunt\w*|uncle\w*|relative\w*|mother|father|Tante\w*|Onkel\w*|Cousine?\w*|Mutter|Vater)\b[^\n.!?;]{0,100}
          (?:#{FOREIGN_SUCCESSION_RESIDENCE_PATTERN.source})
          (?:[^\n.!?;]{0,120}#{FOREIGN_SUCCESSION_DEATH_PATTERN.source}|
             [^\n.!?;]{0,60}[.!?;]\s*(?:she|he|they|ze|zij|hij|il|elle|sie|er)\b[^\n.!?;]{0,100}#{FOREIGN_SUCCESSION_DEATH_PATTERN.source})
      ))
      .*\z
    }imxu.freeze
    PUBLIC_BUDGET_SOURCE_PATTERN = /\b(?:begroting\w*|budget\w*|budgétaire\w*|Haushaltsgesetz\w*|Haushaltsplan\w*)\b/iu.freeze
    PUBLIC_BUDGET_QUERY_PATTERN = /\b(?:begroting\w*|budgetdecreet\w*|budgetwet\w*|public\s+budget\w*|government\s+budget\w*|budget\s+(?:decree|law|de\s+l['’][ée]tat)|budgétaire\w*|Haushaltsgesetz\w*|Haushaltsplan\w*)\b/iu.freeze
    SUCCESSION_PENSION_SOCIAL_INSURANCE_QUERY_PATTERN = /\b(?:sociale\s+zekerheid|sécurité\s+sociale|social\s+(?:security|insurance)|Sozialversicherung\w*|sociale\s+verzekering\w*|assurances?\s+sociales?|\p{L}*pensioen\p{L}*|pension\w*|retirement\w*|retraite\w*|(?-i:Rente\w*)|uitkering\w*|benefit\w*|prestation\w*)\b/iu.freeze
    SUCCESSION_TAX_SOURCE_SUBJECT_PATTERN = /\b(?:erfbelast\p{L}*|erf[-\s]+en\s+schenkbelast\p{L}*|successie\p{L}*|droits?\s+(?:de\s+)?succession|inheritance\s+tax\p{L}*|estate\s+tax\p{L}*|Erbschafts?steuer\p{L}*)\b/iu.freeze
    SUCCESSION_PARTNER_SOURCE_PATTERN = /\b(?:langstlevend\p{L}*|partner\p{L}*|echtgeno(?:ot|te|ten)|samenwon\p{L}*|conjoint\p{L}*|partenaire\p{L}*|[ée]pou(?:x|se)|cohabitant\p{L}*|surviv\p{L}*\s+(?:spouse|partner)|spouse\p{L}*|Lebenspartner\p{L}*|Ehegatt\p{L}*)\b/iu.freeze
    SUCCESSION_SURVIVOR_COHABITANT_QUERY_PATTERN = /\b(?:langstlevend\p{L}*|weduw\p{L}*|veuf\p{L}*|veuve\p{L}*|widow\p{L}*|widower\p{L}*|samenwon\p{L}*|cohabit\p{L}*|surviving\s+(?:spouse|partner)|(?:conjoint|partenaire|[ée]pou(?:x|se))\s+survivant\p{L}*|überlebend\p{L}*\s+(?:Ehegatt\p{L}*|Lebenspartner\p{L}*)|Witwe\p{L}*|Witwer\p{L}*|Lebensgemeinschaft\p{L}*)\b/iu.freeze
    SUCCESSION_PARTNER_RELATIONSHIP_PATTERN = /\b(?:vrouw|man|echtgeno(?:ot|te|ten)|partner\p{L}*|femme|mari|[ée]pou(?:x|se)|conjoint\p{L}*|partenaire\p{L}*|wife|husband|spouse|Ehegatt\p{L}*|Ehefrau|Ehemann|Lebenspartner\p{L}*)\b/iu.freeze
    SUCCESSION_PARTNER_DEATH_PATTERN = Regexp.union(
      FOREIGN_SUCCESSION_DEATH_PATTERN,
      /\b(?:overlijd\p{L}*|décèd\p{L}*|dies|sterb\p{L}*|stirb\p{L}*)\b/iu
    ).freeze
    SUCCESSION_NON_PARTNER_RELATIVE_PATTERN = /\b(?:achternicht\p{L}*|achterneef\p{L}*|tante\p{L}*|oom\p{L}*|nicht\p{L}*|neef\p{L}*|familielid\p{L}*|moeder|vader|cousin\p{L}*|aunt\p{L}*|uncle\p{L}*|relative\p{L}*|mother|father|Tante\p{L}*|Onkel\p{L}*|Cousine?\p{L}*|Mutter|Vater)\b/iu.freeze
    SUCCESSION_REGIONAL_INSTRUMENT_PATTERN = /\b(?:decreet|décret|decree|ordonnantie|ordonnance|ordinance|Dekret)\b/iu.freeze
    SUCCESSION_REFORM_HISTORY_QUERY_PATTERN = /\b(?:hervorm\p{L}*|moderniser\p{L}*|wijzig\p{L}*|historisch\p{L}*|historique\p{L}*|historical|geschichtlich\p{L}*|amend\p{L}*|réform\p{L}*|reform\p{L}*|modifi\p{L}*|Änder\p{L}*|Modernisier\p{L}*)\b/iu.freeze
    SUCCESSION_INSTRUMENT_STATUS_QUERY_PATTERN = /\b(?:nog\s+(?:van\s+kracht|geldig)|geldt\s+nog|huidige\s+(?:status|versie)|actuele\s+(?:status|versie)|current\s+(?:status|version)|still\s+(?:in\s+force|valid|applicable)|toujours\s+(?:en\s+vigueur|valable)|statut\s+actuel|version\s+actuelle|noch\s+(?:in\s+Kraft|gültig)|aktueller?\s+(?:Stand|Status|Fassung))\b/iu.freeze
    FOREIGN_SUCCESSION_SPECIALIST_SOURCE_GATES = [
      [%w[1975092450], /\b(?:Belgi\p{L}*|Belgique|Belgium|Belgien)\b.{0,80}\b(?:Zwitserland|Suisse|Switzerland|Schweiz)\b.{0,100}\b(?:sociale\s+zekerheid|sécurité\s+sociale|social\s+security|Sozialversicherung)\b/iu,
       /\b(?:sociale\s+zekerheid|sécurité\s+sociale|social\s+(?:security|insurance)|Sozialversicherung|pensioen\w*|pension\w*|rente\w*|uitkering\w*|benefit\w*|prestation\w*)\b/iu],
      [%w[2009200916], /\b(?:waarborgregeling|garantie\w*\s+régionale\w*|regional\s+guarantee\w*)\b/iu,
       /\b(?:waarborgregeling|overheidswaarborg\w*|bankgarantie\w*|borgtocht\w*|garantie\w*\s+régionale\w*|regional\s+guarantee\w*|guarantee\s+(?:scheme|loan\w*)|state\s+guarantee\w*|Bürgschaft\w*)\b/iu],
      [[], /\b(?:sociale\s+zekerheid|sécurité\s+sociale|social\s+(?:security|insurance)|Sozialversicherung\w*|sociale\s+verzekering\w*|assurances?\s+sociales?)\b/iu,
       SUCCESSION_PENSION_SOCIAL_INSURANCE_QUERY_PATTERN],
      [[], /\b(?:\p{L}*pensioen\p{L}*|pension\w*|Rentenversicherung\w*|Rentenrecht)\b/iu,
       SUCCESSION_PENSION_SOCIAL_INSURANCE_QUERY_PATTERN],
      [[], PUBLIC_BUDGET_SOURCE_PATTERN, PUBLIC_BUDGET_QUERY_PATTERN]
    ].map(&:freeze).freeze
    # This bounded pack supplies connecting factors before rates. An unknown
    # region admits only these exact applicability rows, with regional labels;
    # it does not admit the surrounding Flemish/residual tariff chapters.
    FOREIGN_SUCCESSION_APPLICABILITY_TARGETS = [%w[1936033102 1], %w[1989021010 5],
                                                %w[2013036154 2.7.3.2.2]].map(&:freeze).freeze
    FOREIGN_SUCCESSION_REGIONAL_LABELS = {
      'nl' => { '1936033102' => 'Brussel / Wallonië (toepasselijkheid te controleren)',
                '2013036154' => 'Vlaanderen (alleen indien de Vlaamse regeling van toepassing is)' },
      'fr' => { '1936033102' => 'Bruxelles / Wallonie (applicabilité à vérifier)',
                '2013036154' => 'Flandre (uniquement si le régime flamand est applicable)' },
      'de' => { '1936033102' => 'Brüssel / Wallonien (Anwendbarkeit zu prüfen)',
                '2013036154' => 'Flandern (nur wenn die flämische Regelung anwendbar ist)' },
      'en' => { '1936033102' => 'Brussels / Wallonia (applicability to be checked)',
                '2013036154' => 'Flanders (only if the Flemish regime applies)' }
    }.transform_values(&:freeze).freeze
    REGIONAL_FAMILY_BENEFIT_PATTERN = /\b(?:groeipakket|kinderbijslag|allocations?\s+familiales|kindergeld|child\s+benefit|family\s+allowance)\b/i
    REGIONAL_HOUSING_NUMACS = Set.new(%w[2018015087 2013A31614 2018201408]).freeze
    HOUSING_CONTEXT_EXCLUDED_NUMACS = Set.new(%w[1978070303]).freeze
    # Keep the established legal vocabulary, but also recognise the colloquial
    # residential wording users actually type.  The added branches require a
    # dwelling term alongside a rental/landlord cue: "appartement" or "huur"
    # alone must not open a regional housing lane (and neither must a car/hall/
    # business rental).  Region selection remains unchanged downstream.
    REGIONAL_HOUSING_SUBJECT_PATTERN = %r{
      \b(?:woninghuur|huurwoning(?:en)?|huurwaarborg|huurcontract|huurder|verhuurder|uithuiszetting|plaatsbeschrijving|bail\s+(?:d['’]habitation|de\s+residence|de\s+résidence)|locataire|bailleur|garantie\s+locative|expulsion|état\s+des\s+lieux|mietvertrag|mietkaution|mieterh[oö]hung|mieter|vermieter|wohnungsmiete|kurzzeitmiete|mietdauer|tenant|landlord|rental\s+deposit|residential\s+(?:rent|lease|tenancy)|short-term\s+rental|eviction|property\s+inventory|condition\s+report)\b
      |
      \b(?:huur|huren|huurde)\b
      (?:(?!\b(?:auto|wagen|kantoor|winkel|bedrijf|zaal|hal|loods|commercieel|business|office|shop|car)\w*\b)[^.!?,;\n]){0,45}
      \b(?:appartement|woning|huis)\b
      |
      \b(?:appartement|woning|huis)\b
      (?:(?!\b(?:auto|wagen|kantoor|winkel|bedrijf|zaal|hal|loods|commercieel|business|office|shop|car)\w*\b)[^.!?,;\n]){0,45}
      \bgehuurd\b
      |
      \bhuisbaas\b
      (?:(?!\b(?:kantoor|winkel|bedrijf|zaal|hal|loods|commercieel|business|office|shop)\w*\b)[^.!?,;\n]){0,45}
      \b(?:appartement|woning|huis)\b
      |
      \b(?:appartement|woning|huis)\b
      (?:(?!\b(?:kantoor|winkel|bedrijf|zaal|hal|loods|commercieel|business|office|shop)\w*\b)[^.!?,;\n]){0,45}
      \bhuisbaas\b
    }ix
    # An explicit residential tenancy in solely Flanders is a sufficient core
    # intent, even when the ordinary catalogue has no "huurwoning" key. Do not
    # turn a CV application, owner-occupied heating or commercial lease into
    # a residential-rental answer. Comparisons keep their ordinary retrieval.
    FLANDERS_RESIDENTIAL_RENTAL_PATTERN = %r{
      \A
      (?=.*#{FLANDERS_REGION_PATTERN.source})
      (?!.*(?:#{BRUSSELS_WALLONIA_REGION_PATTERN.source}))
      (?!.*#{RegionalSearch::UNSUPPORTED_GERMAN_COMMUNITY_PATTERN.source})
      (?=.*\b(?:
        woninghuur(?:decreet)?|huurwoning(?:en)?|huurhuis|huurappartement|
        bail\s+(?:d['’]habitation|de\s+r[ée]sidence)|logement\s+(?:lou[ée]|en\s+location)|
        residential\s+(?:rent|lease|tenancy)|rental\s+(?:home|dwelling|apartment)|
        rented\s+(?:home|dwelling|apartment)|wohnungsmiete|mietwohnung|
        rent(?:ing)?\s+(?:a|an|the|my|our)\s+(?:home|house|apartment|dwelling)|
        huur(?:en)?\s+(?:een|de|mijn|onze)\s+(?:woning|huis|appartement)|
        loue(?:r|nt)?\s+(?:un|une|le|la|mon|ma|notre)\s+(?:logement|maison|appartement)|
        miete(?:n)?\s+(?:eine?|meine?|unsere?)\s+(?:wohnung|haus)
      )\b|
      # English Reddit questions often say only “landlord/tenant + lease”
      # and put the residential cue in a separate sentence (for example,
      # “Landlord gave notice ... on a registered lease ... apartment”).
      # Require all three facts so a commercial or railway management
      # contract cannot activate the residential regional lane.
      (?=.*\b(?:lease|tenancy|huurcontract|huurovereenkomst|geregistreerde\s+huur|bail|mietvertrag|[\p{L}\p{N}_-]+mietvertrag)\b)
      (?=.*\b(?:landlord|tenant|verhuurder|huurder|huisbaas|bailleur|locataire|vermieter|mieter)\b)
      (?=.*\b(?:apartment|appartment|flat|home|house|dwelling|appartement|woning|huis|logement|maison|wohnung|haus)\b)
      )
      (?!.*\b(?:do\s+not|don't|never)\s+rent(?:ing)?\s+(?:a|an|the|my|our)\s+(?:home|house|apartment|dwelling)\b)
      (?!.*\b(?:handelshuur|bail\s+commercial|commercial\s+(?:lease|rent|tenancy|rental)|gewerbe(?:raum)?miete|gesch[aä]ftsmiete)\b)
      .*\z
    }imxu.freeze
    FLANDERS_RENTAL_APPLICATION_PATTERN = %r{
      \A(?=#{FLANDERS_RESIDENTIAL_RENTAL_PATTERN.source})
      (?=.*\b(?:cv|curriculum\s+vitae|document(?:en|s)?|gegevens|informatie|information|donn[ée]es|unterlagen|angaben)\b)
      (?=.*\b(?:aanvraag|kandidaat[\s-]huurder|candidature|candidat[\s-](?:locataire|preneur)|application|prospective\s+tenant|bewerbung|mietinteressent)\b)
      .*\z
    }imxu.freeze
    FLANDERS_RENTAL_MAINTENANCE_PATTERN = %r{
      \A(?=#{FLANDERS_RESIDENTIAL_RENTAL_PATTERN.source})
      (?=.*\b(?:onderhoud|herstelling(?:en)?|herstellen|reparatie(?:s)?|repareren|entretien|r[ée]paration(?:s)?|maintenance|repairs?|reparatur(?:en)?|wartung|instandhaltung)\b)
      .*\z
    }imxu.freeze

    # These provisions belong to the main-residence regime, not student
    # leases. A dated pre-2019 contract must retain ordinary retrieval rather
    # than receiving current-regime pins. Merely naming the 2018 decree is
    # not a historical-contract signal.
    RESIDENTIAL_LEASE_WORD_PATTERN = /\b(?:huurcontract|huurovereenkomst|woninghuur|bail|mietvertrag|lease|tenancy)\b/i.freeze
    RESIDENTIAL_LEASE_HISTORY_WORD_PATTERN = %r{(?:#{RESIDENTIAL_LEASE_WORD_PATTERN.source}|geregistreerde\s+huur|[\p{L}\p{N}_-]+mietvertrag)}i.freeze
    HISTORICAL_RESIDENTIAL_LEASE_PATTERN = %r{
      #{RESIDENTIAL_LEASE_HISTORY_WORD_PATTERN.source}
      [^.!?;]{0,30}\b(?:signed|started|began|commenced|concluded|entered\s+into|dated|from|ondertekend|afgesloten|aangegaan|ingegaan|begonnen|sinds|van|sign[ée]|conclu|commenc[ée]|depuis|unterzeichnet|abgeschlossen|begonnen|seit)\b
      [^.!?;]{0,15}(?<!\d)(?:19\d{2}|200\d|201[0-8])(?!\d)
      |
      (?<!\d)(?:19\d{2}|200\d|201[0-8])(?!\d)[^.!?;]{0,25}
      \b(?:signed|started|concluded|ondertekende|sloot|begon|sign[ée]|conclu|unterzeichnet|abgeschlossen)\b
      [^.!?;]{0,20}#{RESIDENTIAL_LEASE_HISTORY_WORD_PATTERN.source}
    }ixu.freeze
    FLANDERS_CURRENT_MAIN_RESIDENCE_RENTAL_PATTERN = %r{
      \A(?=#{FLANDERS_RESIDENTIAL_RENTAL_PATTERN.source})
      (?!.*\b(?:student(?:en)?(?:huur|woning|kamer|koten|kot|en)?|kot|koten|kotbaas|kotstudent\w*|student\s+(?:lease|tenancy|housing|accommodation)|bail\s+[ée]tudiant|logement\s+[ée]tudiant|[ée]tudiant(?:e)?|studenten(?:mietvertrag|wohnung|wohnheim)|studierenden(?:miete|wohnung))\b)
      (?!.*(?:#{HISTORICAL_RESIDENTIAL_LEASE_PATTERN.source}))
      .*\z
    }imxu.freeze
    SHORT_RESIDENTIAL_LEASE_DURATION_PATTERN = %r{
      \b(?:short[\s\p{Pd}]?(?:term|duration)|kort(?:e|lopend(?:e)?)|courte\s+dur[ée]e|kurzfristig(?:en|er|e)?)\s+(?:residential\s+)?(?:lease|tenancy|huurcontract|huurovereenkomst|bail|mietvertrag)\b
      |
      #{RESIDENTIAL_LEASE_WORD_PATTERN.source}\s+(?:of\s+short\s+duration|de\s+courte\s+dur[ée]e|van\s+korte\s+duur)\b
      |
      \b(?:1|2|3|one|two|three|[ée][ée]n|twee|drie|un|une|deux|trois|ein(?:en|em|e)?|zwei|drei)[\s\p{Pd}]+(?:year(?:s)?|jaar|jaren|an(?:s)?|jahr(?:e|en)?)[\s\p{Pd}]+(?:lease|tenancy|huurcontract|huurovereenkomst|bail|mietvertrag)\b
      |
      \b(?:[1-9]|[12]\d|3[0-6])[\s\p{Pd}]+(?:month(?:s)?|maand(?:en)?|mois|monat(?:e|en)?)[\s\p{Pd}]+(?:lease|tenancy|huurcontract|huurovereenkomst|bail|mietvertrag)\b
      |
      #{RESIDENTIAL_LEASE_WORD_PATTERN.source}\s+(?:(?:of|for|lasting|van|voor|de|pour|von|f[üu]r|[üu]ber)\s+|d['’])?(?:a\s+)?
      (?:1|2|3|one|two|three|[ée][ée]n|twee|drie|un|une|deux|trois|ein(?:en|em|e)?|zwei|drei)[\s\p{Pd}]+(?:year(?:s)?|jaar|jaren|an(?:s)?|jahr(?:e|en)?)\b
      |
      #{RESIDENTIAL_LEASE_WORD_PATTERN.source}\s+(?:(?:of|for|lasting|van|voor|de|pour|von|f[üu]r|[üu]ber)\s+)?(?:[1-9]|[12]\d|3[0-6])[\s\p{Pd}]+(?:month(?:s)?|maand(?:en)?|mois|monat(?:e|en)?)\b
    }ixu.freeze
    RESIDENTIAL_LEASE_NONREGISTRATION_PATTERN = %r{
      \b(?:unregistered|ongeregistreerd(?:e)?|niet\s+geregistreerd(?:e)?|non\s+enregistr[ée]|nicht\s+registriert(?:en|er|e)?)\s+#{RESIDENTIAL_LEASE_WORD_PATTERN.source}
      |
      #{RESIDENTIAL_LEASE_WORD_PATTERN.source}\s+(?:(?:is|was|has|have|been|yet|werd|wordt|est|[ée]t[ée]|n['’]a|n['’]est|n['’][ée]tait|a|[ée]tait|ist|wurde)\s+){0,4}
      (?:not|never|isn't|wasn't|hasn't|niet|nooit|pas|jamais|non|nicht|nie)\s+(?:(?:been|yet|[ée]t[ée]|encore|noch)\s+){0,3}(?:registered|geregistreerd|enregistr[ée]|registriert)\b
      |
      \b(?:not|never|didn't|niet|nooit|pas|jamais|nicht|nie)\s+(?:register|registreren|enregistrer|registrieren)\s+(?:(?:the|my|our|het|mijn|ons|le|mon|notre|den|meinen|unseren)\s+)?#{RESIDENTIAL_LEASE_WORD_PATTERN.source}
      |
      #{RESIDENTIAL_LEASE_WORD_PATTERN.source}[^.!?;]{0,45}\b(?:non[\s\p{Pd}]registration|niet[\s\p{Pd}]registratie|non[\s\p{Pd}]enregistrement|nichtregistrierung)\b
    }ixu.freeze
    RESIDENTIAL_LEASE_REGISTRATION_PATTERN = %r{
      #{RESIDENTIAL_LEASE_NONREGISTRATION_PATTERN.source}
      |
      #{RESIDENTIAL_LEASE_WORD_PATTERN.source}\s+(?:(?:is|was|has|have|been|not|never|yet|niet|nooit|werd|wordt|est|[ée]t[ée]|pas|jamais|n['’]a|a|[ée]tait|ist|wurde|nicht|nie|noch)\s+){0,6}(?:registered|geregistreerd|enregistr[ée]|registriert)\b
      |
      \b(?:register|registered|registreren|registreert|enregistrer|enregistr[ée]|registrieren|registriert)\s+(?:(?:the|my|our|het|mijn|ons|le|mon|notre|den|meinen|unseren)\s+)?#{RESIDENTIAL_LEASE_WORD_PATTERN.source}
      |
      \b(?:registration|registratie|enregistrement|registrierung)\s+(?:of|van|de|des)\s+(?:(?:the|my|our|het|mijn|ons|mon|notre|meines|unseres)\s+)?#{RESIDENTIAL_LEASE_WORD_PATTERN.source}
    }ixu.freeze
    RESIDENTIAL_EARLY_TERMINATION_PATTERN = /\b(?:early\s+(?:termination|departure|ending)|(?:leave|leaving|end|ending|terminate)\s+early|opzeg(?:gen|ging)?|vroegtijdig(?:e)?|be[ëe]indig\w*|r[ée]sili(?:er|ation)|quitter\s+avant|vorzeitig|k[üu]ndig(?:en|ung))\b/i.freeze
    FLANDERS_SHORT_RENTAL_TERMINATION_PATTERN = %r{
      \A(?=#{FLANDERS_CURRENT_MAIN_RESIDENCE_RENTAL_PATTERN.source})
      (?=.*(?:#{SHORT_RESIDENTIAL_LEASE_DURATION_PATTERN.source}))
      (?=.*(?:#{RESIDENTIAL_EARLY_TERMINATION_PATTERN.source}|#{RESIDENTIAL_LEASE_NONREGISTRATION_PATTERN.source}))
      .*\z
    }imxu.freeze
    FLANDERS_RENTAL_REGISTRATION_PATTERN = %r{
      \A(?=#{FLANDERS_CURRENT_MAIN_RESIDENCE_RENTAL_PATTERN.source})
      (?=.*(?:#{RESIDENTIAL_LEASE_REGISTRATION_PATTERN.source}))
      .*\z
    }imxu.freeze
    FLANDERS_RENTAL_HABITABILITY_PATTERN = %r{
      \A(?=#{FLANDERS_CURRENT_MAIN_RESIDENCE_RENTAL_PATTERN.source})
      (?=.*\b(?:mou?ld|schimmel|moisissure(?:s)?|habitability|uninhabitable|onbewoonbaar|onbewoonbaarheid|bewoonbaarheid|insalubrit[ée]|inhabitabilit[ée]|salubrit[ée]|unbewohnbar|bewohnbarkeit|housing\s+inspection|woninginspectie|wooninspectie|conformiteits(?:onderzoek|attest)|inspection\s+du\s+logement|wohnungsinspektion)\b)
      .*\z
    }imxu.freeze
    # A standard (long) Flemish lease question can concern a landlord's
    # proposed sale, personal occupation, renovation or no-motive notice. A
    # sale itself is not a termination ground; the matcher only makes the
    # relevant notice/ground provisions available for that distinction. The
    # existing short-
    # lease matcher intentionally does not cover a five-year lease, so keep
    # this as a separate, explicit residential route. It requires the named
    # Flemish region, a landlord/tenant relationship, a dwelling and both a
    # notice/termination cue and a sale/occupation/renovation cue; a generic
    # business or railway contract must not enter this lane.
    FLANDERS_LANDLORD_TERMINATION_PATTERN = %r{
      \A(?=#{FLANDERS_CURRENT_MAIN_RESIDENCE_RENTAL_PATTERN.source})
      (?!.*(?:#{SHORT_RESIDENTIAL_LEASE_DURATION_PATTERN.source}))
      (?=.*\b(?:landlord|verhuurder|huisbaas|bailleur|vermieter)\b)
      (?=.*\b(?:notice|préavis|opzeg\w*|terminate\w*|end\w*|leave\w*|evict\w*|be[ëe]indig\w*|r[ée]sili\w*|k[üu]ndig\w*)\b)
      (?=.*\b(?:sale|sell\w*|sold|verkop\w*|verkoop\w*|vente|vendre\w*|vendu|verkauf\w*|verkaufen\w*|occupation|occupy\w*|personal\s+use|eigen\s+gebruik|renovat\w*|travaux|renovation|renovatie)\b)
      .*\z
    }imxu.freeze
    # A sale also raises the distinct transfer-to-the-buyer rule (Art. 38),
    # even when the tenant is not asking about termination. Keep this
    # relationship and dwelling gate separate from the notice/ground route.
    FLANDERS_LANDLORD_SALE_TRANSFER_PATTERN = %r{
      \A(?=#{FLANDERS_CURRENT_MAIN_RESIDENCE_RENTAL_PATTERN.source})
      (?=.*\b(?:landlord|verhuurder|huisbaas|bailleur|vermieter)\b)
      (?=.*\b(?:sale|sell\w*|sold|verkop\w*|verkoop\w*|vente|vendre\w*|vendu|verkauf\w*|verkaufen\w*)\b)
      .*\z
    }imxu.freeze
    # Notice/compensation and habitability rules sit in Title II. Supplying
    # them without its applicability and mandatory-law provisions left the
    # model unable to evaluate a contradictory twelve-month contractual fee.
    # Keep the same main-residence, region and historical-contract gates.
    FLANDERS_RENTAL_SCOPE_PATTERN = Regexp.union(
      FLANDERS_SHORT_RENTAL_TERMINATION_PATTERN,
      FLANDERS_RENTAL_REGISTRATION_PATTERN,
      FLANDERS_RENTAL_HABITABILITY_PATTERN,
      FLANDERS_LANDLORD_TERMINATION_PATTERN,
      FLANDERS_LANDLORD_SALE_TRANSFER_PATTERN
    ).freeze
    # A focused residential-tenancy question can contain broad terms such as
    # "registration", "inspection" and "address".  Those terms are common
    # in education and administrative-law documents too, so vector/lexical
    # retrieval must not use them as a licence to fill the legal answer with a
    # foreign domain.  This deliberately recognises the *candidate source*,
    # rather than maintaining a blacklist of document numbers: a federal
    # provision that actually concerns a lease remains available alongside the
    # governing regional code.
    RESIDENTIAL_HOUSING_SOURCE_PATTERN = /\b(?:woning\w*|woon\w*|logement\w*|habitat\w*|r[ée]siden\w*|\
      dwelling\w*|housing\w*|habitation\w*|wohn\w*)\b/ixu.freeze
    RESIDENTIAL_TENANCY_RELATIONSHIP_PATTERN = %r{
      (?=.*\b(?:huur\w*|bail\w*|locat\w*|lease\w*|rental\w*|miet\w*)\b)
      (?=.*\b(?:huurder\w*|verhuurder\w*|tenant\w*|landlord\w*|locataire\w*|bailleur\w*|mieter\w*|vermieter\w*)\b)
    }ixu.freeze
    LANDLORD_TERMINATION_QUERY_PATTERN = %r{
      \b(?:landlord|verhuurder|huisbaas|bailleur|propri[ée]taire|vermieter)\b[^.!?;\n]{0,60}
      \b(?:terminate\w*|cancel\w*|end(?:s|ing)?|evict\w*|opzeg\w*|be[ëe]indig\w*|r[ée]sili\w*|expuls\w*|k[üu]ndig\w*)\b
      |
      \b(?:termination|opzegging|r[ée]siliation|k[üu]ndigung)\s+(?:by|door|par|durch)\s+(?:(?:the|de|le|den)\s+)?(?:landlord|verhuurder|bailleur|vermieter)\b
    }ixu.freeze
    RENTAL_DEPOSIT_ABSENCE_CLAUSE_PATTERN = %r{
      \bno\s+(?:rental\s+)?deposit\s+(?:(?:was|has\s+been)\s+)?(?:requested|asked\s+for|paid|provided)\b
      |\b(?:er\s+(?:is|werd)\s+)?geen\s+(?:huur)?waarborg\s+(?:(?:werd|is)\s+)?(?:gevraagd|betaald|gestort)\b
      |\baucune\s+garantie\s+locative\s+(?:n['’]a\s+[ée]t[ée]\s+)?(?:demand[ée]e|vers[ée]e)\b
      |\bkeine\s+mietkaution\s+(?:wurde\s+)?(?:verlangt|gezahlt|bezahlt)\b
    }ixu.freeze
    RENTAL_DEPOSIT_SUBJECT_PATTERN = /\b(?:deposit|huurwaarborg|waarborg|garantie\s+locative|mietkaution|kaution)\b/iu.freeze
    FLANDERS_PLANNING_NUMACS = Set.new(%w[2009A35738 2014036510 2010035645 2010035576]).freeze
    REGIONAL_PLANNING_SUBJECT_PATTERN = /\b(?:ruimtelijke\s+ordening|stedenbouw\w*|omgevingsvergunning|bouwvergunning|verkavelingsvergunning|planologisch\w*|aménagement\s+du\s+territoire|urbanisme|permis\s+(?:d['’])?(?:urbanisme|environnement)|spatial\s+planning|planning\s+permission|planning\s+permits?|building\s+permits?|environmental\s+permits?|raumordnung|baugenehmigung\w*|bauerlaubnis|umgebungsgenehmigung\w*|städtebau\w*)\b/i

    # Shared by pin eligibility, source scoping and regional-lane selection.
    # A browser pop-up is not a commercial lease; the joined Dutch term
    # "pop-uphuur" and explicit short-commercial-lease titles are.
    SHORT_COMMERCIAL_SUBJECT_PATTERN = %r{
      (?=
        .*\bpop[\s\p{Pd}]?ups?\b
      )
      (?=
        .*\b(?:huur|hur(?:en)?|winkel|handelszaak|handelshuur|zaak|locat\w*|bail|commerce|lease|rent(?:al)?|shop|miet\w*|geschäft\w*)\b
      )
      |
      \bpop[\s\p{Pd}]?up(?:huur|huurovereenkomst(?:en)?|leases?|miete(?:n)?)\b
      |
      \b(?:
        handelshuur\s+(?:van\s+)?korte\s+duur |
        huur\s+van\s+korte\s+duur\s+voor\s+handel |
        (?:bail\s+commercial|baux\s+commerciaux)\s+de\s+courte\s+dur[eé]e |
        short[\s-]term\s+commercial\s+(?:lease|rent(?:al)?) |
        commercial\s+(?:lease|rent(?:al)?)\s+(?:of\s+)?short\s+duration |
        kurz(?:zeitige[rsnm]?|fristige[rsnm]?|zeit)\s+(?:gewerbe(?:raum)?miete|gesch[aä]ftsmiete|gewerbliche[rsnm]?\s+miete)
      )\b
    }imxu.freeze

    # The applicability provision of each distinct regional short-commercial
    # lease regime. These are source candidates, not a choice of jurisdiction:
    # an unqualified overview receives all three labelled regimes, whereas a
    # named/comparative question receives only the jurisdictions it names.
    # Source text is fetched from Article; no legal wording is manufactured.
    REGIONAL_SHORT_COMMERCIAL_TARGETS = [
      %w[2016036108 2].freeze,
      %w[2018201406 1].freeze,
      %w[2019041090 2].freeze
    ].freeze
    REGIONAL_SHORT_COMMERCIAL_LABELS = {
      'nl' => { '2016036108' => 'Vlaanderen', '2018201406' => 'Wallonië', '2019041090' => 'Brussel' },
      'fr' => { '2016036108' => 'Flandre', '2018201406' => 'Wallonie', '2019041090' => 'Bruxelles' },
      'de' => { '2016036108' => 'Flandern', '2018201406' => 'Wallonien', '2019041090' => 'Brüssel' },
      'en' => { '2016036108' => 'Flanders', '2018201406' => 'Wallonia', '2019041090' => 'Brussels' }
    }.freeze

    # Verified provisions of the three residential lease regimes, per topic,
    # read in laws.prod on 2026-10-17 (in force, Dutch and French rows):
    #   rent increase  Flanders, Woninghuurdecreet art. 34 (Indexatie) and 35
    #                  (Herziening van de huurprijs); Brussels, Huisvestingscode
    #                  art. 224/2 (Indexering) and 240 (herziening); Wallonia,
    #                  woninghuurdecreet art. 57 (indexation of a main-residence
    #                  lease, under art. 26) and 58 (revision);
    #   deposit        art. 37 (Huurwaarborg), 248 and 62, then Brussels
    #                  art. 249 (placing and releasing the deposit, missing
    #                  from the 1.0.2 QA's july-282);
    #   termination    art. 20 (by the tenant) and 17 (by the landlord for own
    #                  use), 237 and 55, which cover both sides.
    # Owner rule (2026-10-17): an answer on a regional subject always mentions
    # all three regions. These are therefore never narrowed to a named region;
    # a named region's provisions only come first. Each topic lists one
    # provision per region before the second ones, so a five-source budget
    # keeps every region. Without them the regional-housing scope drops all
    # three statutes from every lane when no region is named: "Mag mijn
    # verhuurder de huurprijs verhogen?" (a suggested question) was answered
    # from social-housing rules on 2026-10-17 and refused three times by the
    # citation guard.
    # A question for the statutory definition of the ordinary employment
    # contract: the noun phrase must end there (punctuation, the end, or a
    # conjunction starting another question), so "What is an employment
    # contract notice period?" or "Wat is een arbeidsovereenkomst voor
    # studenten?" (a subtype with its own definition) do not match, while
    # "Wat is een arbeidsovereenkomst en wat is de opzegtermijn?" does. Each
    # language takes its own conjunctions (root 2026-10-19 21:26:42): French
    # "en" opens a subtype ("contrat de travail en alternance", "en tant
    # qu'étudiant"), where Dutch "en" joins another question.
    EMPLOYMENT_CONTRACT_DEFINITION_PATTERN = %r{
      (?:\bwat\s+is\s+(?:een|de|het)\s+arbeids(?:overeenkomst|contract)
        |\bdefinitie\s+(?:van\s+(?:een|de|het)\s+)?arbeids(?:overeenkomst|contract))
      (?=[[:space:]]*(?:[?.!;,]|\z)|[[:space:]]+(?:en|of)[[:space:]])
      |(?:\bqu['’]est[-\s]ce\s+qu(?:['’][[:space:]]*un|e\s+le)\s+contrat\s+de\s+travail
        |\bd[ée]finition\s+(?:du|d['’][[:space:]]*un)\s+contrat\s+de\s+travail)
      (?=[[:space:]]*(?:[?.!;,]|\z)|[[:space:]]+(?:et|ou)[[:space:]])
      |(?:\bwhat\s+is\s+(?:an?|the)\s+(?:employment|labou?r)\s+contract
        |\bdefinition\s+of\s+(?:an?|the)\s+(?:employment|labou?r)\s+contract)
      (?=[[:space:]]*(?:[?.!;,]|\z)|[[:space:]]+(?:and|or)[[:space:]])
    }ix.freeze
    REGIONAL_RENT_INCREASE_TARGETS = [
      %w[2018015087 34].freeze, %w[2013A31614 224/2].freeze, %w[2018201408 57].freeze,
      %w[2018015087 35].freeze, %w[2013A31614 240].freeze, %w[2018201408 58].freeze
    ].freeze
    # Rent indexation (held-out 1390, "Huurindexatie berekenen?"): first each
    # region's indexation rule, Flanders Art. 34, Brussels Art. 224/2 and
    # Wallonia Art. 26 (the formula that Art. 57 applies), then the Flemish
    # energy-label correction from 1 October 2023 (Art. 4 of the decree of
    # 3 October 2022) and Walloon Art. 57. Read in laws.prod on 2026-10-19:
    # one Dutch and one French row each, no variant, the laws neither
    # repealed nor amending (is_abolished 0, is_modification 0). Art. 3 of the
    # 2022 decree, the restriction of 1 October 2022 to 30 September 2023,
    # has expired and is no target.
    REGIONAL_RENT_INDEXATION_TARGETS = [
      %w[2018015087 34].freeze, %w[2013A31614 224/2].freeze, %w[2018201408 26].freeze,
      %w[2022033702 4].freeze, %w[2018201408 57].freeze
    ].freeze
    REGIONAL_RENTAL_DEPOSIT_TARGETS = [
      %w[2018015087 37].freeze, %w[2013A31614 248].freeze, %w[2018201408 62].freeze,
      %w[2013A31614 249].freeze
    ].freeze
    REGIONAL_RENTAL_TERMINATION_TARGETS = [
      %w[2018015087 20].freeze, %w[2013A31614 237].freeze, %w[2018201408 55].freeze,
      %w[2018015087 17].freeze
    ].freeze
    # Defects, repairs and maintenance of the rented dwelling, read in
    # laws.prod on 2026-10-19 (in force, Dutch rows): Flanders art. 25
    # (landlord) and 26 (tenant), Brussels art. 219 (state of the dwelling)
    # and 223 (repairs and maintenance), Wallonia art. 7 (landlord) and 8
    # (repairs charged to each party); then Flanders art. 28 (use as a good
    # householder). Catalogue item july-280 ("Rechten huurder bij gebreken?")
    # received none of them and a future Book 7 article instead.
    REGIONAL_RENTAL_REPAIR_TARGETS = [
      %w[2018015087 25].freeze, %w[2013A31614 219].freeze, %w[2018201408 7].freeze,
      %w[2018015087 26].freeze, %w[2013A31614 223].freeze, %w[2018201408 8].freeze,
      %w[2018015087 28].freeze
    ].freeze
    # A tenant's rights or duties in general. Sol 2026-12-02 06:42:16Z, on the owner's own reading of the live replay of
    # "Wat zijn mijn rechten bij een huurcontract?" (1.1.140): the only Flemish card was a social-housing annex
    # (2017010811), and the answer said the general rules of a Flemish private lease were missing. No topic above
    # matched, so the regional-housing scope left no private-lease statute of any region. Read in laws.prod on
    # 2026-12-02, Dutch and French rows, the laws in force: Flanders art. 12 (delivery in a good state and the
    # conformity requirement) of the Woninghuurdecreet, Brussels art. 219 (the state of the rented dwelling and its
    # elementary requirements) of the Housing Code, Wallonia art. 7 (the landlord delivers, maintains and secures quiet
    # enjoyment) of the decree on the residential lease; then Flanders art. 14 (quiet enjoyment), art. 3.1 of the
    # Vlaamse Codex Wonen van 2021 (the dwelling-quality requirements, Sol: "any dwelling-quality point in the Codex")
    # and Wallonia art. 9 (the elementary requirements of safety, health and habitability).
    REGIONAL_RENTAL_RIGHTS_TARGETS = [
      %w[2018015087 12].freeze, %w[2013A31614 219].freeze, %w[2018201408 7].freeze,
      %w[2018015087 14].freeze, %w[2020A43545 3.1].freeze, %w[2018201408 9].freeze
    ].freeze
    REGIONAL_HOUSING_LABELS = {
      'nl' => { '2018015087' => 'Vlaanderen', '2013A31614' => 'Brussel', '2018201408' => 'Wallonië', '2022033702' => 'Vlaanderen',
                '2020A43545' => 'Vlaanderen' },
      'fr' => { '2018015087' => 'Flandre', '2013A31614' => 'Bruxelles', '2018201408' => 'Wallonie', '2022033702' => 'Flandre',
                '2020A43545' => 'Flandre' },
      'de' => { '2018015087' => 'Flandern', '2013A31614' => 'Brüssel', '2018201408' => 'Wallonien', '2022033702' => 'Flandern',
                '2020A43545' => 'Flandern' },
      'en' => { '2018015087' => 'Flanders', '2013A31614' => 'Brussels', '2018201408' => 'Wallonia', '2022033702' => 'Flanders',
                '2020A43545' => 'Flanders' }
    }.freeze
    # A rent increase, indexation or revision, in the four site languages.
    RENT_INCREASE_PATTERN = %r{
      \b(?:
        huur(?:prijs)?(?:verhoging|indexatie|indexering|herziening|stijging)
        | (?:verhoging|indexatie|indexering|herziening|stijging|aanpassing)\s+(?:van\s+(?:de\s+|mijn\s+|onze\s+|uw\s+)?)?huur(?:prijs)?\b
        | huur(?:prijs)?\b[^.!?\n]{0,40}\b(?:verho(?:gen|ogt|ogd|ogde)|indexe(?:ren|ert|erde)|geïndexeerd|herzien|optrekken|opgetrokken|stijgen|stijgt|aanpassen|aangepast)\b
        | (?:verho(?:gen|ogt|ogd)|indexe(?:ren|ert)|herzien|optrekken)\b[^.!?\n]{0,40}\bhuur(?:prijs)?\b
        | loyers?\b[^.!?\n]{0,40}\b(?:augment\w*|index\w*|révis\w*|revis\w*|hausse)
        | (?:augment\w*|index\w*|révis\w*|revis\w*|hausse)\b[^.!?\n]{0,40}\bloyers?\b
        | rent\b[^.!?\n]{0,40}\b(?:increase\w*|raise\w*|index\w*|review\w*)
        | (?:increas\w*|rais\w*|index\w*)\b[^.!?\n]{0,40}\brent\b
        | miete\w*\b[^.!?\n]{0,40}\b(?:erhöh\w*|index\w*)
        | (?:erhöh\w*|index\w*)\b[^.!?\n]{0,40}\bmiete\w*\b
      )
    }xi
    # Indexation within a rent-increase question (indexatie, indexering,
    # indexation, Indexierung, geïndexeerd); rental_topic? binds it to the
    # lease.
    RENT_INDEXATION_WORD_PATTERN = /index|geïndexeerd/i
    # Lease words; deposit and termination wording counts only beside one.
    RENTAL_CONTEXT_TERMS = '(?:huur\w*|verhuur\w*|huisbaas|loyer\w*|bail\w*|locat\w*|propriétaire|rent\w*|tenan\w*|landlord\w*|lease\w*|miet\w*|vermiet\w*)'
    RENTAL_LEASE_TERM_PATTERN = /\b#{RENTAL_CONTEXT_TERMS}\b/i
    # Defects, repairs and maintenance; "schade" stays a deposit word.
    RENTAL_REPAIR_TERM_PATTERN = /\b(?:gebrek\w*|herstelling\w*|herstellen|hersteld|reparatie\w*|repareren|onderhoud(?:s|en)?|defect\w*|vocht\w*|schimmel\w*|lekk\w*|lekt|défaut\w*|vices?|réparation\w*|réparer|entretien|humidité|moisissure\w*|fuites?|defects?|repairs?|maintenance|damp|mou?ld|leak\w*|mängel|mangel|reparatur\w*|instandhaltung|feuchtigkeit)\b/i
    RENTAL_DEPOSIT_TERM_PATTERN = /\b(?:huurwaarborg\w*|huurborg\w*|waarborg\w*|borgsom\w*|garanties?\s+locatives?|garantie|cautions?|deposits?|mietkaution\w*|kaution)\b/i
    # "zeg ... op" is the split form of opzeggen; "congé" is the French notice.
    RENTAL_TERMINATION_TERM_PATTERN = /\b(?:opzeg\w*|opgezegd\w*|vooropzeg\w*|zeg(?:t|de|den)?\s+(?:\S+\s+){0,6}?op(?=\s*(?:[.?!,;]|\z))|beëindig\w*|stopzetten|résili\w*|préavis|cong[ée]s?|mettre\s+fin|termin\w*|notice|kündig\w*)\b/i
    # A tenant's rights or duties in general, beside a lease word (REGIONAL_RENTAL_RIGHTS_TARGETS). Plural nouns only:
    # "Heb ik recht op een huurpremie?" asks for an allowance, not for the rights of the lease.
    RENTAL_RIGHTS_TERM_PATTERN = /\b(?:rechten|plichten|verplichtingen|droits|devoirs|obligations|rights|duties|rechte|pflichten)\b/i
    # The lease words beside those rights. Rights are the widest topic, so only the lease words of RENTAL_CONTEXT_TERMS
    # that cannot mean something else count (Sol 2026-12-02 08:24:54Z: "What are my privacy rights if my location data
    # is collected?" and "Quels sont les droits du propriétaire d'une marque déposée ?" received the six rental
    # provisions). "location" counts as the French lease only ("contrat de location", "en location", "la location"),
    # "propriétaire" as the asker's landlord ("mon propriétaire"), "bail" as the French lease ("le bail", "bail
    # d'habitation"), "rent" in its English forms, never "rente" (interest) or "Rente" (pension).
    RENTAL_RIGHTS_LEASE_PATTERN = /
      \b(?:\w*huur\w*|huisbaas|huisbazen|huren|gehuurd\w*|loyers?|locataires?|bailleur\w*|baux|locati(?:f|fs|ve|ves))\b
      | \b(?:le|mon|ma|ton|son|notre|votre|leur|leurs|un|du|au|ce|d['’]un)\s+bail\b
      | \bbail\s+(?:d['’]habitation|de\s+r[ée]sidence|[ée]tudiant|de\s+colocation)\b
      | \b(?:contrats?|baux)\s+de\s+location\b | \ben\s+location\b
      | \b(?:la|une|ma|sa|votre|notre|cette)\s+location\b
      | \blocation\s+(?:d['’]une?|de\s+(?:mon|ma|la|l['’]|ce|cette))\s*(?:logement|appartement|maison|studio|chambre|kot)
      | \b(?:mon|ma|notre|votre)\s+propri[ée]taire\b
      | \b(?:tenants?|tenancy|tenancies|landlords?|lease\w*|rent|rents|rented|renting|renters?|rentals?)\b
      | \b(?:miet\w*|vermiet\w*)\b
    /xi
    EMPLOYMENT_SUBJECT_PATTERN = /\b(?:werkgever\w*|werknemer\w*|arbeidsovereenkomst\w*|arbeidscontract\w*|ontslag\w*|ontslagen|tewerkstelling|employer\w*|employee\w*|employment|dismiss\w*|contrat\s+de\s+travail|employeur\w*|travailleur\w*|licenci\w*|arbeitgeber\w*|arbeitnehmer\w*|arbeitsvertrag\w*)\b/i
    # The employment contract or its ending, not the employer as a person: an
    # employer can be the actor or landlord of a named lease ("Kan mijn
    # werkgever mijn huurcontract opzeggen?", Codex review 18:21, 2026-10-17).
    EMPLOYMENT_CONTRACT_PATTERN = /\b(?:arbeidsovereenkomst\w*|arbeidscontract\w*|ontslag\w*|ontslagen|tewerkstelling|employment|dismiss\w*|contrat\s+de\s+travail|licenci\w*|arbeitsvertrag\w*|kündigung\s+des\s+arbeitsverhältnisses)\b/i
    # The rented object and the contract decide the regime, not a word anywhere
    # in the question (Codex review, 2026-10-17): a rented car, machine or
    # business premises received the residential provisions; an apartment
    # with a garage, "geen sociale woning" and a student on an ordinary
    # residential lease lost them; a tenancy mentioned beside an employment
    # dismissal received the lease termination rules.
    RENTAL_DWELLING_PATTERN = /\b(?:woning\w*|huurwoning\w*|woninghuur\w*|huis|huizen|appartement\w*|studio\w*|flat|woonst|hoofdverblijf\w*|kamer|dwelling\w*|house|home|apartment\w*|logement\w*|maison\w*|résidence|habitation\w*|wohnung\w*|haus|wohnraum\w*|zimmer)\b/i
    # Objects of another regime that a dwelling in the question overrides
    # (the garage that comes with an apartment).
    RENTAL_OTHER_OBJECT_PATTERN = /\b(?:auto|auto's|autos|wagen|wagens|voitures?|véhicules?|vehicles?|cars?|fahrzeug\w*|pkw|machine\w*|maschine\w*|materiaal|matériel|equipment|toestel\w*|garage\w*|parking\w*|parkeerplaats\w*|staanplaats\w*|loods\w*|hangar\w*|opslagruimte\w*|box|fiets\w*|v[ée]los?|bikes?|bicycles?|fahrr[äa]d\w*|laptops?|computers?|ordinateurs?|telefoons?|gsm|smartphones?|camera's|cameras?|gereedschap\w*|outils?|tools?|boten|boot|bateaux?|boats?|aanhangwagens?|remorques?|trailers?)\b/i
    # The same objects split by kind, for the court pins below: a hired movable,
    # or an immovable that is not a dwelling (a garage, a parking space, a
    # warehouse). A guard test keeps the two lists equal to the pattern above.
    RENTAL_MOVABLE_OBJECT_PATTERN = /\b(?:auto|auto's|autos|wagen|wagens|voitures?|véhicules?|vehicles?|cars?|fahrzeug\w*|pkw|machine\w*|maschine\w*|materiaal|matériel|equipment|toestel\w*|fiets\w*|v[ée]los?|bikes?|bicycles?|fahrr[äa]d\w*|laptops?|computers?|ordinateurs?|telefoons?|gsm|smartphones?|camera's|cameras?|gereedschap\w*|outils?|tools?|boten|boot|bateaux?|boats?|aanhangwagens?|remorques?|trailers?)\b/i
    RENTAL_IMMOVABLE_OTHER_OBJECT_PATTERN = /\b(?:garage\w*|parking\w*|parkeerplaats\w*|staanplaats\w*|loods\w*|hangar\w*|opslagruimte\w*|box)\b/i
    COMMERCIAL_LEASE_PATTERN = /\b(?:handelshuur\w*|handelspand\w*|bedrijfsruimte\w*|bedrijfspand\w*|bedrijfsgebouw\w*|kantoor|kantoren|kantoorruimte\w*|winkel(?:s|pand\w*|ruimte\w*)?|bail\s+(?:commercial|professionnel)|baux\s+commerciaux|locaux?\s+(?:commerciaux|commercial|professionnels?)|commercial\s+(?:lease|premises)|business\s+premises|office\s+(?:lease|space)|gewerbe\w*|geschäftsräum\w*|pop-?up\w*)\b/i
    AGRICULTURAL_LEASE_PATTERN = /\b(?:pacht\w*|landpacht|landbouw\w*|bail\s+à\s+ferme|fermage|baux\s+à\s+ferme|agricultural\s+(?:lease|tenancy)|landpacht|pachtvertrag\w*)\b/i
    SOCIAL_HOUSING_LEASE_PATTERN = /\b(?:sociale?\s+(?:huur)?woning\w*|sociale\s+huur\w*|sociaal\s+(?:wonen|huren|verhuurkantoor)|logements?\s+sociaux|logement\s+social|social\s+(?:housing|rent\w*)|sozialwohnung\w*)\b/i
    # "geen sociale woning", "niet-sociale woning", "non-social housing".
    SOCIAL_HOUSING_NEGATION_PATTERN = /\b(?:geen|niet|pas|not|no|non|kein\w*)(?:\s+(?:(?:een|in\s+een|de|d['’]un|un|a|in\s+a|in)\s+)?|-)\z/i
    # A building named only as where the rented object is, not as the rented
    # object: "mijn appartement boven een winkel" rents the apartment. "over"
    # counts only in its English sense, before "a", "an" or "the": in Dutch it
    # means "about", and "Indexering huurprijs over mijn garage?" rents the
    # garage (1.0.2; it had received the regions' home-lease provisions).
    LOCATION_PREFIX_PATTERN = /\b(?:boven|onder|naast|achter|tegenover|nabij|above|below|over(?=\s+(?:a|an|the)\b)|under|next\s+to|beside|behind|opposite|near|au[-\s]dessus|en[-\s]dessous|à\s+côté|derrière|en\s+face|près|über|unter|neben|hinter|gegenüber)\s+(?:(?:d['’]|de|du|des|een|het|a|an|the|un|une|le|la|les|l['’]|einem|einer|dem|der|den)\s*)?(?:\p{L}+\s+)?\z/i
    # A clause ends at sentence punctuation, a colon or semicolon, or a
    # contrast: "Ik huur een appartement, maar mijn vraag gaat over mijn
    # arbeidscontract: wat is mijn opzegtermijn?" asks about the employment.
    RENTAL_CLAUSE_BOUNDARY_PATTERN = /(?<=[.!?;:])\s+|\n+|,?\s+\b(?:maar|echter|doch|but|however|whereas|mais|cependant|toutefois|aber|jedoch)\b/i
    # "studentenkot" since 1.1.142 (Sol 2026-12-02 08:24:54Z: it read as an ordinary lease, "studentenkamer" did not).
    STUDENT_LEASE_PATTERN = /\b(?:studentenhuur\w*|studentenkamer\w*|studentenwoning\w*|studentenhuis\w*|studentenkot\w*|kotstudent\w*|kot|koten|kotbaas|bail\s+(?:d['’])?étudiant|logement\s+étudiant|chambre\s+d['’]étudiant|student\s+(?:room|housing|lease|accommodation)|studentenwohn\w*|studentenzimmer\w*)\b/i
    ORDINARY_RESIDENTIAL_LEASE_PATTERN = /\b(?:gewone\s+(?:woning)?huurovereenkomst|woninghuurovereenkomst|hoofdverblijf\w*|bail\s+(?:de\s+résidence\s+principale|d['’]habitation|ordinaire)|résidence\s+principale|ordinary\s+(?:residential\s+)?(?:lease|tenancy)|main\s+residence|hauptwohnsitz)\b/i
    REGIONAL_HOUSING_TOPIC_TARGETS = [
      [:rent_increase, REGIONAL_RENT_INCREASE_TARGETS].freeze,
      [:indexation, REGIONAL_RENT_INDEXATION_TARGETS].freeze,
      [:deposit, REGIONAL_RENTAL_DEPOSIT_TARGETS].freeze,
      [:termination, REGIONAL_RENTAL_TERMINATION_TARGETS].freeze,
      [:repairs, REGIONAL_RENTAL_REPAIR_TARGETS].freeze,
      [:rights, REGIONAL_RENTAL_RIGHTS_TARGETS].freeze
    ].freeze

    # :residential, :social, :student, :commercial, :agricultural or
    # :other_object: the regime of the lease a question is about.
    def self.rental_regime(question)
      text = question.to_s.gsub(/[[:space:]]+/, ' ')
      return :social if social_housing_lease?(text)
      return :student if text.match?(STUDENT_LEASE_PATTERN) && !text.match?(ORDINARY_RESIDENTIAL_LEASE_PATTERN)
      return :agricultural if text.match?(AGRICULTURAL_LEASE_PATTERN)
      return :commercial if rented_object?(text, COMMERCIAL_LEASE_PATTERN)
      return :residential if text.match?(RENTAL_DWELLING_PATTERN)
      return :other_object if rented_object?(text, RENTAL_OTHER_OBJECT_PATTERN)

      :residential
    end

    def self.rented_object?(text, pattern)
      text.to_enum(:scan, pattern).any? { !Regexp.last_match.pre_match.last(40).match?(LOCATION_PREFIX_PATTERN) }
    end

    # A hired movable only (a bike, a car, a laptop): a movable named, and no
    # dwelling, premises or other immovable. The location prefixes above are
    # not applied: in "Huurgeschil over een gehuurde fiets" the Dutch "over"
    # means "about", not "above".
    def self.movable_rental_only?(question)
      text = question.to_s.gsub(/[[:space:]]+/, ' ')
      return false unless %i[residential other_object].include?(rental_regime(text))
      return false if text.match?(RENTAL_DWELLING_PATTERN) || text.match?(RENTAL_IMMOVABLE_OTHER_OBJECT_PATTERN)

      text.match?(RENTAL_MOVABLE_OBJECT_PATTERN)
    end

    # Social housing the question asserts, not one it denies ("geen sociale woning").
    def self.social_housing_lease?(text)
      text.to_enum(:scan, SOCIAL_HOUSING_LEASE_PATTERN).any? do
        !Regexp.last_match.pre_match.last(24).match?(SOCIAL_HOUSING_NEGATION_PATTERN)
      end
    end

    def self.rent_increase_question?(question)
      question.to_s.match?(RENT_INCREASE_PATTERN)
    end

    def self.rent_indexation_question?(question)
      rent_increase_question?(question) && rental_topic?(question, RENT_INDEXATION_WORD_PATTERN)
    end

    def self.rental_deposit_question?(question)
      rental_topic?(question, RENTAL_DEPOSIT_TERM_PATTERN)
    end

    def self.rental_termination_question?(question)
      rental_topic?(question, RENTAL_TERMINATION_TERM_PATTERN)
    end

    def self.rental_repair_question?(question)
      rental_topic?(question, RENTAL_REPAIR_TERM_PATTERN)
    end

    def self.rental_rights_question?(question)
      rental_topic?(question, RENTAL_RIGHTS_TERM_PATTERN, lease: RENTAL_RIGHTS_LEASE_PATTERN)
    end

    # The topic word beside a lease word in one clause; across clauses only
    # when no employment subject could own the word instead.
    def self.rental_topic?(question, term_pattern, lease: RENTAL_LEASE_TERM_PATTERN)
      text = question.to_s
      clauses = text.split(RENTAL_CLAUSE_BOUNDARY_PATTERN)
      return true if clauses.any? { |clause| lease_owned_topic?(clause, term_pattern, lease: lease) }

      text.match?(term_pattern) && text.match?(lease) && !text.match?(EMPLOYMENT_SUBJECT_PATTERN)
    end

    # Within one clause the topic word belongs to the lease only when its own
    # phrase names the lease: "Ik huur een appartement en mijn werkgever zegt
    # mijn arbeidsovereenkomst op" is the employer ending the employment
    # contract (Codex review 16:53, 2026-10-17). Without an employment subject
    # in the clause, a lease word anywhere in it still owns the topic.
    RENTAL_PHRASE_BOUNDARY_PATTERN = /,|\s+(?:en|and|et|und|maar|but|mais|aber)\s+/i
    def self.lease_owned_topic?(clause, term_pattern, lease: RENTAL_LEASE_TERM_PATTERN)
      return false unless clause.match?(term_pattern) && clause.match?(lease)
      return true unless clause.match?(EMPLOYMENT_SUBJECT_PATTERN)

      clause.split(RENTAL_PHRASE_BOUNDARY_PATTERN).any? do |phrase|
        phrase.match?(term_pattern) && phrase.match?(lease) && !phrase.match?(EMPLOYMENT_CONTRACT_PATTERN)
      end
    end

    def self.housing_topic?(question, kind)
      case kind
      when :rent_increase then rent_increase_question?(question)
      when :indexation then rent_indexation_question?(question)
      when :deposit then rental_deposit_question?(question)
      when :termination then rental_termination_question?(question)
      when :repairs then rental_repair_question?(question)
      when :rights then rental_rights_question?(question)
      end
    end

    LEGACY_CRIMINAL_CODE_NUMAC = '1867060850'
    CURRENT_CRIMINAL_CODE_NUMACS = Set.new(%w[2024002052 2024002088]).freeze
    LEGACY_CRIMINAL_CODE_NAME_PATTERN = /\b(?:oud\s+strafwetboek|strafwetboek\s+van\s+1867|ancien\s+code\s+pénal|old\s+criminal\s+code|altes\s+strafgesetzbuch)\b/i
    CRIMINAL_OFFENCE_PATTERN = /\b(?:feiten?|misdrijf|strafbaar\s+feit|diefstal|stelen|belaging|inbraak|oplichting|fraude|moord|doodslag|verkrachting|mishandeling|drugs?(?:bezit|handel)?|vol|harcèlement|infraction|cambriolage|escroquerie|fraude|meurtre|homicide|viol|agression|stupéfiants?|drogue|theft|offen[cs]e|burglary|robbery|fraud|murder|homicide|rape|assault|drugs?|diebstahl|straftat|einbruch|raub|betrug|mord|totschlag|vergewaltigung|körperverletzung|drogen(?:handel|besitz)?)\b/i
    CRIMINAL_EVENT_PATTERN = %r{
      \b(?:
        vond\s+plaats|gebeurde|dateert|(?:werd|is|heb|heeft|hebben)?\s*gepleegd|begaan|
        (?:a|ont)\s+été\s+commis(?:e|es)?|commis(?:e|es)?|a\s+eu\s+lieu|dat(?:e|ent)|
        was\s+committed|committed|happened|occurred|took\s+place|
        wurde\s+begangen|begangen|ereignete\s+sich|fand\s+statt
      )\b
    }ix
    # Dates before the new Criminal Code took effect, and the day itself, built from
    # LegalChatbot::CriminalCodeCommencement::EFFECTIVE (1 September 2026). Until 1.1.106 these held 8 April 2026, the
    # date first planned, so facts of 8 April to 31 August 2026 were read as new-Code facts.
    LEGACY_CRIMINAL_DATE_PATTERN = Regexp.new("(?:#{LegalChatbot::CriminalCodeCommencement.legacy_date_source})",
                                              Regexp::IGNORECASE | Regexp::EXTENDED)
    PRE_CUTOVER_CRIMINAL_REFERENCE_PATTERN = Regexp.new(
      "(?:#{LegalChatbot::CriminalCodeCommencement.cutover_reference_source})", Regexp::IGNORECASE | Regexp::EXTENDED
    )
    LEGACY_CRIMINAL_FACT_PATTERN = %r{
      (?:
        #{CRIMINAL_OFFENCE_PATTERN.source}\s+(?:op|in|uit|van|on|from|im|am|aus|le|en|de)\s+#{LEGACY_CRIMINAL_DATE_PATTERN.source}|
        #{CRIMINAL_OFFENCE_PATTERN.source}.{0,30}(?:vóór|voor|avant|before|vor)\s+(?:de\s+|le\s+|dem\s+|the\s+)?
          (?:#{PRE_CUTOVER_CRIMINAL_REFERENCE_PATTERN.source}|#{LEGACY_CRIMINAL_DATE_PATTERN.source})|
        #{CRIMINAL_OFFENCE_PATTERN.source}.{0,80}#{CRIMINAL_EVENT_PATTERN.source}.{0,30}#{LEGACY_CRIMINAL_DATE_PATTERN.source}|
        #{CRIMINAL_OFFENCE_PATTERN.source}.{0,80}#{LEGACY_CRIMINAL_DATE_PATTERN.source}.{0,30}#{CRIMINAL_EVENT_PATTERN.source}|
        #{LEGACY_CRIMINAL_DATE_PATTERN.source}.{0,40}#{CRIMINAL_EVENT_PATTERN.source}.{0,40}#{CRIMINAL_OFFENCE_PATTERN.source}
      )
    }ix
    HISTORICAL_THEFT_PATTERN = %r{\A(?=.*#{LEGACY_CRIMINAL_FACT_PATTERN.source})(?=.*\b(?:diefstal|stelen|gestolen|vol|theft|diebstahl)\b).*\z}ix
    HISTORICAL_STALKING_PATTERN = %r{\A(?=.*#{LEGACY_CRIMINAL_FACT_PATTERN.source})(?=.*\b(?:belaging|belagen|belaagd|harcèlement|stalking)\b).*\z}ix

    # selected_law_numac: the law page the question is asked from, an
    # explicit selection. Conversation context NUMACs are not one.
    def initialize(embedding_service:, language: 'nl', context_numacs: [], profile: 'general', selected_law_numac: nil, followup_numacs: nil)
      @language = language
      @language_id = %w[fr de].include?(language) ? 2 : 1
      @embedding_service = embedding_service
      @context_numacs = context_numacs
      @followup_numacs = followup_numacs
      @profile = profile
      @selected_law_numac = selected_law_numac.to_s.strip.presence
    end

    # nil after a search whose semantic leg answered (or was disabled by env),
    # 'semantic_unavailable' when the FAISS service did not answer and the
    # lexical routes carried the search alone. The fan-out reads it in the
    # worker thread right after #search returns.
    attr_reader :retrieval_degradation

    # ------------------------------------------------------------------
    # PUBLIC API
    # ------------------------------------------------------------------

    # Find similar legislation articles via FAISS, lexical FTS supplementation,
    # and core-law boosting. Keeping the hybrid retrieval here (rather than in
    # an orchestrator-only post-step) means FTS can rescue a FAISS zero-hit.
    # Returns array of article hashes with metadata.
    #
    # german_pointers: the rows the German lane resolved from German hits
    # (GermanArticleSearch#search, gesetzguide only, pointers and wording
    # modes): French rows, plus binding German originals with
    # GERMAN_ORIGINALS_MODE=on. nil or [] leaves this method exactly as it was.
    def search(question_embedding, limit: 12, question: nil, german_pointers: nil, keyword_limit: 5, keyword_passes: 1, keyword_quota: 3)
      # Reset first: one service instance can serve more than one ask.
      @retrieval_degradation = nil
      @telemarketing_scope_resolver = nil

      # Main semantic hits must come from a manifest-bound loaded generation
      # and survive the post-generation public article change ledger. Old
      # unbound services fail closed; lexical/pinned routes remain available.
      top_articles = if legislation_faiss_enabled?
                       # nil means the service did not answer, [] means it
                       # answered with nothing; only the first is degraded.
                       # On 2026-09-20 the 10 s read ran out on a cold mmap,
                       # the keyword search below filled in (15 FTS hits on
                       # the word "kleding", three of which reached the
                       # model) and the search still read as 'completed' to
                       # everything downstream. Disabled by env is a
                       # configuration, not a failure, so that branch never
                       # sets it.
                       semantic = search_faiss(question_embedding, limit * 3)
                       @retrieval_degradation = 'semantic_unavailable' if semantic.nil?
                       semantic || []
                     else
                       Rails.logger.info(
                         "[Search] Main legislation FAISS disabled by #{FAISS_ENABLED_ENV}; " \
                         'using verified lexical and pinned routes'
                       )
                       []
                     end

      # Merge semantic and lexical candidates before applying any legal or
      # regional scope. Otherwise a lexical hit added after scoping can
      # reintroduce a repealed code or a law from the wrong region.
      if question.present?
        # The lexical supplement covers the vocabulary gap where a user's word
        # differs from the statute's wording. Preserve a small BM25-ranked
        # lexical quota so a high-volume semantic result set cannot crowd it
        # out before title filtering.
        lexical_limit = (Integer(keyword_limit, exception: false) || 5).clamp(1, 12)
        lexical_quota = (Integer(keyword_quota, exception: false) || 3).clamp(1, 12)
        passes = (Integer(keyword_passes, exception: false) || 1).clamp(1, 3)
        keywords = extract_keywords(question)
        variants = research_keyword_variants(question, keywords, passes: passes)
        batches = variants.map { |variant| find_by_keywords(variant, limit: lexical_limit) }
        # Interleave ranked local-query batches so the primary query cannot
        # consume every lexical slot. No generated/reworded question, extra
        # embedding or paid provider call is needed for these variants.
        keyword_articles = (0...batches.map(&:length).max.to_i).flat_map do |rank|
          batches.filter_map { |batch| batch[rank] }
        end.uniq { |article| article[:id] }
        in_law = in_law_phrase_hits(top_articles, question, limit: lexical_quota)
        keyword_articles = (in_law + keyword_articles).uniq { |article| article[:id] } if in_law.any?
        if keyword_articles.any?
          top_articles = merge_search_results(top_articles, keyword_articles, limit: limit * 3, lexical_quota: lexical_quota)
        end
      end

      # German pointers (and binding German originals) join here, after the
      # lexical merge and BEFORE the core-law boosting, so they take the same
      # scoping, penalties (is_modification x0.5, abolished x0.3), pins,
      # future-law cut and final quota as every other row.
      top_articles = merge_german_pointers(top_articles, german_pointers) if german_pointers.present?

      top_articles = apply_core_law_boosting(top_articles, question, profile: @profile) if question.present?

      # "Pop-uphuur" has no literal equivalent in these statutes' titles.
      # Semantic top hits can consequently contain only generic regional
      # neighbours. Preserve the three exact, labelled applicability sources
      # (or the named subset) through the downstream low-tier source budget.
      # Normal candidate scores deliberately do not pretend a generic
      # overview selected the existing Flemish-only 99.0 article pins.
      if question.present?
        regional_candidates = regional_short_commercial_candidates(question) +
                              regional_housing_topic_candidates(question) +
                              general_noise_candidates(question) +
                              road_speed_candidates(question)
        if regional_candidates.any?
          candidate_ids = regional_candidates.to_set { |article| article[:id] }
          top_articles = regional_candidates + top_articles.reject { |article| candidate_ids.include?(article[:id]) }
        end
      end

      # Article-level pins: for well-known concepts whose governing article the
      # semantic search misses on VOCABULARY MISMATCH (user says "belaging",
      # the statute says "belaagd"; "verjaring" vs "rechtsvorderingen verjaren";
      # "beslagvrije som" vs "voor beslag vatbaar"), force the exact governing
      # article to the top. Core-law boosting is only numac-level, so it
      # surfaces a code's Art.1/headings, never the specific article.
      if question.present?
        pins = pinned_articles(question).uniq { |article| article[:id] }
        if pins.any?
          # A pin is a ranking instruction, not merely an injection fallback.
          # Promote it even when FAISS already found the same article lower in
          # the result list, while retaining exactly one copy of every result.
          # A pin that is also one of this question's governing housing
          # candidates keeps the candidate's place in the governing group; the
          # candidate copy is the duplicate dropped below.
          governing_ids = top_articles.select { |article| self.class.governing_source?(article) }.to_set { |article| article[:id] }
          pins = pins.map { |pin| governing_ids.include?(pin[:id]) ? pin.merge(governing_group: true) : pin }
          pinned_ids = pins.to_set { |article| article[:id] }
          top_articles = pins + top_articles.reject { |article| pinned_ids.include?(article[:id]) }
        end
      end

      # Return top N without allowing the final ranking cut to undo the
      # vocabulary-rescue quota established by the hybrid merge.
      # Sanitize INSIDE the quota call, so rows dropped for being future law are backfilled
      # and the caller still receives `limit` articles that are actually in force.
      retain_final_search_quota(sanitize_future_law(top_articles), limit: limit)
    end

    # Private hospitalisation insurance is governed by the Insurance Act, not
    # by the statutory sickness-insurance regime. These deliberately require a
    # product-specific phrase: the retrieved provisions and policy terms must
    # still establish the concrete duration, premium, eligibility, or waiting
    # rule for the user's contract.
    HOSPITALISATION_POLICY_PATTERN = /\b(?:hospitalisatieverzekering(?:en)?|hospitalisatiepolis(?:sen)?|assurance\s+(?:d[’']hospitalisation|hospitalisation|hospitalière)|hospital(?:i[sz]ation)?\s+insurance|krankenhauszusatzversicherung)\b/i
    HOSPITALISATION_WAITING_PATTERN = /\A(?=.*\b(?:hospitalisatieverzekering(?:en)?|hospitalisatiepolis(?:sen)?|assurance\s+(?:d[’']hospitalisation|hospitalisation|hospitalière)|hospital(?:i[sz]ation)?\s+insurance|krankenhauszusatzversicherung)\b)(?=.*\b(?:wachttijd|wachtperiode|stageperiode|délai\s+de\s+carence|période\s+d[’']attente|waiting\s+period|wartezeit)\b).*\z/im
    HOSPITALISATION_DURATION_PATTERN = /\A(?=.*\b(?:hospitalisatieverzekering(?:en)?|hospitalisatiepolis(?:sen)?|assurance\s+(?:d[’']hospitalisation|hospitalisation|hospitalière)|hospital(?:i[sz]ation)?\s+insurance|krankenhauszusatzversicherung)\b)(?=.*\b(?:levenslang\w*|looptijd|duur|voortzetting|continu[iï]teit|opzeg\w*|be[eë]indig\w*|délai|durée|à\s+vie|résili\w*|cessation|lifetime|duration|terminat\w*|lebenslang\w*|laufzeit|kündig\w*)\b).*\z/im

    # Concept -> governing article, when FAISS reliably misses it. Keep this
    # LIST tight and high-confidence: a wrong pin poisons an answer. Format:
    # [question-regex, numac, article-number]. Seeded 2026-07-15 from the
    # hands-on retrieval diagnosis; expandable from the full-corpus audit.
    DRUG_OFFENCE_PATTERN = %r{
      \b(?:
        drugs?bezit|drugshandel|
        bezit\s+(?:van\s+)?(?:drugs?|verdovende\s+middelen|cannabis|cocaïne|heroïne)|
        handel\s+(?:in|van)\s+(?:drugs?|verdovende\s+middelen)|
        (?:détention|possession|trafic|commerce)\s+(?:de|des)\s+(?:drogues?|stupéfiants?|cannabis|cocaïne|héroïne)|
        drug\s+possession|possession\s+of\s+(?:(?:small|limited)\s+amounts?\s+of\s+)?(?:drugs?|narcotics|cannabis|cocaine|heroin)|drug\s+trafficking|trafficking\s+in\s+(?:drugs?|narcotics)|
        drogenbesitz|drogenhandel|besitz\s+von\s+(?:drogen|betäubungsmitteln?|cannabis|kokain|heroin)|handel\s+mit\s+(?:drogen|betäubungsmitteln?)
      )\b
    }ix.freeze
    CANNABIS_OR_POSSESSION_PATTERN = %r{
      \A(?!.*\b(?:cocaïne|cocaine|heroïne|héroïne|heroin|kokain)\b).*\b(?:
        drugs?bezit|bezit\s+(?:van\s+)?(?:drugs?|verdovende\s+middelen|cannabis)|cannabisbezit|
        (?:détention|possession)\s+(?:de|des)\s+(?:drogues?|stupéfiants?|cannabis)|
        drug\s+possession|possession\s+of\s+(?:(?:small|limited)\s+amounts?\s+of\s+)?(?:drugs?|narcotics|cannabis)|cannabis\s+possession|
        drogenbesitz|besitz\s+von\s+(?:drogen|betäubungsmitteln?|cannabis)
      )\b.*\z
    }ix.freeze
    MAJORITY_AGE_PATTERN = /
      (?=.*\b(?:meerderjarig(?:heid)?|majorité|majeur(?:e)?|age\s+of\s+majority|legally\s+adult|volljährig\w*)\b)
      (?=.*\b(?:leeftijd|jaar|vanaf|wanneer|âge|ans|quel\s+âge|age|years?|when|alter|jahre|wann|18|achttien|dix-huit|achtzehn)\b)
    /ix
    TESTAMENT_FORM_PATTERN = /
      \A
      (?!.*\b(?:aanvecht\w*|betwist\w*|bedrog|dwang|wilsgebrek|wilsbekwaam\w*|onbekwaam\w*|
                 herroep\w*|intrek\w*|révoqu\w*|contest\w*|fraude?|dol|capacité|incapacité|
                 revoc\w*|revok\w*|challeng\w*|fraud|capacity|undue\s+influence|
                 widerruf\w*|anfecht\w*|betrug|testierfähigkeit)\b)
      (?=.*\b(?:testament(?:en|s)?|last\s+will|(?:handwritten|notarial|international)\s+will)\b)
      (?=.*\b(?:geldig(?:heid)?|vorm(?:en)?|voorwaard(?:e|en)|eigenhandig|notarieel|internationaal|
                    valide?|validité|forme|conditions?|olographe|notarié|international|requis|
                    valid(?:ity)?|forms?|requirements?|required|necessary|handwritten|notarial|
                    gültig(?:keit)?|formen?|voraussetzungen?|eigenhändig|handschriftlich\w*|notariell|
                    erforderlich|notwendig)\b)
      .*\z
    /ix
    # Shared employment-change intent fragments, also used by the
    # unilateral-change topic (TopicCitations) so the pin and the topic
    # cannot drift: the employer, the employment scope words, the employee's
    # consent clause (NL/FR/EN), the unilateral marker, the change verbs, the
    # employment terms a change can target, and the generic contract words
    # that count only inside an employer-as-changer phrase.
    EMPLOYER_PATTERN = /\b(?:werkgever|employeur|employer)\b/i
    EMPLOYMENT_SCOPE_WORD_PATTERN = /\b(?:werkgever|werknemer|arbeidsovereenkomst|arbeidscontract|employeur|travailleur|employer|employee)\b/i
    EMPLOYEE_CONSENT_CLAUSE_PATTERN = /
      \bzonder\s+(?:het\s+|de\s+)?(?:akkoord|toestemming|instemming|goedkeuring)\s+van\s+(?:de\s+|zijn\s+|haar\s+)?werknemer\b|
      \bsans\s+(?:l['’]accord|le\s+consentement)\s+d[ue]\s+(?:travailleur|salari[eé])\b|
      \bwithout\s+(?:the\s+)?(?:employee['’]s\s+(?:agreement|consent)|(?:agreement|consent)\s+of\s+the\s+employee)\b
    /ix
    UNILATERAL_MARKER_PATTERN = /\b(?:eenzijdig\w*|unilat[eé]ral\w*|unilateral\w*)\b/i
    # Stems and their Dutch past participles ("gewijzigd worden", "aangepast").
    EMPLOYMENT_CHANGE_VERB_PATTERN = /
      \b(?:(?:ge)?wijzig\w*|(?:ge)?verander\w*|(?:ge)?verla(?:ag|g)\w*|(?:ge)?verminder\w*|aanpass\w*|aangepast\w*|
          modifi\w*|chang\w*|r[eé]dui\w*|baiss\w*|reduc\w*|lower\w*|cut\w*)\b
    /ix
    # The core terms are specific enough to carry a question on their own;
    # the consent list adds the function and the short English words, which
    # only the employee's consent clause scopes.
    EMPLOYMENT_CORE_TERMS_PATTERN = /
      \b(?:arbeidsvoorwaarden|arbeidsovereenkomst|arbeidscontract|loon|salaris|uurrooster|werkrooster|arbeidsrooster|arbeidstijd\w*|
          conditions\s+de\s+travail|contrat\s+de\s+travail|salaire|r[eé]mun[eé]ration|horaires?(?:\s+de\s+travail)?|
          working\s+conditions|employment\s+contract|wages?|salary|working\s+(?:hours|time|schedule))\b
    /ix
    EMPLOYMENT_CONSENT_TERMS_PATTERN = /#{EMPLOYMENT_CORE_TERMS_PATTERN}|\b(?:functie|fonction|pay|schedule)\b/i
    GENERIC_CONTRACT_PATTERN = /\b(?:contract|overeenkomst|contrat|agreement)\b/i
    # The employer changing "the contract" unilaterally, said with the generic
    # contract word: "Kan werkgever eenzijdig contract wijzigen?" (catalogue
    # item july-2 and the live question of 2026-10-19 06:19), which neither
    # Art. 25 pin matched: the employer and the unilateral marker in one
    # clause, a change verb and the contract word in that clause. Shared with
    # the unilateral-change topic so the pin and the topic cannot drift.
    # The marker may also open the clause with the employer as its agent:
    # "Eenzijdig kan de werkgever het contract wijzigen?", "Unilatéralement,
    # l'employeur peut-il modifier le contrat ?". An employer named as the
    # beneficiary ("Eenzijdig kan ik het contract voor de werkgever
    # wijzigen?", "eenzijdig wijzigen voor mijn werkgever") does not count.
    INVERSE_EMPLOYER_AGENT_PATTERN = /[[:space:]]*#{UNILATERAL_MARKER_PATTERN}[,[:space:]]+
      (?:(?:kan|mag|kunnen|mogen|wil|willen|moet|peut|peuvent|can|may|might|could)[[:space:]]+)?
      (?:(?:de|het|een|mijn|onze?|uw|le|la|un|une|mon|notre|votre|the|an?|my|our|your)[[:space:]]+|l['’][[:space:]]*)?
      #{EMPLOYER_PATTERN}/ix
    EMPLOYMENT_UNILATERAL_GENERIC_CONTRACT_PATTERN = /\A(?:[^.;?!]*[.;?!])*?
      (?=[^.;?!]*#{EMPLOYER_PATTERN}[^.;?!]*#{UNILATERAL_MARKER_PATTERN}|#{INVERSE_EMPLOYER_AGENT_PATTERN})
      (?=[^.;?!]*#{EMPLOYMENT_CHANGE_VERB_PATTERN})
      (?=[^.;?!]*#{GENERIC_CONTRACT_PATTERN})/x
    # The employer changing a contract to or within part-time work, in one
    # clause (catalogue item july-1081: "Mijn werkgever wil mijn contract
    # wijzigen van voltijds naar deeltijds, mag dat?"); the 11bis pin only knew
    # "deeltijdse arbeidsovereenkomst". A part-time word is required: a
    # full-time contract changed for telework is not a part-time question.
    PART_TIME_WORK_PATTERN = /\b(?:deeltijd\w*|halftijd\w*|part[-\s]?time|temps\s+partiel|mi-temps|teilzeit\w*)\b/i
    EMPLOYER_WORKING_TIME_CHANGE_PATTERN = /\A(?:[^.;?!]*[.;?!])*?
      (?=[^.;?!]*#{EMPLOYER_PATTERN})
      (?=[^.;?!]*#{PART_TIME_WORK_PATTERN})
      (?=[^.;?!]*#{EMPLOYMENT_CHANGE_VERB_PATTERN})/x

    # An employer changing pay, the fixed working schedule, the function or
    # the working conditions without the employee's agreement: the Art. 25
    # question asked without the word "eenzijdig" (live question of
    # 2026-10-19, 06:28 CEST, dated "op 19 oktober 2026"). The consent clause
    # must name the employee, so a landlord's or a client's consent clause
    # never pins employment law.
    EMPLOYMENT_CHANGE_WITHOUT_CONSENT_PATTERN = /
      (?=.*#{EMPLOYER_PATTERN})(?=.*#{EMPLOYEE_CONSENT_CLAUSE_PATTERN})
      (?=.*#{EMPLOYMENT_CONSENT_TERMS_PATTERN})(?=.*#{EMPLOYMENT_CHANGE_VERB_PATTERN})
    /x
    # The same Art. 25 question with the target before the verb ("mijn
    # arbeidsvoorwaarden eenzijdig wijzigen"), which the Art. 25 pin only
    # knew for wages: a core employment term, then the unilateral marker and
    # a change verb, with an employment actor or contract somewhere in the
    # question. A generic word such as "functie" is not a target, so a
    # landlord's clause never qualifies.
    EMPLOYMENT_UNILATERAL_TARGET_FIRST_PATTERN = /
      \A(?=.*#{EMPLOYMENT_SCOPE_WORD_PATTERN})
      .*?#{EMPLOYMENT_CORE_TERMS_PATTERN}.{0,60}?#{UNILATERAL_MARKER_PATTERN}\s+(?:te\s+|laten\s+)?#{EMPLOYMENT_CHANGE_VERB_PATTERN}
    /ix
    # The employer as the actor changing pay or another core employment term,
    # without "eenzijdig" or a consent clause (held-out 2145 of the r47 QA:
    # "Kan mijn werkgever mijn loon verlagen?" received wage deductions and
    # job subsidies instead of Art. 20 and 25). The three words are bound in
    # one clause, in order and at a short distance: the employer, at most five
    # words, the term, at most three words, the change verb (Dutch and German
    # put the verb last); the employer, at most three words, the verb, at most
    # three words, the term (French and English); or the term changed by
    # ("door", "par", "by", "von") the employer. A gap word never contains
    # punctuation, so pay merely mentioned beside another party's change
    # ("Mijn werkgever is ook mijn verhuurder; ik werk deeltijds en mijn loon
    # is laag. Mag hij mijn huur verhogen?") binds nothing.
    EMPLOYMENT_ACTOR_PATTERN = /\b(?:werkgever|employeur|employer|arbeitgeber)\b/i
    EMPLOYMENT_CHANGED_TERM_PATTERN = /
      \b(?:loon|lonen|salaris|wedde|bezoldiging|uurrooster|werkrooster|arbeidsrooster|arbeidsuren|arbeidsvoorwaarden|
          salaire|r[ée]mun[ée]ration|horaires?|conditions[[:space:]]+de[[:space:]]+travail|
          pay|wages?|salary|remuneration|working[[:space:]]+(?:hours|conditions)|schedule|
          lohn|gehalt|arbeitszeit\w*|arbeitsbedingungen)\b
    /ix
    EMPLOYMENT_TERM_CHANGE_VERB_PATTERN = /#{EMPLOYMENT_CHANGE_VERB_PATTERN}|\b(?:k(?:ü|ue)rz\w*|gek(?:ü|ue)rzt|senk\w*|gesenkt)\b/i
    EMPLOYMENT_GAP_WORD = '(?:[[:space:]]+[^[:space:].,;:?!]+)'
    EMPLOYER_CHANGES_CORE_TERM_PATTERN = /
      #{EMPLOYMENT_ACTOR_PATTERN}#{EMPLOYMENT_GAP_WORD}{0,5}[[:space:]]+#{EMPLOYMENT_CHANGED_TERM_PATTERN}
        #{EMPLOYMENT_GAP_WORD}{0,3}[[:space:]]+#{EMPLOYMENT_TERM_CHANGE_VERB_PATTERN}
      |#{EMPLOYMENT_ACTOR_PATTERN}#{EMPLOYMENT_GAP_WORD}{0,3}[[:space:]]+#{EMPLOYMENT_TERM_CHANGE_VERB_PATTERN}
        #{EMPLOYMENT_GAP_WORD}{0,3}[[:space:]]+#{EMPLOYMENT_CHANGED_TERM_PATTERN}
      |#{EMPLOYMENT_CHANGED_TERM_PATTERN}#{EMPLOYMENT_GAP_WORD}{0,3}[[:space:]]+#{EMPLOYMENT_TERM_CHANGE_VERB_PATTERN}
        #{EMPLOYMENT_GAP_WORD}{0,2}[[:space:]]+(?:door|par|by|von)#{EMPLOYMENT_GAP_WORD}{0,2}[[:space:]]+#{EMPLOYMENT_ACTOR_PATTERN}
      |#{EMPLOYMENT_CHANGED_TERM_PATTERN}#{EMPLOYMENT_GAP_WORD}{0,3}[[:space:]]+(?:door|par|by|von)
        #{EMPLOYMENT_GAP_WORD}{0,2}[[:space:]]+#{EMPLOYMENT_ACTOR_PATTERN}#{EMPLOYMENT_GAP_WORD}{0,2}[[:space:]]+#{EMPLOYMENT_TERM_CHANGE_VERB_PATTERN}
    /ix
    # The pay cut said as a noun, in a clause that names the employer or asks
    # whether it is allowed ("Is een loonsverlaging zonder akkoord mogelijk?").
    # A pay cut only told as background ("Ik heb een loonsverlaging gehad;
    # mag mijn verhuurder de huur verhogen?") stays out.
    EMPLOYMENT_PAY_CUT_NOUN_PATTERN = /
      \b(?:loons?verlaging\w*|loons?vermindering\w*|salarisverlaging\w*|weddeverlaging\w*|
          (?:baisse|r[ée]duction|diminution)[[:space:]]+(?:de|du)[[:space:]]+(?:salaire|r[ée]mun[ée]ration)|
          pay[[:space:]]+cuts?|wage[[:space:]]+cuts?|salary[[:space:]]+(?:cuts?|reductions?)|
          lohnk(?:ü|ue)rzung\w*|gehaltsk(?:ü|ue)rzung\w*)\b
    /ix
    EMPLOYMENT_PERMISSION_PATTERN = /
      \b(?:mag|mogen|toegestaan|toegelaten|legaal|wettig|mogelijk|kan|kunnen|peut|peuvent|permis\w*|autoris\w*|l[ée]gal\w*|
          possible|allowed|legal|lawful|can|may|darf|d(?:ü|ue)rfen|erlaubt|zul(?:ä|ae)ssig|m(?:ö|oe)glich)\b
    /ix
    EMPLOYER_PAY_CUT_NOUN_PATTERN = /
      \A(?:[^.;?!]*[.;?!])*?
      (?=[^.;?!]*#{EMPLOYMENT_PAY_CUT_NOUN_PATTERN})
      (?=[^.;?!]*(?:#{EMPLOYMENT_ACTOR_PATTERN}|#{EMPLOYMENT_PERMISSION_PATTERN}))
    /ix
    # The part-time employment contract named as a contract (held-out 9 of the
    # r47 QA: "Wat is deeltijds contract?" received the timeshare law, Civil
    # Code Book 5 and an education decree instead of Art. 11bis); the 11bis
    # pin only knew "deeltijdse (arbeids)overeenkomst". Contract forms only,
    # in four languages: part-time work said in passing ("ik werk deeltijds en
    # huur een studio") is no contract question. Within the clause that names
    # the contract, a timeshare or holiday-use contract, a student,
    # apprenticeship or part-time-education contract, or a lease without any
    # employment party keeps the pin out; another clause may name a holiday
    # home without erasing a genuine employment question.
    PART_TIME_CONTRACT_PHRASE_PATTERN = /
      \b(?:deeltijds|halftijds)(?:e)?[[:space:]]+(?:arbeids|werk)?(?:overeenkomst|contract)\w*
      |\bdeeltijd(?:s)?(?:arbeids)?(?:overeenkomst|contract)\w*
      |\b(?:arbeids|werk)?(?:overeenkomst|contract)\w*[^.;?!]{0,30}\bdeeltijd
      |\bcontrats?[[:space:]]+(?:de[[:space:]]+travail[[:space:]]+)?(?:à|a)[[:space:]]+(?:temps[[:space:]]+partiel|mi-temps)\b
      |\bpart[-[:space:]]?time[[:space:]]+(?:employment[[:space:]]+|work[[:space:]]+|job[[:space:]]+)?(?:contract|agreement)s?\b
      |\b(?:employment|work)[[:space:]]+contracts?[[:space:]]+(?:for[[:space:]]+(?:a[[:space:]]+)?)?part[-[:space:]]?time\b
      |\bteilzeit(?:arbeits)?vertr(?:a|ä|ae)g\w*
      |\barbeitsvertr(?:a|ä|ae)g\w*[^.;?!]{0,30}\bteilzeit
    /ix
    PART_TIME_CONTRACT_EXCLUSION_PATTERN = /
      \btimeshar\w*|\btime[-[:space:]]?share\w*|\bgebruik[[:space:]]+van[[:space:]]+goederen[[:space:]]+in[[:space:]]+deeltijd|\bdeeltijds[[:space:]]+gebruik\b
      |\bvakantie(?:woning|verblijf|appartement|club|park)\w*|\bjouissance[[:space:]]+(?:à|a)[[:space:]]+temps[[:space:]]+partag\w*|\btemps[[:space:]]+partag\w*|\bmultipropri\w*
      |\bholiday[[:space:]]+(?:accommodation|home|club|property)\w*|\bteilzeitnutzung\w*|\bteilzeitwohnrecht\w*|\bferienwohn\w*
      |\bstudent\w*|\bjobstudent\w*|\bleerling\w*|\balternerend\w*|\bduaal[[:space:]]+leren\b|\bleren[[:space:]]+en[[:space:]]+werken\b
      |\bdeeltijds[[:space:]]+(?:onderwijs|kunstonderwijs|leren)\b|\b(?:leer|opleidings|stage)overeenkomst\w*
      |(?<![[:alpha:]])[ée]tudiant\w*|(?<![[:alpha:]])[ée]l[èe]ve\w*|\balternance\b|\bapprenti\w*
      |\benseignement[[:space:]]+(?:à|a)[[:space:]]+temps[[:space:]]+partiel\b
      |\bapprentice\w*|\bpart[-[:space:]]?time[[:space:]]+(?:education|studies|study|course|school)\b|\bwerkstudent\w*|\bausbildung\w*|\bsch(?:ü|ue)ler\w*
    /ix
    PART_TIME_EMPLOYMENT_CONTRACT_PATTERN = /
      \A(?:[^.;?!]*[.;?!])*?
      (?=[^.;?!]*(?:#{PART_TIME_CONTRACT_PHRASE_PATTERN}))
      (?![^.;?!]*(?:#{PART_TIME_CONTRACT_EXCLUSION_PATTERN}))
      (?!(?=[^.;?!]*#{RENTAL_LEASE_TERM_PATTERN})(?![^.;?!]*#{EMPLOYMENT_SUBJECT_PATTERN}))
    /ix
    EMPLOYMENT_NON_COMPETE_PATTERN = /
      (?:
        \b(?:niet[-\s]?)?concurrentiebeding(?:en)?\b|\bnon[-\s]?concurrence\b
      ).{0,80}\b(?:
        arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|ontslag|tewerkstelling|
        contrat\s+de\s+travail|travailleur|employeur|licenciement
      )\b
      |
      \b(?:
        arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|ontslag|tewerkstelling|
        contrat\s+de\s+travail|travailleur|employeur|licenciement
      )\b.{0,80}(?:
        \b(?:niet[-\s]?)?concurrentiebeding(?:en)?\b|\bnon[-\s]?concurrence\b
      )
    /ix
    # Art. 20 of the Act of 7 October 2022 (NUMAC 2022206298) governs
    # parallel employment. Users frequently describe the exclusivity clause
    # without saying "concurrentiebeding", so require both employment context
    # and a functional side-work/exclusivity cue before pinning it.
    PARALLEL_EMPLOYMENT_PATTERN = %r{
      \A
      (?=.*\b(?:werknemer|werkgever|arbeidsovereenkomst|arbeidscontract|tewerkstelling|employee|employer|employment\s+contract|travailleur|employeur|contrat\s+de\s+travail|arbeitnehmer|arbeitgeber|arbeitsvertrag)\b)
      (?:(?=.*\b(?:nevenactiviteit(?:en)?|bijberoep|exclusiviteitsbeding|parallelle?\s+arbeid|andere\s+werkgever|meerdere\s+werkgevers|side\s+job|secondary\s+employment|other\s+employer|another\s+employer|parallel\s+employment|activit[eé](?:\s+professionnelle)?\s+(?:parall[eè]le|accessoire)|autre\s+employeur|Nebenbesch[aä]ftigung|Nebent[aä]tigkeit|parallele\s+Besch[aä]ftigung|andere[rn]?\s+Arbeitgeber)\b)
        |(?=.*\b(?:eigen\s+rekening|rekening\s+van\s+derden|own\s+account|third\s+part(?:y|ies)|compte\s+propre|compte\s+de\s+tiers|eigene\s+Rechnung|Rechnung\s+von\s+Dritten)\b)(?=.*\b(?:werk\w*|werken|beroepsactiviteit|activiteit|work\w*|professional\s+activity|activity|travail\w*|activit[eé]|arbeiten|T[aä]tigkeit)\b)
        |(?=.*\b(?:gehele\s+beroepsactiviteit|entire\s+professional\s+activity|activit[eé]\s+professionnelle\s+enti[eè]re|gesamte\s+berufliche\s+T[aä]tigkeit)\b)(?=.*\b(?:wijden|uitsluitend|exclusief|devote|exclusive|dedicate|consacrer|exclusif|widmen|ausschlie[sß]lich)\b)
        |(?=.*\b(?:schriftelijk\s+akkoord|prior\s+written\s+(?:consent|approval)|accord\s+[ée]crit\s+pr[eé]alable|schriftliche\s+Zustimmung)\b)(?=.*\b(?:nevenactiviteit(?:en)?|bijberoep|andere\s+werkgever|parallelle?\s+arbeid|other\s+employer|another\s+employer|side\s+job|secondary\s+employment|parallel\s+employment|activit[eé](?:\s+professionnelle)?\s+(?:parall[eè]le|accessoire)|autre\s+employeur|Nebenbesch[aä]ftigung|Nebent[aä]tigkeit|parallele\s+Besch[aä]ftigung)\b))
      .*
    \z
    }ixm.freeze
    # These observed specialist cards do not govern ordinary contractual
    # exclusivity. Preserve actual cross-border/notarial questions, and the
    # explicit/viewed/pinned bypass at the shared relevance boundary.
    PARALLEL_EMPLOYMENT_SPECIALIST_SOURCE_GATES = [
      [%w[1977040406],
       /\b(?:sociale\s+zekerheid|s[ée]curit[ée]\s+sociale|social\s+security|Sozialversicherung)\b.{0,160}\b(?:Oostenrijk|Autriche|Austria|[ÖO]sterreich)\b/iu,
       /\b(?:Oostenrijk|Autriche|Austria|[ÖO]sterreich|Wenen|Vienne|Vienna|Wien)\b/iu],
      [%w[2005A09766],
       /\b(?:deontolog\p{L}*|professional\s+conduct|Berufsordnung)\b.{0,160}\b(?:notari\p{L}*|notar\p{L}*|notaire\p{L}*)\b/iu,
       /\b(?:notari\p{L}*|notar\p{L}*|notaire\p{L}*)\b/iu],
      [%w[1998016303 1998016201], /\A(?!)\z/,
       /\b(?:bedrijfsbeheer|beroepsbekwaam\p{L}*|vestigingswet\p{L}*|ondernemingsloket|inschrijv\p{L}*|registrat\p{L}*|vergunn\p{L}*|business\s+registration|professional\s+qualification\p{L}*|business\s+licen[cs]\p{L}*|inscription\p{L}*|immatricul\p{L}*|capacit[ée]\s+professionnelle|gestion\s+de\s+base|autorisation\p{L}*|Gewerbeanmeld\p{L}*|Berufszulass\p{L}*|Betriebsf[üu]hrung|Zulassung)\b/iu]
    ].map(&:freeze).freeze
    # A first-job offer/contract review is a bounded employment-law signal;
    # generic contract or compensation questions must not activate it alone.
    EMPLOYMENT_OFFER_REVIEW_PATTERN = %r{
      \A
      (?=.*\b(?:first\s+full[-\s]?time\s+job|full[-\s]?time\s+job\s+offer|job\s+offer|employment\s+offer|employment\s+contract|offer\s+letter|arbeidsovereenkomst|arbeidscontract|contrat\s+de\s+travail|arbeitsvertrag)\b)
      (?=.*\b(?:review|analyse|check|terms?|package|compensation|salary|wage|benefits?|voorwaarden|verloning|bezoldiging|r[eé]mun[eé]ration|conditions|Gehalt|Verg[uü]tung)\b)
      .*
      \z
    }ixm.freeze
    # A sale by a private person, said as the seller relationship: "van een
    # particulier gekocht", "particuliere verkoper", "entre particuliers",
    # "from a private seller". "Ik ben particulier" (the consumer), a
    # second-hand good, or a platform such as 2dehands proves no private sale
    # (root 2026-10-19 23:27:12). The consumer-goods routes below never give
    # the consumer conformity rules for such a sale.
    EXPLICIT_PRIVATE_SELLER_PATTERN = /
      \b(?:van|bij)[[:space:]]+een[[:space:]]+(?:andere[[:space:]]+)?particulier\b
      |\bparticuliere[[:space:]]+verkoper\w*|\bverkoper[[:space:]]+(?:is|was)[[:space:]]+(?:een[[:space:]]+)?particulier\b
      |\btussen[[:space:]]+particulieren\b|\bpriv[ée][-[:space:]]?verkoper\w*|\bparticulier[[:space:]]+(?:verkocht|verkoopt|heeft[[:space:]]+verkocht)\b
      |\b(?:achet[ée]e?s?|acquise?s?|vendue?s?)[[:space:]]+(?:à|a|par|auprès[[:space:]]+d['’])[[:space:]]*(?:un|une)[[:space:]]+particulier\w*
      |\bvendeur[[:space:]]+particulier\b|\bentre[[:space:]]+particuliers\b
      |\b(?:from|by)[[:space:]]+(?:a[[:space:]]+)?private[[:space:]]+(?:seller|person|individual|party)\b|\bprivate[[:space:]]+(?:seller|sale)\b
      |\bvon[[:space:]]+(?:einer|einem)[[:space:]]+privat(?:person|verk(?:ä|ae)ufer)\w*|\bvon[[:space:]]+privat\b|\bprivatverk(?:a|ä|ae)u\w*
      |\bprivate[nr]?[[:space:]]+verk(?:ä|ae)ufer\w*
    /ix
    USED_GOODS_WARRANTY_PATTERN = /
      \A
      (?=.*\b(?:tweedehands(?:e)?|2dehands?|2e[-\s]?hands?|occasie(?:wagen)?|d[’']occasion|seconde?\s+main|used|second[-\s]?hand|gebraucht\w*)\b)
      (?:(?=.*\b(?:aankoop|koop|kopen|gekocht|vente|achat|acheter|purchase|buy|bought|kauf|gekauft)\b)|(?=.*\b(?:voertuig|auto|wagen|vehicle|car|fahrzeug)\b)(?=.*\b(?:handelaar|dealer|vendeur|concessionnaire|seller|Händler)\b))
      (?=.*\b(?:garantie|conformiteit|conformité|warranty|gewährleistung)\b)
      (?!.*(?:#{EXPLICIT_PRIVATE_SELLER_PATTERN.source}))
      .*\z
    /ixm
    # A product warranty is not a bank guarantee, a tenancy deposit, health
    # insurance or a construction warranty. Match the transaction and the
    # movable good, not a bare word such as "garantie" or "repair".
    CONSUMER_GOODS_DISPUTE_PATTERN = %r{
      \A
      (?=.*\b(?:fiets|fietsen|auto|wagen|voertuig|versnellingsbak|koppeling|toestel|laptop|telefoon|product|goederen|schoen\w*|sneaker\w*|zool\w*|vélo|bicyclette|voiture|véhicule|embrayage|boîte\s+de\s+vitesses|appareil|ordinateur|téléphone|produit|chaussure\w*|basket\w*|semelle\w*|bike|bicycle|car|vehicle|gearbox|clutch|appliance|phone|goods|shoe\w*|sneaker\w*|trainer\w*|sole\w*|Fahrrad|Auto|Fahrzeug|Kupplung|Getriebe|Gerät|Telefon|Produkt|Schuh\w*|Turnschuh\w*|Sohle\w*)\b)
      (?=.*\b(?:koop|kopen|gekocht|aankoop|koper|handelaar|winkel|verkoper|achat|acheter|acheté|acheteur|vendeur|magasin|concessionnaire|buy|bought|purchase|buyer|seller|shop|dealer|retailer|kauf|gekauft|käufer|händler|verkäufer|geschäft|werkstatt)\b)
      (?=.*\b(?:garantie|conformiteit|gebrek|defect|schade|beschadigd|kras|herstell\w*|reparatie|loskom\w*|loslaat|losgelat\w*|slijt\w*|conformité|défaut|endommag\p{L}*|dégât\w*|rayure|répar\w*|se\s+détach\w*|usure\w*|warrant\w*|guarantee|damage\w*|scratch\w*|repair\w*|coming\s+loose|wear\w*|Gewährleistung|Mangel|Mängel|Schaden|beschädigt\w*|Kratzer|Reparatur|löst\s+sich|Verschleiß)\b)
      (?!.*\b(?:bouwgarantie|nieuwbouw|aannemer|architect|garantie\s+décennale|construction\s+warranty|Baugarantie)\b)
      (?!.*\b(?:bankgarantie|financiële\s+garantie|garantie\s+financière|financial\s+guarantee|Bankgarantie)\b)
      .*\z
    }imxu.freeze
    CONSUMER_GOODS_WARRANTY_PATTERN = %r{
      \A(?=#{CONSUMER_GOODS_DISPUTE_PATTERN.source})
      (?=.*\b(?:garantie|conformiteit|conformité|warrant\w*|guarantee|Gewährleistung)\b)
      (?!.*(?:#{EXPLICIT_PRIVATE_SELLER_PATTERN.source}))
      .*\z
    }imxu.freeze
    # A bought product that does not work, said without any of the warranty
    # or defect words above (catalogue item july-1082: "Ik heb online een
    # product gekocht dat niet werkt en de verkoper reageert niet, wat nu?"):
    # the consumer conformity rules, not a withdrawal or complaint route.
    # Construction, bank and rental questions stay out.
    CONSUMER_GOODS_MALFUNCTION_PATTERN = %r{
      \A
      (?=.*\b(?:product|toestel|laptop|telefoon|goederen|apparaat|produit|appareil|ordinateur|téléphone|appliance|phone|goods|device)\b)
      (?=.*\b(?:gekocht|aangekocht|besteld|aankoop|verkoper|webshop|achet\w*|commandé|vendeur|bought|ordered|purchase\w*|seller)\b)
      (?=.*(?:\bwerkt\s+(?:het\s+)?(?:nog\s+)?niet\b|\bniet\s+(?:meer\s+)?werkt\b|\bdoet\s+het\s+niet\b|\bkapot\b|\bstuk\b|
            \bne\s+(?:fonctionne|marche)\s+pas\b|\ben\s+panne\b|\b(?:does\s+not|doesn['’]t)\s+work\b|\bbroken\b))
      (?!.*\b(?:bouwgarantie|nieuwbouw|aannemer|architect|bankgarantie|huur\w*|verhuurder|huurder|bail|bailleur|locataire)\b)
      (?!.*(?:\bB2B\b|\b(?:mijn|onze?|ma|mon|notre|my|our)\s+(?:BV|NV|VZW|bedrijf|onderneming|vennootschap|firma|soci[ée]t[ée]|entreprise|company|business)\b|
            \bals\s+(?:zelfstandige|onderneming|bedrijf|ondernemer)\b|\bzakelijke?\s+aankoop\b))
      (?!.*(?:#{EXPLICIT_PRIVATE_SELLER_PATTERN.source}))
      .*\z
    }imxu.freeze
    # "Wat is een koop op afstand?" (catalogue item july-2600): the definition
    # in WER art. I.8, not the information duties of VI.46.
    DISTANCE_CONTRACT_DEFINITION_PATTERN = %r{
      \b(?:wat\s+(?:is|zijn|betekent)|definitie|begrip|qu['’]est[-\s]ce\s+que?|d[ée]finition|what\s+is|definition)\b
      [^.?!;]{0,40}
      (?:\b(?:(?:ver)?koop|overeenkomst|contract|vente|contrat|sale)\s+(?:op|à|at\s+a)\s+(?:afstand|distance)\b
       |\bdistance\s+(?:contracts?|sales?|selling)\b)
    }ix.freeze
    # A rental dispute before the justice of the peace (catalogue item
    # july-297): the special rental competence of Judicial Code art. 591, 1°
    # irrespective of the amount, and the territorial rule of art. 629. Both
    # concern leases of immovables, so matching_article_pins drops them for a
    # hired movable, and drops art. 629 for an agricultural lease, which its
    # 1° excludes ("met uitzondering van vorderingen inzake pacht").
    RENTAL_DISPUTE_PEACE_JUDGE_PATTERN = %r{
      (?=.*\b(?:vrederechter\w*|vredegerecht\w*|juges?\s+de\s+paix|justice\s+de\s+paix|justice\s+of\s+the\s+peace|friedensrichter\w*|friedensgericht\w*)\b)
      (?=.*\b(?:huur\w*|verhuur\w*|loyer\w*|bail\w*|locat\w*|rent\w*|lease\w*|tenan\w*|landlord\w*|miet\w*|vermiet\w*)\b)
    }ix.freeze
    # Bringing a rental claim before the court (held-out 2432, "Hoe stap ik
    # naar de vrederechter voor huur?"; root 2026-10-19 23:30:47): an act of
    # filing, starting or answering the claim, bound in its own words to the
    # court or to the procedural document. A judge who is only named
    # ("Hoeveel huurverhoging kan de vrederechter toestaan?") or a competence
    # question ("Welke rechter is bevoegd voor een huurgeschil?") is no
    # filing and keeps Art. 591 and 629 alone. rental_filing_question? binds
    # the act to the lease the way the housing topics are bound.
    RENTAL_FILING_COURT = '(?:vrederechter\w*|vredegerecht\w*|rechter|rechtbank\w*|griffie|juges?\s+de\s+paix|' \
                          'justice\s+de\s+paix|juges?|tribunal|greffe|justice\s+of\s+the\s+peace|courts?|judges?|' \
                          'friedensrichter\w*|friedensgericht\w*|gericht|richter)'
    RENTAL_FILING_ACTION_PATTERN = %r{
      \b(?:stap\w*|ga|gaat|gaan|trek\w*|daag\w*|dagen|roep\w*|breng\w*|sleep\w*)\b[^.;?!]{0,40}?
        \b(?:naar|voor|bij)\s+(?:de\s+|het\s+|een\s+)?#{RENTAL_FILING_COURT}\b
      |\b(?:naar|voor)\s+(?:de\s+|het\s+|een\s+)?#{RENTAL_FILING_COURT}\b[^.;?!]{0,30}?
        \b(?:stappen|gaan|trekken|dagen|brengen|slepen|roepen)\b
      |\bdien\w*\b[^.;?!]{0,40}?\b(?:verzoekschrift\w*|dagvaarding\w*|vordering\w*|eis)\b[^.;?!]{0,30}?\bin\b
      |\bleid\w*\b[^.;?!]{0,40}?\b(?:procedure|vordering\w*|rechtszaak\w*|geding|eis)\b[^.;?!]{0,30}?\bin\b
      |\bstel\w*\b[^.;?!]{0,40}?\b(?:vordering\w*|rechtsvordering\w*|eis)\b[^.;?!]{0,30}?\bin\b
      |\bleg\w*\b[^.;?!]{0,40}?\b(?:verzoekschrift\w*|dagvaarding\w*)\b[^.;?!]{0,30}?\bneer\b
      |\bspan\w*\b[^.;?!]{0,40}?\b(?:procedure|rechtszaak\w*|geding)\b[^.;?!]{0,30}?\baan\b
      |\b(?:verzoekschrift\w*|dagvaarding\w*|vordering\w*|procedure|rechtszaak\w*|geding)\b[^.;?!]{0,30}?
        \b(?:in\s*te\s*(?:dienen|leiden|stellen)|indien\w*|ingediend|inleid\w*|ingeleid|instell\w*|ingesteld|
           neer\s*te\s*leggen|neerleg\w*|neergelegd|start\w*|opstart\w*|aanspann\w*|aangespannen)\b
      |\b(?:start\w*|begin\w*|opstart\w*)\b[^.;?!]{0,30}?\b(?:procedure|rechtszaak\w*|geding|vordering\w*)\b
      |\baanhangig\b|\b(?:ge)?dagvaard\w*|\bverzoekschrift\w*
      |\b(?:procedure|stappen)\b[^.;?!]{0,30}?\b(?:bij|voor|naar)\s+(?:de\s+|het\s+)?#{RENTAL_FILING_COURT}\b
      |\b(?:uitzett\w*|uithuiszetting\w*)\b[^.;?!]{0,40}?\b(?:via|door|bij|voor)\s+(?:de\s+|het\s+)?#{RENTAL_FILING_COURT}\b
      |\bprocedure\b[^.;?!]{0,20}?\b(?:tot|voor|van)\s+(?:een\s+|de\s+)?(?:uithuiszetting|uitzetting)\b
      |\bsaisi\w*\b[^.;?!]{0,30}?\b(?:le\s+|la\s+|du\s+)?(?:juges?|justice|tribunal)\b
      |\b(?:introdui\w*|intent\w*|engag\w*|entam\w*|lanc\w*|d[ée]pos\w*)\b[^.;?!]{0,30}?
        \b(?:requ[êe]te|action|proc[ée]dure|recours|citation)
      |\b(?:requ[êe]te|action|proc[ée]dure|demande|recours)\b[^.;?!]{0,30}?
        \b(?:devant|aupr[èe]s\s+du|au)\s+(?:le\s+|la\s+)?(?:juges?|justice|tribunal|greffe)\b
      |\b(?:aller|vais|va|allons|recourir|adresser|traîner|trainer|amener|convoquer|citer|attraire)\b[^.;?!]{0,30}?
        \b(?:devant|au|en)\s+(?:le\s+|la\s+)?(?:juges?|justice|tribunal)\b
      |\bproc[ée]dure\s+d['’]\s*expulsion|\bassign(?:ation|er|[ée]e?s?)(?![[:alpha:]])|\brequ[êe]tes?\b
      |\bcitation\s+(?:en\s+justice|devant|[àa]\s+compara[iî]tre)
      |\b(?:take|takes|taking|bring|brings|bringing|drag|haul|summon\w*)\b[^.;?!]{0,40}?
        \b(?:to|before|into)\s+(?:the\s+|a\s+)?(?:justice\s+of\s+the\s+peace|courts?|judges?|tribunal)\b
      |\b(?:file|files|filing|lodge|lodging|start|starting|initiate|commence)\b[^.;?!]{0,30}?
        \b(?:claims?|petitions?|case|action|lawsuit|suit|proceedings|summons)\b
      |\bsu(?:e|es|ed|ing)\b|\bsummons\b|\blawsuit\b|\beviction\s+(?:procedure|process|proceedings)\b
      |\b(?:procedure|process|steps)\b[^.;?!]{0,30}?\b(?:at|before|in|to)\s+(?:the\s+)?(?:justice\s+of\s+the\s+peace|courts?)\b
      |\b(?:klage|klageschrift)\b[^.;?!]{0,40}?\b(?:einreich\w*|eingereicht|erheb\w*|erhoben)
      |\b(?:einreich\w*|erheb\w*)\b[^.;?!]{0,40}?\bklage\b|\bräumungsklage\w*
      |\bantrag\b[^.;?!]{0,40}?\b(?:beim|bei\s+dem|am)\s+(?:friedensrichter\w*|friedensgericht\w*|gericht)\b
      |\bverklag\w*|\bklage\s+gegen\b
      |\b(?:gehe|gehen|geht|ziehe|ziehen|zieht|bringe|bringen|lade|laden)\b[^.;?!]{0,30}?
        \b(?:zum|zur|vor\s+(?:den|das|dem|die))\s+(?:friedensrichter\w*|friedensgericht\w*|gericht|richter)\b
      |\bvor\s+(?:den\s+|das\s+|dem\s+)?(?:friedensrichter\w*|friedensgericht\w*|gericht|richter)\b[^.;?!]{0,30}?
        \b(?:gehen|ziehen|bringen|laden|klagen)\b
      |\bverfahren\b[^.;?!]{0,20}?\bvor\s+(?:dem\s+)?(?:friedensrichter\w*|friedensgericht\w*|gericht)\b
    }ix
    # The pin rows' prefilter: a lease word and a filing act anywhere, read
    # from the start only; rental_filing_targets decides with the clause
    # binding and the lease regime.
    RENTAL_FILING_PATTERN = /\A(?=.*#{RENTAL_LEASE_TERM_PATTERN})(?=.*#{RENTAL_FILING_ACTION_PATTERN})/
    # The filing rules, read in laws.prod on 2026-10-19 (one Dutch and one
    # French row each, no variant, the laws neither repealed nor amending):
    # Judicial Code Art. 1344bis (a claim on any lease of goods may be brought
    # by a petition filed at the registry of the justice of the peace, subject
    # to the rules on agricultural leases) and 1344septies (the judge first
    # tries to reconcile the parties to a claim on the lease of a dwelling),
    # and Brussels Housing Code Art. 233quinquies (how a claim on a home
    # lease, an eviction included, is brought) and 233octies (prior
    # conciliation), both inserted by the ordinance of 22 June 2023 and in
    # force since 31 August 2023.
    RENTAL_FILING_TARGETS = [
      %w[1967101055 1344bis].freeze, %w[1967101055 1344septies].freeze,
      %w[2013A31614 233quinquies].freeze, %w[2013A31614 233octies].freeze
    ].freeze
    RENTAL_COMPETENCE_TARGETS = [%w[1967101054 591].freeze, %w[1967101054 629].freeze].freeze
    RENTAL_PROCEDURE_TARGETS = (RENTAL_COMPETENCE_TARGETS + RENTAL_FILING_TARGETS).freeze
    # Whose rule each filing source is, in the site language: the label opens
    # the source's law title, so the context and the source card carry the
    # federal or Brussels scope and the 31 August 2023 date themselves (root
    # 2026-10-19 23:30:47), not a later date check.
    RENTAL_FILING_SCOPE_LABELS = {
      'nl' => [
        'Federaal, alle gewesten, elke huur van goederen onder voorbehoud van de pachtregels; voor een woninghuur in ' \
        'Brussel gelden sinds 31 augustus 2023 ook de procedureregels van de Brusselse Huisvestingscode',
        'Federaal, alle gewesten, huur van woningen; voor een woninghuur in Brussel gelden sinds 31 augustus 2023 ook ' \
        'de procedureregels van de Brusselse Huisvestingscode',
        'Brussel, alleen woninghuur in het Brussels Hoofdstedelijk Gewest, in werking sinds 31 augustus 2023',
        'Brussel, alleen woninghuur in het Brussels Hoofdstedelijk Gewest, in werking sinds 31 augustus 2023'
      ],
      'fr' => [
        'Fédéral, toutes les régions, tout louage de choses sous réserve des règles du bail à ferme ; pour un bail ' \
        "d'habitation à Bruxelles, les règles de procédure du Code bruxellois du Logement s'appliquent aussi depuis " \
        'le 31 août 2023',
        "Fédéral, toutes les régions, louage d'habitations ; pour un bail d'habitation à Bruxelles, les règles de " \
        "procédure du Code bruxellois du Logement s'appliquent aussi depuis le 31 août 2023",
        "Bruxelles, uniquement le bail d'habitation en Région de Bruxelles-Capitale, en vigueur depuis le 31 août 2023",
        "Bruxelles, uniquement le bail d'habitation en Région de Bruxelles-Capitale, en vigueur depuis le 31 août 2023"
      ],
      'de' => [
        'Föderal, alle Regionen, jede Miete von Gütern vorbehaltlich der Regeln über die Landpacht; für eine ' \
        'Wohnungsmiete in Brüssel gelten seit dem 31. August 2023 auch die Verfahrensregeln des Brüsseler Wohngesetzbuches',
        'Föderal, alle Regionen, Miete von Wohnungen; für eine Wohnungsmiete in Brüssel gelten seit dem 31. August 2023 ' \
        'auch die Verfahrensregeln des Brüsseler Wohngesetzbuches',
        'Brüssel, nur Wohnungsmieten in der Region Brüssel-Hauptstadt, in Kraft seit dem 31. August 2023',
        'Brüssel, nur Wohnungsmieten in der Region Brüssel-Hauptstadt, in Kraft seit dem 31. August 2023'
      ],
      'en' => [
        'Federal, all regions, every lease of goods subject to the agricultural lease rules; for a residential lease ' \
        'in Brussels, the procedural rules of the Brussels Housing Code also apply since 31 August 2023',
        'Federal, all regions, lease of dwellings; for a residential lease in Brussels, the procedural rules of the ' \
        'Brussels Housing Code also apply since 31 August 2023',
        'Brussels, residential leases in the Brussels-Capital Region only, in force since 31 August 2023',
        'Brussels, residential leases in the Brussels-Capital Region only, in force since 31 August 2023'
      ]
    }.transform_values { |labels| RENTAL_FILING_TARGETS.zip(labels).to_h.freeze }.freeze
    # A sale, a buyer or a new owner of the leased property, or the article
    # itself: old Civil Code Art. 1743 (a sale does not end a lease with a
    # certain date) then stays a candidate beside a filing step.
    LEASED_PROPERTY_SALE_PATTERN = %r{
      \b(?:verko\w*|gekocht|koper\w*|aankoop|aangekocht|koop\s+breekt|nieuwe\s+eigenaar\w*|eigendomsoverdracht\w*|vervreemd\w*
        |vente\w*|vend(?:s|u|ue|us|ues|re|ra|rait|ait|ent)?|acqu[ée]reur\w*|acheteur\w*|nouveaux?\s+propri[ée]taires?|achat\w*
        |sale|sales|sell|sells|sold|selling|buyer\w*|purchaser\w*|new\s+owner\w*
        |verkauf\w*|verkauft\w*|käufer\w*|erwerber\w*|neue[rn]?\s+eigentümer\w*)\b
    }ix
    LEASE_SALE_ARTICLE_PATTERN = %r{(?<![\d./])1743(?![\d/])}
    # The explicit governing group (root 2026-10-19 23:30:47): the provisions
    # of every housing topic and the competence and filing rules of a filing
    # question. A row belongs to it only when its own builder marked it for
    # the question (governing_group: true) and it is one of these exact
    # articles; no other pin, regional row or keyword hit qualifies. The
    # optional breadth quotas keep the group whole and first.
    # Since r48 also the general-noise group (GeneralNoiseScope), whose
    # regional rows are keyed by their variant titles (591_vlaams_gewest),
    # and since 1.1.72 the road speed group (RoadSpeedSources, 11_waals_gewest).
    GOVERNING_GROUP_TARGETS = (REGIONAL_HOUSING_TOPIC_TARGETS.flat_map(&:last) + RENTAL_PROCEDURE_TARGETS +
                               GeneralNoiseScope::GOVERNING_PAIRS + RoadSpeedSources::GOVERNING_PAIRS)
                              .to_set { |numac, number| [numac, number.downcase].freeze }.freeze
    # New damage while a professional has a movable good for repair is a
    # performance/liability question, even if the original repair is covered
    # by a sales warranty. Do not conflate that damage with a delivery defect.
    REPAIR_NEW_DAMAGE_RELATION_PATTERN = %r{
      \b(?:tijdens|gedurende|pendant|durant|during|während|bei)\b[^.!?;]{0,45}\b(?:herstell\w*|reparatie|répar\w*|repair\w*|Reparatur)\b
      |
      \b(?:na|après|after|nach)\b[^.!?;]{0,35}\b(?:herstell\w*|reparatie|répar\w*|repair\w*|Reparatur)\b[^.!?;]{0,100}\b(?:schade|beschadigd\w*|kras\w*|endommag\p{L}*|rayure\w*|damage\w*|scratch\w*|Schaden|beschädigt\w*|Kratzer)\b
      |
      \b(?:ophalen|afhalen|terugkreeg|pick\s+(?:it|the\s+\w+)\s+up|picked\s+up|collect\w*|récupér\w*|abhol\w*)\b[^.!?;]{0,120}\b(?:schade|beschadigd\w*|kras\w*|endommag\p{L}*|rayure\w*|damage\w*|scratch\w*|Schaden|beschädigt\w*|Kratzer)\b
      |
      \b(?:winkel|handelaar|hersteller|garage|magasin|réparateur|shop|technician|repairer|Werkstatt)\b[^.!?;]{0,40}\b(?:beschadigd|bekrast|rayé|endommagé|damaged|scratched|beschädigt|zerkratzt)\b
    }ixu.freeze
    PERSONAL_REPAIR_PATTERN = /\b(?:eigen|zelf|my\s+own|DIY|ma\s+propre|moi-même|meiner\s+eigenen|eigene)\b[^.!?;]{0,30}\b(?:herstell\w*|reparatie|répar\w*|repair\w*|Reparatur)\b/i.freeze
    # Book 5 does not automatically govern a repair performed before 2023.
    # Bind an old date to the repair/damage event, in either prose order.
    # A purchase date or a later dated event between them breaks that link:
    # "bought in 2022, damaged during a repair in 2026" is not a 2022 repair.
    REPAIR_DATE_SEPARATING_CONTEXT_PATTERN = /\b(?:koop\w*|kocht\w*|gekocht\w*|aankoop\w*|achat\w*|achet\w*|buy\w*|bought|purchas\w*|kauf\w*|gekauft\w*|20(?:2[3-9]|[3-9]\d))\b/i.freeze
    HISTORICAL_PROFESSIONAL_REPAIR_PATTERN = %r{
      \b(?:repair\w*|herstell\w*|reparatie|répar\w*|Reparatur|repariert\w*|beschadig\w*|bekrast|endommag\p{L}*|rayé\w*|damaged|scratched|beschädigt\w*|zerkratzt\w*)\b
      (?:(?!#{REPAIR_DATE_SEPARATING_CONTEXT_PATTERN.source})[^.!?;\n]){0,35}
      \b(?:in|en|im|tijdens|pendant|during|während)\s+(?:(?:het\s+jaar|the\s+year|l['’]ann[ée]e|Jahr)\s+)?(?:19\d{2}|20[01]\d|202[0-2])\b
      |
      (?:
        \b(?:in|en|im|tijdens|pendant|during|während)\s+(?:(?:het\s+jaar|the\s+year|l['’]ann[ée]e|Jahr)\s+)?(?:19\d{2}|20[01]\d|202[0-2])\b
        |
        (?:\A|[.!?;\n])\s*(?:19\d{2}|20[01]\d|202[0-2])\b
      )
      (?:(?!#{REPAIR_DATE_SEPARATING_CONTEXT_PATTERN.source})[^.!?;\n]){0,110}
      \b(?:repaired|hersteld|gerepareerd|réparé\w*|repariert\w*|beschadig\w*|bekrast|endommag\p{L}*|rayé\w*|damaged|scratched|beschädigt\w*|zerkratzt\w*)\b
    }ixu.freeze
    PROFESSIONAL_REPAIR_DAMAGE_PATTERN = %r{
      \A(?=#{CONSUMER_GOODS_DISPUTE_PATTERN.source})
      (?=.*\b(?:winkel|handelaar|verkoper|hersteller|garage|magasin|vendeur|réparateur|shop|seller|dealer|retailer|technician|repairer|Händler|Verkäufer|Geschäft|Werkstatt)\b)
      (?=.*\b(?:herstell\w*|reparatie|repareren|répar\w*|repair\w*|Reparatur|repariert\w*)\b)
      (?=.*\b(?:schade|beschadigd\w*|kras\w*|endommag\p{L}*|dégât\w*|rayure\w*|damage\w*|scratch\w*|Schaden|beschädigt\w*|Kratzer)\b)
      (?=.*(?:#{REPAIR_NEW_DAMAGE_RELATION_PATTERN.source}))
      (?!.*(?:#{PERSONAL_REPAIR_PATTERN.source}))
      (?!.*(?:#{HISTORICAL_PROFESSIONAL_REPAIR_PATTERN.source}))
      .*\z
    }imxu.freeze
    # Rights for a defective good, also without a purchase word (held-out 1006
    # of the r47 QA: "Wat zijn mijn rechten bij een defect product?" received
    # measuring, gambling and grid regulations instead of the consumer
    # conformity rules). A good and a defect, then any one of three branches:
    # a conformity remedy (repair, replacement, refund, warranty) anywhere in
    # the question, so an injury told beside it never removes the warranty
    # sources; a rights question in a clause that does not ask about an injury
    # or liability; or the good bought from a shop or seller. Never for an
    # explicitly private seller (EXPLICIT_PRIVATE_SELLER_PATTERN), new damage
    # during a professional repair, a business purchase, or the construction,
    # bank and rental exclusions of the routes above.
    CONSUMER_DEFECTIVE_GOOD_WORD_PATTERN = /
      \b(?:product(?:en)?|toestel(?:len)?|apparaat|apparaten|artikel|goederen|laptop|telefoon|gsm|smartphone|televisie|tv|
          wasmachine|koelkast|fiets|produit|appareil|article|biens|ordinateur|v[ée]lo|device|appliance|item|goods|phone|bike|
          produkt|ger(?:ä|ae)t|ware|handy|fahrrad)\b
      |(?<![[:alpha:]])t[ée]l[ée]phone\b
    /ix
    CONSUMER_GOOD_DEFECT_PATTERN = /
      \b(?:defect\w*|kapot\w*|stuk|gebrekkig\w*|gebreken|cass[ée]e?s?|defective|faulty|broken|defekt\w*|kaputt|mangelhaft\w*)\b
      |(?<![[:alpha:]])d[ée]fectueu\w*|(?<![[:alpha:]])d[ée]faut\w*
      |\bwerkt[[:space:]]+(?:het[[:space:]]+)?(?:nog[[:space:]]+)?niet\b|\bniet[[:space:]]+(?:meer[[:space:]]+)?werkt\b|\bdoet[[:space:]]+het[[:space:]]+niet\b
      |\ben[[:space:]]+panne\b|\bne[[:space:]]+(?:fonctionne|marche)[[:space:]]+(?:plus|pas)\b|\b(?:does[[:space:]]+not|doesn['’]t)[[:space:]]+work\b
      |\bfunktioniert[[:space:]]+nicht\b
    /ix
    CONSUMER_CONFORMITY_REMEDY_PATTERN = /
      \b(?:herstel\w*|repar\w*|vervang\w*|terugbetal\w*|omruil\w*|terugbreng\w*|garantie\w*|conformiteit\w*|
          r[ée]par\w*|remplac\w*|rembours\w*|conformit[ée]|repair\w*|replac\w*|refund\w*|exchange\w*|warrant\w*|guarantee\w*|
          reparatur\w*|ersatz|erstattung\w*|umtausch\w*|gew(?:ä|ae)hrleistung\w*)\b
      |(?<![[:alpha:]])[ée]chang\w*
    /ix
    CONSUMER_RIGHTS_QUESTION_PATTERN = /
      \b(?:rechten|recht[[:space:]]+op|wat[[:space:]]+(?:kan|moet)[[:space:]]+ik|droits?|que[[:space:]]+(?:faire|puis[-[:space:]]je)|
          rights?|what[[:space:]]+can[[:space:]]+i|rechte|anspruch|was[[:space:]]+kann[[:space:]]+ich)\b
    /ix
    PRODUCT_INJURY_PATTERN = /
      \b(?:letsel\w*|gewond\w*|verwond\w*|ongeval\w*|aansprakelijk\w*|blessure\w*|bless[ée]\w*|accident\w*|responsabilit\w*|
          injur\w*|liabilit\w*|verletzung\w*|unfall\w*|haftung\w*)\b
    /ix
    CONSUMER_PURCHASE_CONTEXT_PATTERN = /
      \b(?:gekocht|aangekocht|kocht|koop|aankoop|besteld|winkel\w*|webshop\w*|verkoper\w*|handelaar\w*|achet[ée]\w*|achat\w*|
          command[ée]\w*|magasin\w*|vendeur\w*|bought|purchas\w*|ordered|shop\w*|store\w*|seller\w*|dealer\w*|retailer\w*|
          gekauft|kauf\w*|bestellt|gesch(?:ä|ae)ft\w*|h(?:ä|ae)ndler\w*|verk(?:ä|ae)ufer\w*)\b
    /ix
    CONSUMER_DEFECTIVE_GOOD_PATTERN = %r{
      \A
      (?=.*#{CONSUMER_DEFECTIVE_GOOD_WORD_PATTERN})
      (?=.*#{CONSUMER_GOOD_DEFECT_PATTERN})
      (?=.*#{CONSUMER_CONFORMITY_REMEDY_PATTERN}
        |(?:[^.;?!]*[.;?!])*?(?![^.;?!]*#{PRODUCT_INJURY_PATTERN})[^.;?!]*#{CONSUMER_RIGHTS_QUESTION_PATTERN}
        |.*#{CONSUMER_PURCHASE_CONTEXT_PATTERN})
      (?!.*#{EXPLICIT_PRIVATE_SELLER_PATTERN})
      (?!.*#{REPAIR_NEW_DAMAGE_RELATION_PATTERN})
      (?!.*\b(?:bouwgarantie|nieuwbouw|aannemer|architect|bankgarantie|huur\w*|verhuurder|huurder|bail|bailleur|locataire)\b)
      (?!.*(?:\bB2B\b|\b(?:mijn|onze?|ma|mon|notre|my|our)[[:space:]]+(?:BV|NV|VZW|bedrijf|onderneming|vennootschap|firma|entreprise|company|business)\b|
            \bals[[:space:]]+(?:zelfstandige|onderneming|bedrijf|ondernemer)\b|\bzakelijke?[[:space:]]+aankoop\b))
    }ix
    CONSUMER_HIDDEN_DEFECT_PATTERN = /\b(?:verborgen\s+gebrek\w*|vices?\s+cach[ée]s?|hidden\s+defect\w*|latent\s+defect\w*|versteckte\w*\s+(?:Mangel|Mängel))\b/i.freeze
    # A private house sale is not the physical consumer-goods conformity
    # regime. Require both the dwelling and purchase; a tenant's defect or
    # an abstract construction question must not acquire the sales pack.
    HOUSE_PURCHASE_HIDDEN_DEFECT_PATTERN = %r{
      \A
      (?=.*#{CONSUMER_HIDDEN_DEFECT_PATTERN.source})
      (?=.*\b(?:huis|huizen|woning\w*|appartement\w*|vastgoed|maison\w*|logement\w*|immobilier|house\w*|home\w*|apartment\w*|real\s+estate|Haus|Häuser|Wohnung\w*|Immobilie\w*)\b)
      (?=.*\b(?:kocht|gekocht|koop\w*|aankoop\w*|verkoop\w*|koper\w*|verkoper\w*|achet\p{L}*|achat\w*|vente|vendeur\w*|buy\w*|bought|purchas\w*|sale|seller\w*|Kauf\w*|gekauft|Verkäufer\w*)\b)
      .*\z
    }imxu.freeze
    HOUSE_HIDDEN_DEFECT_PRIORITY = [%w[1804032154 1641], %w[1804032154 1648],
                                    %w[1804032154 1643], %w[1804032154 1644]].map(&:freeze).freeze
    LAWYER_FEE_PATTERN = %r{
      \A
      (?=.*\b(?:advoca\w*|avocat\w*|lawyer\w*|attorney\w*|Rechtsanwalt\w*|Anwalt\w*)\b)
      (?=.*\b(?:ereloon\w*|honorari\w*|honoraire\w*|kosten|tarie\w*|uurtarie\w*|fee\w*|hourly|percentage|procent\w*|pourcentage|Gebühr\w*|Honorar\w*|Stundensatz|Prozent\w*)\b)
      .*\z
    }imxu.freeze
    # The product is often described as a cover inside home insurance, not
    # as a compound "legal-assistance insurance" label. Bind the colloquial
    # legal-assistance term to nearby insurance/policy wording; legal aid on
    # its own must not acquire an insurance free-choice provision.
    LEGAL_EXPENSE_INSURANCE_PATTERN = %r{
      \b(?:rechtsbijstands?verzekering\w*|assurance\s+(?:de\s+)?protection\s+juridique|legal[\s-]+(?:assistance|expenses?)\s+insurance|Rechtsschutzversicherung\w*)\b |
      \b(?:\p{L}*verzeker\p{L}*|(?:woon|brand|auto|verzekerings)?polis(?:sen|voorwaarden)?|assurance\w*|assureur\w*|insurance|insurer\w*|policy|\p{L}*Versicher\p{L}*)\b
      [^.!?;\n]{0,160}\b(?:rechtsbijstand|protection\s+juridique|legal[\s-]+(?:assistance|expenses?)|Rechtsschutz)\b |
      \b(?:rechtsbijstand|protection\s+juridique|legal[\s-]+(?:assistance|expenses?)|Rechtsschutz)\b
      [^.!?;\n]{0,160}\b(?:\p{L}*verzeker\p{L}*|(?:woon|brand|auto|verzekerings)?polis(?:sen|voorwaarden)?|assurance\w*|assureur\w*|insurance|insurer\w*|policy|\p{L}*Versicher\p{L}*)\b
    }ixu.freeze
    # A drain camera describes a diagnostic tool, not surveillance. A mixed
    # query about CCTV/privacy still admits the Camera Act independently.
    TECHNICAL_CAMERA_PATTERN = /\b(?:camera\w*|caméra\w*|Kamera\w*)\b.{0,90}\b(?:inspect\w*|detect\w*|riool\w*|afvoer\w*|leidingen?|lek\w*|égout\w*|canalisat\w*|fuite\w*|sewer\w*|drain\w*|pipe\w*|leak\w*|Rohr\w*|Abwasser\w*)\b|\b(?:inspect\w*|detect\w*|riool\w*|afvoer\w*|leidingen?|lek\w*|égout\w*|canalisat\w*|fuite\w*|sewer\w*|drain\w*|pipe\w*|leak\w*|Rohr\w*|Abwasser\w*)\b.{0,90}\b(?:camera\w*|caméra\w*|Kamera\w*)\b/iu.freeze
    SURVEILLANCE_CAMERA_PATTERN = /\b(?:bewakingscamera\w*|camerabewaking|videobewaking|vidéosurveillance|caméra\w*\s+de\s+surveillance|CCTV|surveillance|security\s+camera\w*|privacy|buren|voorbijganger\w*|neighbou?r\w*|passersby|voisin\w*|passant\w*|Nachbar\w*|Videoüberwachung\w*|Überwachungskamera\w*)\b/iu.freeze
    HOUSE_PURCHASE_SPECIALIST_SOURCE_GATES = [
      [%w[2010014108], /\b(?:gevaarlijke\s+goederen|marchandises\s+dangereuses|dangerous\s+goods|Gefahrgut)\b/iu,
       /\b(?:gevaarlijke\s+goederen|marchandises\s+dangereuses|dangerous\s+goods|Gefahrgut|ADR|RID)\b/iu],
      [%w[2022033799], /\b(?:erfrecht|nalatenschap|successie|succession|inheritance|Erbrecht)\b/iu,
       /\b(?:erf\w*|nalatenschap\w*|successie\w*|succession\w*|hérit\p{L}*|inherit\w*|Erb\w*|testament\w*|last\s+will)\b/iu],
      [%w[1984023228], /\b(?:grondwaterwinning\w*|captage\w*\s+(?:des?\s+)?eaux\s+souterraines|groundwater\s+abstraction|Grundwasserentnahme)\b/iu,
       /\b(?:grondwaterwinning\w*|grondwater\s+(?:oppompen|onttrekken)|waterwinning\w*|boorput\w*|captage\w*|pompage\w*|puits|groundwater\s+(?:abstraction|extract\w*|pump\w*)|borehole\w*|well\s+water|Grundwasserentnahme|Brunnen\w*)\b/iu],
      [%w[2016031013], /\b(?:verwerving|verkrijging|vervreemding|acquisition|aliénation)\b.{0,140}\b(?:openbare\s+besturen|pouvoirs\s+publics|public\s+authorit\w*)\b/iu,
       /\b(?:openbare\s+(?:verwerving|aankoop|verkoop|besturen)|gemeent\w*|overheids\w*|pouvoirs\s+publics|commune\w*|public\s+(?:acquisition|authorit\w*)|municipal\w*|local\s+authorit\w*|Gemeinde\w*)\b/iu],
      [%w[2007037155], /\b(?:minnelijke\s+ontbinding|résolution\s+amiable|mutual\s+(?:termination|rescission))\b/iu,
       /\b(?:minnelijke\s+ontbinding|résolution\s+amiable|mutual\s+(?:termination|rescission)|registration\s+(?:tax|duties)|registratierecht\w*|droits?\s+d['’]enregistrement)\b/iu]
    ].map(&:freeze).freeze
    HOUSE_ECONOMIC_LAW_CONTEXT_PATTERN = /\b(?:(?-i:WER)|wetboek\s+(?:van\s+)?economisch\s+recht|code\s+de\s+droit\s+économique|economic\s+law\s+code|consument\w*|consumer\w*|consommateur\w*|Verbraucher\w*|makelaar\w*|estate\s+agent\w*|agent\s+immobilier|courtier\w*|Makler\w*|professionele\s+verkoper\w*|professional\s+seller\w*|vendeur\w*\s+professionnel\w*|gewerblich\w*\s+Verkäufer\w*|projectontwikkelaar\w*|unfair\s+(?:term\w*|practice\w*)|oneerlijk\w*\s+(?:beding\w*|praktijk\w*))\b/iu.freeze
    # These are subject families, not a list of the latest false-positive
    # NUMACs. Private-sale evidence cannot borrow relevance from inheritance,
    # public appropriations or procurement just through "sale", "fees" or
    # "insolvency". A genuinely mixed question admits each domain normally.
    HOUSE_PURCHASE_SOURCE_FAMILY_GATES = [
      [[], /\b(?:erfrecht\w*|erfopvolg\w*|nalatenschap\w*|successie\w*|succession\w*|inheritance|Erbrecht|schenkingen|donations?|testament\w*)\b/iu,
       /\b(?:erf\w*|nalatenschap\w*|successie\w*|succession\w*|hérit\p{L}*|inherit\w*|Erb\w*|testament\w*|last\s+will|donat\w*|schenking\w*|gifted|deceased|overleden|décédé\w*|verstorben\w*)\b/iu],
      [[], PUBLIC_BUDGET_SOURCE_PATTERN, PUBLIC_BUDGET_QUERY_PATTERN],
      [[], /\b(?:overheidsopdracht\w*|march[ée]s?\s+publics?|public\s+procurement|[öo]ffentliche\w*\s+(?:Auftrag\w*|Vergabe\w*))\b/iu,
       /\b(?:overheidsopdracht\w*|aanbesteding\w*|march[ée]s?\s+publics?|public\s+(?:procurement|tender\w*)|government\s+contract\w*|[öo]ffentliche\w*\s+(?:Auftrag\w*|Vergabe\w*))\b/iu]
    ].map(&:freeze).freeze
    COURT_ORGANISATION_SOURCE_PATTERN = %r{
      \b(?:gerechtelijke\s+organisatie|organisation\s+judiciaire|court\s+organi[sz]ation|Gerichtsorganisation)\b |
      \b(?:hof\s+van\s+beroep|cour\s+d['’]appel|court\s+of\s+appeal|Berufungsgericht\w*)\b
      .{0,90}\b(?:bestaat\s+uit|se\s+compose|consists\s+of|besteht\s+aus)\b |
      \b(?:er\s+zijn|il\s+(?:existe|y\s+a)|there\s+are)\b.{0,50}
      \b(?:hof\s+van\s+beroep|cour\s+d['’]appel|court\s+of\s+appeal)\b
      .{0,60}\b(?:kamers?|chambres?|chambers?)\b
    }ixu.freeze
    COURT_ORGANISATION_QUERY_PATTERN = %r{
      \b(?:gerechtelijke\s+organisatie|organisation\s+judiciaire|court\s+(?:organi[sz]ation|structure|composition)|Gerichtsorganisation|eerste\s+voorzitter|premier\s+président|first\s+president)\b |
      \b(?:hof\s+van\s+beroep|rechtbank\w*|cour\s+d['’]appel|tribunal\w*|court\w*|Gericht\w*)\b
      .{0,80}\b(?:samenstelling|kamers?|composition|chambres?|chambers?|number\s+of\s+judges|aantal\s+rechters|Besetzung|Kammer\w*)\b |
      \b(?:samenstelling|composition|number\s+of\s+judges|aantal\s+rechters|Besetzung)\b.{0,80}
      \b(?:hof\s+van\s+beroep|rechtbank\w*|cour\s+d['’]appel|tribunal\w*|court\w*|Gericht\w*)\b
    }ixu.freeze
    # Performing office work on a commute does not make someone a railway
    # employee. The governing working-time definition and overtime rule must
    # precede the specialist transport sources that share the word "train".
    RAILWAY_EMPLOYMENT_PATTERN = /\b(?:treinbestuurder\w*|treinbesturingspersoneel|treinbegeleider\w*|spoorwegpersoneel|spoorwegwerknemer\w*|machinist\w*|conducteur\w*|railway\s+(?:driver\w*|worker\w*|employee\w*|staff)|train\s+(?:driver\w*|crew)|cheminot\w*|personnel\s+ferroviaire|conducteur\w*\s+de\s+train|Lokführer\w*|Bahnpersonal|Eisenbahner\w*|mobiele\s+werknemers.{0,50}spoorweg\w*|mobile\s+worker\w*.{0,50}rail\w*|(?:personeel\p{L}*|werknemer\p{L}*|employees?|workers?|staff|personnel|Personal)\b.{0,60}\b(?:Belgische\s+Spoorwegen|chemins\s+de\s+fer\s+belges|Belgian\s+Railways|Belgischen\s+Bahnen|NMBS|SNCB)|(?:NMBS|SNCB)\b.{0,60}\b(?:personeel\p{L}*|werknemer\p{L}*|employees?|workers?|staff|personnel|Personal))\b/iu.freeze
    OFFICE_COMMUTE_WORK_PATTERN = %r{
      \A
      (?!.*#{RAILWAY_EMPLOYMENT_PATTERN.source})
      (?=.*\b(?:trein\w*|train\w*|Zug|Bahn)\b)
      (?=.*\b(?:werk\w*|arbeid\w*|travail\w*|work\w*|arbeit\w*|laptop|emails?|e-mails?)\b.{0,55}\b(?:trein\w*|train\w*|Zug|Bahn)\b|.*\b(?:trein\w*|train\w*|Zug|Bahn)\b.{0,55}\b(?:werk\w*|arbeid\w*|travail\w*|work\w*|arbeit\w*|laptop|emails?|e-mails?)\b)
      (?=.*\b(?:kantoor\w*|office|bureau|Büro|woon[-\s]?werk\w*|onderweg\s+naar\s+(?:het\s+)?werk|pendel\w*|commut\w*|trajet\w*|Arbeitsweg)\b)
      (?=.*\b(?:overur\w*|overwerk|overtime|heures\s+supplémentaires|Überstunden|werkur\w*|arbeidsduur|gewerkte\s+uren|working\s+(?:time|hours)|temps\s+de\s+travail|Arbeitszeit|tellen?|tell?ke|clock\w*|geklokt|uitgeklokt|ingeklokt|betaal\w*|paid|pay\w*)\b)
      .*\z
    }imxu.freeze
    OFFICE_COMMUTE_PRIORITY = [%w[1971031602 19], %w[1971031602 29]].map(&:freeze).freeze
    WORK_SCHEDULE_QUERY_PATTERN = /\b(?:uurrooster\w*|ploegen\w*|flexibel\w*|wisselend\w*\s+week\w*|horaires?\w*|équipes?|flexible\w*|shift\w*|schedule\w*|alternating\s+week\w*|Schicht\w*|Dienstplan\w*)\b/iu.freeze
    # Subscription/ticket alone can mean software, streaming or an event.
    # Require a travel-fare expression, not incidental proximity to a journey.
    COMMUTER_FARE_QUERY_PATTERN = %r{
      \b(?:treinabonnement\p{L}*|treinkaart\p{L}*|vervoerskosten|reiskosten|woon[-\s]?werkvergoeding\p{L}*|
          train\s+pass\p{L}*|season\s+(?:ticket|pass)\p{L}*|commut\p{L}*\s+(?:cost\p{L}*|fare\p{L}*|reimburse\p{L}*)|
          frais\s+de\s+transport|Fahrkarte\p{L}*|Fahrkosten\p{L}*|Pendlerpauschale)\b|
      \b(?:train|rail|bus|tram)\s+(?:tickets?|pass|subscription\p{L}*)\b|
      \b(?:abonnement\p{L}*|tickets?|subscription\p{L}*)\s+(?:voor|van|for|on|de|du|pour|f[uü]r)\s+(?:(?:de|the|le|la|den)\s+)?(?:trein|bus|tram|train|rail|Zug|Bahn)\b|
      \b(?:trein|bus|tram|openbaar\s+vervoer|train|rail|public\s+transport|transports?\s+en\s+commun|Zug|Bahn|ÖPNV)\b
        \s+(?:fare\p{L}*|cost\p{L}*|prijs|kosten|tarie\p{L}*|bijdrage|prix|frais|coût\p{L}*|Kosten|Preis\p{L}*)\b|
      \b(?:fare\p{L}*|cost\p{L}*|prijs|kosten|tarie\p{L}*|bijdrage|prix|frais|coût\p{L}*|Kosten|Preis\p{L}*)\b
        \s+(?:van|voor|of|for|de|du|des|pour|f[uü]r)\s+(?:(?:de|het|mijn|the|my|le|la|les|mon|mes|den|meine\p{L}*)\s+)?
        (?:trein|bus|tram|openbaar\s+vervoer|train|rail|public\s+transport|transports?\s+en\s+commun|Zug|Bahn|ÖPNV)\b
    }ixu.freeze
    FARE_REIMBURSEMENT_QUERY_PATTERN = /\b(?:vergoed\p{L}*|terugbetal\p{L}*|reimburse\p{L}*|refund\p{L}*|rembours\p{L}*|erstatt\p{L}*)\b/iu.freeze
    COMMUTER_FARE_SOURCE_PATTERN = %r{
      \b(?:financi[ëe]le\s+bijdrage\s+van\s+(?:de\s+)?werkgevers?|intervention\s+financi[èe]re\s+de\s+l['’]employeur|
          (?:financial\s+)?(?:employer\p{L}*\s+contribution|contribution\s+of\s+(?:the\s+)?employer\p{L}*)|
          (?:finanziell\p{L}*\s+)?(?:Arbeitgeberbeitrag|Beitrag\s+des\s+Arbeitgebers))\b
        .{0,100}\b(?:prijs|prix|price|fare\p{L}*|Preis\p{L}*|Fahrkosten)\b
        .{0,65}\b(?:gemeenschappelijk\s+openbaar\s+vervoer|openbaar\s+vervoer|transports?\s+en\s+commun(?:\s+publics)?|public\s+transport|öffentlichen\s+(?:Verkehr|Nahverkehr))\b
    }ixu.freeze
    RAILWAY_SAFETY_QUERY_PATTERN = %r{
      \A(?=.*\b(?:trein\w*|spoorweg\w*|train\w*|rail\w*|ferroviaire\w*|Zug|Bahn\w*)\b)
      (?=.*\b(?:veilig\w*|ongeval\w*|sécurité|accident\w*|safe\w*|crash\w*|Sicherheit|Unfall\w*)\b).*\z
    }imxu.freeze
    # An ordinary train commuter is not maritime/transport personnel or a
    # railway-policing subject. Identify the occupation/employer or regulatory
    # function positively; a bare ship, train, passenger or fare is not enough.
    TRANSPORT_EMPLOYER_SUBJECT_PATTERN = /\b(?:regie\s+voor\s+maritiem\s+transport|r[ée]gie\s+des\s+transports\s+maritimes|maritiem\s+transport|transports?\s+maritimes|navigation\s+maritime|maritime\s+transport|Seeverkehr|Schifffahrt\p{L}*|scheepvaart\p{L}*|zeevaart\p{L}*|shipping\s+(?:compan\p{L}*|undertaking\p{L}*)|transportonderneming\p{L}*|vervoer\p{L}*maatschappij\p{L}*|transportbedrijf\p{L}*|entreprises?\s+de\s+transport|transport\s+(?:compan\p{L}*|undertaking\p{L}*|operator\p{L}*)|Verkehrsunternehmen\p{L}*)\b/iu.freeze
    TRANSPORT_WORK_ROLE_PATTERN = %r{
      \b(?:personeel|werknemers?)\s+(?:(?:tewerkgesteld|werkzaam)\s+(?:aan|in|voor)|belast\s+met)\s+vervoerwerken\b|
      \bpersonnel\s+(?:occup[ée]|affect[ée])\s+(?:[àa]|aux)\s+(?:(?:des|les)\s+)?travaux\s+de\s+transport\b|
      \b(?:staff|employees?|workers?)\s+(?:employed|assigned)\s+(?:in|to|on)\s+transport\s+work\b|
      \b(?:Personal|Arbeitnehmer\p{L}*|Beschäftigte)\s+(?:mit\s+Transportarbeiten\s+betraut|f[uü]r\s+Transportarbeiten\s+eingesetzt)\b
    }ixu.freeze
    TRANSPORT_STAFF_SUBJECT_PATTERN = %r{
      (?:#{TRANSPORT_WORK_ROLE_PATTERN.source})|
      \b(?:zeevarend\p{L}*|zeelieden|zeelui|scheepspersoneel|scheepsbemanning\p{L}*|transportpersoneel|
          truck\s+drivers?|lorry\s+drivers?|vrachtwagenchauffeur\p{L}*|chauffeurs?\s+de\s+poids\s+lourds|Lkw[-\s]?Fahrer\p{L}*|
          marins?|gens\s+de\s+mer|seafarers?|seafaring\s+(?:staff|workers?)|maritime\s+(?:staff|employees?|workers?|crew)|maritiem\p{L}*\s+(?:personeel|werknemer\p{L}*)|
          transport\s+(?:staff|employees?|workers?)|Seeleute|Seemann\p{L}*|Schiffspersonal|Schiffsbesatzung\p{L}*)\b|
      \b(?:personeel\p{L}*|werknemer\p{L}*|bemanning\p{L}*|personnel|salari[ée]\p{L}*|staff|employees?|workers?|crew|Personal|Beschäftigt\p{L}*|Arbeitnehmer\p{L}*)\b
        .{0,220}#{TRANSPORT_EMPLOYER_SUBJECT_PATTERN.source}|
      #{TRANSPORT_EMPLOYER_SUBJECT_PATTERN.source}.{0,140}
        \b(?:personeel\p{L}*|werknemer\p{L}*|bemanning\p{L}*|personnel|salari[ée]\p{L}*|staff|employees?|workers?|crew|Personal|Beschäftigt\p{L}*|Arbeitnehmer\p{L}*)\b
    }ixmu.freeze
    TRANSPORT_STAFF_QUERY_PATTERN = Regexp.union(
      TRANSPORT_STAFF_SUBJECT_PATTERN,
      /\b(?:regie\s+voor\s+maritiem\s+transport|r[ée]gie\s+des\s+transports\s+maritimes)\b/iu
    ).freeze
    RAILWAY_POLICING_SOURCE_PATTERN = %r{
      \b(?:spoorwegpolitie|spoorweginspectie|railway\s+(?:police|policing|inspection|inspectorate)|rail\s+(?:police|inspection)|Bahnpolizei|Eisenbahnpolizei|Eisenbahnaufsicht)\b|
      \b(?:politie|police|policing|inspectie|inspection|inspectorate|Polizei|Aufsicht|Inspektion)\b.{0,65}
        \b(?:spoorweg\p{L}*|chemins?\s+de\s+fer|ferroviaire\p{L}*|railways?|Eisenbahn\p{L}*|Bahn)\b|
      \b(?:spoorweg\p{L}*|chemins?\s+de\s+fer|ferroviaire\p{L}*|railways?|Eisenbahn\p{L}*|Bahn)\b.{0,65}
        \b(?:politie|police|policing|inspectie|inspection|inspectorate|Polizei|Aufsicht|Inspektion)\b
    }ixmu.freeze
    RAILWAY_POLICING_QUERY_PATTERN = RAILWAY_POLICING_SOURCE_PATTERN
    # These occupational scopes can appear only in an article's body (or a
    # ruling with a generic heading). Company/agency names and a commuter's
    # journey alone do not identify specialist staff or driver obligations.
    VICINAL_RAILWAY_EMPLOYER_PATTERN = /\b(?:NMVB|SNCV|Nationale\s+Maatschappij\s+(?:van|der)\s+(?:de\s+)?Buurtspoorwegen|Soci[ée]t[ée]\s+nationale\s+des\s+chemins\s+de\s+fer\s+vicinaux|National\s+Vicinal\s+Railway\s+Company)\b/iu.freeze
    OCCUPATIONAL_PERSONNEL_PATTERN = /\b(?:personeel\p{L}*|werknemer\p{L}*|werklieden|arbeider\p{L}*|ambtena\p{L}*|personnel|salari[ée]\p{L}*|ouvriers?|fonctionnaire\p{L}*|staff|employees?|workers?|civil\s+servants?|public\s+(?:officials?|employees?)|Personal\p{L}*|Beschäftigt\p{L}*|Mitarbeiter\p{L}*|Arbeitnehmer\p{L}*|Beamt\p{L}*)\b/iu.freeze
    OCCUPATIONAL_RULE_PATTERN = /\b(?:arbeidsduur|arbeidstijd\p{L}*|werkuren|werktijd\p{L}*|werkbelasting|arbeidsvoorwaarden|overur\p{L}*|rusttijd\p{L}*|statuut|rechtspositieregeling\p{L}*|bezoldig\p{L}*|geldelijk|deconnectie|working\s+(?:time|hours|conditions)|workload|overtime|rest\s+(?:time|periods?)|employment\s+(?:status|rules)|remuneration|pay\s+statute|disconnection|dur[ée]e\s+du\s+travail|temps\s+de\s+travail|charge\s+de\s+travail|conditions\s+de\s+travail|heures\s+suppl[ée]mentaires|r[ée]gime.{0,35}\d{1,2}\s+heures|statut\p{L}*|r[ée]mun[ée]ration|d[ée]connexion|Arbeitszeit\p{L}*|Arbeitsbelastung|Arbeitsbedingungen|Überstunden|Ruhezeit\p{L}*|Besoldung\p{L}*|Dienstrecht|Dienstplan\p{L}*|\d{1,2}[-\s]*(?:uren|hours?|heures|Stunden)[-\s]*(?:stelsel|regime|schedule|week))\b/iu.freeze
    VICINAL_RAILWAY_STAFF_PATTERN = Regexp.union(
      /#{OCCUPATIONAL_PERSONNEL_PATTERN.source}.{0,40}\b(?:van|bij|door|de|du|des|of|for|at|chez|bei|der)\b.{0,35}#{VICINAL_RAILWAY_EMPLOYER_PATTERN.source}/imu,
      /#{VICINAL_RAILWAY_EMPLOYER_PATTERN.source}.{0,50}\b(?:tewerkgesteld\p{L}*|werkzaam|employed|employ[ée]\p{L}*|beschäftigt\p{L}*)\b.{0,25}#{OCCUPATIONAL_PERSONNEL_PATTERN.source}/imu,
      /#{VICINAL_RAILWAY_EMPLOYER_PATTERN.source}[-\s]*(?:personeel\p{L}*|staff|personnel|Personal)\b/iu
    ).freeze
    RAILWAY_PERSONAL_EMPLOYMENT_PATTERN = /\b(?:NMBS|SNCB)\b.{0,180}\b(?:zijn|haar|his|her|sa|son|sein\p{L}*)\s+(?:aanvraag|verzoek|request|demande|Antrag)\b.{0,160}\b(?:werken|tewerkgesteld|arbeidsregime|work|working|travailler|employ[ée]\p{L}*|arbeiten|beschäftigt)\b/imu.freeze
    RAILWAY_OCCUPATIONAL_SUBJECT_PATTERN = /\b(?:treinbestuurder\p{L}*|treinbesturingspersoneel|treinpersoneel|spoorwegpersoneel|spoorwegwerknemer\p{L}*|railway\s+(?:staff|workers?|employees?|drivers?)|train\s+(?:crew|drivers?)|personnel\s+ferroviaire|conducteurs?\s+de\s+trains?|cheminot\p{L}*|Bahnpersonal\p{L}*|Eisenbahnpersonal\p{L}*|Lokführer\p{L}*|Zugpersonal\p{L}*)\b/iu.freeze
    RAILWAY_TRANSPORT_SUBJECT_PATTERN = /\b(?:NMBS|SNCB|Infrabel|spoor\p{L}*|trein\p{L}*|ferroviaire\p{L}*|chemins?\s+de\s+fer|railways?|rail|trains?|Eisenbahn\p{L}*|Bahn\p{L}*)\b/iu.freeze
    RAILWAY_STRIKE_PATTERN = /\b(?:staking\p{L}*|stakingsdag\p{L}*|(?:trein|spoor(?:weg)?)[-\s]?staking\p{L}*|gr[èe]ve\p{L}*|strikes?|Streik\p{L}*|Bahn[-\s]?streik\p{L}*)\b/iu.freeze
    PASSENGER_SERVICE_PATTERN = /\b(?:dienstverlening|vervoersaanbod|vervoersplan\p{L}*|personenvervoer|passenger\s+(?:transport|service)|railway\s+service|offre\s+de\s+transport|service\s+de\s+transport|continuit[ée]\s+du\s+service|Personenverkehr|Bahnverkehr|Mindestdienst\p{L}*)\b/iu.freeze
    MANAGEMENT_CONTRACT_PATTERN = /\b(?:beheerscontract\p{L}*|contrat\s+de\s+gestion|management\s+contract|Verwaltungsvertrag|Leistungsvereinbarung)\b/iu.freeze
    ROAD_DRIVER_SUBJECT_PATTERN = /\b(?:vrachtwagenchauffeur\p{L}*|buschauffeur\p{L}*|zelfstandige\s+bestuurder\p{L}*|independent\s+drivers?|truck\s+drivers?|lorry\s+drivers?|bus\s+drivers?|road\s+transport\s+drivers?|chauffeurs?\s+(?:routiers?|de\s+poids\s+lourds)|conducteurs?\s+(?:routiers?|ind[ée]pendants?|d['’]autobus)|Lkw[-\s]?Fahrer\p{L}*|Busfahrer\p{L}*|Berufskraftfahrer\p{L}*|selbst[aä]ndige\s+Fahrer\p{L}*|bestuurder\p{L}*.{0,65}(?:wegvervoer|voertuig\p{L}*)|drivers?.{0,65}road\s+transport)\b/imu.freeze
    TACHOGRAPH_SUBJECT_PATTERN = /\b(?:tachogra\p{L}*|tachograph\p{L}*|Tachograf\p{L}*|Fahrtenschreiber\p{L}*|Kontrollger[aä]t\p{L}*)\b/iu.freeze
    DRIVING_REST_SCOPE_PATTERN = /\b(?:rij[-\s]*(?:en\s+)?rusttijd\p{L}*|rijtijden|driving\s+(?:and\s+rest\s+)?(?:time|hours|periods?)|temps\s+de\s+conduite|Lenk[-\s]*(?:und\s+Ruhe)?zeiten|Lenkzeit\p{L}*)\b/iu.freeze
    DRIVER_REGULATORY_RULE_PATTERN = /\b(?:verplicht\p{L}*|reglement\p{L}*|regel\p{L}*|controle\p{L}*|install\p{L}*|gebruik|toezicht|sancti\p{L}*|oblig\p{L}*|r[ée]glement\p{L}*|utilis\p{L}*|contr[oô]le\p{L}*|require\p{L}*|regulat\p{L}*|rules?|use|enforcement|pflicht\p{L}*|Vorschrift\p{L}*|Kontrolle\p{L}*|Verwendung)\b/iu.freeze
    LOCAL_PUBLIC_EMPLOYER_PATTERN = /\b(?:(?:lokale(?:\s+en\s+provinciale)?|provinciale)\s+besturen|gemeentebestur\p{L}*|provinciebestur\p{L}*|administrations?\s+(?:locales?(?:\s+et\s+provinciales?)?|provinciales?|communales?)|(?:local(?:\s+and\s+provincial)?|municipal|provincial)\s+(?:governments?|authorities|administrations?)|(?:kommunal\p{L}*(?:\s+und\s+provinziell\p{L}*)?|provinziell\p{L}*)\s+Verwaltung\p{L}*)\b/iu.freeze
    LOCAL_PUBLIC_STAFF_PATTERN = Regexp.union(
      /#{OCCUPATIONAL_PERSONNEL_PATTERN.source}\s+(?:van|bij|de|du|des|of|for|at|chez|der|bei)\s+(?:(?:de|het|the|a|an|le|la|les|der|die|dem)\s+)?#{LOCAL_PUBLIC_EMPLOYER_PATTERN.source}/iu,
      /#{LOCAL_PUBLIC_EMPLOYER_PATTERN.source}\s+#{OCCUPATIONAL_PERSONNEL_PATTERN.source}/iu,
      /\b(?:(?:gemeentelijke|provinciale)\s+personeel\p{L}*|agents?\s+(?:communaux|provinciaux)|municipal\s+(?:staff|employees?)|Kommunalbedienstet\p{L}*|Gemeindeangestellt\p{L}*)\b/iu
    ).freeze
    CIVIL_SERVICE_POPULATION_PATTERN = Regexp.union(
      /\b(?:ambtena\p{L}*|fonctionnaire\p{L}*|civil\s+servants?|public\s+(?:officials?|employees?)|government\s+(?:staff|employees?)|Beamt\p{L}*|Staatsbedienstet\p{L}*|(?:personeel\p{L}*|personnel|staff|employees?).{0,100}(?:overheidsinstelling\p{L}*|instellingen\s+van\s+openbaar\s+nut|organismes?\s+d['’]int[ée]r[êe]t\s+public|public\s+institutions?|government\s+institutions?))\b/imu,
      LOCAL_PUBLIC_STAFF_PATTERN
    ).freeze
    PUBLIC_EMPLOYER_QUERY_PATTERN = Regexp.union(
      /\b(?:FOD|SPF|federale\s+overheid|federal\s+government|overheidsinstelling\p{L}*|instellingen\s+van\s+openbaar\s+nut|organismes?\s+d['’]int[ée]r[êe]t\s+public|public\s+institutions?|government\s+institutions?|Bundesbeh[oö]rde\p{L}*|gemeente|provincie|commune|province|municipality|Gemeinde)\b/iu,
      LOCAL_PUBLIC_EMPLOYER_PATTERN
    ).freeze
    MILITARY_EMPLOYER_PATTERN = /\b(?:ADIV|SGRS|Algemene\s+Dienst\s+Inlichtingen\s+en\s+Veiligheid|Service\s+g[ée]n[ée]ral\s+du\s+renseignement\s+et\s+de\s+la\s+s[ée]curit[ée]|Krijgsmacht|forces?\s+arm[ée]es|armed\s+forces|Streitkr[aä]fte|militair\p{L}*|military|militaire\p{L}*|Soldat\p{L}*)\b/iu.freeze
    MILITARY_CIVILIAN_ROLE_PATTERN = /\b(?:burgerlijke\s+ambtena\p{L}*|burgerpersoneel|personnel\s+civil|fonctionnaires?\s+civils?|civilian\s+(?:staff|employees?|officials?)|zivil\p{L}*\s+(?:Personal|Beamt\p{L}*))\b/iu.freeze
    MILITARY_PERSONNEL_PATTERN = Regexp.union(
      /#{MILITARY_CIVILIAN_ROLE_PATTERN.source}.{0,180}#{MILITARY_EMPLOYER_PATTERN.source}/imu,
      /#{OCCUPATIONAL_PERSONNEL_PATTERN.source}.{0,35}\b(?:van|bij|door|de|du|des|of|for|at|chez|bei|der)\b.{0,35}#{MILITARY_EMPLOYER_PATTERN.source}/imu,
      /\b(?:militairen|militaire\s+personeelsleden|militair\s+personeel|military\s+personnel|personnel\s+militaire|Soldaten)\b/iu
    ).freeze
    SPECIALIST_QUESTION_REQUEST_PATTERN = /\b(?:vraag\p{L}*|wat|welke|hoe|leg\s+uit|ask\p{L}*|what|which|how|explain|question|demande\p{L}*|quels?|quelles?|comment|explique\p{L}*|frage\p{L}*|welche\p{L}*|wie|erkl[aä]r\p{L}*)\b/iu.freeze
    NEGATED_OCCUPATION_PATTERN = /\b(?:geen|niet|not|no|pas|nicht|kein\p{L}*)\b.{0,40}\b(?:werknemer\p{L}*|ambtena\p{L}*|chauffeur\p{L}*|bestuurder\p{L}*|employees?|workers?|civil\s+servants?|drivers?|fonctionnaire\p{L}*|conducteur\p{L}*|chauffeur\p{L}*|Beamt\p{L}*|Fahrer\p{L}*)\b/iu.freeze
    ORDINARY_OFFICE_SOURCE_SUBJECT_PATTERN = /\b(?:kantoormedewerker\p{L}*|kantoorpersoneel|office\s+(?:employees?|workers?|commuters?)|salari[ée]\p{L}*.{0,40}bureau|Bürobeschäftigt\p{L}*|Büroangestellt\p{L}*)\b/imu.freeze
    OFFICE_COMMUTE_SPECIALIST_SOURCE_GATES = [
      [%w[1951042416 1950100150 1950102050],
       /\b(?:sociale\s+zekerheid|social\s+security|sécurité\s+sociale|Sozialversicherung|sociale\s+verzekering\w*|assurances?\s+sociales?)\b/iu,
       /\b(?:sociale\s+zekerheid|social\s+(?:security|insurance)|sécurité\s+sociale|Sozialversicherung|sociale\s+verzekering\w*|assurances?\s+sociales?|grensarbeid\w*|cross[-\s]?border\s+(?:work\w*|employ\w*)|travailleur\w*\s+frontalier\w*|Grenzgänger\w*|mijnwerker\w*|mine\s+worker\w*|mineur\w*|Bergarbeiter\w*)\b/iu],
      [%w[2021022705], /\b(?:deconnectie|déconnexion|disconnection)\b.{0,120}\b(?:federale\s+(?:ambtenaren|overheid)|fonctionnaires?\s+fédéra\w*|federal\s+(?:civil|public))\b/iu,
       /\b(?:ambtena\w*|fonctionnaire\w*|civil\s+servant\w*|federal\s+(?:public|employment|employee\w*)|federale\s+overheid|FOD|SPF|Bundesbeamte\w*)\b/iu],
      [%w[2008014330], /\b(?:interoperabel\w*|interopérable\w*|interoperable)\b.{0,100}\b(?:spoorweg\w*|ferroviaire\w*|rail\w*)\b/iu,
       RAILWAY_EMPLOYMENT_PATTERN],
      [[], RAILWAY_EMPLOYMENT_PATTERN, RAILWAY_EMPLOYMENT_PATTERN],
      [[], TRANSPORT_STAFF_SUBJECT_PATTERN, TRANSPORT_STAFF_QUERY_PATTERN],
      [[], COMMUTER_FARE_SOURCE_PATTERN, COMMUTER_FARE_QUERY_PATTERN],
      [[], RAILWAY_POLICING_SOURCE_PATTERN, RAILWAY_POLICING_QUERY_PATTERN],
      [[], /\b(?:veilig\w*|sécurité|safe\w*|Sicherheit)\b.{0,120}\b(?:spoorweg\w*|ferroviaire\w*|railway\w*|Eisenbahn\w*)\b|\b(?:spoorweg\w*|ferroviaire\w*|railway\w*|Eisenbahn\w*)\b.{0,120}\b(?:veilig\w*|sécurité|safe\w*|Sicherheit)\b/iu,
       Regexp.union(RAILWAY_EMPLOYMENT_PATTERN, RAILWAY_SAFETY_QUERY_PATTERN, RAILWAY_POLICING_QUERY_PATTERN)],
      [[], /\b(?:werkgever\w*|employer\w*|employeur\w*|Arbeitgeber\w*)\b.{0,160}\b(?:NMBS|SNCB|nationale\s+maatschappij.{0,60}spoorwegen|société\s+nationale.{0,60}chemins\s+de\s+fer)\b|\b(?:NMBS|SNCB)\b.{0,160}\b(?:werkgever\w*|employer\w*|employeur\w*|Arbeitgeber\w*)\b/iu,
       COMMUTER_FARE_QUERY_PATTERN]
    ].map(&:freeze).freeze
    # Source families that acquired lexical relevance from "calls", "contact
    # information", "data" or a generic obligation. Their own subject must
    # be asked about in a caller-origin/removal question; no law-id blacklist.
    TELEMARKETING_PRIVACY_PATTERN = TelemarketingPrivacyIntent::QUESTION_PATTERN
    TELEMARKETING_PRIORITY = [%w[2013A11134 VI.110], %w[2013A11134 VI.112], %w[2013A11134 VI.111]].map(&:freeze).freeze
    MUNICIPAL_SANCTIONS_PATTERN = /\A(?=.*#{MunicipalSanctionsSourceScope::MUNICIPAL_FINE_PATTERN})(?=.*#{MunicipalSanctionsSourceScope::SIDEWALK_NUISANCE_PATTERN})(?=.*#{MunicipalSanctionsSourceScope::MUNICIPALITY_PATTERN}).*\z/imu.freeze
    MUNICIPAL_SANCTIONS_PRIORITY = %w[2 4 25 31].map { |number| ['2013000441', number].freeze }.freeze
    # Sol 2026-11-18 21:35:34Z: three built-in questions missed the instrument
    # that answers them (FocusedTopicSourceScope). The appeal to the police
    # court comes first, then enforceability, the decision after the defence,
    # and the notice that opens the defence.
    GAS_FINE_CHALLENGE_PATTERN = /\A(?=.*#{FocusedTopicSourceScope::GAS_FINE_PATTERN})(?=.*#{FocusedTopicSourceScope::CHALLENGE_PATTERN}).*\z/imu.freeze
    GAS_FINE_CHALLENGE_PRIORITY = %w[31 30 27 25].map { |number| ['2013000441', number].freeze }.freeze
    INTERNET_IMAGE_PATTERN = /\A(?=.*#{FocusedTopicSourceScope::IMAGE_PATTERN})(?=.*#{FocusedTopicSourceScope::ONLINE_ORIGIN_PATTERN}).*\z/imu.freeze
    PORTRAIT_USE_PATTERN = FocusedTopicSourceScope::PORTRAIT_USE_PATTERN
    GUARANTEED_PAY_PATTERN = FocusedTopicSourceScope::GUARANTEED_PAY_PATTERN
    WORKPLACE_CAMERA_PATTERN = /\A(?=.*#{FocusedTopicSourceScope::CAMERA_PATTERN})(?=.*#{FocusedTopicSourceScope::WORKPLACE_PATTERN}).*\z/imu.freeze
    VEHICLE_HEADLIGHT_PATTERN = VehicleHeadlightGlareSourceScope::QUESTION_PATTERN
    VEHICLE_HEADLIGHT_LIABILITY_PATTERN = VehicleHeadlightGlareSourceScope::LIABILITY_QUESTION_PATTERN
    # Exact parent articles contain the numbered road-code clauses. The
    # enacted postponement is a current-date companion, not a replacement
    # for the law text or a licence to use today's regime for old accidents.
    VEHICLE_HEADLIGHT_PRIORITY = [%w[2026004490 58], %w[1975120109 30], %w[1968031501 28],
                                  %w[2024001600 6.6], %w[2024001600 6.18], %w[1975120109 8],
                                  %w[1975120109 10], %w[2024001600 6.20], %w[2024001600 6.5]].map(&:freeze).freeze
    TELEMARKETING_ENERGY_SUPPORT_SUBJECT_PATTERN = /\b(?:groene[-\s]+warmte|restwarmte|stadsverwarming|stadskoeling|biomethaan|biomassa|biomass|Biomasse|green\s+heat|waste\s+heat|district\s+(?:heating|cooling)|biomethane|chaleur\s+(?:verte|fatale)|(?:chauffage|refroidissement)\s+urbain|biom[ée]thane|gr[üu]ne\s+W[äa]rme|Abw[äa]rme|Fernw[äa]rme|Fernk[üu]hlung|Biomethan)\b/iu.freeze
    TELEMARKETING_ENERGY_SUPPORT_PATTERN = /\b(?:ondersteun\p{L}*|steun\p{L}*|subsid\p{L}*|grants?|funding|support|aides?|soutien|subvention\p{L}*|F[öo]rder\p{L}*|Unterst[üu]tz\p{L}*)\b/iu.freeze
    TELEMARKETING_ENERGY_CALL_PATTERN = /\b(?:calls?|appels?|oproep\p{L}*|Aufruf\p{L}*)\b/iu.freeze
    TELEMARKETING_FINANCIAL_SUPPORT_PATTERN = /\b(?:subsid\p{L}*|grants?|funding|steunaanvr\p{L}*|steunbedrag|financi[ëe]le\s+ondersteuning|financial\s+support|aides?\s+financi[èe]res?|soutien\s+financier|subvention\p{L}*|F[öo]rder\p{L}*|finanzielle\s+Unterst[üu]tzung)\b/iu.freeze
    TELEMARKETING_NONFUNDING_SUPPORT_PATTERN = /\b(?:customer\s+support|technical\s+support|klanten(?:support|ondersteuning)|technische\s+ondersteuning|support\s+(?:client\p{L}*|technique)|assistance\s+technique|Kundendienst|technische\s+Unterst[üu]tzung)\b/iu.freeze
    TELEMARKETING_TOPIC_REQUEST_PATTERN = /\A\s*(?:(?:and|also|en|ook|et|aussi|und|auch)\s+)?(?:what|which|how|can|could|wat|welk\p{L}*|hoe|kan|quel\p{L}*|comment|pouvez|was|welch\p{L}*|wie|kann)\b|\b(?:I\s+(?:also\s+)?(?:ask|want\s+to\s+know)|ik\s+(?:vraag|wil\s+weten)|je\s+(?:demande|veux\s+savoir)|ich\s+(?:frage|m[öo]chte\s+wissen)|explain|bespreek|explique\p{L}*|erkl[äa]r\p{L}*)\b/iu.freeze
    TELEMARKETING_CONTRACT_SUBJECT_PATTERN = /\b(?:contracts?|contrats?|overeenkomst\p{L}*|Vertrag\p{L}*|Vertr[äa]ge\p{L}*)\b/iu.freeze
    TELEMARKETING_CONTRACT_REMEDY_PATTERN = /\b(?:onmogelijkheid|nakoming|wanprestatie|overmacht|restitutie|tegenprestatie|ontbind\p{L}*|inex[ée]cution|impossibilit\p{L}*|ex[ée]cution|r[ée]sili\p{L}*|restitut\p{L}*|force\s+majeure|impossibilit\p{L}*|performan\p{L}*|breach|rescis\p{L}*|Unm[öo]glichkeit|Erf[üu]ll\p{L}*|Leistungsst[öo]rung|R[üu]ckgew[äa]hr|R[üu]ckabwicklung|Gegenleistung|h[öo]here\s+Gewalt)\b/iu.freeze
    TELEMARKETING_PERSONAL_DATA_PATTERN = /\b(?:persoonsgegevens|personal\s+data|donn[ée]es\s+(?:[àa]\s+caract[èe]re\s+)?personnelles|personenbezogene\p{L}*\s+Daten)\b/iu.freeze
    TELEMARKETING_DATA_RIGHT_PATTERN = /\b(?:verwijder\p{L}*|wis(?:sen|sing)|bron|herkomst|toestemming|verzet|eras\p{L}*|delet\p{L}*|source|origin|consent|objection|effac\p{L}*|supprim\p{L}*|suppress\p{L}*|consentement|opposition|l[öo]sch\p{L}*|Herkunft|Einwilligung|Widerspruch)\b/iu.freeze
    TELEMARKETING_DIRECT_PRIVACY_PAIR_PATTERN = /(?:#{TELEMARKETING_PERSONAL_DATA_PATTERN.source})[^.!?;]{0,180}(?:#{TELEMARKETING_DATA_RIGHT_PATTERN.source})|(?:#{TELEMARKETING_DATA_RIGHT_PATTERN.source})[^.!?;]{0,180}(?:#{TELEMARKETING_PERSONAL_DATA_PATTERN.source})/iu.freeze
    TELEMARKETING_GRANT_CALL_SOURCE_PATTERN = /(?=.*\b(?:calls?|appels?|oproep\p{L}*|Aufruf\p{L}*)\b)(?=.*\b(?:steunaanvragen|subsidie\p{L}*|grants?|funding|demandes?\s+d['’]aide|subvention\p{L}*|Förder\p{L}*)\b)/iu.freeze
    TELEMARKETING_SPECIALIST_SOURCE_GATES = [
      [/(?=.*\b(?:schepen|schip|ships?|navires?|Schiff\p{L}*)\b)(?=.*\b(?:klachtenprocedure|klachtenformulier|complaint\p{L}*|plainte\p{L}*|Beschwerde\p{L}*)\b)/iu,
       /(?=.*\b(?:schepen|schip|zeeman|ships?|seafarer\p{L}*|navires?|marins?|Schiff\p{L}*|Seeleute)\b)(?=.*\b(?:klacht\p{L}*|complaint\p{L}*|plainte\p{L}*|Beschwerde\p{L}*)\b)/iu],
      [TELEMARKETING_GRANT_CALL_SOURCE_PATTERN,
       /\b(?:steunaanvragen|subsidie\p{L}*|grants?|funding|demandes?\s+d['’]aide|subvention\p{L}*|Förder\p{L}*|Zusch[uü]ss\p{L}*)\b/iu],
      [/(?=.*\b(?:digitale\s+(?:inhoud|dienst)|digital\s+(?:content|service)|contenu\s+num[ée]rique|service\s+num[ée]rique|digitale\p{L}*\s+(?:Inhalte|Dienstleistung\p{L}*))\b)(?=.*\b(?:conform\p{L}*|consument\p{L}*|consumer\p{L}*|consommateur\p{L}*|Verbraucher\p{L}*|overeenkomst\p{L}*|contracts?|contrats?|Vertrag\p{L}*)\b)/iu,
       /(?=.*\b(?:digitale\s+(?:inhoud|dienst)|digital\s+(?:content|service)|contenu\s+num[ée]rique|service\s+num[ée]rique|software|logiciel\p{L}*|streaming|digitale\p{L}*\s+(?:Inhalte|Dienstleistung\p{L}*))\b)(?=.*\b(?:conform\p{L}*|garantie|warranty|refund\p{L}*|terugbetal\p{L}*|prijsvermindering|rembourse\p{L}*|Erstattung|Gewährleistung|updates?|levering|delivery|livraison|overeenkomst\p{L}*|contracts?|contrats?|Vertrag\p{L}*)\b)/iu],
      [/(?=.*\b(?:schuldeisers?|cr[ée]anciers?|creditors?|Gläubiger\p{L}*)\b)(?=.*\b(?:schuldena\p{L}*|d[ée]biteurs?|debtors?|Schuldner\p{L}*)\b)(?=.*\b(?:betal\p{L}*|schuldvordering|paiement|cr[ée]ance|payment|debt|Zahlung\p{L}*|Forderung\p{L}*)\b)/iu,
       /\b(?:schuldeisers?|schuldena\p{L}*|schuldvordering\p{L}*|cr[ée]anciers?|d[ée]biteurs?|cr[ée]ances?|creditors?|debtors?|debt\p{L}*|Gläubiger\p{L}*|Schuldner\p{L}*|Forderung\p{L}*)\b/iu]
    ].map(&:freeze).freeze
    # Title VIbis (Art.1701/1-19) governs digital content/services, not an
    # ordinary physical-product repair. A bare "service" is not enough to
    # make a bicycle repair a digital-content contract.
    DIGITAL_CONTENT_SERVICE_CONTEXT_PATTERN = /\b(?:digitaal\w*|digitale\w*|digital\w*|num[ée]rique\w*|software|logiciel\w*|app(?:s)?|applicatie\w*|application\w*\s+(?:mobile|informatique)|mobile\s+application|streaming\w*|streamdienst\w*|download\w*|t[ée]l[ée]charg\w*|herunterlad\w*)\b/iu.freeze
    # Ordinary warranty/refund discussion is not a buyer-payment dispute.
    # Keep the old Civil Code's price/payment duties only when the question
    # actually asks about paying, an unpaid sum or outstanding instalments.
    BUYER_PAYMENT_CONTEXT_PATTERN = /\b(?:betal\w*|betaal\w*|onbetaal\w*|achterstallig\w*|restsaldo|verschuldig\w*|payer|pay[ée]\w*|paie\w*|paiement\w*|payement\w*|impay[ée]\w*|solde\s+(?:restant|d[uû])|pay|paying|paid|payment\w*|non[\s-]?payment|unpaid|owe|owed|owing|outstanding\s+balance|balance\s+due|zahl\w*|bezahl\w*|unbezahlt\w*|schulde\w*|Restbetrag|Ratenzahlung\w*)\b/iu.freeze
    # Explicit hazard names are specialist subject evidence too. A tenant
    # need not know the legal label "algemene rampen" to ask about damage
    # from an earthquake, drought or landslide. This only admits the source;
    # its coverage and any compensation conditions still require grounding.
    NATURAL_HAZARD_QUESTION_PATTERN = %r{
      \b(?:ramp\w*|overstrom\w*|storm\w*|catastrophe\w*|inondation\w*|calamit[ée]\w*|flood\w*|disaster\w*|Naturkatastrophe\w*|Überschwemmung\w*|
          aardbev\w*|earthquake\w*|s[ée]isme\w*|tremblement\w*\s+de\s+terre|Erdbeben\w*|
          droogte\w*|drought\w*|s[ée]cheresse\w*|Dürre\w*|
          aardverschuiv\w*|grondverschuiv\w*|landslid\w*|landslip\w*|mudslide\w*|glissement\w*\s+de\s+terrain|[ée]boulement\w*|Erdrutsch\w*)\b
    }ixu.freeze
    # Official titles normally say "kalender voor het schooljaar" rather
    # than the compound "schoolkalender". Keep this bound to educational
    # years, including academic-year equivalents, not arbitrary calendars.
    EDUCATION_CALENDAR_TITLE_PATTERN = %r{
      \b(?:schoolkalender|calendrier\s+(?:scolaire|acad[ée]mique|universitaire)|(?:schul|studien)kalender|(?:school|academic)\s+calendar|
          kalender.{0,60}\b(?:(?:school|academie)j(?:aar|aren)|Schuljahr\w*|Studienjahr\w*|akademisch\w*\s+Jahr\w*)|
          calendrier.{0,60}\bann[ée]es?\s+(?:scolaire|acad[ée]mique|universitaire)s?|
          calendar.{0,60}\b(?:school|academic)(?:\s+and\s+(?:school|academic))?\s+years?)\b
    }ixu.freeze
    # This is a named public-body personnel title family, not a general
    # employment-law category. It happened to rank for a mortgage question
    # because the factual background says that a partner recently started
    # working. Keep it for an actual employment query or an explicit request
    # about the Central Council for the Economy, without turning ordinary
    # mentions of work into subject evidence.
    CENTRAL_ECONOMIC_COUNCIL_PERSONNEL_TITLE_PATTERN = %r{
      \A
      (?=.*\b(?:centrale\s+raad\s+voor\s+(?:het\s+)?bedrijfsleven|conseil\s+central\s+de\s+l['’](?:économie|economie)|central\s+economic\s+council|zentralrat\s+für\s+die\s+wirtschaft)\b)
      (?=.*\b(?:personeelsleden|personeel|personnel|staff|Mitarbeiter(?:innen)?)\b)
      (?=.*\b(?:evaluatie|évaluation|evaluation|beoordeling|loopbaan|carrière|carriere|career|Laufbahn)\b)
      .*\z
    }ixu.freeze
    CENTRAL_ECONOMIC_COUNCIL_PERSONNEL_QUERY_PATTERN = /\b(?:centrale\s+raad\s+voor\s+(?:het\s+)?bedrijfsleven|conseil\s+central\s+de\s+l['’](?:économie|economie)|central\s+economic\s+council|zentralrat\s+für\s+die\s+wirtschaft|arbeids(?:overeenkomst|contract|recht)|contrat\s+de\s+travail|droit\s+du\s+travail|employment\s+(?:contract|law)|labou?r\s+law|Arbeits(?:vertrag|recht)|werknemer\w*|werkgever\w*|employee\w*|employer\w*|employ[ée]\w*|salari[ée]\w*|loon\w*|salaris\w*|wage\w*|salary\w*|bezoldig\w*|rémunérat\w*|remunerat\w*)\b/iu.freeze
    # The 2009029098 education omnibus ranked for the mortgage question's
    # incidental employment background. Match its distinctive TWO-part title,
    # not any decree mentioning education: its retrieved Art.103 concerns
    # education-staff evaluation/priority, not purchasing or renting housing.
    EDUCATION_SPORTS_LEAVE_TITLE_PATTERN = %r{
      \A
      (?=.*\b(?:verlof\s+voor\s+sportactiviteiten|cong[ée]\s+pour\s+(?:des\s+)?activit[ée]s\s+sportives|leave\s+for\s+sport(?:ing)?\s+activities|Urlaub\s+f[üu]r\s+Sportaktivit[äa]ten)\b)
      (?=.*\b(?:diverse\s+dringende\s+maatregelen\s+inzake\s+(?:het\s+)?onderwijs|diverses\s+mesures\s+urgentes\s+en\s+mati[èe]re\s+d['’]enseignement|various\s+urgent\s+measures\s+(?:in|concerning)\s+education|verschiedene\s+dringende\s+Ma[ßs]nahmen\s+im\s+Unterrichtswesen)\b)
      .*\z
    }ixu.freeze
    EDUCATION_SPORTS_LEAVE_QUERY_PATTERN = /\b(?:onderwijs\p{L}*|school\p{L}*|leraar\p{L}*|leerkracht\p{L}*|enseignement\p{L}*|[ée]cole\p{L}*|enseignant\p{L}*|Schule\p{L}*|Unterricht\p{L}*|Lehrer\p{L}*|teacher\p{L}*|education\p{L}*|sportverlof|verlof\s+voor\s+sportactiviteiten|cong[ée]\s+pour\s+(?:des\s+)?activit[ée]s\s+sportives|leave\s+for\s+sport(?:ing)?\s+activities|Urlaub\s+f[üu]r\s+Sportaktivit[äa]ten)\b/iu.freeze
    # Specialist statutes can score highly on generic words ("bike",
    # "repair", "compensation", "employment"). A focused civil dispute
    # needs evidence of the specialist subject before such a source can
    # survive, not merely a high boosted cosine score. Each exclusion has a
    # positive query control; explicitly requested NUMACs remain available.
    CONTEXTUAL_SPECIALIST_SOURCE_GATES = [
      [Regexp.union(EDUCATION_CALENDAR_TITLE_PATTERN,
                    /\b(?:onderwijspersoneel|personeel.{0,30}(?:onderwijs|school)|personnel.{0,30}(?:enseignement|scolaire)|lehrpersonal|school\s+staff)\b/i),
       /\b(?:school|onderwijs|leraar|leerkracht|enseignement|école|enseignant|Schule|Schuljahr|Studienjahr|Lehrer|teacher|education|academi|acad[ée]mi|akademi|universit)\p{L}*\b/iu],
      [CENTRAL_ECONOMIC_COUNCIL_PERSONNEL_TITLE_PATTERN,
       CENTRAL_ECONOMIC_COUNCIL_PERSONNEL_QUERY_PATTERN],
      [EDUCATION_SPORTS_LEAVE_TITLE_PATTERN,
       EDUCATION_SPORTS_LEAVE_QUERY_PATTERN],
      # Generic words such as "notice", "period" and "leave" made lottery
      # and market-rule snippets appear beside an employment resignation
      # question.  Do not filter those domains globally: preserve them where
      # the question actually concerns gaming or securities.
      [/\b(?:kansspel\w*|loterij\w*|loterie\w*|gambling|lottery|Gl[üu]cksspiel\w*)\b/i,
       /\b(?:kansspel\w*|loterij\w*|loterie\w*|gambling|lottery|Gl[üu]cksspiel\w*)\b/i],
      [/\b(?:euronext|verrekeningsorganisme|clearing(?:house)?|effectenbeurs|beursreglement|stock\s+exchange|securities\s+market|march[eé]\s+(?:des\s+)?(?:valeurs|titres)|bourse\s+des\s+valeurs|Wertpapierb[öo]rse|B[öo]rsenreglement)\b/i,
       /\b(?:effecten(?:beurs|markt|handel)?|aandelen\w*|aandeelhouder\w*|securities|stock\s+(?:exchange|market)|financial\s+market|Euronext\s+(?:clearing|market|rules)|beurs(?:reglement|notering|handel|koers|markt)|bourse\s+(?:des\s+)?(?:valeurs|titres)|Wertpapier\w*)\b/i],
      # Official allowances for uniforms or work clothing can resemble an
      # ordinary consumer question about shoes or clothing. Keep them when
      # the user actually asks in an employment setting, rather than letting
      # a product-warranty search turn a staff allowance into a source card.
      [/\b(?:kled(?:ij|ing)\w*|uniform\w*|tenue\w*|vestiment\w*|bekleidung\w*)\b/i,
       WORKPLACE_CONTEXT_PATTERN],
      # Footwear materials and professional licensing share "schoenen" with
      # a sole-defect query, but neither establishes consumer remedies.
      [/\b(?:etikettering|[ée]tiquetage|labelling|labeling|kennzeichnung)\b.{0,100}\b(?:schoeisel|chaussures?|footwear|schuh\w*)\b/iu,
       /\b(?:etiket\w*|[ée]tiquet\w*|label\w*|kennzeich\w*|materiaalsamenstelling|composition\s+des\s+mat[ée]riaux|material\s+composition|materialzusammensetzung)\b/iu],
      [/\b(?:programma\s+van\s+het\s+examen|programme\s+de\s+l['’]examen|examination\s+syllabus|pr[üu]fungsprogramm)\b.{0,150}\b(?:bandagist\w*|orthop[ée]d\w*)\b/iu,
       /\b(?:bandagist\w*|orthop[ée]d\w*|erkenning|agr[ée]ment|licen[sc]\w*|qualification\w*|examen\w*|exam\w*|pr[üu]fung\w*|zulassung)\b/iu],
      [/\b(?:algemene\s+rampen|natuurramp\w*|catastrophes?\s+naturelles?|calamit[ée]\w*|Naturkatastrophe\w*|natural\s+disaster\w*)\b/i,
       NATURAL_HAZARD_QUESTION_PATTERN],
      [/\b(?:uit\s+de\s+handel|uit\s+de\s+markt|retrait\s+(?:du\s+march[ée]|de\s+la\s+vente)|market\s+withdrawal|Rückruf|Verkaufsverbot)\b/i,
       /\b(?:terugroep\w*|uit\s+de\s+handel|recall\w*|product\s+ban|rappel\s+(?:du\s+)?produit|retrait\s+du\s+march[ée]|Rückruf|Verkaufsverbot)\b/i],
      [/\b(?:hospital\w*|hôpital\w*|ziekenhuis\w*|beroepsziekte\w*|maladie\s+professionnelle|Berufskrankheit\w*|occupational\s+disease\w*)\b/i,
       /\b(?:medisch\w*|ziekenhuis\w*|patiënt\w*|hospital\w*|hôpital\w*|médical\w*|patient\w*|beroepsziekte\w*|maladie\s+professionnelle|Berufskrankheit\w*|occupational\s+disease\w*)\b/i],
      [/\b(?:integratie|int[ée]gration|Integration)\b.{0,60}\b(?:handicap\w*|gehandicapt\w*|Behinder\w*)\b/i,
       /\b(?:handicap\w*|gehandicapt\w*|Behinder\w*|disabilit\w*)\b/i]
    ].map(&:freeze).freeze
    # The Flemish wijk-werken regulation (2017031373) gives a fourteen-day right
    # to cancel a purchase of wijk-werk cheques, so a withdrawal question
    # matched it on words alone: "Herroepingsrecht online aankoop?" showed its
    # Art. 42 beside the consumer-law answer (Sol 2026-11-18 06:50:03Z). It
    # stays a source when the question names the scheme or the law.
    WIJK_WERKEN_TITLE_PATTERN = /\b(?:wijk[-\s]?werk\p{L}*|travail\s+de\s+proximit[ée]|Nachbarschaftsarbeit\p{L}*)\b/iu
    WIJK_WERKEN_QUERY_PATTERN = /\b(?:wijk[-\s]?werk\p{L}*|travail\s+de\s+proximit[ée]|ch[èe]ques?[-\s]+travail\s+de\s+proximit[ée]|Nachbarschaftsarbeit\p{L}*|neighbou?rhood\s+work\p{L}*)\b/iu
    WITHDRAWAL_RIGHT_QUERY_PATTERN = /\b(?:herroep\p{L}*|bedenktijd|r[ée]tractation|r[ée]tracter|withdraw\p{L}*|cooling[-\s]off|Widerruf\p{L}*)\b/iu
    DISTANCE_WITHDRAWAL_PATTERN = /\A(?=.*#{FocusedTopicSourceScope::DISTANCE_SALE})(?=.*#{WITHDRAWAL_RIGHT_QUERY_PATTERN})/imu
    CUSTOM_GOODS_WITHDRAWAL_PATTERN = /\A(?=.*#{FocusedTopicSourceScope::CUSTOM_GOODS})#{DISTANCE_WITHDRAWAL_PATTERN}/imu
    # Sol 2026-11-30 21:32:40Z (production 1.1.131, turn 4): "wat is de wettelijke bedenktijd voor een online aankoop?"
    # lost Art. VI.49 while the answer explained the timely dispatch and the burden of proof. VI.49 (read in full NL and
    # FR, 2026-11-30): the notice before the period ends (§ 1), the period kept by sending it in time (§ 2), the burden
    # of proof on the consumer (§ 4). It comes with VI.47 unless the question is about the exception for custom goods.
    DISTANCE_WITHDRAWAL_EXERCISE_PATTERN = /\A(?!.*#{FocusedTopicSourceScope::CUSTOM_GOODS})#{DISTANCE_WITHDRAWAL_PATTERN}/imu
    # The timeshare and long-term holiday products act (2011011331) has its
    # own withdrawal period, so the same sample also showed its Art. 15 unused
    # beside the general consumer answer (Sol 2026-11-18 13:42:47Z).
    TIMESHARE_TITLE_PATTERN = /\b(?:goederen\s+in\s+deeltijd|vakantieproducten?\s+van\s+lange\s+duur|biens\s+[àa]\s+temps\s+partag[ée]s?|produits?\s+de\s+vacances\s+[àa]\s+long\s+terme|timeshare\p{L}*|Teilzeitnutzung\p{L}*|langfristige\p{L}*\s+Urlaubsprodukt\p{L}*)\b/iu
    TIMESHARE_QUERY_PATTERN = /\b(?:deeltijd\p{L}*|timeshar\p{L}*|vakantieproduct\p{L}*|vakantieclub\p{L}*|temps\s+partag[ée]\p{L}*|multipropri[ée]t[ée]\p{L}*|produits?\s+de\s+vacances|club\s+de\s+vacances|holiday\s+(?:product|club)\p{L}*|vacation\s+(?:club|ownership)\p{L}*|Teilzeitnutzung\p{L}*|Urlaubsprodukt\p{L}*|Ferienclub\p{L}*)\b/iu
    # A specialist regime with its own right of withdrawal: [NUMAC, title, the words that make it the question's subject].
    WITHDRAWAL_SPECIALIST_REGIMES = [
      ['2017031373', WIJK_WERKEN_TITLE_PATTERN, WIJK_WERKEN_QUERY_PATTERN],
      ['2011011331', TIMESHARE_TITLE_PATTERN, TIMESHARE_QUERY_PATTERN]
    ].freeze

    # Sol 2026-11-23 20:00:46Z (live 1.1.96): old Civil Code art. 1701/13, the refund when a contract for digital content
    # ends, stood as a card beside the off-premises deadline answer it does not support. Arts. 1701/1 to 1701/19 are the
    # old Civil Code's title on digital content and digital services (art. 1701/1 defines both "voor de toepassing van
    # deze titel"; the titles read in the corpus on 2026-11-23); a withdrawal question keeps them only when it names such
    # content or service.
    DIGITAL_CONTENT_ARTICLE = %r{\A(?:Art(?:ikel|icle)?\.?\s*)?1701/(?:[1-9]|1[0-9])\z}i
    # Sol 2026-11-24 07:02:22Z (live 1.1.97): WER art. VII.87, a tied or ancillary contract when credit is taken out,
    # stood as a card beside a doorstep service's withdrawal deadline. Book VII (payment and credit services) stays out
    # of an off-premises withdrawal question that names no credit, loan, instalments or payment service, and stays for
    # one that does. Every other question keeps it: in book VII a payment order is "herroepen" too (arts. VII.31 and
    # VII.50, read in the corpus on 2026-11-24).
    # Sol 2026-11-24 08:22:18Z: "... en kan ik ook mijn betalingsopdracht herroepen?" asks for book VII's payment
    # services. Each subject keeps its own title: as the corpus heads book VII (read on 2026-11-24), title 3 (payment
    # services) runs from art. VII.4 to VII.63/3 and title 4 (credit agreements) from art. VII.63/4 to VII.188.
    BOOK_VII_ARTICLE = %r{\A(?:Art(?:ikel|icle)?\.?\s*)?VII\.(\d+)(?:/(\d+))?(?![\d/])}i
    PAYMENT_SERVICES_ARTICLES = ([4, 0]..[63, 3])
    CREDIT_AGREEMENT_ARTICLES = ([63, 4]..[188, 9999])
    PAYMENT_QUERY_PATTERN = /\b(?:betalingsopdracht\p{L}*|betaalopdracht\p{L}*|overschrijving\p{L}*|domicili[ëe]ring\p{L}*|
                               doorlopende\s+opdracht\p{L}*|betaalrekening\p{L}*|zichtrekening\p{L}*|betalingsrekening\p{L}*|
                               betalingsdienst\p{L}*|betaaldienst\p{L}*|betalingstransactie\p{L}*|betaalkaart\p{L}*|bankkaart\p{L}*|
                               debetkaart\p{L}*|kredietkaart\p{L}*|ordres?\s+de\s+paiement|virements?|domiciliations?|
                               comptes?\s+(?:de\s+paiement|à\s+vue)|op[ée]rations?\s+de\s+paiement|services?\s+de\s+paiement|
                               cartes?\s+de\s+(?:d[ée]bit|paiement|cr[ée]dit)|zahlungsauftr\p{L}*|überweisung\p{L}*|lastschrift\p{L}*|
                               zahlungskont\p{L}*|girokont\p{L}*|zahlungsdienst\p{L}*|zahlungsvorg\p{L}*|kreditkart\p{L}*|
                               payment\s+(?:orders?|accounts?|services?|transactions?)|direct\s+debits?|standing\s+orders?|
                               (?:bank|credit)\s+transfers?|(?:debit|credit)\s+cards?)\b/iux
    # "dienstverlening" is no loan; a "credit transfer" is a payment (Sol 2026-11-24 13:50:41Z)
    CREDIT_QUERY_PATTERN = /\b(?:\p{L}*krediet\p{L}*|\p{L}*(?<!ver)lening\p{L}*|lenen|geleend|financier\p{L}*|afbetal\p{L}*|
                              aflos\p{L}*|in\s+(?:\d+\s+)?(?:maandelijkse\s+)?termijnen|\p{L}*hypoth[eéè]\p{L}*|mortgages?|
                              cr[ée]dit(?!\s+transfers?)\p{L}*|pr[êe]ts?|emprunt\p{L}*|financement\p{L}*|mensualit[ée]s?|en\s+(?:\d+|plusieurs)\s+fois|
                              \p{L}*kredit\p{L}*|\p{L}*darlehen\p{L}*|finanzier\p{L}*|ratenzahlung\p{L}*|ratenkauf\p{L}*|in\s+raten|
                              credit(?!\s+transfers?)\p{L}*|loans?|financ\p{L}*|instal+ments?)\b/iux
    # Sol 2026-11-24 01:24:47Z: "digitaal ondertekend" (a doorstep cleaning service signed on a tablet) is no digital
    # content: the content or service itself is named, or a product that is one.
    DIGITAL_CONTENT_QUERY_PATTERN = /\b(?:digitale?\s+(?:inhoud\p{L}*|dienst\p{L}*|content|inhalte?n?|services?|product\p{L}*|abonnement\p{L}*)|
                                     contenus?\s+num[ée]riques?|services?\s+num[ée]riques?|digital\s+(?:content|services?|products?)|
                                     software|apps?|streaming\p{L}*|download\p{L}*|e-?books?)\b/iux

    # [63, 4] for "Art. VII.63/4"; nil outside book VII's numbered articles
    def self.book_vii_number(article_title)
      match = article_title.match(BOOK_VII_ARTICLE)
      match && [match[1].to_i, match[2].to_i]
    end

    def self.book_vii_subject_named?(number, question)
      payment = question.match?(PAYMENT_QUERY_PATTERN)
      credit = question.match?(CREDIT_QUERY_PATTERN)
      return payment if PAYMENT_SERVICES_ARTICLES.cover?(number)
      return credit if CREDIT_AGREEMENT_ARTICLES.cover?(number)

      payment || credit
    end

    def self.withdrawal_borrowed_from_specialist_regime?(article, question)
      return false unless question.match?(WITHDRAWAL_RIGHT_QUERY_PATTERN)

      numac = (article[:numac] || article['numac']).to_s
      title = (article[:law_title] || article[:title] || article['law_title'] || article['title']).to_s
      article_title = (article[:article_title] || article['article_title']).to_s.strip
      return !question.match?(DIGITAL_CONTENT_QUERY_PATTERN) if numac == '1804032154' && article_title.match?(DIGITAL_CONTENT_ARTICLE)
      if numac == '2013A11134' && (number = book_vii_number(article_title))
        return question.match?(OFF_PREMISES_PATTERN) && !book_vii_subject_named?(number, question)
      end

      WITHDRAWAL_SPECIALIST_REGIMES.any? do |regime_numac, title_pattern, query_pattern|
        (numac == regime_numac || title.match?(title_pattern)) && !question.match?(query_pattern)
      end
    end

    # Constitution Arts. 10 and 11 answer an abstract equality question; a
    # municipal tax circular (BA-2000/03) and an exam regulation for tax
    # inspectors were still shown beside them on the built-in sample (Sol
    # 2026-11-18 13:42:47Z). They stay when the question is about a tax, a
    # circular, an exam or a recruitment.
    #
    # Sol 2026-11-18 16:15:53Z, live 1.1.64: two more were shown, an entrance
    # test for inspectors whose Dutch title says "proef" (2021041983 Art. 11)
    # and the IRENA statute (2014A15005 Art. I: "het gelijkheidsbeginsel van al
    # zijn leden", the sovereign equality of member states). The statute of an
    # international organisation stays when the question is about one.
    #
    # Sol 2026-11-18 20:05:22Z, live 1.1.65: one more, the Brussels ordinance on
    # paid educational leave (2015031424 Art. 5, "het gelijkheidsbeginsel" for
    # leave applicants). Each family has its own exception words, so a question
    # about one family (an inspector recruitment) keeps no other family (IRENA).
    EQUALITY_PERIPHERAL_FAMILIES = [
      # Administrative circulars, such as the municipal tax circular BA-2000/03.
      [/\b(?:omzendbrie\p{L}*|circulaire\p{L}*|Rundschreiben\p{L}*)\b/iu,
       /\b(?:omzendbrie\p{L}*|circulaire\p{L}*|Rundschreiben\p{L}*|\p{L}*belasting\p{L}*|tax\p{L}*|imp[ôo]t\p{L}*|\p{L}*steuer\p{L}*|
            taxe\p{L}*|heffing\p{L}*|redevance\p{L}*|Abgabe\p{L}*)\b/iux],
      # Exams, competitions and admission tests.
      [/\b(?:\p{L}*examen\p{L}*|concours|[ée]preuves?|\p{L}*pr[üu]fung\p{L}*|\p{L}*proef|\p{L}*proeven)\b/iu,
       /\b(?:\p{L}*examen\p{L}*|concours|[ée]preuves?|\p{L}*pr[üu]fung\p{L}*|\p{L}*proef\p{L}*|\p{L}*proeven|toelating\p{L}*|admission\p{L}*|
            aanwerving\p{L}*|recrutement\p{L}*|recruit\p{L}*|selectie\p{L}*|s[ée]lection\p{L}*|ambtena\p{L}*|fonctionnaire\p{L}*|
            Beamt\p{L}*|inspecteur\p{L}*|Inspektor\p{L}*)\b/iux],
      # Statutes and founding agreements of international organisations.
      [/\bstatuut\s+van\s+(?:het|de)\s+internationa\p{L}*|\bstatuts?\s+(?:de\s+la|de\s+l['’]|du)\s*\p{L}+\s+internationa\p{L}*|
        \bstatute\s+of\s+the\s+international\b|\bSatzung\s+de[rs]\s+Internationa\p{L}*|
        \b(?:akkoord|overeenkomst|verdrag)\s+tot\s+oprichting\b|\baccord\s+portant\s+cr[ée]ation\b|\bagreement\s+establishing\b/iux,
       /\b(?:internationa\p{L}*|agentschap\p{L}*|agence\p{L}*|agency|organisati\p{L}*|organization\p{L}*|statuut|statut|statuts|statute|
            Satzung|IRENA|verdrag\p{L}*|trait[ée]s?|treat(?:y|ies)|lidsta\p{L}*|Mitgliedsta\p{L}*)\b|
        \bmember\s+states?\b|\b[ée]tats\s+membres\b/iux],
      # Paid educational leave and the Experience Fund.
      [/\beducatief\s+verlof\b|\bervaringsfonds\b|\bcong[ée]-?\s*[ée]ducation\b|\bfonds\s+de\s+l['’]\s*exp[ée]rience\b|\bBildungsurlaub\p{L}*/iu,
       /\b(?:\p{L}*verlof\p{L}*|educati\p{L}*|opleiding\p{L}*|ervaringsfonds|cong[ée]\p{L}*|formation\p{L}*|Bildungsurlaub\p{L}*|
            Weiterbildung\p{L}*|Fortbildung\p{L}*|Urlaub\p{L}*|training\p{L}*|leave)\b|\bexp[ée]rience\s+professionnelle\b/iux]
    ].freeze

    def self.equality_question_borrows_peripheral_rule?(article, question)
      return false unless question.match?(CONSTITUTION_EQUALITY_PATTERN)

      title = (article[:law_title] || article[:title] || article['law_title'] || article['title']).to_s
      EQUALITY_PERIPHERAL_FAMILIES.any? { |title_pattern, query_pattern| title.match?(title_pattern) && !question.match?(query_pattern) }
    end

    # The same act as an ordinary retrieved row (Sol 2026-11-18 16:15:53Z: the
    # rendered card list, not only the pins): a civil succession question
    # (civil_succession_question?) does not show the Special Financing Act.
    # Pinned, or named by NUMAC, it stays.
    SPECIAL_FINANCING_ACT = '1989021010'
    SPECIAL_FINANCING_TITLE_PATTERN = /\bfinanciering\s+van\s+de\s+gemeenschappen\s+en\s+de\s+gewesten\b|\bfinancement\s+des\s+communaut[ée]s\s+et\s+des\s+r[ée]gions\b|\bFinanzierung\s+der\s+Gemeinschaften\s+und\s+Regionen\b/iu

    # A succession or gift question without tax or cost wording is civil: it
    # gets neither the Special Financing Act pins nor its cards. First limited
    # to intestacy (Sol 2026-11-18 13:42:47Z and 16:15:53Z); the same two
    # articles then filled the cards of renunciation, reserve and other civil
    # inheritance questions (Sol 2026-11-20 04:12:53Z). A named tax subject
    # ("droits d'enregistrement", "verkooprecht") is tax wording too.
    def self.civil_succession_question?(question)
      text = question.to_s
      text.match?(REGIONAL_TAX_COMPETENCE_PATTERN) &&
        !text.match?(SUCCESSION_TAX_WORDING_PATTERN) && !text.match?(REGIONAL_TAX_SUBJECT_PATTERN)
    end

    def self.civil_intestacy_borrows_tax_competence?(article, question)
      return false unless civil_succession_question?(question)

      numac = (article[:numac] || article['numac']).to_s
      title = (article[:law_title] || article[:title] || article['law_title'] || article['title']).to_s
      numac == SPECIAL_FINANCING_ACT || title.match?(SPECIAL_FINANCING_TITLE_PATTERN)
    end

    # Inheritance without a will: who inherits is Civil Code Book 4, Arts. 4.10
    # (the order of heirs), 4.16 (descendants) and 4.17 (surviving spouse). The
    # built-in sample "Hoe verloopt een nalatenschap zonder testament?" was
    # answered from the heirship certificate (Art. 4.59) alone (Sol 2026-11-18
    # 06:50:03Z).
    # A succession question about tax or cost. Without such words, an intestacy
    # question is civil and gets no regional tax-competence pins: the sample
    # showed the Special Financing Act Arts. 3 and 4 unused because the bare
    # word "nalatenschap" is also a succession-duty subject (Sol 2026-11-18
    # 13:42:47Z).
    SUCCESSION_TAX_WORDING_PATTERN = /\b(?:\p{L}*belasting\p{L}*|successierecht\p{L}*|schenkingsrecht\p{L}*|registratierecht\p{L}*|droits?\s+(?:de\s+)?(?:succession|donation|enregistrement)|imp[ôo]t\p{L}*|tax\p{L}*|\p{L}*steuer\p{L}*|tarie[fv]\p{L}*|tarif\p{L}*|taux|betal\p{L}*|payer|pay\p{L}*|zahl\p{L}*|kost\p{L}*|co[ûu]t\p{L}*|cost\p{L}*|vrijstelling\p{L}*|exon[ée]r\p{L}*|exempt\p{L}*|Freibetr[äa]g\p{L}*|aangifte\p{L}*|d[ée]claration\p{L}*|Erkl[äa]rung\p{L}*|gewest\p{L}*|r[ée]gion\p{L}*|Region\p{L}*|Vlaanderen|Wallonie|Walloni[ëe]|Brussel|Bruxelles|Flandre)\b/iu
    INTESTATE_SUCCESSION_PATTERN = /\b(?:zonder\s+(?:een\s+)?testament|geen\s+testament|wie\s+erft|wettelijke\s+erfopvolging|erfopvolging\s+bij\s+versterf|bij\s+versterf|sans\s+(?:de\s+|un\s+)?testament|pas\s+de\s+testament|ab\s+intestat|qui\s+h[ée]rite|succession\s+l[ée]gale|without\s+(?:a\s+)?will|intestate|intestacy|who\s+inherits|ohne\s+(?:ein\s+)?Testament|kein(?:en)?\s+Testament|gesetzliche\s+Erbfolge|wer\s+erbt)\b/iu
    # Refusing an inheritance: Civil Code Book 4, Arts. 4.44 (renunciation by a
    # declaration before a notary, entered in the central inheritance
    # register), 4.34 (nobody has to accept), 4.37 (three months for the
    # inventory and forty days to deliberate), 4.39 (the renouncer is deemed
    # never to have been an heir) and 4.45 (where the share goes). "Kan ik een
    # erfenis weigeren?" got none of them and failed to answer (Sol 2026-11-20
    # 04:12:53Z).
    INHERITANCE_RENUNCIATION_PATTERN = /
      \A
      (?=.*(?<![[:alnum:]])(?:erfenis\p{L}*|nalatenschap\p{L}*|erfdeel|successions?|h[ée]ritages?|Erbschaft\p{L}*|Erbe|Erbteil\p{L}*|Nachlass\p{L}*|inheritance\p{L}*)(?![[:alnum:]]))
      (?=.*(?<![[:alnum:]])(?:weiger\p{L}*|geweigerd|verwerp\p{L}*|verworpen|afstand\s+(?:doen|te\s+doen|gedaan)|renonc\p{L}*|refus\p{L}*|ausschlag\p{L}*|ausgeschlagen|Ausschlagung|verzicht\p{L}*|ablehn\p{L}*|abgelehnt|renounc\p{L}*|disclaim\p{L}*|reject\p{L}*|declin\p{L}*)(?![[:alnum:]]))
      .*\z
    /imxu.freeze
    # The compounds count ("gelijkheidsbeginsel", "Gleichheitsgrundsatz"): the
    # built-in sample "Gelijkheidsbeginsel grondwet?" missed both pins because
    # "gelijkheid" had to end the word (Sol 2026-11-18 06:50:03Z).
    # Constitution Art. 15 (the home is inviolable) and Art. 24 (freedom of and
    # the right to education). The built-in samples "Onschendbaarheid woning?"
    # and "Hoe is het recht op onderwijs gewaarborgd in België?" missed them
    # (Sol 2026-11-19 07:20:42Z, live v1.1.69). "Onschendbaarheid" alone is
    # also parliamentary immunity, so the home must be named.
    CONSTITUTION_HOME_INVIOLABILITY_PATTERN = /(?=.*\bonschendba\p{L}*)(?=.*\b(?:woning\p{L}*|huis|domicilie)\b)|\binviolabilit[ée]\s+du\s+domicile\b|\bdomicile\s+(?:est(?:-il)?\s+)?inviolable\b|\bUnverletzlichkeit\s+der\s+Wohnung\b|\bWohnung\s+ist\s+unverletzlich\b|\binviolability\s+of\s+(?:the\s+)?home\b/iu
    CONSTITUTION_EDUCATION_PATTERN = /\b(?:recht\s+op\s+(?:\p{L}+\s+)?onderwijs|onderwijsvrijheid|vrijheid\s+van\s+onderwijs|droit\s+[àa]\s+l['’]\s*(?:enseignement|[ée]ducation|instruction)|libert[ée]\s+(?:de\s+l['’]\s*|d['’]\s*)enseignement|Recht\s+auf\s+(?:Unterricht|Bildung)|Unterrichtsfreiheit|right\s+to\s+education|freedom\s+of\s+education)\b/iu
    CONSTITUTION_EQUALITY_PATTERN = /(?=.*\b(?:gelijkheid\p{L}*|gelijk\p{L}*\s+(?:voor\s+de\s+wet|behandel\p{L}*)|non[-\s]?discriminatie\p{L}*|discriminatie\p{L}*|[ée]galit[ée]|[ée]gaux\s+devant\s+la\s+loi|non[-\s]?discrimination|discrimination|equality|equal\s+treatment|Gleichheit\p{L}*|Gleichbehandlung\p{L}*|Diskriminierung\p{L}*)\b)(?=.*\b(?:grondwet\p{L}*|constitution\p{L}*|Verfassung\p{L}*)\b)/iu
    WITHDRAWAL_NOTICE_PATTERN = /(?=.*\b(?:verwittig\p{L}*|kennisgev\p{L}*|kennis\s+geven|meedel\p{L}*|op\s+de\s+hoogte\s+(?:stellen|brengen)|laten\s+weten|notifi\p{L}*|informer|avertir|pr[ée]venir|notify\p{L}*|inform\s+the)\b)(?=.*\b(?:herroep\p{L}*|terugsturen|terugzenden|retour\p{L}*|bedenktijd|r[ée]tract\p{L}*|withdraw\p{L}*|termijn|d[ée]lai)\b)(?=.*\b(?:webshop\p{L}*|webwinkel\p{L}*|online|verkoper|handelaar|onderneming|vendeur|commer[çc]ant|entreprise|trader|seller|consument\p{L}*|consommateur\p{L}*|consumer)\b)/iu
    ONLINE_CONSUMER_RIGHTS_PATTERN = /
      \A
      (?=.*\b(?:online|webshop|internet|op\s+afstand|afstandsovereenkomst|en\s+ligne|
                    vente\s+à\s+distance|contrat\s+à\s+distance|distance\s+(?:contract|sale)|online\s+purchase)\b)
      (?=.*\b(?:consument|consumenten|consumer|consommateur)\b)
      (?=.*\b(?:bescherming|recht(?:en)?|droits?|protection|rights?)\b)
      .*\z
    /ix
    UNEMPLOYMENT_BENEFIT_PATTERN = /
      \b(?:werkloosheidsuitkering(?:en)?|werkloosheidsvergoeding|werkloze|rva|ch[oô]mage|allocations?\s+de\s+ch[oô]mage|onem)\b
    /ix
    # Sol 2026-11-27 06:39:23Z (#304 "Hoeveel werkloosheidsuitkering krijg ik na een arbeidsongeval?", live 1.1.114): the
    # headline only explained the extension of the duration (art. 116, § 2) and left out art. 61, § 2 of the
    # unemployment decree. Read in full in NL and FR on 2026-11-27: no benefits for a worker temporarily fully or partly
    # unfit for work under the legislation on occupational accidents, commuting accidents or occupational diseases, except
    # as temporarily unemployed for work allowed subject to suspension or temporary reduction of the compensation; a
    # permanently unfit worker can have benefits unless art. 62 deems the worker unfit for work (unfit in the sense of the
    # sickness and invalidity insurance, by the director on the doctor's advice). A question on unemployment benefit
    # after an accident, an occupational disease or an incapacity, in the four languages.
    ACCIDENT_UNEMPLOYMENT_PATTERN = /
      \A
      (?=.*(?<![[:alnum:]])(?:\p{L}*werkloos\p{L}*|werkloze\p{L}*|ch[oô]m\p{L}*|\p{L}*arbeitslos\p{L}*|unemploy\p{L}*|jobless)(?![[:alnum:]]))
      (?=.*(?<![[:alnum:]])(?:\p{L}*arbeidsongeval\p{L}*|ongeval\p{L}*\s+op\s+de\s+weg|\p{L}*beroepsziekte\p{L}*|arbeidsongeschikt\p{L}*|
           accidents?\s+du\s+travail|accidents?\s+sur\s+le\s+chemin|maladies?\s+professionnelles?|incapacit[ée]\p{L}*|
           \p{L}*arbeitsunf[äa]ll\p{L}*|wegeunf[äa]ll\p{L}*|berufskrankheit\p{L}*|arbeitsunf[äa]hig\p{L}*|
           (?:occupational|industrial|work(?:place)?|commuting)\s+(?:accidents?|injur\p{L}*|diseases?)|incapacity)(?![[:alnum:]]))
    /imxu
    # Sol 2026-11-27 09:38:22Z (#304 on live 1.1.115): "Please prioritise the applicable unemployment provisions for the
    # amount (110/114/115 as relevant)". Art. 114 of the decree (read in full in NL and FR on 2026-11-27): the daily
    # amount of the first period is a percentage of the average daily wage by household category (art. 110) under the
    # wage limits of art. 111; the second period pays the minima of art. 115 (read in full in NL and FR on 2026-11-26). An
    # accident-unemployment question that asks an amount.
    ACCIDENT_UNEMPLOYMENT_AMOUNT_PATTERN = /\A(?=#{ACCIDENT_UNEMPLOYMENT_PATTERN})
                                            (?=.*(?<![[:alnum:]])(?:hoeveel|\p{L}*bedrag\p{L}*|hoogte|combien|montant\p{L}*|
                                            wie\s+(?:viel|hoch)|h[öo]he|\p{L}*betrag\p{L}*|how\s+much|amount\p{L}*)(?![[:alnum:]]))/imxu
    # Sol 2026-11-27 09:38:22Z (#2534 on live 1.1.115): the answer's ordinary notice and indemnity statement had no
    # reference or card to art. 39 of the employment contracts act this time; on 1.1.114 retrieval had brought it. "Please
    # preserve relevant support for that specific statement." Art. 39 (read in full in NL and FR on 2026-11-27): the
    # indemnity for ending a contract for an indefinite term without serious cause or without the notice period. A question
    # on an employment trial period (FocusedTopicSourceScope) that names a dismissal or notice.
    TRIAL_PERIOD_DISMISSAL_PATTERN = /\A(?=#{FocusedTopicSourceScope::EMPLOYMENT_TRIAL_PERIOD_PATTERN})
                                      (?=.*(?<![[:alnum:]])(?:\p{L}*ontsla\p{L}*|ontslag\p{L}*|opzeg\p{L}*|licenci\p{L}*|pr[ée]avis|
                                      \p{L}*k[üu]ndig\p{L}*|entlass\p{L}*|dismiss\p{L}*|fired|notice)(?![[:alnum:]]))/imxu
    # How long a collective debt settlement lasts, in the four languages (#2797). Sol 2026-11-26 02:34:41Z: a bare year
    # word ("op 65 jaar", "à 70 ans") is an age or a condition, no duration, so only words of duration count.
    DEBT_SETTLEMENT_DURATION_PATTERN = /
      \A
      (?=.*\b(?:collectieve\s+schuldenregeling|r[èe]glement\s+collectif\s+de\s+dettes|kollektive\p{L}*\s+schuldenregelung|
                collective\s+debt\s+settlement)\b)
      (?=.*\b(?:hoe\s*lang|duur\p{L}*|looptijd|dur[ée]e|combien\s+de\s+temps|how\s+long|duration|wie\s+lange|dauer\p{L}*|
                laufzeit)\b)
      .*\z
    /ix
    # Sol 2026-11-26 08:49:45Z (#2548 "Hoeveel RSZ werknemer?", live 1.1.109): the worker's rates come from art. 38 of the
    # law of 29 June 1981, third of five cards behind an annual holidays decree and a wage subsidy for disabled workers.
    # A question on the rate of a worker's or an employer's social security contributions; the reductions, the student
    # exemption and the self-employed have rules of their own (the catalogue's 13 RSZ/ONSS questions, read 2026-11-26).
    # CI receipt-1-1-111: "the employer contribution to my train ticket" is no social security contribution, so a bare
    # employer or worker contribution (werkgeversbijdrage, cotisation patronale) does not count: the question names the
    # RSZ, the ONSS or social security, as every rate question of the catalogue does.
    SOCIAL_CONTRIBUTION_RATE_PATTERN = /
      \A
      (?!.*(?<![[:alnum:]])(?:\p{L}*vermindering\p{L}*|verminder\p{L}*|r[ée]duction\p{L}*|vrijstelling\p{L}*|exon[ée]ration\p{L}*|
           zelfstandig\p{L}*|ind[ée]pendant\p{L}*|selbst[äa]ndig\p{L}*|self-employed|student\p{L}*|[ée]tudiant\p{L}*|
           erm[äa](?:ß|ss)igung\p{L}*|befreiung\p{L}*|reductions?|exemptions?)(?![[:alnum:]]))
      (?=.*(?<![[:alnum:]])(?:rsz\p{L}*|onss|lss|socialezekerheidsbijdrage\p{L}*|sociale\s+(?:zekerheids)?bijdrage\p{L}*|
           cotisations?\s+(?:sociales?|onss|de\s+s[ée]curit[ée]\s+sociale)|sozialversicherungsbeitr\p{L}*|sozialabgabe\p{L}*|
           social\s+security\s+contributions?|social\s+contributions?)(?![[:alnum:]]))
      (?=.*(?<![[:alnum:]])(?:werknemer\p{L}*|werkgever\p{L}*|bediende\p{L}*|arbeider\p{L}*|loon|lonen|brutoloon\p{L}*|betaal\p{L}*|
           salari[ée]\p{L}*|salariale\p{L}*|travailleur\p{L}*|employeur\p{L}*|patronal\p{L}*|r[ée]mun[ée]ration\p{L}*|salaire\p{L}*|
           pay\p{L}*|arbeitnehmer\p{L}*|arbeitgeber\p{L}*|lohn\p{L}*|gehalt\p{L}*|zahl\p{L}*|employee\p{L}*|employer\p{L}*|
           worker\p{L}*|wage\p{L}*|salary|personnelle\p{L}*|persoonlijke)(?![[:alnum:]]))
      .*\z
    /imxu
    # Unemployment with company supplement (SWT, formerly brugpensioen, prépension), in the four languages
    SWT_PATTERN = /
      \b(?:swt|bedrijfstoeslag|brugpensioen|compl[ée]ment\s+d['’]entreprise|pr[ée]pension|betriebszuschlag|
         company\s+supplement)\b
    /ix
    UNEMPLOYMENT_CONDITIONS_PATTERN = /
      \A
      (?=.*#{UNEMPLOYMENT_BENEFIT_PATTERN})
      (?=.*\b(?:voorwaarden|voorwaarde|recht\s+op|toegelaten|toelaatbaar|beroepsverleden|voorwaarden\s+voor\s+toelating|
                conditions?|droit\s+aux?|admis|admissibilit[eé]|stage)\b)
      .*\z
    /ix
    UNEMPLOYMENT_AVAILABILITY_PATTERN = /
      \A
      (?=.*#{UNEMPLOYMENT_BENEFIT_PATTERN})
      (?=.*\b(?:beschikbaar(?:heid)?|arbeidsmarkt|actief\s+zoeken|passende\s+dienstbetrekking|
                disponibilit[eé]|march[eé]\s+de\s+l['’]emploi|recherche\s+d['’]emploi|emploi\s+convenable)\b)
      .*\z
    /ix
    UNEMPLOYMENT_TRAINING_EXEMPTION_PATTERN = /
      \A
      (?=.*#{UNEMPLOYMENT_BENEFIT_PATTERN})
      (?=.*\b(?:vrijstelling|vrijgesteld|dispense|exemption)\b)
      (?=.*\b(?:opleiding|studie|studies|vorming|beroepsopleiding|formation|[eé]tudes?)\b)
      .*\z
    /ix
    UNEMPLOYMENT_FAULT_DISMISSAL_PATTERN = /
      \A
      (?=.*#{UNEMPLOYMENT_BENEFIT_PATTERN})
      (?=.*\b(?:dringende\s+reden|motif\s+grave|eigen\s+toedoen|ontslag\s+wegens\s+fout|faute|ch[oô]mage\s+volontaire)\b)
      .*\z
    /ix
    TEMPORARY_UNEMPLOYMENT_ECONOMIC_PATTERN = /
      \A
      (?=.*\b(?:tijdelijke\s+werkloosheid|ch[oô]mage\s+temporaire)\b)
      (?=.*\b(?:economisch(?:e)?|oorzaken|raisons?\s+[eé]conomiques?|[eé]conomique)\b)
      .*\z
    /ix
    TEMPORARY_UNEMPLOYMENT_FORCE_MAJEURE_PATTERN = /
      \A
      (?=.*\b(?:tijdelijke\s+werkloosheid|ch[oô]mage\s+temporaire)\b)
      (?=.*\b(?:overmacht|force\s+majeure)\b)
      .*\z
    /ix
    VAT_SMALL_ENTERPRISE_EXEMPTION_PATTERN = /
      \A
      (?=.*\b(?:btw|tva|belasting\s+over\s+de\s+toegevoegde\s+waarde|taxe\s+sur\s+la\s+valeur\s+ajout[eé]e)\b)
      (?=.*\b(?:kleine\s+onderneming(?:en)?|kleineondernemersregeling|vrijstellingsregeling|vrijstelling|franchise|petites?\s+entreprises?)\b)
      .*\z
    /ix
    ALCOHOL_DRIVING_LIMIT_PATTERN = /
      \A
      (?=.*\b(?:alcohol(?:limiet|grens)?|alcohollimiet|promille|ademanalyse|bloedanalyse|alcool|alcool[eé]mie|taux\s+d['’]?alcool)\b)
      (?=.*\b(?:bestuurders?|rijden|verkeer|wegverkeer|bloed|voertuig|conducteurs?|conduire|circulation|volant|v[eé]hicules?|route|routi[eè]re?)\b)
      .*\z
    /ix

    # Payment refusal is narrower than a generic card mention: Book VI
    # applies to payment-method acceptance, not identity/gift cards or rent terms.
    PAYMENT_INSTRUMENT_PATTERN = /\b(?:kaartbetaling|betaling\s+(?:per|met)\s+kaart|betalen\s+met\s+kaart|betaalkaart|bankkaart|creditcard|kredietkaart|credit\s+card|debit\s+card|payment\s+card|carte\s+(?:bancaire|de\s+cr[eé]dit)|carte\s+de\s+paiement|paiement\s+par\s+carte|payer\s+par\s+carte|kreditkarte|zahlungskarte)\b/i.freeze
    PAYMENT_REFUSAL_PATTERN = %r{\A
      (?!.*\b(?:cadeaukaart|gift\s+card|carte\s+(?:d['’]identité|cadeau)|identity\s+card|verhuurder|landlord|bailleur|huur(?:der|contract|woning))\b)
      (?=.*#{PAYMENT_INSTRUMENT_PATTERN})
      (?=.*\b(?:weig(?:er|eren|ert)|niet\s+aanvaard(?:en)?|niet\s+accepteren|verplicht\s+aanvaarden|moet\s+aanvaarden|refus(?:er|e)|accepter|obligatoire|refuse|accept|must\s+accept|required\s+to\s+accept|ablehnen|akzeptieren|muss\s+akzeptieren)\b)
      .*\z}ix.freeze
    CASH_PAYMENT_PATTERN = %r{\A
      (?!.*\b(?:verhuurder|landlord|bailleur|huur(?:der|contract|woning))\b)
      (?=.*\b(?:cash|contant(?:e)?|esp[eè]ces|bar|bargeld)\b)
      (?=.*\b(?:weig(?:er|eren|ert)|aanvaard(?:en)?|accepteren|verplicht|refus(?:er|e)|accepter|obligatoire|refuse|accept|must\s+accept|required|ablehnen|akzeptieren)\b)
      .*\z}ix.freeze
    # Sol 2026-11-20 16:20:33Z (#2148, "Hoe lang mag de politie mij vasthouden?"): the question named neither "garde à
    # vue" nor "politiearrest", so the answer had the 48 hours of a judicial arrest but no limit for an administrative
    # one. The police holding someone, in either order, counts too; it pins Art. 31 of the Police Function Act beside
    # Art. 1 of the pre-trial detention act (both read in full NL and FR on 2026-11-20).
    # Sol 2026-11-20 16:20:33Z (#2706, "Aangifte nalatenschap termijn?"): the answer gave no number of months. A question on
    # the estate declaration deadline pins VCF art. 3.3.1.0.5 (Flanders: four months from a death in Belgium, five in
    # another EEA country, six outside the EEA) and W.Succ. art. 40 (Brussels and Wallonia: four, five elsewhere in
    # Europe, six outside Europe), both read in full on 2026-11-20.
    SUCCESSION_DECLARATION_DEADLINE_PATTERN = %r{
      (?=.*\b(?:aangifte\s+(?:van\s+(?:de\s+)?)?nalatenschap|nalatenschapsaangifte|successieaangifte|d[ée]claration\s+de\s+succession
             |Erbschaft(?:steuer)?erkl[äa]rung|Nachlasserkl[äa]rung|estate\s+declaration|inheritance\s+tax\s+return)\b)
      (?=.*\b(?:termijn|binnen\s+hoeveel\s+tijd|wanneer|uiterlijk|deadline|d[ée]lai|quand|Frist|wann|when|how\s+long|within)\b)
    }ix.freeze
    POLICE_HOLD_VERB = '(?:vasthouden|vastgehouden|vast\\s+houden|aanhouden|aangehouden|opsluiten|opgesloten|arrest\\w*|retenir|' \
                       'd[ée]tenir|garder|arr[êe]ter|festhalten|festgehalten|festnehmen|hold|held|detain\\w*)'
    POLICE_CUSTODY_DURATION_PATTERN = %r{
      (?=.*(?:\b(?:garde\s+[àa]\s+vue|politiearrest|police\s+custody|polizeigewahrsam)\b
             |\b(?:politie|police|polizei)\b.{0,60}?\b#{POLICE_HOLD_VERB}
             |\b#{POLICE_HOLD_VERB}.{0,40}?\b(?:politie|police|polizei)\b))
      (?=.*\b(?:hoe\s+lang|hoelang|duur|termijn|combien\s+de\s+temps|dur[eé]e|how\s+long|duration|wie\s+lange|dauer)\b)
    }ix.freeze
    # An employee asking whether they may resign while ill, or whether illness
    # changes their notice period, needs the notice-form rule and the
    # suspension rule together.  The older individual pins knew Dutch and
    # French notice vocabulary, but missed the ordinary English "job
    # resignation" / "sick leave" formulation (and its German equivalent).
    # Keep the three concepts conjunctive: health, a termination/notice, and
    # an employment setting.  That avoids treating a sick tenant or a sports
    # club member as an employment-contract question.
    EMPLOYMENT_NOTICE_SICKNESS_PATTERN = %r{
      \A
      (?=.*\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|tewerkstelling|job|werk(?:nemer|gever|plek)?|contrat\s+de\s+travail|travailleur|employeur|salari[ée]e?s?|emploi|employee|employer|employment(?:\s+contract)?|job|work(?:place|er)?|Arbeitsvertrag|Arbeitnehmer|Arbeitgeber|Arbeitsplatz|Beschäftigung)\b)
      (?=.*\b(?:ontslag|opzeg(?:ging|termijn|brief)?|d[eé]mission(?:ner)?|pr[eé]avis|licenciement|resign(?:ation)?|notice(?:\s+period)?|dismissal|termination|k[üu]ndig(?:en|ung|ungsfrist)?|Entlassung)\b)
      (?=.*\b(?:ziek\w*|ziekteverlof|arbeidsongeschikt\w*|malad(?:e|ie)?|incapacit[eé]\s+de\s+travail|cong[eé]\s+de\s+maladie|sick(?:\s+leave)?|illness|medical\s+leave|krank\w*|Krankschreibung|Arbeitsunf[aä]hig\w*)\b)
      .*\z
    }imxu.freeze
    # Urgent medical aid (dringende medische hulp, aide médicale urgente) is
    # the one help an OCMW still owes an alien who stays illegally (Art. 57,
    # § 2, 1° of the OCMW Act); the KB of 12 December 1996 defines it (Art. 1)
    # and has the State reimburse it (Art. 2). 2026-10-14: the catalogue
    # question "Wat is dringende medische hulp?" retrieved the decrees of the
    # Brussels fire and ambulance service (Dienst voor Brandweer en Dringende
    # Medische Hulp) and the 1964 ambulance Act instead; the answer cited
    # Art. 57 without its text, and the citation guard replaced it with the
    # list of consulted sources. The phrase has other senses: that Brussels
    # service, in French the 112 regime of the Law of 8 July 1964 ("loi
    # relative à l'aide médicale urgente", in Dutch "dringende geneeskundige
    # hulpverlening"), and care abroad. So the pins need the OCMW or residence
    # sense in the question, or a question that asks no more than what the
    # term means (the catalogue's wording in all four languages); any other
    # question keeps ordinary retrieval. Boundaries are [[:alnum:]], not \b
    # and \w, which stop at "é" and "ä".
    URGENT_MEDICAL_AID_TERM_PATTERN = %r{
      (?<![[:alnum:]])(?:
        dringende\s+medische\s+(?:hulp|hulpverlening|zorg|bijstand)|
        aide\s+m[ée]dicale\s+urgente|
        dringender?\s+medizinischer?\s+hilfe|
        urgent\s+medical\s+(?:aid|assistance|help)
      )(?![[:alnum:]])
    }ix.freeze
    URGENT_MEDICAL_AID_CONTEXT_PATTERN = %r{
      (?<![[:alnum:]])(?:
        ocmw[[:alpha:]]*|cpas|öshz|sozialhilfezentr[[:alpha:]]*|pcsw|
        leefloon|maatschappelijke\s+(?:dienstverlening|hulp|integratie)|aide\s+sociale|
        revenu\s+d['’]int[ée]gration|sozialhilfe|social\s+(?:assistance|welfare)|
        ill[ée]ga[[:alpha:]]*|onwettig[[:alpha:]]*|irr[ée]gul[[:alpha:]]*|
        zonder\s+(?:wettig\s+)?(?:verblijf[[:alpha:]]*|papieren)|sans[\s-]papiers?|
        ohne\s+(?:papiere|aufenthalt[[:alpha:]]*)|undocumented|without\s+(?:papers|(?:a\s+)?residence[[:alpha:]]*)|
        vreemdeling[[:alpha:]]*|ausländer[[:alpha:]]*|asiel[[:alpha:]]*|asile|asyl[[:alpha:]]*|
        medisch[[:alpha:]]*\s+(?:attest|getuigschrift)|certificat\s+m[ée]dical|
        ärztlich[[:alpha:]]*\s+bescheinigung|medical\s+certificate|medische\s+kaart|carte\s+m[ée]dicale
      )(?![[:alnum:]])
    }ix.freeze
    URGENT_MEDICAL_AID_DEFINITION_PATTERN = %r{
      \A[[:space:][:punct:]]*
      (?:
        wat\s+(?:is|betekent|houdt)|
        qu['’]\s*est[\s-]+ce\s+qu(?:e|['’])|c['’]\s*est\s+quoi|que\s+(?:signifie|recouvre|couvre|comprend)|
        was\s+(?:ist|bedeutet|umfasst)|
        what\s+(?:is|does)
      )
      \s*(?:precies\s+|eigenlijk\s+|juridisch\s+)?
      (?:de\s+|een\s+|l['’]\s*|la\s+|une?\s+|die\s+|eine\s+|an?\s+|the\s+)?
      #{URGENT_MEDICAL_AID_TERM_PATTERN}
      (?:\s+(?:in|precies|eigenlijk|juridisch(?:\s+gezien)?|in\s+belgi[eë]|en\s+belgique|in\s+belgien|in\s+belgium|mean|cover))?
      [[:space:][:punct:]]*\z
    }ix.freeze
    URGENT_MEDICAL_AID_PATTERN = %r{
      \A(?=.*#{URGENT_MEDICAL_AID_TERM_PATTERN})
      (?:(?=.*#{URGENT_MEDICAL_AID_CONTEXT_PATTERN})|(?=#{URGENT_MEDICAL_AID_DEFINITION_PATTERN}))
    }imx.freeze
    # A company's minimum capital: the BV has none since the WVV (Art. 5:1),
    # its founders owe sufficient initial equity (Art. 5:3) and a financial
    # plan (Art. 5:4); the NV keeps 61 500 euro (Art. 7:2). 2026-10-14: "Hoeveel
    # startkapitaal heb ik nodig voor een BV?" retrieved no WVV article in 6
    # of 6 evaluated runs, so the answer stood on the prompt alone and its
    # quotes were dropped as unverifiable. A named form (or, for a plain
    # "vennootschap", a question that asks how much is needed) is required: a
    # capital increase or reduction (Art. 5:120 ff., 7:177 ff.), capital gains,
    # and an insurer's or a pension's capital keep ordinary retrieval.
    COMPANY_CAPITAL_TERM_PATTERN = %r{
      (?<![[:alnum:]])(?:[[:alpha:]]*kapita(?:al|l)|capital|capitaux\s+propres|fonds\s+propres|aanvangsvermogen|eigen\s+vermogen)(?![[:alnum:]])
    }ix.freeze
    COMPANY_CAPITAL_EXCLUDED_PATTERN = %r{
      kapitaal(?:s)?(?:verhoging|vermindering)|(?:verhoging|vermindering)\s+van\s+(?:het\s+)?kapitaal|
      (?:augmentation|r[ée]duction)\s+(?:de\s+|du\s+)?capital|capital\s+(?:increase|reduction|gains?)|
      kapital(?:erh[öo]hung|herabsetzung)|plus-values?|meerwaarde
    }ix.freeze
    BV_FORM_PATTERN = %r{
      (?<![[:alnum:]])(?:bv(?:ba)?|besloten\s+vennootschap|srl|sprl|soci[ée]t[ée]\s+[àa]\s+responsabilit[ée]\s+limit[ée]e|gmbh)(?![[:alnum:]])
    }ix.freeze
    NV_FORM_PATTERN = %r{
      (?<![[:alnum:]])(?:nv|naamloze\s+vennootschap|soci[ée]t[ée]\s+anonyme|aktiengesellschaft|(?-i:SA|AG))(?![[:alnum:]])
    }ix.freeze
    GENERIC_COMPANY_CAPITAL_PATTERN = %r{
      \A(?=.*(?<![[:alnum:]])(?:vennootschap(?:pen)?|soci[ée]t[ée]s?|gesellschaft(?:en)?|compan(?:y|ies))(?![[:alnum:]]))
      (?=.*(?:minimum|minimal|mindest|start|hoeveel|combien|how\s+much|wie\s+viel|nodig|vereist|requis|faut|need|required))
    }ix.freeze
    MINIMUM_CAPITAL_BV_PATTERN = %r{
      \A(?=.*#{COMPANY_CAPITAL_TERM_PATTERN})(?!.*#{COMPANY_CAPITAL_EXCLUDED_PATTERN})
      (?:(?=.*#{BV_FORM_PATTERN})|(?=#{GENERIC_COMPANY_CAPITAL_PATTERN})(?!.*#{NV_FORM_PATTERN}))
    }imx.freeze
    MINIMUM_CAPITAL_NV_PATTERN = %r{
      \A(?=.*#{COMPANY_CAPITAL_TERM_PATTERN})(?!.*#{COMPANY_CAPITAL_EXCLUDED_PATTERN})
      (?:(?=.*#{NV_FORM_PATTERN})|(?=#{GENERIC_COMPANY_CAPITAL_PATTERN})(?!.*#{BV_FORM_PATTERN}))
    }imx.freeze

    # Sol 2026-11-19 22:47:08Z (#1696, #1711, #1723): annual-leave answers gave the day scale of workers without the
    # monthly regime of employees. The duration of the ordinary leave is in the Royal Decree of 30 March 1967
    # (1967033001): art. 35 under Title II (workers), art. 60 under Title III (employees); the coordinated laws'
    # art. 3 gives the right itself.
    ANNUAL_LEAVE_DURATION_PATTERN = /(?=.*\b(?:jaarlijkse\s+vakantie|vakantiedagen|betaald\s+verlof|wettelijke\s+vakantie|congés?\s+payés?)\b)(?=.*\b(?:hoeveel|aantal|dagen|duur|per\s+jaar|combien|nombre|jours|durée)\b)/i

    # Sol 2026-11-19 22:47:08Z (#1666): palliative leave is one month, renewable twice by one month (Herstelwet of
    # 22 January 1985, 1985021271, art. 100bis, § 3, as amended in 2017). Palliative CARE alone is another law.
    PALLIATIVE_LEAVE_PATTERN = /(?<![[:alpha:]])(?:palliatie(?:f|ve)\s+verlof|cong[ée]s?\s+(?:pour\s+(?:des\s+)?soins\s+)?palliatifs?|palliative\s+(?:care\s+)?leave|palliativurlaub)(?![[:alpha:]])/i

    # Sol 2026-11-19 19:52:56Z (#687 "BTW-aangifte frequentie?"): the answer relied on the import regime of
    # art. 58sexies. Royal Decree no. 1 on VAT (1992003823), art. 17: the monthly return by the 20th of the next month,
    # the quarterly return (by the 25th) up to 2.500.000 EUR turnover.
    VAT_RETURN_PERIOD_PATTERN = /\A(?=.*\b(?:btw|tva|vat|mwst|mehrwertsteuer)\b)(?=.*\b(?:aangifte\w*|d[ée]clarations?|returns?|erkl[äa]rung\w*|voranmeldung\w*)\b)(?=.*\b(?:frequent\w*|fr[ée]quence|maand\w*|kwarta\w*|hoe\s+vaak|mensuel\w*|trimestr\w*|monthly|quarterly|how\s+often|monatlich\w*|viertelj[äa]hrlich\w*|wanneer|uiterlijk|termijn\w*|deadline|d[ée]lai\w*|frist\w*|when)\b)/im

    # retrieval_degradation when a pattern could not be asked, or the pins were lost altogether.
    ARTICLE_PINS_UNAVAILABLE = 'article_pins_unavailable'

    # Sol 2026-11-20 00:21:18Z (#1934): an employee contesting a pension decision was given one month (KB nr. 50 art.
    # 66). Art. 23 of the Charter of the socially insured (1995022286, from 1 January 1997) gives three months after
    # the notification, keeping only more favourable periods, so both articles are pinned and the fact note says which
    # applies. Matched: a pension (not FR "pension alimentaire", maintenance) together with contesting it or a court.
    PENSION_WORD = /(?<![[:alnum:]])(?:\p{L}*pensioen\p{L}*|pensions?(?!\s+alimentaires?)(?:\s+de\s+(?:retraite|survie))?|retraite|renten(?:bescheid|antrag|versicherung)\p{L}*|altersrente\p{L}*|ruhegehalt\p{L}*)(?![[:alnum:]])/iu
    PENSION_CONTEST_WORD = /(?<![[:alnum:]])(?:betwist\p{L}*|bezwaar\p{L}*|aanvecht\p{L}*|aan\s+te\s+vechten|in\s+beroep|hoger\s+beroep|beroep\s+(?:aan)?tekenen|beroep\s+instellen|beroepstermijn\p{L}*|niet\s+akkoord|het\s+niet\s+eens|oneens|arbeidsrechtbank\p{L}*|contest\p{L}*|recours|faire\s+appel|tribunal\s+du\s+travail|appeal\p{L}*|dispute\p{L}*|challeng\p{L}*|labou?r\s+court|widerspruch\p{L}*|einspruch\p{L}*|anfecht\p{L}*|klage\p{L}*|arbeitsgericht\p{L}*)(?![[:alnum:]])/iu
    PENSION_APPEAL_PATTERN = /\A(?=.*#{PENSION_WORD.source})(?=.*#{PENSION_CONTEST_WORD.source}).*\z/imu

    # Sol 2026-11-20 01:32:31Z (#2109): a Black Friday question got casino and lottery cards and no WER art. VI.18, the
    # previous price of an announced price reduction (the lowest price of the 30 days before; 7 days for goods on the
    # market for less than 30 days; not for perishable goods). Matched: a sales event, or a price reduction together
    # with the previous or reference price, or with whether it is genuine.
    SALES_EVENT_WORD = /(?<![[:alnum:]])(?:black[-\s]+friday|cyber[-\s]+monday|solden|soldenperiode\p{L}*|soldes|sales?\s+season|schlussverk(?:ä|ae|a)uf\p{L}*)(?![[:alnum:]])/iu
    PRICE_REDUCTION_WORD = /(?<![[:alnum:]])(?:korting\p{L}*|kortingscode\p{L}*|codes?\s+(?:de\s+)?r[ée]duction|rabattcode\p{L}*|discount\s+codes?|prijsvermindering\p{L}*|prijsverlaging\p{L}*|promoties?|actieprijs\p{L}*|r[ée]ductions?\s+de\s+prix|promotions?|rabais|remises?|discounts?|price\s+reductions?|rabatt\p{L}*|preisnachl(?:ä|ae)ss\p{L}*|preiserm(?:ä|ae)(?:ß|ss)igung\p{L}*)(?![[:alnum:]])/iu
    PREVIOUS_PRICE_WORD = /(?<![[:alnum:]])(?:vorige\s+prijs|referentieprijs\p{L}*|doorstreept\p{L}*|oude\s+prijs|laagste\s+prijs|30\s+dagen|echt|nep|misleid\p{L}*|prix\s+(?:ant[ée]rieur|barr[ée]|de\s+r[ée]f[ée]rence)|30\s+jours|vraie?s?|fausses?|trompeu\p{L}*|previous\s+price|reference\s+price|was\s+price|struck[-\s]through|30\s+days|genuine|real|fake|misleading|streichpreis\p{L}*|vorheriger\s+preis|referenzpreis\p{L}*|30\s+tage|echt\p{L}*|irref(?:ü|ue)hr\p{L}*)(?![[:alnum:]])/iu
    PRICE_REDUCTION_PATTERN = Regexp.union(
      SALES_EVENT_WORD,
      /\A(?=.*#{PRICE_REDUCTION_WORD.source})(?=.*#{PREVIOUS_PRICE_WORD.source}).*\z/imu
    )

    # Sol 2026-11-20 02:46:51Z and 10:14:49Z (#2231 "Hoe betwist ik een verkeersboete?", with #1259): the live answer quoted
    # art. 65ter, which is not in force ("Inwerkingtreding : onbepaald"), with its 14 days. Contesting a traffic fine depends
    # on the stage (read in full on 2026-11-20): immediate collection with the offender's consent (Road Traffic Act art. 65),
    # the prosecutor's settlement (Code of Criminal Procedure art. 216bis) and, when that sum is not paid in time, the
    # prosecutor's payment order (art. 65/1: 30 days from receipt to pay or to appeal to the police court). Matched: a payment
    # order with a traffic word, or a named traffic fine with contesting it. A bailiff's order to pay for a civil debt, a
    # parking or GAS fine (municipal regimes) and a GDPR fine ("Bußgeld" alone) do not match.
    PAYMENT_ORDER_WORD = /(?<![[:alnum:]])(?:bevel\s+tot\s+betal\p{L}*|betalingsbevel\p{L}*|ordres?\s+de\s+paiement|zahlungsbefehl\p{L}*|zahlungsaufforderung\p{L}*|payment\s+orders?)(?![[:alnum:]])/iu
    TRAFFIC_WORD = /(?<![[:alnum:]])(?:verkeer\p{L}*|snelheid\p{L}*|\p{L}*flits\p{L}*|\p{L}*boete\p{L}*|politierechtbank\p{L}*|proces-verbaal|pv|parket|amendes?|infractions?\s+routi[eè]res?|exc[eè]s\s+de\s+vitesse|radar\p{L}*|tribunal\s+de\s+police|parquet|traffic|speeding|speed\s+camera|fines?|police\s+court|verkehr\p{L}*|bu(?:ß|ss)geld\p{L}*|strafzettel\p{L}*|geschwindigkeit\p{L}*|blitzer\p{L}*|polizeigericht\p{L}*)(?![[:alnum:]])/iu
    TRAFFIC_FINE_WORD = /(?<![[:alnum:]])(?:verkeersboete\p{L}*|flitsboete\p{L}*|snelheids\p{L}+|verkeersovertreding\p{L}*|geflitst|flitspa(?:al|len)|trajectcontrole\p{L}*|te\s+snel\s+(?:rijden|gereden|reed|reden)|onmiddellijke\s+inning|amendes?\s+(?:de\s+(?:roulage|circulation)|routi[eè]res?|pour\s+exc[eè]s\s+de\s+vitesse)|exc[eè]s\s+de\s+vitesse|perception\s+imm[ée]diate|verkehrsbu(?:ß|ss)\p{L}*|geschwindigkeitsbu(?:ß|ss)\p{L}*|geschwindigkeitsüberschreitung\p{L}*|strafzettel\p{L}*|blitzer\p{L}*|sofortige\s+erhebung|speeding|speed\s+camera|(?:traffic|speeding)\s+(?:fines?|tickets?))(?![[:alnum:]])/iu
    FINE_CONTEST_WORD = /(?<![[:alnum:]])(?:betwist\p{L}*|bezwaar\p{L}*|aanvecht\p{L}*|beroep|niet\s+akkoord|het\s+niet\s+eens|oneens|contest\p{L}*|recours|appeal\p{L}*|dispute\p{L}*|challeng\p{L}*|fight(?:ing)?|einspruch\p{L}*|widerspruch\p{L}*|anfecht\p{L}*|wehre\p{L}*)(?![[:alnum:]])/iu
    TRAFFIC_FINE_CONTEST_PATTERN = Regexp.union(
      /\A(?=.*#{PAYMENT_ORDER_WORD.source})(?=.*#{TRAFFIC_WORD.source}).*\z/imu,
      /\A(?=.*#{TRAFFIC_FINE_WORD.source})(?=.*#{FINE_CONTEST_WORD.source}).*\z/imu
    )

    # Sol 2026-11-20 01:05:24Z (catalogue 1671 and 2876): the party's objection came back as an objection to the judge's
    # refusal, with EU AI Act cards; the summoned witness got no duty to appear, with military aircrew cards. Positive
    # authorities (read in full NL and FR, 2026-11-20): Judicial Code (1967101055) art. 915-916 (witness proof of a
    # precise, relevant fact, if admissible; the court's own motion), 925-926 and 928-929 (a civil summons, failure to
    # appear, refusal to testify, a lawful reason such as professional secrecy); Code of Criminal Procedure (1808111701)
    # art. 80-81 (a summons by the investigating judge, lawful excuse).
    WITNESS_WORD = /(?<![[:alnum:]])(?:getuig\p{L}*|t[ée]moi(?:n|gn)\p{L}*|zeug(?:e|en|in)\p{L}*|aussag\p{L}*|witness\p{L}*|testif\p{L}*)(?![[:alnum:]])/iu
    PARTY_OBJECTION_WORD = /(?<![[:alnum:]])(?:als\s+partij|tegenpartij|en\s+tant\s+que\s+partie|partie\s+adverse|als\s+partei|gegenpartei|as\s+a\s+party|opposing\s+party)(?![[:alnum:]])/iu
    OBJECTION_WORD = /(?<![[:alnum:]])(?:bezwaar\p{L}*|verzet\p{L}*|m['’]\s*opposer|s['’]\s*opposer|opposition|widersprech\p{L}*|widerspruch\p{L}*|object\p{L}*|oppos\p{L}*)(?![[:alnum:]])/iu
    SUMMONED_OR_REFUSE_WORD = /(?<![[:alnum:]])(?:opgeroepen|oproeping\p{L}*|gedagvaard|dagvaarding\p{L}*|weiger\p{L}*|convoqu\p{L}*|cit[ée]e?s?|citation\p{L}*|refus\p{L}*|geladen|ladung\p{L}*|vorgeladen|verweiger\p{L}*|summon\p{L}*|subpoena\p{L}*|refuse\p{L}*)(?![[:alnum:]])/iu
    PARTY_WITNESS_OBJECTION_PATTERN = /\A(?=.*#{WITNESS_WORD.source})(?=.*#{PARTY_OBJECTION_WORD.source})(?=.*#{OBJECTION_WORD.source}).*\z/imu
    WITNESS_DUTY_PATTERN = /\A(?!.*#{PARTY_OBJECTION_WORD.source})(?=.*#{WITNESS_WORD.source})(?=.*#{SUMMONED_OR_REFUSE_WORD.source}).*\z/imu

    # Sol 2026-11-20 00:21:18Z (#1884): an answer on contesting a collective dismissal linked "artikel 67" to the
    # Employment Contracts Act, the only article 67 retrieved, while art. 69 of the act of 13 February 1998 (1998012088)
    # means its own art. 67, third paragraph: the registered letter within 30 days. Art. 62 and 66 to 69 (read in full
    # NL and FR, 2026-11-20) give the definition, the information and consultation conditions, the contest, the
    # suspended notice and the reinstatement, so the linker finds the right article 67 or, with both present and no law
    # named, leaves the reference unlinked. "Renault" alone is a car brand and does not match.
    COLLECTIVE_DISMISSAL_PATTERN = /(?<![[:alnum:]])(?:collectie(?:f|ve)\s+ontslag\p{L}*|collectieve\s+ontslagen|renault[-\s]?(?:wet|procedure)|wet[-\s]renault|licenciements?\s+collectifs?|loi[-\s]renault|proc[ée]dure[-\s]renault|massenentlassung\p{L}*|kollektive[nmrs]?\s+entlassung\p{L}*|renault[-\s](?:verfahren|gesetz)|renault\s+(?:procedure|law)|collective\s+(?:dismissals?|redundanc\p{L}*|layoffs?))(?![[:alnum:]])/iu

    # Sol 2026-11-20 10:13:42Z (#2065 "Raad voor Vergunningsbetwistingen?", catalogue 863): both live answers gave an
    # objection during the public inquiry as a normal precondition. The Omgevingsvergunningsdecreet (2014036510) art. 105
    # (read in full NL and FR, 2026-11-20) still prints that paragraph, but footnote (5) records that GwH 46/2019 of 14
    # March 2019 annulled the inserting art. 151, 3° (judgment read in full: the dictum annuls arts. 133, 2°, and 151,
    # 3°, effects not maintained, B.7.3). The exhaustion of the organised administrative appeal (art. 105, § 2, second
    # subparagraph) still applies. "Conseil des litiges relatifs aux permis" is the catalogue's French wording (row 863).
    PERMIT_COUNCIL_PATTERN = /(?<![[:alnum:]])(?:raad\s+voor\s+vergunningsbetwistingen|rvvb|conseil\s+(?:pour\s+les|des)\s+contestations\s+des\s+autorisations|conseil\s+des\s+litiges\s+relatifs\s+aux\s+permis|rat\s+f(?:ü|ue)r\s+genehmigungsstreitigkeiten|council\s+for\s+permit\s+disputes)(?![[:alnum:]])/i

    # Sol 2026-11-20 01:05:24Z (#1988): a recidivism answer said that the whole of Book I art. 60 was annulled, after
    # the Justel note "dit artikel vernietigd". Read in full on 2026-11-20: GwH 29 January 2026, nr. 14/2026, whose
    # dictum annuls only the second subparagraph (B.56: the first stands), and the law of 16 March 2026 (2026002189)
    # art. 19, in force with Book I on 1 September 2026 (its art. 127), which amended the first subparagraph and put a new
    # second subparagraph in the place of the annulled one. Matched: recidivism in criminal law in four languages; not
    # traffic recidivism (the road traffic law has its own rules) and not the relapse of an illness. The context and
    # exclusion words are plain substrings ("wegverkeer", "gevangenisstraf"), which keeps the match linear.
    RECIDIVISM_TERM = /(?<![[:alnum:]])(?:r[eé]cidiv\p{L}*|wettelijke\s+herhaling|staat\s+van\s+herhaling|r(?:ü|ue)ckf(?:ä|ae)llig\p{L}*|r(?:ü|ue)ckfallt(?:ä|ae)ter\p{L}*|wiederholungst(?:ä|ae)ter\p{L}*|repeat\s+offen(?:ces?|ses?|ders?|ding)|re-?offend\p{L}*)(?![[:alnum:]])/iu
    # "Herhaling" and "Rückfall" also mean a repetition or a relapse: they count with a criminal-law word only.
    RECIDIVISM_WEAK_TERM = /(?<![[:alnum:]])(?:herhaling|r(?:ü|ue)ckfall)(?![[:alnum:]])/iu
    RECIDIVISM_CRIMINAL_CONTEXT = /straf|misdri|veroordel|delict|dader|verurteil|delikt|t(?:ä|ae)ter/iu
    RECIDIVISM_EXCLUDED = /verkeer|rijbewijs|rijverbod|circulation|routi[eè]r|permis\s+de\s+conduire|verkehr|f(?:ü|ue)hrerschein|fahrverbot|traffic|driving|ziekte|kanker|tumou?r|medisch|maladie|cancer|m[ée]dical|krankheit|krebs|medizin|illness|disease|medical/iu
    RECIDIVISM_PATTERN = /\A(?!.*(?:#{RECIDIVISM_EXCLUDED.source}))(?:(?=.*#{RECIDIVISM_TERM.source})|(?=.*#{RECIDIVISM_WEAK_TERM.source})(?=.*(?:#{RECIDIVISM_CRIMINAL_CONTEXT.source})))/imu

    # Sol 2026-11-20 13:46:27Z (with #1988): Book II art. 586, receiving a state secret without authority. The consolidated
    # text (Justel, update through 2 April 2026) still prints the wording GwH 14/2026 annulled; art. 110 of the law of
    # 16 March 2026 (2026002189, read in full NL and FR) put a new art. 586 in its place, in force with Book II on
    # 1 September 2026. Matched: a state secret in four languages.
    STATE_SECRET_PATTERN = /(?<![[:alnum:]])(?:staatsgeheim\p{L}*|secrets?\s+d['’]\s*[ée]tat|staatsgeheimnis\p{L}*|state\s+secrets?)(?![[:alnum:]])/iu

    # Sol 2026-11-21 10:54:53Z (#149 "Aangifte arbeidsongeval termijn?"): the answer gave a five-day maritime deadline and
    # missed the ordinary private-sector one. Art. 62 of the Industrial Accidents Act (1971041001) leaves the term to the
    # King; the royal decree of 12 March 2003 (2003022292) art. 2 (read in full NL and FR, 2026-11-21) sets eight days from
    # the day after the accident, and a minor accident entered in the register only once it worsens. That decree covers the
    # private sector, so a question about a civil servant is left to the public-sector rules.
    # Sol 2026-11-22 06:00:58Z: "publieke sector" was missed, and contesting a refused accident is an appeal, not the
    # report: both are left out. A refusal alone is not an appeal ("mijn werkgever weigert het aan te geven" still asks
    # about the report).
    INDUSTRIAL_ACCIDENT_EXCLUDED = /(?:ambtena\p{L}*|openbare\s+sector|publieke\s+sector|overheid\p{L}*|lokale\s+besturen|statutair\p{L}*|fonction\s+publique|secteur\s+public|service\s+public|fonctionnaire\p{L}*|agents?\s+statutaires?|beamte\p{L}*|(?:ö|oe)ffentlich\p{L}*\s+(?:dienst|sektor)|public\s+(?:sector|service)|civil\s+servants?)/iu
    INDUSTRIAL_ACCIDENT_APPEAL = /(?<![[:alnum:]])(?:betwist\p{L}*|aanvecht\p{L}*|afwijzing\p{L}*|afgewezen|beroep\s+(?:aantekenen|instellen|gaan)|hoger\s+beroep|contest\p{L}*|recours|rejet\p{L}*|widerspruch\p{L}*|anfecht\p{L}*|abgelehnt|ablehnung\p{L}*|appeal\p{L}*|disput\p{L}*|reject\p{L}*)(?![[:alnum:]])/iu
    # Sol 2026-11-22 06:35:42Z: "Mon employeur conteste mon accident du travail. Comment le déclarer moi-même ?"
    # the employer disputes the accident and the reader asks to report it: a worker declaring the accident themself
    # is no appeal. Art. 62, al. 2, of the Industrial Accidents Act (1971041001, read in full NL and FR, 2026-11-22)
    # lets the victim or the rights holders declare it; the eight days of the decree's art. 2 bind the employer, its
    # appointee or agent.
    INDUSTRIAL_ACCIDENT_SELF_REPORT = /(?<![[:alnum:]])(?:zelf\s+(?:\p{L}+\s+){0,3}(?:aan\s+te\s+geven|aangeven|aangifte\p{L}*|te\s+melden|melden)|(?:aan\s+te\s+geven|aangeven|aangifte\s+doen|te\s+melden|melden)\s+(?:\p{L}+\s+){0,3}zelf|d[ée]clar\p{L}*\s+(?:\p{L}+\s+){0,3}moi[-\s]m[êe]me|moi[-\s]m[êe]me\s+(?:\p{L}+\s+){0,3}d[ée]clar\p{L}*|selbst\s+(?:\p{L}+\s+){0,3}(?:melden|anzeigen)|(?:melden|anzeigen)\s+(?:\p{L}+\s+){0,3}selbst|(?:report|declare|notify)\p{L}*\s+(?:\p{L}+\s+){0,3}myself)(?![[:alnum:]])/iu
    INDUSTRIAL_ACCIDENT_REPORT_PATTERN = /\A(?!.*#{INDUSTRIAL_ACCIDENT_EXCLUDED.source})(?:(?=.*#{INDUSTRIAL_ACCIDENT_SELF_REPORT.source})|(?!.*#{INDUSTRIAL_ACCIDENT_APPEAL.source}))(?=.*(?<![[:alnum:]])(?:arbeidsongeval\p{L}*|ongeval\s+op\s+(?:het\s+)?werk|accidents?\s+du\s+travail|arbeitsunf(?:a|ä)ll\p{L}*|(?:workplace|occupational|industrial|work)\s+accidents?)(?![[:alnum:]]))(?=.*(?<![[:alnum:]])(?:aangifte\p{L}*|aangeven|aangegeven|melden|melding\p{L}*|gemeld|termijn\p{L}*|binnen\s+hoeveel|d[ée]clar\p{L}*|signal\p{L}*|d[ée]lai\p{L}*|meld\p{L}*|anzeig\p{L}*|frist\p{L}*|report\p{L}*|deadline|notif\p{L}*)(?![[:alnum:]]))/imu

    # Sol 2026-11-21 10:54:53Z (#2158 "Zijn algemene voorwaarden altijd bindend?"): both answers came from the postal
    # money-order rules and missed the general rule. Civil Code Book 5 (2022A32058) art. 5.23 (read in full NL and FR,
    # 2026-11-21): the other party's actual knowledge of the general terms, or at least the opportunity to take actual
    # knowledge, and their acceptance; negotiated terms prevail; offer and acceptance referring to different general terms.
    # Sol 2026-11-22 06:00:58Z: "de algemene voorwaarden om een werkloosheidsuitkering te krijgen" are the conditions
    # of a benefit, not contract terms: a question about a benefit, a permit or what it takes to obtain one is left out.
    # Sol 2026-11-22 06:35:42Z: "... and want to obtain a refund?" is relief sought from the seller: obtaining alone
    # excludes nothing, only the benefit and permit words do.
    GENERAL_TERMS_EXCLUDED = /(?<![[:alnum:]])(?:werkloosheid\p{L}*|subsidie\p{L}*|toelage\p{L}*|kinderbijslag|groeipakket|leefloon|tegemoetkoming\p{L}*|vergunning\p{L}*|toelating\p{L}*|allocation\p{L}*|ch[ôo]mage|subside\p{L}*|subvention\p{L}*|revenu\s+d.int[ée]gration|permis|arbeitslos\p{L}*|zulage\p{L}*|beihilfe\p{L}*|f(?:ö|oe)rder\p{L}*|genehmigung\p{L}*|allowance\p{L}*|subsid\p{L}*|permits?(?![[:alnum:]])(?!\s+(?:me|us|you|him|her|them|buyers?|customers?|consumers?|the\s+(?:buyer|customer|consumer)s?|to)(?![[:alnum:]]))|eligib\p{L}*)(?![[:alnum:]])/iu
    GENERAL_TERMS_CORE = /(?<![[:alnum:]])(?:algemene\s+(?:verkoops?|leverings?|contract)?voorwaarden|conditions\s+g[ée]n[ée]rales|allgemeinen?\s+gesch(?:ä|ae)ftsbedingungen|general\s+terms(?:\s+and\s+conditions)?|standard\s+terms(?:\s+and\s+conditions)?|terms\s+and\s+conditions)(?![[:alnum:]])/iu
    # Sol 2026-11-22 09:33:40Z: an insurer's contractual payout ("uitkering", "benefit") is what its general terms
    # govern, not a social benefit; the payout words leave a question out only when no private insurer is named.
    GENERAL_TERMS_PAYOUT = /(?<![[:alnum:]])(?:uitkering\p{L}*|benefit\p{L}*)(?![[:alnum:]])/iu
    GENERAL_TERMS_INSURER = /(?<![[:alnum:]])(?:verzekeraar\p{L}*|verzekeringsmaatschappij\p{L}*|(?:verzekerings)?polis\p{L}*|verzekeringsovereenkomst\p{L}*|assureur\p{L}*|compagnies?\s+d.assurances?|polices?\s+d.assurances?|contrats?\s+d.assurances?|versicherer\p{L}*|versicherungsgesellschaft\p{L}*|versicherungsvertr(?:a|ä)g\p{L}*|insurer\p{L}*|insurance\s+(?:company|companies|policy|policies|contract)s?)(?![[:alnum:]])/iu
    GENERAL_TERMS_PATTERN = /\A(?!.*#{GENERAL_TERMS_EXCLUDED.source})(?!(?!.*#{GENERAL_TERMS_INSURER.source}).*#{GENERAL_TERMS_PAYOUT.source})(?=.*#{GENERAL_TERMS_CORE.source})/imu

    # Sol 2026-11-21 10:54:53Z (#1151, doorstep sales): the answer gave the deadline to return the goods and missed the
    # 14 days to notify the withdrawal. Code of Economic Law (2013A11134) arts. VI.67, VI.69 and VI.71 (read in full NL and
    # FR, 2026-11-21): 14 days from the contract (services) or the physical possession of the goods; a notice sent within
    # the period is in time; the goods go back within 14 days after the notice. Distance contracts keep their own pins.
    # Sol 2026-11-22 06:00:58Z: "Mag een gerechtsdeurwaarder aan de deur komen?" and a sale by telephone matched. A
    # sale named as such counts on its own; "aan de deur", "démarchage", "doorstep" and the like only beside a sale or
    # contract word. "Bellen" stays allowed: at the door it is the doorbell.
    OFF_PREMISES_STRONG = /(?<![[:alnum:]])(?:colportage|huis[-\s]aan[-\s]huis(?:verkoop|verkoper)\p{L}*|deur[-\s]aan[-\s]deur(?:verkoop|verkoper)\p{L}*|buiten\s+(?:de\s+|zijn\s+|haar\s+|hun\s+|een\s+)?verkoopruimte\p{L}*|hors\s+[ée]tablissement|d[ée]marchage\s+[àa]\s+domicile|vente\s+[àa]\s+domicile|haust(?:ü|ue)r(?:gesch(?:ä|ae)ft|verkauf|vertrag)\p{L}*|au(?:ß|ss)erhalb\s+von\s+gesch(?:ä|ae)ftsr(?:ä|ae)umen|off[-\s]premises|doorstep\s+(?:sale|selling|seller|contract)s?|door[-\s]to[-\s]door\s+(?:sale|selling|seller|salesman|salesperson|contract)s?)(?![[:alnum:]])/iu
    OFF_PREMISES_WEAK = /(?<![[:alnum:]])(?:aan\s+(?:de|je|mijn|uw)\s+(?:voor)?deur|huis[-\s]aan[-\s]huis|deur[-\s]aan[-\s]deur|porte[-\s][àa][-\s]porte|[àa]\s+(?:mon|votre|son)\s+domicile|haust(?:ü|ue)r|an\s+der\s+(?:haus)?t(?:ü|ue)r|door[-\s]to[-\s]door|doorstep|at\s+(?:my|the|your)\s+(?:front\s+)?door)(?![[:alnum:]])/iu
    OFF_PREMISES_SALE = /(?<![[:alnum:]])(?:(?:ver)?ko(?:o|c)ht\p{L}*|(?:ver)?kopen|koop\p{L}*|verkoper\p{L}*|bestel\p{L}*|abonnement\p{L}*|contract\p{L}*|overeenkomst\p{L}*|herroep\p{L}*|annul\p{L}*|opzeg\p{L}*|aankoop\p{L}*|vente\p{L}*|vend\p{L}*|achat\p{L}*|achet\p{L}*|contrat\p{L}*|r[ée]tract\p{L}*|kauf\p{L}*|gekauft|verkauf\p{L}*|vertrag\p{L}*|widerruf\p{L}*|sale\p{L}*|sold|sell\p{L}*|bought|buy\p{L}*|purchas\p{L}*|subscription\p{L}*|cancel\p{L}*|withdraw\p{L}*)(?![[:alnum:]])/iu
    # Sol 2026-11-22 06:35:42Z: "Een verkoper verkocht mij aan de deur een telefoon" sold a telephone at the door: the
    # telephone counts only as the channel (per telefoon, téléphonique, am Telefon, by phone, a call), never as the goods.
    OFF_PREMISES_PHONE = /(?<![[:alnum:]])(?:(?:per|via(?:\s+de)?|over\s+de|aan\s+de|op\s+de)\s+telefoon|telefonisch\p{L}*|telefoneer\p{L}*|telefoneren|getelefoneerd|telefoongesprek\p{L}*|telefoontje\p{L}*|telefoonverkoop\p{L}*|opgebeld|opbellen|belde\s+(?:me|mij|ons|hem|haar)\s+op|(?:par|au)\s+t[ée]l[ée]phone|t[ée]l[ée]phoniqu\p{L}*|t[ée]l[ée]phon(?:er|é(?:e|s|es)?|ait|aient|ant)|(?:am|per)\s+telefon|telefonier\p{L}*|anruf\p{L}*|angerufen|telefonverkauf\p{L}*|telefonwerbung|(?:by|over\s+the|on\s+the)\s+(?:tele)?phone|(?:tele)?phone\s+calls?|(?:tele)?phoned|cold[-\s]call\p{L}*|tele(?:marketing|sales))(?![[:alnum:]])/iu
    # Sol 2026-11-22 09:08:02Z: a seller who called first and concluded the sale at the buyer's door made a doorstep
    # sale; the telephone leaves a question out only as canvassing without a door ("démarchage téléphonique").
    OFF_PREMISES_CANVASS = /(?<![[:alnum:]])d[ée]marchage(?![[:alnum:]])/iu
    # Sol 2026-11-22 09:33:40Z: where the contract was formed decides; a door named only as the place the goods were
    # delivered says nothing about it ("telefonisch gekocht en aan de deur geleverd"). A door counts unless a delivery
    # word comes before it in its clause or follows it within 25 characters.
    OFF_PREMISES_DELIVERY = /(?<![[:alnum:]])(?:(?:ge|af|thuis)?lever(?:d|de|den|en|t|ing|ingen)?|bezorg\p{L}*|koerier\p{L}*|pakket\p{L}*|postbode\p{L}*|livr(?:é|ée|és|ées|er|aison|eur|ait)|colis|facteur|(?:ge)?liefer(?:n|t|te|ten|ung)?|zustell\p{L}*|zugestellt|paket\p{L}*|deliver\p{L}*|courier\p{L}*|parcel\p{L}*|postman|shipped|shipping)(?![[:alnum:]])/iu
    OFF_PREMISES_DOOR = /(?:\A|[.;!?\n])(?:(?!#{OFF_PREMISES_DELIVERY.source})[^.;!?\n])*?#{OFF_PREMISES_WEAK.source}(?![^.;!?\n]{0,25}?#{OFF_PREMISES_DELIVERY.source})/iu
    # Sol 2026-11-23 15:53:08Z: "Ik heb bij mij thuis online een abonnement afgesloten" is no off-premises contract:
    # the consumer's home counts only where a trader came there (a seller, a representative, "kwam", "langs"), and a
    # delivery to the home says nothing of where the contract was formed (the door's rule above).
    OFF_PREMISES_HOME = /(?<![[:alnum:]])(?:bij\s+(?:mij|ons|u|jou)\s+(?:thuis|aan\s+huis)|chez\s+(?:moi|nous)|
                         bei\s+(?:mir|uns)\s+zu\s*hause|at\s+(?:my|our)\s+(?:home|house))(?![[:alnum:]])/iux
    OFF_PREMISES_VISITOR = /(?<![[:alnum:]])(?:verkoper\p{L}*|handelaar\p{L}*|vertegenwoordiger\p{L}*|colporteur\p{L}*|komt|komen|
                            kwam|kwamen|gekomen|langs|langsgekomen|bezoek\p{L}*|bezocht|vendeu\p{L}*|commercia(?:l|ux)|
                            repr[ée]sentant\p{L}*|d[ée]marcheu\p{L}*|venu\p{L}*|verk[äa]ufer\p{L}*|vertreter\p{L}*|
                            h[äa]ndler\p{L}*|kam|besuch\p{L}*|seller\p{L}*|salesm[ae]n|salesperson\p{L}*|sales\s+rep\p{L}*|
                            trader\p{L}*|came|visit\p{L}*)(?![[:alnum:]])/iux
    # Sol 2026-11-24 01:24:47Z: "Ik heb bij mij thuis online een stofzuiger gekocht. De verkoper weigert ..." names the
    # seller in another sentence of a purchase made online. The home counts as the place of the contract only where no
    # online channel is named.
    OFF_PREMISES_ONLINE = /(?<![[:alnum:]])(?:online|via\s+(?:het\s+)?internet|op\s+(?:het\s+)?internet|over\s+(?:het\s+)?internet|
                           op\s+(?:de|een|hun|zijn|haar)\s+website|webshop\p{L}*|webwinkel\p{L}*|en\s+ligne|(?:sur|par)\s+internet|
                           sur\s+(?:le|leur|son|un)\s+site|im\s+internet|[üu]ber\s+das\s+internet|on\s+(?:the|their|a)\s+website|
                           (?:on|over)\s+the\s+internet)(?![[:alnum:]])/iux
    # Sol 2026-11-24 06:57:43Z: "Ik boekte de afspraak online. De verkoper kwam bij mij thuis en daar ondertekenden wij
    # het contract" is a home visit: an online channel counts against the home only in the home's own sentence.
    OFF_PREMISES_HOME_VISIT = /(?:\A|[.;!?\n])(?![^.;!?\n]*?#{OFF_PREMISES_ONLINE})(?:(?!#{OFF_PREMISES_DELIVERY.source})[^.;!?\n])*?#{OFF_PREMISES_HOME}(?![^.;!?\n]{0,25}?#{OFF_PREMISES_DELIVERY.source})/iu
    # Sol 2026-11-23 07:14:35Z: the withdrawal rule holds between a trader and a consumer, so a question about the
    # seller's permit to sell at the door ("Heb ik een vergunning nodig voor colportage?") is not this topic, unless it
    # also asks about withdrawing, cancelling, a refund or the buyer's rights. Sol 2026-11-23 14:42:44Z: "Heb ik een
    # vergunning nodig voor colportage bij consumenten?" names the seller's customers, not a buyer's question, so a
    # consumer counts only as the holder of the rights asked about ("welke rechten heeft de consument").
    OFF_PREMISES_PERMIT = /(?<![[:alnum:]])(?:\p{L}*vergunning\p{L}*|machtiging\p{L}*|leurkaart\p{L}*|ambulant\p{L}*|permis|
                           autorisation\s+(?:de|d['’]|pour)|genehmigung\p{L}*|reisegewerbe\p{L}*|gewerbeschein\p{L}*|
                           gewerbeerlaubnis\p{L}*|permits?|licen[cs]e\p{L}*|authori[sz]ation\s+(?:to|for))(?![[:alnum:]])/iux
    OFF_PREMISES_BUYER = /(?<![[:alnum:]])(?:herroep\p{L}*|bedenktijd|annul\p{L}*|opzeg\p{L}*|ontbind\p{L}*|terugbetal\p{L}*|
                          terugstur\p{L}*|terugzend\p{L}*|(?:mijn|onze|zijn|haar|uw)\s+rechten|consumentenrecht\p{L}*|
                          rechten\s+(?:van|heeft|hebben)\s+(?:de\s+|een\s+)?(?:consument|koper)\p{L}*|r[ée]tract\p{L}*|
                          r[ée]sili\p{L}*|rembours\p{L}*|(?:mes|nos|ses|vos)\s+droits|
                          droits\s+(?:du|des|d['’]un|a\s+le)\s+(?:consommat|achet)\p{L}*|widerruf\p{L}*|r[üu]cktritt\p{L}*|
                          k[üu]ndig\p{L}*|erstatt\p{L}*|(?:meine|unsere|ihre)\s+rechte|verbraucherrecht\p{L}*|
                          rechte\s+(?:des|der|eines|hat\s+der|hat\s+ein)\s+(?:verbraucher|k[äa]ufer)\p{L}*|cancel\p{L}*|
                          withdraw\p{L}*|refund\p{L}*|(?:my|our|your)\s+rights|(?:consumer|buyer)(?:s|['’]s|s['’])?\s+rights|
                          rights\s+(?:of|does|do)\s+(?:the\s+|a\s+)?(?:consumer|buyer)\p{L}*)(?![[:alnum:]])/iux
    # Sol 2026-11-30 22:54:28Z and 22:59:53Z: a comparison of the two channels can name the second one as "außerhalb der
    # Geschäftsräume", "en dehors des locaux (commerciaux)" or "outside the business premises", words that can also say
    # where an online order was delivered ("livré en dehors des locaux de mon employeur"). Such a place names the channel
    # when the conclusion of a contract stands beside it in its sentence, no delivery word between them, and no delivery
    # word follows the place first ("einem außerhalb der Geschäftsräume geschlossenen Vertrag", "un contrat conclu en
    # dehors des locaux commerciaux"; not "die Ware außerhalb der Geschäftsräume meines Arbeitgebers geliefert").
    OFF_PREMISES_PLACE = /(?:au(?:ß|ss)erhalb\s+der\s+gesch(?:ä|ae)ftsr(?:ä|ae)ume|(?:en\s+)?dehors\s+des\s+locaux|hors\s+des\s+locaux|
                          en\s+dehors\s+de\s+l['’]\s*[ée]tablissement|outside\s+(?:the\s+|a\s+)?(?:trader['’]s\s+|business\s+)?premises)/iux
    OFF_PREMISES_CONCLUDED = /(?<![[:alnum:]])(?:(?:ab)?geschlossen\p{L}*|vertr(?:a|ä)g(?:e|en|es|s)?|gesloten|afgesloten|aangegaan|
                              overeenkomst(?:en)?|conclu(?:e|s|es)?|souscrit\p{L}*|sign[ée](?:e|s|es)?|contrats?|ondertekend|
                              unterschrieben|concluded|signed|contracts?)(?![[:alnum:]])/iux
    # The parts are embedded whole (#{...}), each with its own flags.
    OFF_PREMISES_CONTRACTED_PLACE = /#{OFF_PREMISES_PLACE}(?:(?!#{OFF_PREMISES_DELIVERY})[^.;?!\n]){0,40}?#{OFF_PREMISES_CONCLUDED}|
                                     #{OFF_PREMISES_CONCLUDED}(?:(?!#{OFF_PREMISES_DELIVERY})[^.;?!\n]){0,40}?#{OFF_PREMISES_PLACE}
                                     (?!(?:(?!#{OFF_PREMISES_CONCLUDED})[^.;?!\n]){0,40}?#{OFF_PREMISES_DELIVERY})/iux
    OFF_PREMISES_PATTERN = /\A(?!(?=.*#{OFF_PREMISES_PERMIT})(?!.*#{OFF_PREMISES_BUYER}))(?:(?=.*#{OFF_PREMISES_STRONG.source})|(?=.*#{OFF_PREMISES_CONTRACTED_PLACE})|(?=.*?#{OFF_PREMISES_DOOR.source})(?=.*#{OFF_PREMISES_SALE.source})|(?!.*#{OFF_PREMISES_PHONE.source})(?=.*#{OFF_PREMISES_CANVASS.source})(?=.*#{OFF_PREMISES_SALE.source})|(?=.*?#{OFF_PREMISES_HOME_VISIT.source})(?=.*#{OFF_PREMISES_VISITOR})(?=.*#{OFF_PREMISES_SALE.source}))/imu
    # Sol 2026-11-23 15:08:27Z (live 1.1.95): "Een handelaar komt op 3 maart 2026 bij mij thuis, buiten zijn
    # verkoopruimte. [...] Ik ontvang de verplichte informatie over het herroepingsrecht pas op 10 maart 2027. [...] Op welke
    # datum verstrijkt mijn herroepingstermijn?" got the distance contract's VI.47 and VI.48 and neither VI.67 nor VI.68.
    # "Buiten zijn verkoopruimte" and "bij mij thuis" name the place now, and a question about the information on the
    # withdrawal right also gets VI.68 (late or missing information, read in full NL and FR on 2026-11-23).
    OFF_PREMISES_INFORMATION = /(?<![[:alnum:]])(?:informatie\p{L}*|inlichting\p{L}*|ge[ïi]nformeerd|information\p{L}*|
                                inform[ée]\p{L}*|informiert|belehr\p{L}*|widerrufsbelehrung\p{L}*|informed)(?![[:alnum:]])/iux
    # Anchored at the start, as the pins' lookahead guard requires (LegalChatbotLookaheadAnchorTest)
    OFF_PREMISES_LATE_INFORMATION_PATTERN = /\A(?=.*#{OFF_PREMISES_INFORMATION})#{OFF_PREMISES_PATTERN.source.delete_prefix('\A')}/imu
    # Sol 19:11:40Z: who died decides. A landlord's death leaves the lease in place (Woninghuurdecreet art. 42, § 1;
    # Walloon decree of 15 March 2018 art. 36, since that decree repealed art. 1742 for a Walloon residential lease; old
    # Civil Code art. 1742, which the Brussels Housing Code departs from only at the tenant's death); the tenant's death
    # is what ends it in each region.
    # Sol 23:31:33Z: "Ik ben huurder en mijn verhuurder is overleden" names both parties. A tenant's death needs no
    # landlord named between the tenant and the death word. (The landlord's side needs no mirror rule: a tenant named in
    # its gap is a tenant death, which decides.) A landlord's death also needs a lease word: "De eigenaar van het
    # bedrijf is overleden" asks nothing about a lease.
    LANDLORD_NOUN = /(?<![[:alpha:]])(?:verhuurder|huisbaas|eigenaar|bailleur|propri[ée]taire|vermieter|landlord|owner)/iu
    TENANT_NOUN = /(?<![[:alpha:]])(?:huurder|locataire|mieter|tenant)/iu
    # Sol 2026-11-23 03:45:46Z: "na het overlijden van mijn verhuurder" names whose death it is, even after a tenant
    # ("Wat moet ik als huurder doen na het overlijden van mijn verhuurder?"), so a tenant's death word may not be one the
    # landlord owns; and "deceased" and "passed away" are death words for either party.
    DIED_WORD = /(?:overl(?:ij|e)\p{L}*|gestorven|sterft|stierf|d[ée]c[èe]s|d[ée]c[ée]d\p{L}*|deceased|passed\s+away|(?:dood|meurt|mort|stirbt|gestorben|verstorben|died|dies|death)(?![[:alpha:]]))/iu
    # Sol 2026-11-23 05:02:05Z: "Que doit faire le locataire après le décès de ma propriétaire ?" is the landlord's death,
    # but "de ma" was not read as naming whose death it is. Each article and possessive of the four languages now is.
    # One line, not /x: its source is interpolated into DEATH_OF and TENANT_DIED.
    OF_PARTY = /\s+(?:van\s+(?:de|het|een|mijn|onze|zijn|haar|hun|uw|je|jouw)\s+|du\s+|des\s+|d['’]\s*(?:une?\s+)?|de\s+(?:la|mon|ma|mes|notre|nos|son|sa|ses|leur|leurs|votre|vos|ton|ta|tes)\s+|de\s+l['’]\s*|(?:der|dem|eines|einer|meines|meiner|unseres|unserer|seines|seiner|ihres|ihrer|deines|deiner)\s+|of\s+(?:the|an?|my|our|his|her|their|your)\s+)/iu
    DEATH_OF = /(?:overlijden|d[ée]c[èe]s|tod|death)#{OF_PARTY.source}/iu
    LANDLORD_DIED = /#{LANDLORD_NOUN.source}\p{L}*[^.?!]{0,40}?#{DIED_WORD.source}|#{DEATH_OF.source}#{LANDLORD_NOUN.source}/iu
    TENANT_DIED = /#{TENANT_NOUN.source}\p{L}*(?:(?!#{LANDLORD_NOUN.source})[^.?!]){0,40}?#{DIED_WORD.source}(?![[:alpha:]])(?!#{OF_PARTY.source}#{LANDLORD_NOUN.source})|#{DEATH_OF.source}#{TENANT_NOUN.source}/iu
    LEASE_WORD = /(?<![[:alpha:]])(?:(?:ver)?huur\p{L}*|huisbaas\p{L}*|bail|baux|locataire\p{L}*|bailleur\p{L}*|(?:ver)?miet\p{L}*|lease\p{L}*|tenan\p{L}*|landlord\p{L}*|rent(?:al|ed|ing)?(?![[:alpha:]]))/iu
    LANDLORD_DEATH_PATTERN = /\A(?=.*(?:#{LANDLORD_DIED.source}))(?!.*(?:#{TENANT_DIED.source}))(?=.*#{LEASE_WORD.source})/imu
    # #978 (Sol 2026-11-22 13:20:48Z and 17:42:33Z): the tenant's death ends a residential lease differently in each
    # region, and the answer gave Brussels only a Housing Fund scheme. The ordinary rule of each region: Flanders,
    # Woninghuurdecreet art. 42; Wallonia, decree of 15 March 2018 art. 46; Brussels, Housing Code art. 232, which departs
    # from old Civil Code art. 1742 (a lease does not end at the death of either party).
    TENANT_DEATH_PATTERN = /\A(?!(?=.*(?:#{LANDLORD_DIED.source}))(?!.*(?:#{TENANT_DIED.source})))(?=.*#{LEASE_WORD.source})(?=.*(?<![[:alpha:]])(?:overl(?:ij|e)\p{L}*|sterf\p{L}*|stierf|gestorven|d[ée]c[èe]s|d[ée]c[ée]d\p{L}*|verstorben\p{L}*|deceased|passed\s+away|(?:dood|meurt|mort|tod|stirbt|gestorben|dies|died|death)(?![[:alpha:]])))/imu
    PRO_DEO = /pro[\s-]+deo/i
    AID_OR_LAWYER = /rechtsbijstand|juridische\s+bijstand|advoca(?:at|ten)|(?:aide|assistance)\s+(?:juridique|judiciaire)|
                     avocats?|legal\s+(?:aid|assistance)|lawyers?|rechtsbeistand|anw[äa]lt\p{L}*/ixu
    COUNSEL_AID_PATTERN = /(?<![[:alpha:]])(?:
      #{PRO_DEO}[\s-]*(?:#{AID_OR_LAWYER})|(?:#{AID_OR_LAWYER})[\s(-]+#{PRO_DEO}|
      (?:recht\s+op|wat\s+is)\s+#{PRO_DEO}(?=\s*[?.!]?\s*\z)|\A#{PRO_DEO}(?=\s*[?.!]?\s*\z)|
      tweedelijns(?:rechts)?bijstand|bureau\s+voor\s+juridische\s+bijstand|
      (?:aide|assistance)\s+juridique\s+de\s+(?:deuxi[èe]me|seconde)\s+ligne|bureau\s+d['’]aide\s+juridique|
      (?:second[-\s]line|secondary)\s+legal\s+(?:aid|assistance)|legal\s+(?:aid|assistance)\s+pro\s+bono|
      (?:juristisch\p{L}*\s+)?(?:beistand|rechtshilfe)\s+der\s+zweiten\s+linie|zweitlinienbeistand
    )(?![[:alpha:]])/ixu
    # In the Dutch follow-up the colloquial label for a lawyer sits next to the statutory term for court-cost relief.
    # Supply both texts there. The German default suggestion explicitly asks about procedural costs.
    COURT_COST_AID_PATTERN = /(?<![[:alpha:]])(?:
      #{PRO_DEO}[\s-]+rechtsbijstand|rechtsbijstand[\s-]+#{PRO_DEO}|bureau\s+voor\s+rechtsbijstand|
      (?:rechtsbijstand|vrijstelling)\s+(?:(?:voor|van|de)\s+){0,3}(?:gerechts|proces)kosten|
      assistance\s+judiciaire|prozesskostenhilfe|(?:waiver|help|assistance|aid)\s+(?:(?:of|with|for|the)\s+){0,3}court\s+(?:fees|costs)
    )(?![[:alpha:]])/ixu
    # #2746: bare "rechtsbijstand" in the insurance catalogue question keeps the Insurance Act (scope, free choice
    # of lawyer and disagreement with the insurer) unless the question identifies a different kind of assistance.
    LEGAL_EXPENSES_INSURANCE_PATTERN = /(?<![[:alpha:]])(?:
      rechtsbijstands?verzekering\p{L}*|verzekering\p{L}*\s+(?:voor\s+)?rechtsbijstand|
      assurances?\s+(?:de\s+)?protection\s+juridique|protection\s+juridique|rechtsschutz\p{L}*|
      legal\s+(?:expenses|protection)\s+(?:insurance|cover)\p{L}*
    )(?![[:alpha:]])|
      \A(?!.*#{COUNSEL_AID_PATTERN}|.*#{COURT_COST_AID_PATTERN})(?!.*(?<![[:alpha:]])(?:
        juridische|tweedelijns\p{L}*|eerstelijns\p{L}*|#{PRO_DEO}|kosteloze?|gratis|bureau\p{L}*|bjb|verhoor\p{L}*|politieverhoor\p{L}*|
        ondervraging\p{L}*|audition\p{L}*|interrogatoire\p{L}*|vernehmung\p{L}*|interrogation\p{L}*|salduz|politie\p{L}*|
        police\p{L}*|polizei\p{L}*|aanhouding\p{L}*|arrestatie\p{L}*|garde\s+[àa]\s+vue|verdachte\p{L}*|suspect\p{L}*
      )(?![[:alpha:]]))(?=.*(?<![[:alpha:]])rechtsbijstand(?![[:alpha:]]))/imux
    # #72 (Sol 2026-11-22, the twenty catalogue questions): "Wat is een collectieve arbeidsovereenkomst en wanneer geldt
    # die?" got sector agreements, not whom a CAO binds. The act of 5 December 1968: art. 5 (the definition), 19 (whom it
    # binds), 26 (its individual clauses bind the sector's other employers and workers) and 31 (the effect of a
    # declaration of general binding force). A question about one joint committee's agreement keeps its own sources.
    # #2496 (Sol 2026-11-22 13:20:48Z): "Hoe worden warrants fiscaal behandeld in België?" got excise decrees and no tax
    # rule. The act of 26 March 1999 taxes an option granted for professional work at its grant (art. 42) and values it
    # by the option's last closing price when the option itself is listed (art. 43, § 2), otherwise at a percentage of
    # the shares' value (§§ 3 to 6). It does not govern options bought as an investment: such a question gets no pin.
    # Sol 19:11:40Z: a question that also names the employment keeps the act for that branch, beside an investment
    WARRANTS_PATTERN = /\A(?:(?=.*(?<![[:alpha:]])(?:werkgever\p{L}*|employ\p{L}*|arbeitgeber\p{L}*|werknemer\p{L}*|arbeitnehmer\p{L}*|travailleur\p{L}*|loon|salaris\p{L}*|salaire\p{L}*|bezoldig\p{L}*|r[ée]mun[ée]ration\p{L}*|verloning)(?![[:alpha:]]))|(?!.*(?<![[:alpha:]])(?:gekocht|kocht|koop|bought|buy|achet\p{L}*|gekauft|kaufe\p{L}*|belegg\p{L}*|invest\p{L}*|anleger\p{L}*)(?![[:alpha:]])))(?=.*(?<![[:alpha:]])(?:warrants?|aandelenopties?|stock\s+options?|share\s+options?|options?\s+sur\s+actions|aktienoption\p{L}*)(?![[:alpha:]]))(?=.*(?<![[:alpha:]])(?:fisca\p{L}*|fiscaa?l\p{L}*|belast\p{L}*|tax\p{L}*|imp[ôo]\p{L}*|imposi\p{L}*|steuer\p{L}*|voordeel\p{L}*|avantage\p{L}*|benefit\p{L}*|werkgever\p{L}*|employ\p{L}*|arbeitgeber\p{L}*|loon|salaris\p{L}*|salaire\p{L}*|bezoldig\p{L}*|r[ée]mun[ée]ration\p{L}*|verloning)(?![[:alpha:]]))/imu
    CAO_GENERAL_PATTERN = /\A(?!.*(?<![[:alpha:]])(?:pc|cp)\.?\s*\d|.*paritair\p{L}*\s+(?:sub)?comit\p{L}*\s+(?:nr\.?\s*)?\d|.*commission\s+paritaire\s+(?:n°\s*)?\d)(?=.*(?<![[:alpha:]])(?:collectieve\s+arbeidsovereenkomst\p{L}*|cao(?:'s|s)?|conventions?\s+collectives?(?:\s+de\s+travail)?|cct|kollektive[ns]?\s+arbeitsabkommen\p{L}*|collective\s+(?:labour\s+|labor\s+|bargaining\s+)?agreements?)(?![[:alpha:]]))(?=.*(?<![[:alpha:]])(?:wat\s+is|wat\s+zijn|wanneer\s+geld\p{L}*|voor\s+wie|gebonden|bindend\p{L}*|verbindend\p{L}*|qu.est-ce|s.appliqu\p{L}*|li[ée]e?s?|obligatoire\p{L}*|was\s+ist|wann\s+gilt|f[üu]r\s+wen|gebunden|verbindlich\p{L}*|what\s+is|when\s+does|who\s+is\s+bound|bound|binding|applies|apply)(?![[:alpha:]]))/imu

    ARTICLE_PINS = [
      # Criminal / civil procedure
      [LEGACY_CRIMINAL_FACT_PATTERN,                                  '2024002052', '2'],        # Book I: more-favourable-law transition
      [HISTORICAL_THEFT_PATTERN,                                      '1867060850', '461'],      # 1867 Code: historical theft definition
      [HISTORICAL_THEFT_PATTERN,                                      '1867060850', '463'],      # 1867 Code: historical simple-theft penalty
      [HISTORICAL_STALKING_PATTERN,                                   '1867060850', '442bis'],   # 1867 Code: historical stalking provision
      [/\bbelaging\b|\bstalking\b|belaag[dt]|\bbelagen\b/i,        '2024002088', '237'],      # Strafwetboek Boek II
      [/(?:\b(?:verjarings?termijn|verjaring|verjaren|verjaart|verjaarde|verjaard)\b.{0,60}\b(?:strafvordering|misdrij(?:f|ven)|wanbedrijf|overtreding|diefstal|oplichting|strafzaak|strafrecht|drugsbezit|drugshandel|drugsdelict)\b|\b(?:strafvordering|misdrij(?:f|ven)|wanbedrijf|overtreding|diefstal|oplichting|strafzaak|strafrecht|drugsbezit|drugshandel|drugsdelict)\b.{0,60}\b(?:verjarings?termijn|verjaring|verjaren|verjaart|verjaarde|verjaard)\b)/i, '1878041750', '21'], # V.T.Sv. criminal prescription
      [/(?:\b(?:verjarings?termijn|verjaring|verjaren|verjaart|verjaarde|verjaard)\b.{0,60}\b(?:factuur|schuld|vordering|contract|aansprakelijkheid|schadevergoeding|betaling|burgerlijk|civiel)\b|\b(?:factuur|schuld|vordering|contract|aansprakelijkheid|schadevergoeding|betaling|burgerlijk|civiel)\b.{0,60}\b(?:verjarings?termijn|verjaring|verjaren|verjaart|verjaarde|verjaard)\b)/i, '1804032155', '2262bis'], # oud BW civil prescription
      [/(?:\b(?:verjarings?termijn|verjaring|verjaren|verjaart|verjaarde|verjaard)\b.{0,60}\b(?:factuur|schuld|vordering|contract|betaling|periodieke\s+schuld)\b|\b(?:factuur|schuld|vordering|contract|betaling|periodieke\s+schuld)\b.{0,60}\b(?:verjarings?termijn|verjaring|verjaren|verjaart|verjaarde|verjaard)\b)/i, '1804032155', '2277'], # old BW special short prescription candidates
      [/beslagvrije\s*som|loonbeslag|voor\s*beslag\s*vatbaar/i,       '1967101056', '1409'],     # Ger.W. Part V
      [/\b(?:kort\s+geding|référé|einstweilige\s+verfügung)\b/i,       '1967101054', '584'],      # Ger.W. Part III
      [/\A(?!.*\b(?:straf\w*|misdrijf|beklaagde|veroordeelde|correctioneel|pénal\w*|prévenu|condamné)\b)(?=.*(?:\btermijn\b.*\bhoger\s*beroep\b|\bhoger\s*beroep\b.*\btermijn\b|\bdélai\b.*\bappel\b|\bappel\b.*\bdélai\b)).*\z/im, '1967101055', '1051'], # civil appeal only
      [/(?=.*\b(?:minnelijke\s+schikking|verval\s+van\s+strafvordering|transaction\s+pénale)\b)(?=.*\b(?:straf|misdrijf|parket|procureur|pénal|infraction|ministère\s+public)\b)/i, '1808111901', '216bis'],
      [/(?:\bsalduz\b|(?=.*\b(?:verhoor|politieverhoor|ondervraging|audition|interrogatoire)\b)(?=.*\b(?:advocaat|rechtsbijstand|rechten|avocat|assistance|droits)\b))/i, '1808111701', '47bis'],
      [POLICE_CUSTODY_DURATION_PATTERN, '1990099963', '1'],
      [POLICE_CUSTODY_DURATION_PATTERN, '1992000606', '31'],
      [SUCCESSION_DECLARATION_DEADLINE_PATTERN, '2013036154', '3.3.1.0.5'],
      [SUCCESSION_DECLARATION_DEADLINE_PATTERN, '1936033102', '40'],
      [/\b(?:burgerlijke\s+partijstelling|zich\s+burgerlijke\s+partij\s+stellen|constitution\s+de\s+partie\s+civile)\b/i, '1808111701', '63'],
      [/\b(?:diefstal|stelen|gestolen)\b|\b(?:le|du|au|un|ce|des|pour)\s+vol\b|\bvol\s+(?:simple|qualifi[eé]|avec|commis|constitue|puni|passible)\b/i, '2024002088', '463'],
      [/(?=.*(?:\b(?:diefstal|stelen|gestolen)\b|\b(?:le|du|au|un|ce|des|pour)\s+vol\b|\bvol\s+(?:simple|qualifi[eé]|avec|commis|constitue|puni|passible)\b))(?=.*\b(?:straf|bestraft|gevangenis|boete|peine)\b)/i, '2024002088', '465'],
      [/(?=.*(?:\b(?:diefstal|stelen|gestolen|inbraak)\b|\b(?:le|du|au|un|ce|des|pour)\s+vol\b|\bvol\s+(?:simple|qualifi[eé]|commis|constitue|puni|passible)\b))(?=.*\b(?:braak|inklimming|valse\s+sleutel|effraction|escalade|nacht|nuit)\b)/i, '2024002088', '466'],
      [/(?=.*(?:\b(?:diefstal|stelen|gestolen)\b|\b(?:le|du|au|un|ce|des|pour)\s+vol\b|\bvol\s+(?:avec|violence|menace)\b))(?=.*\b(?:geweld|bedreiging|violence|menace)\b)/i, '2024002088', '467'],
      [/(?=.*\b(?:rechtspersoon|rechtspersonen|personne\s+morale|legal\s+person)\b)(?=.*\b(?:strafrechtelijk|pénal\w*|criminal\w*|aansprakelijk\w*|responsab\w*|liab\w*)\b)/i, '1867060850', '5'],
      [/\bdwangsom\b/i,                                                '1967101055', '1385bis'],  # Ger.W. Part IV

      # Formation deeds are form-dependent. Put the common rule and each
      # form's filing/extract provision first: the low-reasoning context keeps
      # only five articles, so company-only ordering would silently exclude
      # associations and foundations. Explicit forms get their complete triple.
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '2:5'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '2:8'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '2:9'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '2:10'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '2:11'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '5:12'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '6:13'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '7:14'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '9:2'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '10:2'],
      [FORMATION_DEED_GENERIC_PATTERN,                                 '2019A40586', '11:2'],
      [FORMATION_DEED_PATTERN,                                         '2019A40586', '2:5'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:bv(?:ba)?|besloten\s+vennootschap|srl)\b)/i, '2019A40586', '2:8'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:bv(?:ba)?|besloten\s+vennootschap|srl)\b)/i, '2019A40586', '5:12'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:bv(?:ba)?|besloten\s+vennootschap|srl)\b)/i, '2019A40586', '5:1'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:bv(?:ba)?|besloten\s+vennootschap|srl)\b)/i, '2019A40586', '5:3'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:bv(?:ba)?|besloten\s+vennootschap|srl)\b)/i, '2019A40586', '5:5'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:bv(?:ba)?|besloten\s+vennootschap|srl)\b)/i, '2019A40586', '5:8'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:bv(?:ba)?|besloten\s+vennootschap|srl)\b)/i, '2019A40586', '5:9'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:cv(?:ba)?|coöperatieve\s+vennootschap|société\s+coopérative|coopérative|(?-i:SC))\b)/i, '2019A40586', '2:8'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:cv(?:ba)?|coöperatieve\s+vennootschap|société\s+coopérative|coopérative|(?-i:SC))\b)/i, '2019A40586', '6:13'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:cv(?:ba)?|coöperatieve\s+vennootschap|société\s+coopérative|coopérative|(?-i:SC))\b)/i, '2019A40586', '6:1'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:cv(?:ba)?|coöperatieve\s+vennootschap|société\s+coopérative|coopérative|(?-i:SC))\b)/i, '2019A40586', '6:4'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:cv(?:ba)?|coöperatieve\s+vennootschap|société\s+coopérative|coopérative|(?-i:SC))\b)/i, '2019A40586', '6:6'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:cv(?:ba)?|coöperatieve\s+vennootschap|société\s+coopérative|coopérative|(?-i:SC))\b)/i, '2019A40586', '6:9'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:cv(?:ba)?|coöperatieve\s+vennootschap|société\s+coopérative|coopérative|(?-i:SC))\b)/i, '2019A40586', '6:10'],
      # Keep French ``sa`` ("its") from being mistaken for the SA legal form;
      # an abbreviated SA must be explicitly capitalised.
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:nv|naamloze\s+vennootschap|société\s+anonyme|(?-i:SA))\b)/i, '2019A40586', '2:8'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:nv|naamloze\s+vennootschap|société\s+anonyme|(?-i:SA))\b)/i, '2019A40586', '7:14'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:nv|naamloze\s+vennootschap|société\s+anonyme|(?-i:SA))\b)/i, '2019A40586', '7:2'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:nv|naamloze\s+vennootschap|société\s+anonyme|(?-i:SA))\b)/i, '2019A40586', '7:4'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:nv|naamloze\s+vennootschap|société\s+anonyme|(?-i:SA))\b)/i, '2019A40586', '7:11'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:nv|naamloze\s+vennootschap|société\s+anonyme|(?-i:SA))\b)/i, '2019A40586', '7:12'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:nv|naamloze\s+vennootschap|société\s+anonyme|(?-i:SA))\b)/i, '2019A40586', '7:22'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:vzw|vereniging\s+zonder\s+winstoogmerk|asbl)\b)/i, '2019A40586', '2:9'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:vzw|vereniging\s+zonder\s+winstoogmerk|asbl)\b)/i, '2019A40586', '9:2'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:ivzw|internationale\s+vereniging|aisbl)\b)/i, '2019A40586', '2:10'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:ivzw|internationale\s+vereniging|aisbl)\b)/i, '2019A40586', '10:2'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:stichting|fondation)\b)/i, '2019A40586', '2:11'],
      [/(?=.*#{FORMATION_DEED_PATTERN.source})(?=.*\b(?:stichting|fondation)\b)/i, '2019A40586', '11:2'],

      # Constitution: narrow rights/concept phrases only.
      [/\b(?:betog(?:en|ing)|vrijheid\s+van\s+vergadering|manifest(?:er|ation)|liberté\s+de\s+réunion)\b/i, '1994021048', '26'],
      [/(?=.*\b(?:godsdienst(?:vrijheid)?|eredienst|religion|culte)\b)(?=.*\b(?:grondwet(?:telijk)?|vrijheid|recht|constitution(?:nel)?|liberté|droit)\b)/i, '1994021048', '19'],
      [/(?=.*\b(?:godsdienst(?:vrijheid)?|eredienst|religion|culte)\b)(?=.*\b(?:grondwet(?:telijk)?|vrijheid|recht|constitution(?:nel)?|liberté|droit)\b)/i, '1994021048', '20'],
      [/(?=.*\b(?:godsdienst(?:vrijheid)?|eredienst|religion|culte)\b)(?=.*\b(?:grondwet(?:telijk)?|vrijheid|recht|constitution(?:nel)?|liberté|droit)\b)/i, '1994021048', '21'],
      [/(?=.*\b(?:bestuursdocumenten|documenten\s+van\s+het\s+bestuur|documents?\s+administratifs?)\b)(?=.*\b(?:openbaarheid|inzage|raadplegen|publicité|consulter|accès)\b)/i, '1994021048', '32'],
      [/(?=.*\b(?:onteigening|expropriation)\b)(?=.*\b(?:schadeloosstelling|vergoeding|indemnité|indemnisation)\b)/i, '1994021048', '16'],
      [/\b(?:grondwettelijk\s+hof|cour\s+constitutionnelle|verfassungsgerichtshof)\b/i, '1994021048', '142'],
      # Equality and non-discrimination in the Constitution (Sol 2026-11-16 16:49:59Z: "Welke twee artikelen van de
      # Belgische Grondwet gaan over gelijkheid en non-discriminatie?" came back without Arts. 10 and 11; "gelijkheid"
      # only boosts the 2007 anti-discrimination acts).
      [CONSTITUTION_EQUALITY_PATTERN, '1994021048', '10'],
      [CONSTITUTION_EQUALITY_PATTERN, '1994021048', '11'],
      [CONSTITUTION_HOME_INVIOLABILITY_PATTERN, '1994021048', '15'],
      [CONSTITUTION_EDUCATION_PATTERN, '1994021048', '24'],
      # Who inherits without a will (INTESTATE_SUCCESSION_PATTERN).
      [INTESTATE_SUCCESSION_PATTERN, '2022B30600', '4.10'],
      [INTESTATE_SUCCESSION_PATTERN, '2022B30600', '4.16'],
      [INTESTATE_SUCCESSION_PATTERN, '2022B30600', '4.17'],
      # Refusing an inheritance (INHERITANCE_RENUNCIATION_PATTERN).
      [INHERITANCE_RENUNCIATION_PATTERN, '2022B30600', '4.44'],
      [INHERITANCE_RENUNCIATION_PATTERN, '2022B30600', '4.34'],
      [INHERITANCE_RENUNCIATION_PATTERN, '2022B30600', '4.37'],
      [INHERITANCE_RENUNCIATION_PATTERN, '2022B30600', '4.39'],
      [INHERITANCE_RENUNCIATION_PATTERN, '2022B30600', '4.45'],

      # Lay-term aliases (decision D, docs/ops/withheld-answers-2026-08-04.md,
      # measured against config/quality/retrieval_recall_fixture_v1.json):
      # the user's everyday word appears nowhere in the official title the
      # index embeds, so the governing law never surfaced. Pins are additive
      # and floor-proof, so a wrong match adds one law to context rather than
      # displacing anything.
      [/\bgroepsverzekering(?:en)?\b|\bassurance[\s\-]groupes?\b/i, '2003022481', '2'],   # WAP: doel/toepassingsgebied
      [/\bgroepsverzekering(?:en)?\b|\bassurance[\s\-]groupes?\b/i, '2003022481', '3'],   # WAP: definities (incl. groepsverzekering)
      [/\bsociaal\s+strafwetboek\b|\bcode\s+p[eé]nal\s+social\b/i,  '2010A09589', '1'],   # the code names itself; the 2024 Strafwetboek otherwise dominates
      # Pop-up rent is regional. Reserve the existing Flemish pins for a
      # solely Flemish question: an unqualified overview or a comparison
      # must not start with a score-99 instruction to apply Flemish law.
      [/\A(?=.*#{FLANDERS_REGION_PATTERN})(?!.*#{BRUSSELS_WALLONIA_REGION_PATTERN})(?=.*#{SHORT_COMMERCIAL_SUBJECT_PATTERN})/imu, '2016036108', '2'],
      [/\A(?=.*#{FLANDERS_REGION_PATTERN})(?!.*#{BRUSSELS_WALLONIA_REGION_PATTERN})(?=.*#{SHORT_COMMERCIAL_SUBJECT_PATTERN})/imu, '2016036108', '3'],

      # Coordinated compulsory health-insurance law (ZIV/AMI). These pins are
      # intentionally concept-specific; exact tariffs and nomenclature remain
      # outside the statute and must still be hedged by the answer model.
      [HEALTH_INSURANCE_OVERVIEW_PATTERN, '1994071451', '34'],
      [HEALTH_INSURANCE_OVERVIEW_PATTERN, '1994071451', '35'],
      [/\b(?:remgeld|persoonlijk\s+aandeel|ticket\s+modérateur)\b/i, '1994071451', '37'],
      [/\b(?:maximumfactuur|maximumfactuurregeling|\bmaf\b)\b/i, '1994071451', '37octies'],
      [/\b(?:derdebetalersregeling|tiers\s+payant)\b/i, '1994071451', '53'],
      [/\b(?:geconventioneerde?\s+arts|médecin\s+conventionné)\b/i, '1994071451', '50'],
      [/\b(?:arbeidsongeschiktheidsuitkering|primaire\s+arbeidsongeschiktheid)\b/i, '1994071451', '87'],
      [/(?=.*\b(?:invaliditeit|invaliditeitsuitkering)\b)(?=.*\b(?:ziekte|arbeidsongeschiktheid|uitkering|mutualiteit|ziekenfonds|riziv|ziv)\b)/i, '1994071451', '93'],
      [/\b(?:progressieve\s+werkhervatting|progressie(?:f|ve)\s+(?:het\s+)?werk\s+hervat\w*|toegelaten\s+arbeid|halftijds\s+werken\s+tijdens\s+arbeidsongeschiktheid)\b/i, '1994071451', '100'],
      [/\b(?:moederschapsuitkering|uitkering\b.{0,40}\bmoederschapsrust|moederschapsrust\b.{0,40}\buitkering)\b/i, '1994071451', '112'],
      [/(?=.*\b(?:aansluiten|aansluiting|aangesloten|verplicht)\b)(?=.*\b(?:ziekenfonds|mutualiteit|ziekteverzekering)\b)/i, '1994071451', '118'],
      [/\b(?:geneesmiddel(?:en)?|medicijn(?:en)?|farmaceutische\s+specialiteit).{0,50}\bterugbeta(?:l|al)\w*\b|\bterugbeta(?:l|al)\w*.{0,50}\b(?:geneesmiddel(?:en)?|medicijn(?:en)?|farmaceutische\s+specialiteit)\b/i, '1994071451', '35bis'],
      [/\b(?:verhoogde\s+tegemoetkoming|bim-statuut|omnio)\b/i, '1994071451', '37'],
      [/\b(?:voorschrijven\s+op\s+stofnaam|voorschrift\s+op\s+stofnaam|international\s+nonproprietary\s+name)\b/i, '1994071451', '73'],

      # Arbeidsovereenkomstenwet (AOW): high-confidence diagnosis cluster.
      [/\b(?:minimumloon|ggmmi|gewaarborgd\s+gemiddeld\s+minimum(?:maand)?inkomen|salaire\s+minimum|rmmmg|revenu\s+minimum\s+mensuel\s+moyen)\b/i, '1988050250', '3'],
      [/\b(?:minimumloon|ggmmi|gewaarborgd\s+gemiddeld\s+minimum(?:maand)?inkomen|salaire\s+minimum|rmmmg|revenu\s+minimum\s+mensuel\s+moyen)\b/i, '1988050250', '5'],
      [/\b(?:ius\s+variandi|eenzijdige?\s+(?:wijziging|wijzigen)\s+(?:van\s+)?(?:arbeidsvoorwaarden|arbeidsovereenkomst|loon|functie)|(?:loon|salaris)\s+eenzijdige?\s+(?:verlagen|verminderen|wijzigen)|eenzijdige?\s+(?:loon|salaris)\s+(?:verlagen|verminderen|wijzigen))\b/i, '1978070303', '25'],
      [EMPLOYMENT_CHANGE_WITHOUT_CONSENT_PATTERN, '1978070303', '25'],
      [EMPLOYMENT_UNILATERAL_TARGET_FIRST_PATTERN, '1978070303', '25'],
      [EMPLOYMENT_UNILATERAL_GENERIC_CONTRACT_PATTERN, '1978070303', '25'],
      [EMPLOYMENT_UNILATERAL_GENERIC_CONTRACT_PATTERN, '1978070303', '20'],
      [EMPLOYER_CHANGES_CORE_TERM_PATTERN, '1978070303', '25'],
      [EMPLOYER_CHANGES_CORE_TERM_PATTERN, '1978070303', '20'],
      [EMPLOYER_PAY_CUT_NOUN_PATTERN, '1978070303', '25'],
      [EMPLOYER_PAY_CUT_NOUN_PATTERN, '1978070303', '20'],
      [EMPLOYER_WORKING_TIME_CHANGE_PATTERN, '1978070303', '11bis'],
      [EMPLOYER_WORKING_TIME_CHANGE_PATTERN, '1978070303', '25'],
      [EMPLOYER_WORKING_TIME_CHANGE_PATTERN, '1978070303', '20'],
      [EMPLOYMENT_NON_COMPETE_PATTERN, '1978070303', '65'],
      [EMPLOYMENT_NON_COMPETE_PATTERN, '1978070303', '86'],
      [PARALLEL_EMPLOYMENT_PATTERN, '2022206298', '20'],
      [PARALLEL_EMPLOYMENT_PATTERN, '1978070303', '17'],
      [EMPLOYMENT_OFFER_REVIEW_PATTERN, '1978070303', '3'],
      [EMPLOYMENT_OFFER_REVIEW_PATTERN, '1978070303', '9'],
      [EMPLOYMENT_OFFER_REVIEW_PATTERN, '1978070303', '17'],
      [EMPLOYMENT_OFFER_REVIEW_PATTERN, '1978070303', '20'],
      # Resigning while ill asks two distinct questions: whether notice can be
      # served (Art. 37) and whether sickness suspends/extends that notice
      # (Art. 38).  Keep these precise instead of promoting medical-certificate
      # or guaranteed-pay provisions merely because the question says "sick".
      [EMPLOYMENT_NOTICE_SICKNESS_PATTERN, '1978070303', '37'],
      [EMPLOYMENT_NOTICE_SICKNESS_PATTERN, '1978070303', '38'],
      [/(?:\b(?:handelsvertegenwoordiger|représentant\s+de\s+commerce)\b.{0,80}\b(?:niet[-\s]?)?concurrentiebeding\b|\b(?:niet[-\s]?)?concurrentiebeding\b.{0,80}\b(?:handelsvertegenwoordiger|représentant\s+de\s+commerce)\b)/i, '1978070303', '104'],
      [/(?=.*\b(?:geheimhoudingsbeding|vertrouwelijkheidsbeding|geheimhoudingsplicht|vertrouwelijkheidsplicht|discretieplicht|clause\s+de\s+confidentialité)\b)(?=.*\b(?:werknemer|werkgever|arbeidsovereenkomst|arbeidscontract|tewerkstelling|travailleur|employeur|contrat\s+de\s+travail)\b)/i, '1978070303', '17'],
      [/(?:scholingsbeding|opleidingsbeding|clause\s+d[’']écolage)/i,   '1978070303', '22bis'],
      [PART_TIME_EMPLOYMENT_CONTRACT_PATTERN, '1978070303', '11bis'],
      [/\bvervangingsovereenkomst\b|contrat\s+de\s+remplacement/i,   '1978070303', '11ter'],
      [/(?=.*\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|tewerkstelling|job|contrat\s+de\s+travail|travailleur|employeur)\b)(?=.*(?:\b(?:opeenvolgende|successieve)\b.{0,50}\b(?:arbeids?)?overeenkomsten\b|\b(?:maximumduur|duur)\b.{0,40}\b(?:bepaalde\s+tijd|durée\s+déterminée)\b))/i, '1978070303', '10'],
      [/(?=.*\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|tewerkstelling|job|contrat\s+de\s+travail|travailleur|employeur)\b)(?=.*(?:\b(?:opeenvolgende|successieve)\b.{0,50}\b(?:arbeids?)?overeenkomsten\b|\b(?:maximumduur|duur)\b.{0,40}\b(?:bepaalde\s+tijd|durée\s+déterminée)\b))/i, '1978070303', '10bis'],
      [/(?=.*\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|tewerkstelling|job|contrat\s+de\s+travail|travailleur|employeur)\b)(?=.*\b(?:ontslag|opzeg(?:ging|brief)|licenciement|préavis)\b)(?=.*\b(?:schriftelijk|aangetekend|deurwaarder|kennisgeving|écrit|recommandé|huissier|notification)\b)/i, '1978070303', '37'],
      [/(?=.*\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|tewerkstelling|job|contrat\s+de\s+travail|travailleur|employeur)\b)(?=.*\b(?:begin(?:nen|t)?|ingang|start|commenc|début)\w*\b)(?=.*\b(?:opzeg(?:termijn|\s+termijn)|préavis)\b)/i, '1978070303', '37/1'],
      [/(?:opzeg|ontslag).{0,50}anci[eë]nniteit|anci[eë]nniteit.{0,50}(?:opzeg|ontslag)/i, '1978070303', '37/4'],
      [/\btegenopzeg\b|(?=.*\bopzeg(?:termijn|\s+termijn)\b)(?=.*\b(?:bereken(?:en|ing)?|hoeveel|anci[eë]nniteit|weken?|jaren?)\b)(?=.*\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|ontslag|tewerkstelling)\b)/i, '1978070303', '37/2'],
      [/\A(?=.*\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|tewerkstelling|job|ontslag|contrat\s+de\s+travail|travailleur|employeur|licenciement)\b)(?=.*\b(?:opzeg(?:termijn|ging)|préavis)\b)(?=.*\b(?:schors\w*|suspend\w*|vakantie|ziekte|congé|maladie)\b).*\z/im, '1978070303', '38'],
      [/(?=.*\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|tewerkstelling|job|ontslag|contrat\s+de\s+travail|travailleur|employeur|licenciement)\b)(?=.*(?:opzeg(?:gings)?vergoeding|verbrekingsvergoeding|vergoeding.{0,30}verbreking|indemnité.{0,30}(?:préavis|rupture)))/i, '1978070303', '39'],
      [/(?:sollicitatieverlof|wederindiensttredingsverlof|congé\s+pour\s+chercher\s+un\s+emploi)/i, '1978070303', '41'],
      [/\b(?:controlearts|controlegeneesheer)\b|\b(?:medisch(?:e)?\s+(?:attest|getuigschrift)|ziekteattest)\b.*\b(?:werkgever|werknemer|ziekte|arbeidsongeschiktheid)\b|\b(?:werkgever|werknemer|ziekte|arbeidsongeschiktheid)\b.*\b(?:medisch(?:e)?\s+(?:attest|getuigschrift)|ziekteattest)\b|certificat\s+médical.*\b(?:employeur|travailleur|maladie|incapacité)\b/i, '1978070303', '31'],
      [/\bmedische\s+overmacht\b/i,                                '1978070303', '34'],
      [/\A(?=.*\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|tewerkstelling|job|ontslag|contrat\s+de\s+travail|travailleur|employeur|licenciement)\b)(?=.*\b(?:dringende\s+reden|motif\s+grave)\b).*\z/im, '1978070303', '35'],
      [TEMPORARY_UNEMPLOYMENT_FORCE_MAJEURE_PATTERN, '1978070303', '26'],
      [TEMPORARY_UNEMPLOYMENT_ECONOMIC_PATTERN, '1978070303', '51'],
      [TEMPORARY_UNEMPLOYMENT_ECONOMIC_PATTERN, '1978070303', '77/1'],
      [/(?:verlof\s+om\s+dwingende\s+redenen|congé\s+pour\s+raisons\s+impérieuses)/i, '1978070303', '30bis'],
      [/(?:adoptieverlof|congé\s+d[’']adoption)/i,                     '1978070303', '30ter'],
      [/(?:pleegzorgverlof|congé\s+d[’']accueil)/i,                    '1978070303', '30quater'],
      [/(?:pleegouderverlof|congé\s+parental\s+d[’']accueil)/i,       '1978070303', '30sexies'],
      [/(?:studenten(?:contract|overeenkomst|arbeid)|jobstudent|contrat\s+d[’']étudiant)/i, '1978070303', '120'],
      [/(?:student(?:en)?(?:contract|overeenkomst).{0,30}(?:proef|proeftijd)|(?:proef|proeftijd).{0,30}student)/i, '1978070303', '127'],
      [/\b(?:proefperiode|proeftijd)\b/i, '1978070303', '127'],
      [/\b(?:proefperiode|proeftijd)\b/i, '1987012597', '5'],
      [/(?:student(?:en)?(?:contract|overeenkomst).{0,30}(?:opzeg|beëindig)|(?:opzeg|beëindig).{0,30}student)/i, '1978070303', '130'],
      [/\bwillekeurige\s+afdanking\b/i,                              '1978070303', '63'],
      # "Wat is een arbeidsovereenkomst?" asks for the statutory definition:
      # Art. 2 (workers) and 3 (employees). The 1.0.2 QA's july-1 retrieved
      # neither and was withheld.
      [EMPLOYMENT_CONTRACT_DEFINITION_PATTERN, '1978070303', '2'],
      [EMPLOYMENT_CONTRACT_DEFINITION_PATTERN, '1978070303', '3'],
      # Classification turns on authority/subordination. Pin the statutory
      # employment definition so a comparison with an independent contractor
      # cannot be built from unrelated termination provisions.
      [/(?=.*\b(?:arbeidsovereenkomst|arbeidscontract)\b)(?=.*\b(?:aannemingsovereenkomst|aannemer|zelfstandig(?:e)?|ondergeschiktheid|gezag)\b)/i, '1978070303', '2'],
      [/(?=.*\b(?:arbeidsovereenkomst|arbeidscontract)\b)(?=.*\b(?:aannemingsovereenkomst|aannemer|zelfstandig(?:e)?|ondergeschiktheid|gezag)\b)/i, '1978070303', '3'],

      # Arbeidswet 1971
      [/(?:zondags(?:rust|arbeid|werk)|travail\s+du\s+dimanche)/i,    '1971031602', '11'],
      [/\b(?:arbeidsduur|maximale?\s+(?:werk|arbeids)uren|hoeveel\s+uur\s+(?:mag|kan)\s+(?:ik|een\s+werknemer)\s+werken|38[-\s]?urenweek)\b/i, '1971031602', '19'],
      [/(?:glijdende\s+(?:werktijd|uurroosters?)|glijtijd|horaires?\s+flexibles?)/i, '1971031602', '20ter'],
      [/\b(?:annualisering|referteperiode)\b.*\b(?:arbeidsduur|werkuren|overuren)\b|\b(?:arbeidsduur|werkuren|overuren)\b.*\b(?:annualisering|referteperiode)\b/i, '1971031602', '26bis'],
      [/\b(?:maximum|plafond|grens)\b.*\b(?:overuren|overwerk)\b|\b(?:overuren|overwerk)\b.*\b(?:maximum|plafond|grens)\b|\b(?:11\s*uur|50\s*uur)\b.*\b(?:werk|arbeid|overuren)\b/i, '1971031602', '27'],
      [/\b(?:overloon|overurenvergoeding|toeslag\s+voor\s+overuren)\b/i, '1971031602', '29'],
      [/(?:nacht(?:arbeid|werk)|travail\s+de\s+nuit)/i,               '1971031602', '35'],
      [/\b(?:uitzondering(?:en)?|toegelaten|toestaan)\b.*\bnacht(?:arbeid|werk|prestaties|shift|dienst)\b|\bnacht(?:arbeid|werk|prestaties|shift|dienst)\b.*\b(?:uitzondering(?:en)?|toegelaten|toestaan)\b/i, '1971031602', '36'],
      [/\b(?:uitzondering(?:en)?|toegelaten|toestaan)\b.*\bnacht(?:arbeid|werk|prestaties|shift|dienst)\b|\bnacht(?:arbeid|werk|prestaties|shift|dienst)\b.*\b(?:uitzondering(?:en)?|toegelaten|toestaan)\b/i, '1971031602', '37'],
      [/\b(?:invoeren|instellen)\b.*\bnacht(?:regeling|prestaties|arbeid)\b|\bnacht(?:regeling|prestaties|arbeid)\b.*\b(?:invoeren|instellen)\b/i, '1971031602', '38'],
      [/\b(?:pauze|rustpauze)\b.*\b(?:werk|arbeid|(?:meer\s+dan\s+)?6\s*uur)\b|\b(?:werk|arbeid|(?:meer\s+dan\s+)?6\s*uur)\b.*\b(?:pauze|rustpauze)\b/i, '1971031602', '38quater'],
      # v5 grader 1: the French maternity questions retrieved the holiday
      # decree's Art. 39 (1967033001) instead of the Labour Act's on q0041, so
      # the pin knows the French, German and English terms too.
      [/\b(?:prenataal|postnataal|nabevallings(?:rust|verlof)?|moederschaps(?:rust|verlof)|bevallingsverlof|zwangerschapsverlof|
           cong[eé]s?\s+de\s+maternit[eé]|repos\s+de\s+maternit[eé]|Mutterschaftsurlaub|Mutterschutz|maternity\s+leave)\b/ix, '1971031602', '39'],
      # Birth leave, Art. 30 § 2 of the Employment Contracts Act (German
      # answers v4, q0046: the question pulled the annual-holidays decrees).
      [/\b(?:geboorteverlof|vaderschapsverlof|cong[eé]s?\s+de\s+(?:naissance|paternit[eé])|birth\s+leave|paternity\s+leave|geburtsurlaub|vaterschaftsurlaub)\b/i, '1978070303', '30'],
      [/(?:zwanger(?:schap|e)?|grossesse).{0,40}(?:ontslag|licenciement)|(?:ontslag|licenciement).{0,40}(?:zwanger(?:schap|e)?|grossesse)/i, '1971031602', '40'],
      [/\bprofylactisch\s+verlof\b|\bpreventieve\s+werkverwijdering\b|\bwerkverwijdering\b.*\b(?:zwangere?|zwangerschap|werkneemster)\b|\b(?:zwangere?|zwangerschap|werkneemster)\b.*\bwerkverwijdering\b/i, '1971031602', '42'],
      [/\b(?:zwangere?|zwangerschap|werkneemster)\b.*\bnacht(?:arbeid|werk|prestaties)\b|\bnacht(?:arbeid|werk|prestaties)\b.*\b(?:zwangere?|zwangerschap|werkneemster)\b/i, '1971031602', '43'],
      [ANNUAL_LEAVE_DURATION_PATTERN, '1971062850', '3'],
      [ANNUAL_LEAVE_DURATION_PATTERN, '1967033001', '35'],        # workers: the day scale (Title II)
      [ANNUAL_LEAVE_DURATION_PATTERN, '1967033001', '60'],        # employees: two days per month (Title III)
      [PALLIATIVE_LEAVE_PATTERN, '1985021271', '100bis'],         # one month, renewable twice
      [VAT_RETURN_PERIOD_PATTERN, '1992003823', '17'],            # monthly or quarterly VAT return

      # German answers v5, grader 1: the guaranteed-pay question reasoned on
      # Art. 72 (the employee hired for under three months) and the pension
      # questions on Art. 4 without its § 3; the same patterns as the
      # TopicCitations topics, kept inline because the two classes load each
      # other's constants.
      [/\A(?=.*\b(?:salaire\s+garanti|r[eé]mun[eé]ration\s+garantie|gewaarborgd\s+loon|garantiert\w*\s+(?:Lohn|Gehalt|Entlohnung)|guaranteed\s+(?:pay|salary|wages?)|maladie|malade|incapacit[eé]\s+de\s+travail|ziek\w*|arbeidsongeschikt\w*|krank\w*|arbeitsunf[aä]hig\w*|sick\w*|illness|arr[eê]ts?\s+de\s+travail|certificat\s+m[eé]dical|cong[eé]\s+de\s+maladie|incapacit[eé]|ziektebriefje|ziekteverlof|Krankschreibung|Krankmeldung)\b)(?=.*\b(?:employ[eé]e?s?|bediendes?|bedienden|Angestellte[rnms]?|white[-\s]collar)\b).*\z/im, '1978070303', '70'],
      # German answers v6, grader 1: the items whose answers reasoned on another article in both runs.
      [/(?:prescri\w*|verjar\w*|verj[aä]hr\w*|limitation\s+period).{0,80}(?:dommage|pr[eé]judice|responsabilit|faute|voisin|schade|aansprakelijk|Schaden|Haftung|Nachbar|damage|liab)|(?:dommage|pr[eé]judice|responsabilit|faute|voisin|schade|aansprakelijk|Schaden|Haftung|Nachbar|damage|liab).{0,80}(?:prescri\w*|verjar\w*|verj[aä]hr\w*|limitation\s+period)/i, '1804032155', '2262bis'], # tort claims: 5 years from knowledge, 20 at most
      [/\b(?:r[eé]serve\s+h[eé]r[eé]ditaire|quotit[eé]\s+disponible|erfrechtelijke\s+reserve|beschikbaar\s+(?:ge)?deel|Pflichtteil|frei\s+verf[uü]gbare[rn]?\s+Teil|forced\s+share|disposable\s+(?:share|portion))\b|(?:testament|erf\w*|succession|h[eé]riti\w*|Erb\w*|inherit\w*).{0,60}(?:enfants|kinderen|Kinder|children).{0,80}(?:disposer|librement|beschikken|verf[uü]gen|dispose)/i, '2022B30600', '4.145'], # the reserve: half of the estate
      [/\b(?:r[eé]serve\s+h[eé]r[eé]ditaire|quotit[eé]\s+disponible|erfrechtelijke\s+reserve|beschikbaar\s+(?:ge)?deel|Pflichtteil|frei\s+verf[uü]gbare[rn]?\s+Teil|forced\s+share|disposable\s+(?:share|portion))\b|(?:testament|erf\w*|succession|h[eé]riti\w*|Erb\w*|inherit\w*).{0,60}(?:enfants|kinderen|Kinder|children).{0,80}(?:disposer|librement|beschikken|verf[uü]gen|dispose)/i, '2022B30600', '4.147'], # the spouse's reserve
      [/\b(?:double\s+p[eé]cule|dubbel\s+vakantiegeld|doppelte[sn]?\s+Urlaubsgeld|double\s+holiday\s+pay)\b/i, '1967033001', '38'], # 92 percent of the month's gross
      [/\b(?:opposition|verzet|Einspruch)\b.{0,60}\b(?:jugement\s+(?:rendu\s+)?par\s+d[eé]faut|verstekvonnis|Vers[aä]umnisurteil|default\s+judgment)|\b(?:jugement\s+(?:rendu\s+)?par\s+d[eé]faut|verstekvonnis|Vers[aä]umnisurteil|default\s+judgment)\b.{0,60}\b(?:opposition|verzet|Einspruch)\b/i, '1967101055', '1048'], # one month from the service
      [/\b(?:pension\s+(?:de\s+retraite\s+)?anticip[eé]e|retraite\s+anticip[eé]e|vervroegde?\s+(?:rust)?pensioen|vervroegde\s+pensionering|vorgezogene[nrs]?\s+(?:Pension|Rente|Ruhestand)|vorzeitige[nrs]?\s+(?:Pension|Pensionierung|Rente|Ruhestand)|Fr[uü]hpension|Fr[uü]hrente|early\s+(?:retirement|pension))\b/i, '1997022010', '4'],
      [/\A(?!.*\b(?:anticip[eé]e?|vervroegd\w*|vorgezogen\w*|vorzeitig\w*|Fr[uü]hpension|Fr[uü]hrente|early)\b)(?=.*(?:\b[aâ]ge\s+(?:l[eé]gal\s+)?de\s+(?:la\s+)?(?:pension|retraite)\b|\b(?:wettelijke\s+)?pensioenleeftijd\b|\bpensioengerechtigde\s+leeftijd\b|\b(?:gesetzliche[sn]?\s+)?(?:Pensions|Renten)alter\b|\b(?:legal\s+|statutory\s+)?(?:pension|retirement)\s+age\b|\b(?:quel|welke?|welchem|what|which)\s+(?:[aâ]ge|leeftijd|Alter|age)\b.{0,60}\b(?:pension|retraite|pensioen|Pension|Rente|retire\w*)\b)).*\z/im, '1997022010', '2'],

      # High-value single-article diagnosis targets.
      # Drug offences: penalties sit in the 1921 Drugs Law, while the current
      # possession/prohibition and penalty bridge are in the 2017 decree. The
      # former KB of 31 December 1930 was repealed by the 2017 decree.
      [DRUG_OFFENCE_PATTERN, '1921022450', '2bis'],
      [CANNABIS_OR_POSSESSION_PATTERN, '1921022450', '2ter'],
      [DRUG_OFFENCE_PATTERN, '2017031231', '6'],
      [DRUG_OFFENCE_PATTERN, '2017031231', '61'],
      # Sol 2026-11-25 11:06:22Z and 11:11:49Z (#1556, #1557): since 1 September 2026 the Drugswet punishes by penalty
      # level (art. 2bis: level 3), so Book I art. 36 says what that level is (its deferred treatment carries the note
      # of CriminalCodeCommencement), and art. 1 of the law of 5 March 1952 raises a fine a court imposes. Both read in
      # full in the corpus on 2026-11-25.
      [DRUG_OFFENCE_PATTERN, '2024002052', '36'],
      [DRUG_OFFENCE_PATTERN, '1952030505', '1'],
      [ALCOHOL_DRIVING_LIMIT_PATTERN, '1968031601', '34'],
      [ALCOHOL_DRIVING_LIMIT_PATTERN, '1968031601', '35'],
      [ALCOHOL_DRIVING_LIMIT_PATTERN, '1968031601', '36'],
      [ALCOHOL_DRIVING_LIMIT_PATTERN, '1968031601', '38'],
      [ALCOHOL_DRIVING_LIMIT_PATTERN, '1968031601', '55'],
      [ALCOHOL_DRIVING_LIMIT_PATTERN, '1968031601', '37/1'],
      [ALCOHOL_DRIVING_LIMIT_PATTERN, '1968031601', '37'],
      [/(?:onmiddellijke\s+inning|verkeersboete.{0,30}(?:betalen|inning)|perception\s+immédiate)/i, '1968031601', '65'],
      # Consumer conformity (old Civil Code) versus hidden defects. These are
      # deliberately consumer/product scoped so they do not capture financial
      # guarantees, rental deposits, or construction warranties.
      [USED_GOODS_WARRANTY_PATTERN, '1804032154', '1649quater'],
      # Preserve the full conformity/remedy cluster in every supported query
      # language. English "warranty" used to inject only the Economic Code,
      # despite the governing sales provisions living in the old Civil Code.
      [CONSUMER_GOODS_WARRANTY_PATTERN, '1804032154', '1649quinquies'],
      [CONSUMER_GOODS_WARRANTY_PATTERN, '1804032154', '1649bis'],
      [CONSUMER_GOODS_WARRANTY_PATTERN, '1804032154', '1649ter'],
      [CONSUMER_GOODS_WARRANTY_PATTERN, '1804032154', '1649quater'],
      [CONSUMER_GOODS_MALFUNCTION_PATTERN, '1804032154', '1649bis'],
      [CONSUMER_GOODS_MALFUNCTION_PATTERN, '1804032154', '1649ter'],
      [CONSUMER_GOODS_MALFUNCTION_PATTERN, '1804032154', '1649quater'],
      [CONSUMER_GOODS_MALFUNCTION_PATTERN, '1804032154', '1649quinquies'],
      [CONSUMER_DEFECTIVE_GOOD_PATTERN, '1804032154', '1649bis'],
      [CONSUMER_DEFECTIVE_GOOD_PATTERN, '1804032154', '1649ter'],
      [CONSUMER_DEFECTIVE_GOOD_PATTERN, '1804032154', '1649quater'],
      [CONSUMER_DEFECTIVE_GOOD_PATTERN, '1804032154', '1649quinquies'],
      # Book 5 contractual remedies are evidence to examine for new damage
      # during a professional repair, not a conclusion that fault or a right
      # to replace the whole original purchase has already been established.
      [PROFESSIONAL_REPAIR_DAMAGE_PATTERN, '2022A32058', '5.83'],
      [PROFESSIONAL_REPAIR_DAMAGE_PATTERN, '2022A32058', '5.86'],
      [PROFESSIONAL_REPAIR_DAMAGE_PATTERN, '2022A32058', '5.225'],
      [PROFESSIONAL_REPAIR_DAMAGE_PATTERN, '2022A32058', '5.231'],
      [PROFESSIONAL_REPAIR_DAMAGE_PATTERN, '2022A32058', '5.87'],
      [PROFESSIONAL_REPAIR_DAMAGE_PATTERN, '2022A32058', '5.90'],
      [PROFESSIONAL_REPAIR_DAMAGE_PATTERN, '2022A32058', '5.237'],
      [/(?=.*\b(?:consument|koper|verkoper|product|goed|toestel|wagen|consommateur|acheteur|vendeur|produit|bien)\b)(?=.*\b(?:wettelijke\s+garantie|garantie\s+légale|conformiteit|non[-\s]?conformiteit|conformité|twee\s+jaar|2\s+jaar)\b)/i, '1804032154', '1649bis'],
      [/(?=.*\b(?:consument|koper|verkoper|product|goed|toestel|wagen|consommateur|acheteur|vendeur|produit|bien)\b)(?=.*\b(?:wettelijke\s+garantie|garantie\s+légale|conformiteit|non[-\s]?conformiteit|conformité)\b)/i, '1804032154', '1649ter'],
      [/(?=.*\b(?:consument|koper|verkoper|product|goed|toestel|wagen|consommateur|acheteur|vendeur|produit|bien)\b)(?=.*\b(?:garantie|conformiteit|conformité|gebrek|défaut)\b)(?=.*\b(?:termijn|duur|jaar|bewijs|vermoeden|délai|durée|an|preuve)\b)/i, '1804032154', '1649quater'],
      [/(?=.*\b(?:consument|koper|verkoper|product|goed|toestel|wagen|consommateur|acheteur|vendeur|produit|bien)\b)(?=.*\b(?:garantie|conformiteit|conformité|gebrek|défaut)\b)(?=.*\b(?:herstel|herstelling|vervanging|prijsvermindering|ontbinding|réparation|remplacement|réduction|résolution)\b)/i, '1804032154', '1649quinquies'],
      [/\A(?=.*\b(?:verborgen\s+gebrek|verborgen\s+gebreken|vice\s+caché|vices\s+cachés)\b)(?!.*\b(?:nieuwbouw|aannemer|architect|constructie|bouwwerk|construction|entrepreneur|architecte)\b).*\z/im, '1804032154', '1641'],
      [/\A(?=.*\b(?:verborgen\s+gebrek|verborgen\s+gebreken|vice\s+caché|vices\s+cachés)\b)(?=.*\b(?:terugbetaling|prijsvermindering|ontbinding|remboursement|réduction|résolution)\b)(?!.*\b(?:nieuwbouw|aannemer|architect|constructie|bouwwerk|construction|entrepreneur|architecte)\b).*\z/im, '1804032154', '1644'],
      [HOUSE_PURCHASE_HIDDEN_DEFECT_PATTERN, '1804032154', '1641'],
      [HOUSE_PURCHASE_HIDDEN_DEFECT_PATTERN, '1804032154', '1648'],
      [HOUSE_PURCHASE_HIDDEN_DEFECT_PATTERN, '1804032154', '1644'],
      [HOUSE_PURCHASE_HIDDEN_DEFECT_PATTERN, '1804032154', '1643'],
      [LAWYER_FEE_PATTERN, '1967101053', '446ter'],
      [LEGAL_EXPENSE_INSURANCE_PATTERN, '2014011239', '156'],
      [OFFICE_COMMUTE_WORK_PATTERN, '1971031602', '19'],
      [OFFICE_COMMUTE_WORK_PATTERN, '1971031602', '29'],

      # Family law (old Civil Code, Book I).
      [MAJORITY_AGE_PATTERN, '1804032150', '488'],
      [/(?=.*\b(?:onderhoudsgeld|alimentatie|pension\s+alimentaire)\b)(?=.*\b(?:kind|kinderen|ouder|ouders|enfant|parent)\b)/i, '1804032150', '203'],
      [/(?=.*\b(?:onderhoudsgeld|alimentatie|pension\s+alimentaire)\b)(?=.*\b(?:kind|kinderen|ouder|ouders|bijdrage|enfant|parent|contribution)\b)/i, '1804032150', '203bis'],
      [/(?=.*\b(?:onderhoudsgeld|alimentatie|pension\s+alimentaire)\b)(?=.*\b(?:index|aanpassing|indexation)\b)/i, '1804032150', '203quater'],
      [/(?=.*\b(?:onderhoudsgeld|alimentatie|pension\s+alimentaire)\b)(?=.*\b(?:ex[-\s]?(?:echtgenoot|partner)|echtscheiding|divorce|ex[-\s]?(?:époux|partenaire))\b)/i, '1804032150', '301'],
      [/\b(?:wettelijke\s+samenwoning|cohabitation\s+légale)\b.*\b(?:aangaan|verklaring|begin|voorwaarden|conclure|déclaration|conditions)\b|\b(?:aangaan|verklaring|begin|voorwaarden|conclure|déclaration|conditions)\b.*\b(?:wettelijke\s+samenwoning|cohabitation\s+légale)\b/i, '1804032153', '1475'],
      [/\b(?:wettelijke\s+samenwoning|cohabitation\s+légale)\b.*\b(?:verklaring|ambtenaar|burgerlijke\s+stand|déclaration|officier|état\s+civil)\b/i, '1804032153', '1476'],
      [/(?=.*\b(?:wettelijke\s+samenwoning|cohabitation\s+légale)\b)(?=.*\b(?:rechten|plichten|kosten|schulden|woning|droits|obligations|charges|dettes|logement)\b)/i, '1804032153', '1477'],
      [/(?=.*\b(?:wettelijke\s+samenwoning|cohabitation\s+légale)\b)(?=.*\b(?:eigendom|goederen|vermogen|propriété|biens|patrimoine)\b)/i, '1804032153', '1478'],
      [/(?=.*\b(?:wettelijke\s+samenwoning|cohabitation\s+légale)\b)(?=.*\b(?:beëindig|einde|dringende\s+maatregel|cessation|fin|mesure\s+urgente)\b)/i, '1804032153', '1479'],
      [/\b(?:ouderlijk\s+gezag|autorité\s+parentale)\b/i,             '1804032150', '371'],
      [/\b(?:ouderlijk\s+gezag|autorité\s+parentale)\b/i,             '1804032150', '373'],
      [/(?=.*\b(?:ouderlijk\s+gezag|verblijf|huisvesting|autorité\s+parentale|hébergement)\b)(?=.*\b(?:scheiding|gescheiden|ouders|séparation|parents)\b)/i, '1804032150', '374'],
      [/\b(?:contactrecht\s+(?:van\s+)?grootouders|omgangsrecht\s+(?:van\s+)?grootouders|relations\s+personnelles\s+(?:des\s+)?grands[-\s]?parents)\b/i, '1804032150', '375bis'],
      [/(?=.*\b(?:echtscheiding|divorce)\b)(?=.*\b(?:onherstelbare\s+ontwrichting|désunion\s+irrémédiable|voorwaarden|conditions)\b)/i, '1804032150', '229'],
      # The family home remains protected during marriage; this narrow pin is
      # useful when a divorce question expressly concerns the marital home.
      [/(?=.*\b(?:echtscheiding|divorce)\b)(?=.*\b(?:woonrecht|echtelijke\s+woning|gezinswoning|logement\s+familial|résidence\s+familiale)\b)/i, '1804032150', '215'],

      # Vlaams Woninghuurdecreet: candidate-tenant documents (Art. 7) and
      # landlord/tenant repair allocation (Arts. 25-26), confirmed against
      # Vlaamse Codex 1029963. Eligibility requires an explicitly residential
      # question in solely Flanders; the pin supplies text, not a conclusion
      # that the decree applies to an unspecified historical contract.
      [FLANDERS_RENTAL_APPLICATION_PATTERN, '2018015087', '7'],
      # Exact short-lease termination, registration and habitability anchors
      # (Arts. 21, 11 and 12), verified in the same Vlaamse Codex text. A
      # duration alone or a landlord's address-registration dispute does not
      # select the short-lease/lease-registration provisions.
      [FLANDERS_SHORT_RENTAL_TERMINATION_PATTERN, '2018015087', '21'],
      [FLANDERS_LANDLORD_TERMINATION_PATTERN, '2018015087', '16'],
      [FLANDERS_LANDLORD_TERMINATION_PATTERN, '2018015087', '17'],
      [FLANDERS_LANDLORD_TERMINATION_PATTERN, '2018015087', '18'],
      [FLANDERS_LANDLORD_TERMINATION_PATTERN, '2018015087', '19'],
      [FLANDERS_LANDLORD_SALE_TRANSFER_PATTERN, '2018015087', '38'],
      [FLANDERS_RENTAL_REGISTRATION_PATTERN, '2018015087', '11'],
      [FLANDERS_RENTAL_HABITABILITY_PATTERN, '2018015087', '12'],
      [FLANDERS_RENTAL_SCOPE_PATTERN, '2018015087', '5'],
      [FLANDERS_RENTAL_SCOPE_PATTERN, '2018015087', '6'],
      [FLANDERS_RENTAL_MAINTENANCE_PATTERN, '2018015087', '25'],
      [FLANDERS_RENTAL_MAINTENANCE_PATTERN, '2018015087', '26'],

      # General lease defects: the exact residential regime remains regional,
      # but these Civil Code provisions safely anchor the general warranty and
      # urgent-repairs baseline.
      [/(?=.*\b(?:huurder|huur|huurcontract|verhuurder|bail|locataire|bailleur)\b)(?=.*\b(?:gebrek|gebreken|herstelling|herstellingen|defect|défaut|vice|réparation)\b)/i, '1804032154', '1721'],
      [/(?=.*\b(?:huurder|huur|huurcontract|verhuurder|bail|locataire|bailleur)\b)(?=.*\b(?:gebrek|gebreken|herstelling|herstellingen|defect|défaut|vice|réparation)\b)/i, '1804032154', '1724'],
      [/(?=.*\b(?:echtscheiding|divorce)\b)(?=.*\b(?:onderlinge\s+toestemming|consentement\s+mutuel|mutual\s+consent)\b)/i, '1804032150', '230'],
      [/(?=.*\b(?:echtscheiding|divorce)\b)(?=.*\b(?:onderlinge\s+toestemming|consentement\s+mutuel|mutual\s+consent)\b)/i, '1967101055', '1287'],
      [/(?=.*\b(?:echtscheiding|divorce)\b)(?=.*\b(?:onderlinge\s+toestemming|consentement\s+mutuel|mutual\s+consent)\b)/i, '1967101055', '1288'],
      [/(?=.*\b(?:adoptie|adoption)\b)(?=.*\b(?:voorwaarden|leeftijd|toestemming|conditions|âge|consentement)\b)/i, '1804032150', '343'],
      [/\b(?:bewindvoering|bewindvoerder|beschermde\s+persoon|administration\s+des\s+biens|administrateur\s+de\s+la\s+personne)\b/i, '1804032150', '488/1'],

      # Occupational risks.
      [/(?=.*\b(?:arbeidsongeval|accident\s+du\s+travail)\b)(?=.*\b(?:wanneer|definitie|erken|voorwaarden|quand|définition|reconnaître|conditions)\b)/i, '1971041001', '7'],
      [/(?=.*\b(?:arbeidsongeval|accident\s+du\s+travail)\b)(?=.*\b(?:oorzaak|uitvoering|overkomen|cause|exécution|survenu)\b)/i, '1971041001', '9'],
      [/(?=.*\b(?:arbeidsongeval|accident\s+du\s+travail)\b)(?=.*\b(?:vergoeding|arbeidsongeschiktheid|loon|indemnité|incapacité|rémunération)\b)/i, '1971041001', '24'],
      # Sol 2026-11-22 06:35:42Z: the verbs too ("le déclarer moi-même", "zelf aangeven"): art. 62 is the declaration.
      # 09:08:02Z: a stated public-sector case is left to the public-sector rules, as for the decree's art. 2.
      [/\A(?!.*#{INDUSTRIAL_ACCIDENT_EXCLUDED.source})(?=.*\b(?:arbeidsongeval|accident\s+du\s+travail)\b)(?=.*\b(?:aangifte|aangeven|aan\s+te\s+geven|melden|termijn|déclaration|déclarer|signaler|délai)\b)/im, '1971041001', '62'],
      [/\b(?:beroepsziekte|beroepsziekten|maladie\s+professionnelle|maladies\s+professionnelles)\b/i, '1970060309', '30'],
      [/\b(?:beroepsziekte|beroepsziekten|maladie\s+professionnelle|maladies\s+professionnelles)\b/i, '1970060309', '30bis'],

      # Motor liability insurance and business registers.
      [/(?=.*\b(?:autoverzekering|verzekering\s+burgerlijke\s+aansprakelijkheid|assurance\s+responsabilité\s+civile)\b)(?=.*\b(?:verplicht|voertuig|obligatoire|véhicule)\b)/i, '1989011371', '2'],
      [/(?=.*\b(?:onverzekerd|zonder\s+verzekering|non\s+assuré|sans\s+assurance)\b)(?=.*\b(?:voertuig|rijden|véhicule|conduire)\b)/i, '1989011371', '22'],
      [/\b(?:zwakke\s+weggebruiker|usager\s+faible)\b/i,             '1989011371', '29bis'],
      [/(?=.*\b(?:onverzekerd|onbekend\s+voertuig|non\s+assuré|véhicule\s+inconnu)\b)(?=.*\b(?:fonds|vergoeding|indemnisation)\b)/i, '1989011371', '19bis-11'],

      # Book 4 Civil Code replaced the old testament-form articles in 2022.
      # Art. 4.184 is explicitly the international-form provision in the
      # current canonical NL corpus.
      [TESTAMENT_FORM_PATTERN, '2022B30600', '4.180'],
      [TESTAMENT_FORM_PATTERN, '2022B30600', '4.181'],
      [TESTAMENT_FORM_PATTERN, '2022B30600', '4.183'],
      [TESTAMENT_FORM_PATTERN, '2022B30600', '4.184'],

      # Private/supplementary hospitalisation policies. Articles 201-206 are
      # supplied as the governing cluster, while the order favours the more
      # specific duration or waiting-period provisions. A pin is evidence to
      # inspect, never proof that a particular policy grants the claimed term.
      [HOSPITALISATION_WAITING_PATTERN, '2014011239', '205'],
      [HOSPITALISATION_WAITING_PATTERN, '2014011239', '206'],
      [HOSPITALISATION_DURATION_PATTERN, '2014011239', '201'],
      [HOSPITALISATION_DURATION_PATTERN, '2014011239', '202'],
      [HOSPITALISATION_DURATION_PATTERN, '2014011239', '203'],
      [HOSPITALISATION_DURATION_PATTERN, '2014011239', '204'],
      [HOSPITALISATION_POLICY_PATTERN, '2014011239', '201'],
      [HOSPITALISATION_POLICY_PATTERN, '2014011239', '202'],
      [HOSPITALISATION_POLICY_PATTERN, '2014011239', '203'],
      [HOSPITALISATION_POLICY_PATTERN, '2014011239', '204'],
      [HOSPITALISATION_POLICY_PATTERN, '2014011239', '205'],
      [HOSPITALISATION_POLICY_PATTERN, '2014011239', '206'],

      [/\b(?:ubo[-\s]register|registre\s+ubo|uiteindelijk\s+begunstigde|bénéficiaire\s+effectif)\b/i, '2017013368', '73'],
      [/\b(?:ubo[-\s]register|registre\s+ubo|uiteindelijk\s+begunstigde|bénéficiaire\s+effectif)\b/i, '2017013368', '74'],
      [/\b(?:ubo[-\s]register|registre\s+ubo|uiteindelijk\s+begunstigde|bénéficiaire\s+effectif)\b/i, '2017013368', '75'],
      [/(?=.*\b(?:kbo|kruispuntbank\s+van\s+ondernemingen|bce|banque-carrefour\s+des\s+entreprises)\b)(?=.*\b(?:inschrij|registr|nummer|identifier|immatricul)\w*\b)/i, '2013A11134', 'III.15'],
      [ONLINE_CONSUMER_RIGHTS_PATTERN, '2013A11134', 'VI.47'],
      [FocusedTopicSourceScope::FLEXI_QUARTER, '2015205102', '4'],
      [FocusedTopicSourceScope::FLEXI_PENSIONER, '2015205102', '3'],
      [DISTANCE_WITHDRAWAL_PATTERN, '2013A11134', 'VI.47'],
      [DISTANCE_WITHDRAWAL_EXERCISE_PATTERN, '2013A11134', 'VI.49'],
      [CUSTOM_GOODS_WITHDRAWAL_PATTERN, '2013A11134', 'VI.53'],
      # How the consumer tells the trader of the withdrawal (Sol 2026-11-16 16:49:59Z: the follow-up "Welk artikel
      # regelt die kennisgeving?" missed Art. VI.49 § 1).
      [WITHDRAWAL_NOTICE_PATTERN, '2013A11134', 'VI.49'],
      [OFF_PREMISES_PATTERN, '2013A11134', 'VI.67'],
      [OFF_PREMISES_LATE_INFORMATION_PATTERN, '2013A11134', 'VI.68'],
      [OFF_PREMISES_PATTERN, '2013A11134', 'VI.69'],
      [OFF_PREMISES_PATTERN, '2013A11134', 'VI.71'],
      [GENERAL_TERMS_PATTERN, '2022A32058', '5.23'],
      [TENANT_DEATH_PATTERN, '2018015087', '42'],
      [TENANT_DEATH_PATTERN, '2018201408', '46'],
      [TENANT_DEATH_PATTERN, '2013A31614', '232'],
      [TENANT_DEATH_PATTERN, '1804032154', '1742'],
      [LANDLORD_DEATH_PATTERN, '2018015087', '42'],
      [LANDLORD_DEATH_PATTERN, '2018201408', '36'],
      [LANDLORD_DEATH_PATTERN, '1804032154', '1742'],
      [COUNSEL_AID_PATTERN, '1967101053', '508/1'],
      [COUNSEL_AID_PATTERN, '1967101053', '508/13'],
      [COUNSEL_AID_PATTERN, '1967101053', '508/7'],
      [COURT_COST_AID_PATTERN, '1967101055', '664'],
      [LEGAL_EXPENSES_INSURANCE_PATTERN, '2014011239', '154'],
      [LEGAL_EXPENSES_INSURANCE_PATTERN, '2014011239', '156'],
      [LEGAL_EXPENSES_INSURANCE_PATTERN, '2014011239', '157'],
      [WARRANTS_PATTERN, '1999012205', '42'],
      [WARRANTS_PATTERN, '1999012205', '43'],
      [CAO_GENERAL_PATTERN, '1968120503', '5'],
      [CAO_GENERAL_PATTERN, '1968120503', '19'],
      [CAO_GENERAL_PATTERN, '1968120503', '26'],
      [CAO_GENERAL_PATTERN, '1968120503', '31'],
      [INDUSTRIAL_ACCIDENT_REPORT_PATTERN, '2003022292', '2'],
      [DISTANCE_CONTRACT_DEFINITION_PATTERN, '2013A11134', 'I.8'],
      [RENTAL_DISPUTE_PEACE_JUDGE_PATTERN, '1967101054', '591'],
      [RENTAL_DISPUTE_PEACE_JUDGE_PATTERN, '1967101054', '629'],
      [RENTAL_FILING_PATTERN, '1967101055', '1344bis'],
      [RENTAL_FILING_PATTERN, '1967101055', '1344septies'],
      [RENTAL_FILING_PATTERN, '2013A31614', '233quinquies'],
      [RENTAL_FILING_PATTERN, '2013A31614', '233octies'],
      [TELEMARKETING_PRIVACY_PATTERN, '2013A11134', 'VI.110'],
      [TELEMARKETING_PRIVACY_PATTERN, '2013A11134', 'VI.112'],
      [TELEMARKETING_PRIVACY_PATTERN, '2013A11134', 'VI.111'],
      [MUNICIPAL_SANCTIONS_PATTERN, '2013000441', '2'],
      [MUNICIPAL_SANCTIONS_PATTERN, '2013000441', '4'],
      [MUNICIPAL_SANCTIONS_PATTERN, '2013000441', '25'],
      [MUNICIPAL_SANCTIONS_PATTERN, '2013000441', '31'],
      # Challenging a GAS fine: the appeal, enforceability, the decision after
      # the defence and the notice (Sol 2026-11-18 21:35:34Z).
      [GAS_FINE_CHALLENGE_PATTERN, '2013000441', '31'],
      [GAS_FINE_CHALLENGE_PATTERN, '2013000441', '30'],
      [GAS_FINE_CHALLENGE_PATTERN, '2013000441', '27'],
      [GAS_FINE_CHALLENGE_PATTERN, '2013000441', '25'],
      # A photo or image taken from the internet: the author's exclusive
      # right, the quotation exception and the other exceptions.
      [INTERNET_IMAGE_PATTERN, '2013A11134', 'XI.165'],
      [INTERNET_IMAGE_PATTERN, '2013A11134', 'XI.189'],
      [INTERNET_IMAGE_PATTERN, '2013A11134', 'XI.190'],
      # A picture of a person: the portrait right (PORTRAIT_USE_PATTERN).
      [PORTRAIT_USE_PATTERN, '2013A11134', 'XI.174'],
      # Cameras at work: CAO nr. 68 (conditions, purposes, proportionality,
      # informing the works council).
      [WORKPLACE_CAMERA_PATTERN, '1998A12677', '3'],
      [WORKPLACE_CAMERA_PATTERN, '1998A12677', '4'],
      [WORKPLACE_CAMERA_PATTERN, '1998A12677', '7'],
      [WORKPLACE_CAMERA_PATTERN, '1998A12677', '9'],
      # Refusing a treatment (TREATMENT_REFUSAL_PATTERN): the right to refuse
      # or withdraw consent, and a refusal in an advance directive.
      [TREATMENT_REFUSAL_PATTERN, '2002022737', '8/1'],
      [TREATMENT_REFUSAL_PATTERN, '2002022737', '8/2'],
      # Guaranteed pay for each category (GUARANTEED_PAY_PATTERN; #1732): the worker (Art. 52), the employee
      # (Art. 70) and the employee hired for less than three months (Art. 71).
      [GUARANTEED_PAY_PATTERN, '1978070303', '52'],
      [GUARANTEED_PAY_PATTERN, '1978070303', '70'],
      [GUARANTEED_PAY_PATTERN, '1978070303', '71'],
      # Contesting a pension decision (#1934): the Charter's three months and the one month KB nr. 50 still
      # prints, side by side, with the fact note saying which applies.
      [PENSION_APPEAL_PATTERN, '1995022286', '23'],
      [PENSION_APPEAL_PATTERN, '1967102410', '66'],
      # The previous price of an announced price reduction (#2109).
      [PRICE_REDUCTION_PATTERN, '2013A11134', 'VI.18'],
      # Contesting a traffic fine (#2231): the immediate collection, the settlement and the payment order.
      [TRAFFIC_FINE_CONTEST_PATTERN, '1968031601', '65/1'],
      [TRAFFIC_FINE_CONTEST_PATTERN, '1968031601', '65'],
      [TRAFFIC_FINE_CONTEST_PATTERN, '1808111901', '216bis'],
      # Witnesses (catalogue 1671, 2876): the party's objection, and the summoned witness's duty in a civil
      # case and before the investigating judge.
      [PARTY_WITNESS_OBJECTION_PATTERN, '1967101055', '915'],
      [PARTY_WITNESS_OBJECTION_PATTERN, '1967101055', '916'],
      [WITNESS_DUTY_PATTERN, '1967101055', '925'],
      [WITNESS_DUTY_PATTERN, '1967101055', '926'],
      [WITNESS_DUTY_PATTERN, '1967101055', '928'],
      [WITNESS_DUTY_PATTERN, '1967101055', '929'],
      [WITNESS_DUTY_PATTERN, '1808111701', '80'],
      [WITNESS_DUTY_PATTERN, '1808111701', '81'],
      # Collective dismissal (#1884): the act of 13 February 1998, chapter VII.
      [COLLECTIVE_DISMISSAL_PATTERN, '1998012088', '62'],
      [COLLECTIVE_DISMISSAL_PATTERN, '1998012088', '66'],
      [COLLECTIVE_DISMISSAL_PATTERN, '1998012088', '67'],
      [COLLECTIVE_DISMISSAL_PATTERN, '1998012088', '68'],
      [COLLECTIVE_DISMISSAL_PATTERN, '1998012088', '69'],
      # The Raad voor Vergunningsbetwistingen (#2065): who may appeal, the exhaustion rule and the 45 days.
      [PERMIT_COUNCIL_PATTERN, '2014036510', '105'],
      # Recidivism (#1988): Book I art. 60, whose consolidated text is out of date, and art. 19 of the law of
      # 16 March 2026, which amended it and replaced the second subparagraph that GwH 14/2026 annulled.
      [RECIDIVISM_PATTERN, '2024002052', '60'],
      [RECIDIVISM_PATTERN, '2026002189', '19'],
      # Receiving a state secret: Book II art. 586, whose consolidated text is out of date, and art. 110 of the law
      # of 16 March 2026, which replaced it after GwH 14/2026.
      [STATE_SECRET_PATTERN, '2024002088', '586'],
      [STATE_SECRET_PATTERN, '2026002189', '110'],
      [VEHICLE_HEADLIGHT_PATTERN, '2026004490', '58'],
      [VEHICLE_HEADLIGHT_PATTERN, '1975120109', '30'],
      [VEHICLE_HEADLIGHT_PATTERN, '1968031501', '28'],
      [VEHICLE_HEADLIGHT_PATTERN, '1975120109', '8'],
      [VEHICLE_HEADLIGHT_PATTERN, '1975120109', '10'],
      [VEHICLE_HEADLIGHT_LIABILITY_PATTERN, '2024001600', '6.6'],
      [VEHICLE_HEADLIGHT_LIABILITY_PATTERN, '2024001600', '6.18'],
      [VEHICLE_HEADLIGHT_LIABILITY_PATTERN, '2024001600', '6.20'],
      [VEHICLE_HEADLIGHT_LIABILITY_PATTERN, '2024001600', '6.5'],
      [PAYMENT_REFUSAL_PATTERN, '2013A11134', 'VI.7/4'],
      [CASH_PAYMENT_PATTERN, '2013A11134', 'VI.7/5'],
      [/(?=.*\b(?:online|webshop|internet|op\s+afstand|afstandsovereenkomst|en\s+ligne|vente\s+à\s+distance|contrat\s+à\s+distance|distance\s+(?:contract|sale)|online\s+purchase)\b)(?=.*\b(?:herroepingsrecht|droit\s+de\s+rétractation|retour(?:neren)?|terugsturen|herroepen|rétracter|retourner|(?:le|la|les|l['’])\s*renvoy\w*|renvoy\w*\s+(?:le|la|les|un|une|mon|ma|mes|ce|cet|cette|ces|l['’])|chang\w*\s+d['’]avis|van\s+gedachten\s+verander\w*|change\w*\s+(?:my|his|her|their)\s+mind|withdraw\w*)\b)/i, '2013A11134', 'VI.47'],
      [/\bontslagmotivering\b|\bmotiveringsplicht\b.{0,60}\b(?:ontslag|werkgever|werknemer)\b|\b(?:ontslag|werkgever|werknemer)\b.{0,60}\bmotiveringsplicht\b|\b(?:motivering|reden(?:en)?)\s+(?:voor|van)\s+(?:mijn\s+)?ontslag\b/i, '2014A01545', '3'],
      [/\bkennelijk\s+onredelijk\s+ontslag\b.*\b(?:vergoeding|schade|weken)\b|\b(?:vergoeding|schade|weken)\b.*\bkennelijk\s+onredelijk\s+ontslag\b/i, '2014A01545', '9'],
      [/\bkennelijk\s+onredelijk\s+ontslag\b|\blicenciement\s+manifestement\s+déraisonnable\b/i, '2014A01545', '8'],

      # Urgent medical aid for an alien staying illegally: the definition
      # first, then who owes it, then who pays. Art. 57 is pinned in the
      # Brussels-Capital version of the OCMW Act: its § 2 is word for word the
      # same in the four regional versions (Flemish 1976B70810, Walloon
      # 1976A70810, German-speaking 1976C70810), and the federal 1976070810
      # holds no article text.
      [URGENT_MEDICAL_AID_PATTERN, '1996022721', '1'],
      [URGENT_MEDICAL_AID_PATTERN, '1976D70810', '57'],
      [URGENT_MEDICAL_AID_PATTERN, '1996022721', '2'],

      # A company's minimum capital: none for the BV, 61 500 euro for the NV.
      [MINIMUM_CAPITAL_BV_PATTERN, '2019A40586', '5:1'],
      [MINIMUM_CAPITAL_BV_PATTERN, '2019A40586', '5:3'],
      [MINIMUM_CAPITAL_BV_PATTERN, '2019A40586', '5:4'],
      [MINIMUM_CAPITAL_NV_PATTERN, '2019A40586', '7:2'],

      # Werkloosheidsbesluit: high-confidence diagnosis cluster.
      [UNEMPLOYMENT_CONDITIONS_PATTERN, '1991013192', '30'],
      [UNEMPLOYMENT_CONDITIONS_PATTERN, '1991013192', '44'],
      [UNEMPLOYMENT_CONDITIONS_PATTERN, '1991013192', '56'],
      [UNEMPLOYMENT_CONDITIONS_PATTERN, '1991013192', '58'],
      [UNEMPLOYMENT_AVAILABILITY_PATTERN, '1991013192', '56'],
      [UNEMPLOYMENT_AVAILABILITY_PATTERN, '1991013192', '58'],
      [UNEMPLOYMENT_TRAINING_EXEMPTION_PATTERN, '1991013192', '92'],
      [UNEMPLOYMENT_TRAINING_EXEMPTION_PATTERN, '1991013192', '93'],
      [UNEMPLOYMENT_TRAINING_EXEMPTION_PATTERN, '1991013192', '94'],
      [UNEMPLOYMENT_FAULT_DISMISSAL_PATTERN, '1991013192', '51'],
      [UNEMPLOYMENT_FAULT_DISMISSAL_PATTERN, '1991013192', '52'],
      [UNEMPLOYMENT_FAULT_DISMISSAL_PATTERN, '1991013192', '53'],
      # Sol 2026-11-25 14:42:20Z (#1944 "Wat is SWT stelsel werkloosheid met bedrijfstoeslag?"): the answer never said
      # who pays the supplement. CAO nr. 17 (1974121960) art. 4, § 1: it is borne by the last employer, unless a
      # generally binding agreement moved that duty to a subsistence fund; art. 3 (as amended by the agreement of
      # 21 October 2025): only after a dismissal notified before 1 April 2025, at 62 by 30 June 2025, with a career of
      # 40 years. Both read in full in NL and FR on the production corpus on 2026-11-26.
      [SWT_PATTERN, '1974121960', '4'],
      [SWT_PATTERN, '1974121960', '3'],

      # Federal VAT Code: small-enterprise exemption/franchise.
      [VAT_SMALL_ENTERPRISE_EXEMPTION_PATTERN, '1969070305', '56bis'],

      # Consumer debt settlement is judicial procedure, not enterprise bankruptcy.
      [/\b(?:collectieve\s+schuldenregeling|règlement\s+collectif\s+de\s+dettes)\b/i, '1967101056', '1675/2'],
      # Sol 2026-11-25 23:21:19Z (#2797 "Hoelang duurt een collectieve schuldenregeling?"): the answer refused any
      # duration. Judicial Code art. 1675/10, § 6: an amicable settlement at most seven years, unless the debtor expressly
      # and with reasons asks for an extension; art. 1675/12, § 2: a judicial settlement at most five years; art.
      # 1675/13, § 2: with a remission of capital, three to five years. Read in full in NL and FR on 2026-11-26.
      [DEBT_SETTLEMENT_DURATION_PATTERN, '1967101056', '1675/10'],
      [DEBT_SETTLEMENT_DURATION_PATTERN, '1967101056', '1675/12'],
      [DEBT_SETTLEMENT_DURATION_PATTERN, '1967101056', '1675/13'],
      # Sol 2026-11-26 07:05:47Z (#2797 on live 1.1.108): the five years of art. 1675/12 were stated as an absolute
      # maximum. Judicial Code art. 51 (1967101052), which art. 1675/12, § 2, lets the debtor invoke and art. 1675/13,
      # § 2, rules out: unless the law provides otherwise, an extension is no longer than the original time limit. Read
      # in full in NL and FR on 2026-11-26.
      [DEBT_SETTLEMENT_DURATION_PATTERN, '1967101052', '51'],
      # Sol 2026-11-26 08:49:45Z (#2548 on live 1.1.109): the rate of a worker's or an employer's social security
      # contributions is art. 38 of the law of 29 June 1981 (1981001048), its first card. Read in full in NL and FR on
      # 2026-11-26.
      [SOCIAL_CONTRIBUTION_RATE_PATTERN, '1981001048', '38'],
      # Sol 2026-11-27 06:39:23Z (#304 on live 1.1.114): unemployment benefit after an occupational accident starts from
      # art. 61, § 2 of the unemployment decree, and its permanent incapacity rule from art. 62. Both read in full and
      # present in NL and FR on 2026-11-27.
      [ACCIDENT_UNEMPLOYMENT_PATTERN, '1991013192', '61'],
      [ACCIDENT_UNEMPLOYMENT_PATTERN, '1991013192', '62'],
      # Sol 2026-11-27 09:38:22Z (#304 on live 1.1.115): for the amount, arts. 114 and 115 of the decree, read in full and
      # present in NL and FR (art. 114 on 2026-11-27, art. 115 on 2026-11-26).
      [ACCIDENT_UNEMPLOYMENT_AMOUNT_PATTERN, '1991013192', '114'],
      [ACCIDENT_UNEMPLOYMENT_AMOUNT_PATTERN, '1991013192', '115'],
      # Sol 2026-11-27 09:38:22Z (#2534 on live 1.1.115): the indemnity statement of a trial-period dismissal answer keeps
      # its support, art. 39 of the employment contracts act (a target already, for an indemnity question).
      [TRIAL_PERIOD_DISMISSAL_PATTERN, '1978070303', '39'],
      [/(?:\bfaillissement\b.{0,60}\b(?:onderneming|vennootschap|handelaar)\b|\b(?:onderneming|vennootschap|handelaar)\b.{0,60}\bfaillissement\b)/i, '2013A11134', 'XX.99'],

      # Regional tax competence. Succession and registration duties are REGIONAL taxes, and
      # for them the region sets the rate, the base and the exemptions while the federal
      # text is residual, so an answer that gives a figure without naming a gewest is
      # quoting a rate that may apply nowhere.
      #
      # These are pinned rather than left to retrieval because the citation has to survive
      # the guards: an /laws/1989021010 link whose law was not retrieved is stripped by
      # LinkGuard, and the bare "art. 3" left behind is then reported as an unsupported
      # citation. Pinning is what makes the statement quotable at all.
      [REGIONAL_TAX_COMPETENCE_PATTERN, '1989021010', '3'],
      [REGIONAL_TAX_COMPETENCE_PATTERN, '1989021010', '4'],
      [FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN, '1936033102', '1'],
      [FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN, '1989021010', '5'],
      [FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN, '2013036154', '2.7.3.2.2'],
      [GIFT_TAX_RATE_PATTERN, '2013036154', '2.8.4.1.1'],
    ].freeze

    # What each row of ARTICLE_PINS is matched with (LookaheadAnchor). The row itself stays the answer, because later
    # steps ask by identity which pattern it came from. matching_article_pins normalises whitespace first, which the
    # anchor requires, and uses the match as a boolean.
    ARTICLE_PIN_MATCHERS = begin
      anchored = {}.compare_by_identity
      ARTICLE_PINS.map { |pin| [anchored[pin.first] ||= LookaheadAnchor.anchored(pin.first), pin] }.freeze
    end

    # Deployment tooling must validate the complete target surface, not a
    # hand-maintained subset of laws that happened to need a repair import.
    # Include the exact regional rescue targets as well as ARTICLE_PINS so
    # neither deterministic source path can escape the readiness contract.
    # The historical 1867 Criminal Code targets are
    # the only pins that may intentionally resolve through an abolished law.
    ARTICLE_PIN_TARGETS = (ARTICLE_PINS
                          .map { |_pattern, numac, article_number| [numac, article_number].freeze } +
                          REGIONAL_SHORT_COMMERCIAL_TARGETS + REGIONAL_RENT_INCREASE_TARGETS +
                          REGIONAL_RENT_INDEXATION_TARGETS +
                          REGIONAL_RENTAL_DEPOSIT_TARGETS + REGIONAL_RENTAL_TERMINATION_TARGETS +
                          REGIONAL_RENTAL_REPAIR_TARGETS + REGIONAL_RENTAL_RIGHTS_TARGETS + RENTAL_FILING_TARGETS +
                          CommercialWebsiteIntent::ALL_ARTICLE_TARGETS +
                          MarketplaceCivilClaimIntent::ALL_ARTICLE_TARGETS)
                          .uniq
                          .sort
                          .freeze
    ARTICLE_PIN_ALLOWED_ABOLISHED_TARGETS = ARTICLE_PIN_TARGETS
                                             .select { |numac, _article_number| numac == '1867060850' }
                                             .freeze
    ZIV_ARTICLE_PIN_TARGETS = ARTICLE_PIN_TARGETS
                              .select { |numac, _article_number| numac == '1994071451' }
                              .freeze

    def self.article_pin_targets
      ARTICLE_PIN_TARGETS
    end

    # The readiness targets whose title differs per language (the general
    # noise group's territorial rows and the road speed group's regional
    # Art. 11): [numac, language_id, article, phrase], each checked in its own
    # language only (GeneralNoiseScope and RoadSpeedSources READINESS_TARGETS).
    def self.language_article_pin_targets
      GeneralNoiseScope::READINESS_TARGETS + RoadSpeedSources::READINESS_TARGETS
    end

    # A member of GOVERNING_GROUP_TARGETS that its builder marked for the
    # question: a regional housing topic candidate, or a competence or filing
    # pin of a filing question.
    def self.governing_source?(article)
      return false unless article[:governing_group] == true

      number = article[:article_title].to_s[%r{\A\s*Art(?:ikel|icle)?\.?\s*([[:alnum:]][\w/.:-]*?)\.?\s*\z}i, 1]
      GOVERNING_GROUP_TARGETS.include?([article[:numac].to_s, number.to_s.downcase])
    end

    def self.rental_filing_question?(question)
      rental_topic?(question.to_s.gsub(/[[:space:]]+/, ' '), RENTAL_FILING_ACTION_PATTERN)
    end

    # The filing rules follow the lease regime: a home lease (residential,
    # social or student) keeps all four; any other lease of goods (a hired
    # movable, a garage, business premises) keeps Judicial Code Art. 1344bis
    # only, which covers every lease of goods; an agricultural lease keeps
    # none, as Art. 1344bis yields to the rules on agricultural leases and the
    # other three concern dwellings.
    def self.rental_filing_targets(question)
      return [] unless rental_filing_question?(question)

      case rental_regime(question)
      when :agricultural then []
      when :residential, :social, :student then RENTAL_FILING_TARGETS
      else RENTAL_FILING_TARGETS.first(1)
      end
    end

    # Old Civil Code Art. 1743 in a pure filing question: no sale, buyer or
    # new owner named and the article not asked for (held-out 2432).
    def self.lease_sale_rule_in_pure_filing?(article, question)
      return false unless (article[:numac] || article['numac']).to_s == '1804032154'

      number = (article[:article_title] || article['article_title']).to_s.sub(/\A\s*Art(?:ikel|icle)?\.?\s*/i, '').delete(' ')
      return false unless number.sub(/\.+\z/, '').casecmp?('1743')

      text = question.to_s.gsub(/[[:space:]]+/, ' ')
      rental_filing_question?(text) && !text.match?(LEASED_PROPERTY_SALE_PATTERN) && !text.match?(LEASE_SALE_ARTICLE_PATTERN)
    end

    def pinned_articles(question)
      matched = matching_article_pins(question)
      return [] if matched.empty?

      # A filing question's competence and filing rules are its governing
      # group (governing_source?).
      procedure_governing = self.class.rental_filing_targets(question).any?
      matched.filter_map do |_rx, numac, artnum|
        normalized_title = "Art#{artnum}".delete(' .').downcase
        art = ::Article
              .select('articles.*, COALESCE(legislation.short_title, legislation.title) as law_title, ' \
                      'legislation.is_abolished, legislation.is_modification')
              .joins('LEFT JOIN contents ON articles.content_numac = contents.legislation_numac AND articles.language_id = contents.language_id')
              .joins('LEFT JOIN legislation ON contents.legislation_numac = legislation.numac AND contents.language_id = legislation.language_id')
              .where(content_numac: numac, language_id: @language_id)
              .where("LOWER(REPLACE(REPLACE(article_title, ' ', ''), '.', '')) = ?", normalized_title)
              .first
        unless art
          Rails.logger.warn("[ArticlePins] target missing: #{numac} Art. #{artnum} (language #{@language_id})")
          next
        end

        law_title = art.law_title || lookup_law_title(numac, @language_id) || "Wetgeving #{numac}"
        if question.match?(FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN) &&
           FOREIGN_SUCCESSION_APPLICABILITY_TARGETS.include?([numac, artnum])
          labels = FOREIGN_SUCCESSION_REGIONAL_LABELS.fetch(@language, FOREIGN_SUCCESSION_REGIONAL_LABELS.fetch('nl'))
          law_title = "#{labels.fetch(numac)}: #{law_title}" if labels.key?(numac)
        end
        filing_scope = RENTAL_FILING_SCOPE_LABELS.fetch(@language, RENTAL_FILING_SCOPE_LABELS.fetch('nl'))[[numac, artnum]]
        law_title = "#{filing_scope}: #{law_title}" if filing_scope

        source = {
          id: art.id, numac: art.content_numac,
          law_title: law_title,
          article_title: art.article_title, article_text: art.article_text,
          article_variant: art.try(:article_variant),
          language_id: art.language_id, similarity: 99.0, pinned: true,
          is_abolished: art.try(:is_abolished) == 1, is_modification: art.try(:is_modification) == 1
        }
        source[:governing_group] = true if procedure_governing && RENTAL_PROCEDURE_TARGETS.include?([numac, artnum])
        if numac == '1975120109' && artnum == '8' && VehicleHeadlightGlareSourceScope.topic?(question)
          # The actual 8.3 control rule follows more than 7k characters of
          # age rules. Keep the full source unchanged, but start this automatic
          # headlight-query context window at the literal stored subsection.
          source[:context_excerpt_anchor] = '8.3.'
        end
        if numac == '1976D70810' && artnum == '57' && question.to_s.gsub(/[[:space:]]+/, ' ').match?(URGENT_MEDICAL_AID_PATTERN)
          # The stored text opens the urgent-medical-aid paragraph as
          # "(§ 2. (In afwijking", and the model read past it: 4 of 78
          # evaluated answers cited the clause as "§ 1, 1°". Start this
          # context window at the paragraph; § 1 is not what is asked.
          source[:context_excerpt_anchor] = '§ 2.'
        end
        source
      end
    rescue StandardError => e
      # Pins recover the governing articles ordinary retrieval misses, so losing them is a search that did not finish,
      # and the reader is told, as for any other source that could not be searched through.
      @retrieval_degradation ||= ARTICLE_PINS_UNAVAILABLE
      Rails.logger.warn("[ArticlePins] skipped: #{e.class}")
      []
    end

    # Extract keywords from a legal question (bilingual NL/FR + cross-lingual)
    def extract_keywords(question)
      # Legal term mappings: user term → [search terms with synonyms]
      legal_terms = build_legal_term_map

      # Find matching legal terms
      phrases = []
      legal_terms.each do |pattern, terms|
        match = if pattern.is_a?(Regexp)
                  question =~ pattern
                else
                  question.downcase.include?(pattern.to_s.downcase)
                end
        phrases += terms if match
      end

      # A mapped concept must not erase the remainder of the actual question,
      # and a forum introduction must not consume all four old fallback slots.
      # Reserve room for distinct original terms before adding synonyms. This
      # keeps dates and the concrete noun being classified without an LLM call,
      # a statute-specific pin, or unbounded OR terms in the FTS query.
      result = (phrases.compact.uniq.take(4) + meaningful_query_words(question)).uniq.take(MAX_LEXICAL_TERMS)
      expansions = result.flat_map { |term| QUERY_EXPANSIONS[term.downcase] || [] }
      (result + expansions).uniq.take(MAX_LEXICAL_TERMS)
    end

    def meaningful_query_words(question)
      question.to_s.downcase.scan(/[[:alnum:]]+/)
              .select { |word| (word.length >= 4 || IMPORTANT_SHORT_QUERY_WORDS.include?(word)) && !QUERY_STOP_WORDS.include?(word) }
              .uniq
    end

    # Cheap, bounded second/third lexical views of the user's same question:
    # original meaningful words and the already-owned legal vocabulary map.
    # Relevance, legal scope, future-law sanitation and pins still run AFTER
    # the merge. One pass is byte-for-byte the legacy keyword query.
    def research_keyword_variants(question, keywords, passes: 1)
      variants = [keywords]
      return variants if passes <= 1

      original = meaningful_query_words(question).take(MAX_LEXICAL_TERMS)
      variants << original if original.any? && original != keywords
      if passes >= 3
        mapped = (keywords - original).take(MAX_LEXICAL_TERMS)
        variants << mapped if mapped.length >= 2 && !variants.include?(mapped)
      end
      variants.take(passes)
    end

    # Find articles by keyword search (FTS5 with LIKE fallback)
    def find_by_keywords(keywords, limit: 5)
      return [] if keywords.empty?

      articles = find_by_keywords_fts(keywords, limit)
      return articles if articles.any?

      find_by_keywords_like(keywords, limit)
    end

    # Open item 59 (10 December 2026): when the semantic hits are about one law, the lexical slots go first to the
    # question's phrases inside that law. The global pass is an OR of single words over the whole corpus, so for "Qui
    # sont les instances de réparation en matière d'aménagement du territoire en Flandre ?" its slots went to articles
    # of two environment decrees, while VCRO art. 1.4.9, the one article naming those instances, reached the model or
    # not depending on its semantic rank (4th or 5th of four semantic slots). A law is the subject when it holds at
    # least IN_LAW_MIN_ROWS of the first IN_LAW_WINDOW semantic hits and more than twice any other law's count.
    IN_LAW_WINDOW = 20
    IN_LAW_MIN_ROWS = 5
    # FTS rowids ranked before the law filter. Measured on production: 0.04 s for the 354 matches of the example's
    # phrases, 0.1 to 0.55 s for a full window of common phrases. Bounding the MATCH by the law's rowids instead took
    # 22 s.
    IN_LAW_FTS_WINDOW = 2000
    # Phrase hits kept: the lexical places of the context (lexical_quota 2 at every depth but thorough).
    IN_LAW_SLOTS = 2
    # Words that may join two words of a phrase ("instances de réparation", "matière d'aménagement").
    PHRASE_CONNECTIVES = Set.new(%w[de du des d la le les l van der het den von dem of the]).freeze

    def in_law_phrase_hits(semantic, question, limit:)
      numac, law_title = dominant_law(semantic)
      return [] unless numac

      phrases = question_phrases(question, law_title)
      return [] if phrases.empty?

      ranked = in_law_ranked_ids(phrases.map { |phrase| "\"#{phrase}\"" }.join(' OR '))
      return [] if ranked.empty?

      # Articles only: a heading row (LNK, "Division 4. ... Les instances de réparation") ranked first for the example.
      in_law = Article.where(id: ranked, content_numac: numac, language_id: @language_id, article_type: 'ART').pluck(:id).to_set
      ids = ranked.select { |id| in_law.include?(id) }
      Rails.logger.info("[Search] In-law phrase pass: #{numac}, #{phrases.size} phrases, #{ids.size} hits")
      return [] if ids.empty?

      # Flagged, so the context's lexical places take them first (SearchFanOut#retain_final_hybrid_quota):
      # on the first evaluation every phrase hit became an ordinary keyword row and the places went by semantic score.
      keyword_hits_for(ids, [limit, IN_LAW_SLOTS].min).map { |hit| hit.merge(in_law_phrase: true) }
    rescue StandardError => e
      Rails.logger.warn("[Search] In-law phrase pass skipped (#{e.class})")
      []
    end

    # [numac, law title] of the law the semantic hits are about, or nil.
    def dominant_law(semantic)
      top = Array(semantic).first(IN_LAW_WINDOW)
      counts = top.group_by { |row| row[:numac].to_s }.except('').transform_values(&:size)
      numac, count = counts.max_by { |_numac, size| size }
      return unless numac && count >= IN_LAW_MIN_ROWS && count > 2 * counts.except(numac).values.max.to_i

      row = top.find { |hit| hit[:numac].to_s == numac && hit[:language_id].to_i == @language_id } ||
            top.find { |hit| hit[:numac].to_s == numac }
      [numac, row[:law_title].to_s]
    end

    # Two meaningful question words, side by side or joined by one connective, as FTS phrases. A phrase that starts or
    # ends with a word of the law's title ("aménagement du territoire", "matière d'aménagement" in the VCRO) matches
    # much of that law and is left out.
    def question_phrases(question, law_title)
      tokens = fts_tokens(question)
      title_words = fts_tokens(law_title).to_set
      meaningful = ->(token) { token.present? && (token.length >= 4 || IMPORTANT_SHORT_QUERY_WORDS.include?(token)) && !QUERY_STOP_WORDS.include?(token) }
      phrases = tokens.each_with_index.filter_map do |first, index|
        next unless meaningful.call(first)

        second = tokens[index + 1]
        if meaningful.call(second)
          [first, second]
        elsif PHRASE_CONNECTIVES.include?(second) && meaningful.call(tokens[index + 2])
          [first, second, tokens[index + 2]]
        end
      end
      phrases.reject { |words| title_words.include?(words.first) || title_words.include?(words.last) }
             .map { |words| words.join(' ') }.uniq.take(MAX_LEXICAL_TERMS)
    end

    # FTS rowids for the phrases in BM25 order, from the primary laws database, whose FTS rowids are article ids.
    def in_law_ranked_ids(match_expr)
      path = primary_fts_search_database_path
      return [] unless path && File.file?(path)

      fts_search_database(path).execute('SELECT rowid FROM articles_fts WHERE articles_fts MATCH ? ORDER BY rank LIMIT ?',
                                        [match_expr, IN_LAW_FTS_WINDOW]).map(&:first)
    end

    # Merge semantic and lexical results while reserving a small lexical slice.
    # FTS is especially valuable for terminology/morphology misses; without the
    # quota, high-scoring semantic neighbours can push every lexical hit out of
    # the context before the title relevance filter gets to inspect it.
    def merge_search_results(embedding_results, keyword_results, limit: 15, lexical_quota: 3)
      seen_ids = Set.new
      semantic = []

      embedding_results.each do |result|
        next if seen_ids.include?(result[:id])

        seen_ids.add(result[:id])
        semantic << result
      end

      semantic_by_id = semantic.index_by { |result| result[:id] }
      lexical_seen = Set.new
      lexical = keyword_results.filter_map do |result|
        next if lexical_seen.include?(result[:id])

        lexical_seen.add(result[:id])
        # A lexical hit may also be a low-ranked semantic hit. It still needs
        # to consume one lexical-quota slot; otherwise marking every semantic
        # ID as seen before truncation silently defeats the vocabulary rescue.
        (semantic_by_id[result[:id]] || result).merge(keyword_hit: true)
      end

      lexical_keep = lexical.take([lexical_quota, limit].min)
      lexical_ids = lexical_keep.to_set { |result| result[:id] }
      semantic_keep = semantic.reject { |result| lexical_ids.include?(result[:id]) }
                              .take([limit - lexical_keep.length, 0].max)
      (semantic_keep + lexical_keep).sort_by { |result| -result[:similarity] }
    end

    # The German lane's rows (GermanArticleSearch#search): pointers (French
    # rows plus :german_evidence) and, with GERMAN_ORIGINALS_MODE=on, binding
    # German originals (language 3 rows plus :german_original). Each kind
    # merges by its own rule and under its own cap.
    def merge_german_pointers(articles, rows)
      rows = Array(rows).select { |row| row.is_a?(Hash) && row[:id] }
      return articles if rows.empty?

      originals, pointers = rows.partition { |row| row[:german_original].is_a?(Hash) }
      articles = merge_pointer_rows(articles, pointers) if pointers.any?
      articles = merge_german_originals(articles, originals) if originals.any?
      articles
    end

    # A pointer to a row the pool already holds adds its evidence and lifts
    # the similarity to the higher of the two, taking no slot; otherwise at
    # most MAX_POINTERS new rows enter, best first. The pool is re-ranked by
    # similarity, as merge_search_results ranks it.
    def merge_pointer_rows(articles, pointers)
      pointer_by_id = pointers.index_by { |pointer| pointer[:id] }
      existing = 0
      merged = articles.map do |article|
        pointer = pointer_by_id[article[:id]]
        next article unless pointer

        existing += 1
        article.merge(
          similarity: [article[:similarity].to_f, pointer[:similarity].to_f].max,
          german_evidence: pointer[:german_evidence]
        )
      end
      existing_ids = articles.to_set { |article| article[:id] }
      entering = pointers.reject { |pointer| existing_ids.include?(pointer[:id]) }
                         .take(LegalChatbot::GermanArticleSearch::MAX_POINTERS)
      Rails.logger.info("[GermanLane] merged: existing=#{existing} entered=#{entering.size} of #{pointers.size}")

      (merged + entering).sort_by { |result| -result[:similarity].to_f }
    end

    # Binding German originals enter as rows of their own, at most
    # MAX_ORIGINALS, best first. The binding text wins: every NL or FR row of
    # the pool with the same numac and article number as an entering original
    # is its translation and leaves the pool, so the model reads the article
    # once, in the language that is law. Other articles of the same act stay.
    def merge_german_originals(articles, originals)
      existing_ids = articles.to_set { |article| article[:id] }
      entering = originals.reject { |original| existing_ids.include?(original[:id]) }
                          .sort_by { |original| -original[:similarity].to_f }
                          .take(LegalChatbot::GermanArticleSearch::MAX_ORIGINALS)
      keys = entering.filter_map { |original| german_original_key(original) }.to_set
      kept = articles.reject do |article|
        [1, 2].include?(article[:language_id]) && keys.include?(german_original_key(article))
      end
      Rails.logger.info(
        "[GermanLane] originals merged: entered=#{entering.size} of #{originals.size} " \
        "replaced_translations=#{articles.size - kept.size}"
      )

      (kept + entering).sort_by { |result| -result[:similarity].to_f }
    end

    # [numac, "#art-N"], nil without an article number (such a row is never
    # taken for a translation).
    def german_original_key(row)
      anchor = extract_article_anchor(row[:article_title].to_s)
      anchor && [row[:numac].to_s, anchor]
    end

    # Future law (TOEKOMSTIG RECHT / DROIT FUTUR) is enacted but NOT YET IN FORCE. Drop a
    # row that IS future law; cut the trailing future block off a row that merely carries
    # one, keeping its in-force half.
    #
    # This has to happen on the way OUT rather than in the SELECTs. normalize_article_number
    # strips the marker from an article number, so once a row is keyed a future variant is
    # indistinguishable from the in-force article it shadows - same anchor, same
    # citation-repair key. And validate_answer_quotes would then certify a blockquote taken
    # from it, because verification is verbatim presence in the source text.
    #
    # Justel keeps filing a version as future law after its commencement has passed
    # (FutureLaw.commenced_on). Such a version, when it is newer than the plain row, is the
    # text in force: it takes the plain row's place under the plain title (the road traffic
    # law's Art. 33, Sol #2058); without a plain row it stands in its own. A future block
    # inside a row whose commencement has passed is that row's text (FutureLaw.in_force_text).
    # An article inserted with an undetermined commencement stays, marked as not in force
    # (Sol #2231).
    #
    # See docs/ops/future-law-in-retrieval-2026-08-07.md.
    # Admission and citation repair can receive rows from different retrievers
    # and languages. Consult the current review status of the cited edition.
    def self.without_review_holds(articles)
      held = {}
      articles.reject do |article|
        numac = article[:numac] || article[:content_numac]
        if numac == LogiesAnnex6::NUMAC && article[:article_title].to_s.delete(' ').delete_suffix('.') == LogiesAnnex6::KEY
          lang = article[:language_id].to_i
          languages = [1, 2].include?(lang) ? [lang] : [1, 2]
          next languages.any? { |id| held.fetch([numac, id]) { held[[numac, id]] = LogiesAnnex6.held?(id) } }
        end
        next false unless numac == ReviewedArticleEdition::VCRO

        number = article[:article_title].to_s[/\AArt\.\s*(\d+[._]\d+[._]\d+)(?:[._ ](?:TOEK\w*|DROIT\w*|FUT\w*))?\.?\z/i, 1]
        next false unless number

        title = "Art.#{number.tr('_', '.')}"
        language = article[:language_id].to_i
        languages = [1, 2].include?(language) ? [language] : [1, 2]
        languages.any? do |lang|
          held[lang] ||= ReviewedArticleEdition.held_titles(ReviewedArticleEdition::VCRO, lang)
          held[lang].include?(title)
        end
      end
    end

    # Texts that do not apply yet, kept as coming rules per search (sanitize_future_law). An article counts once,
    # whatever its languages.
    UPCOMING_LIMIT = 2

    def sanitize_future_law(articles)
      rows = self.class.without_review_holds(Array(articles))
      reviewed = reviewed_wordings_for(rows)
      as_of = Date.current
      versions = commenced_versions_for(rows.reject { |article| reviewed.key?(reviewed_key(article)) }, as_of: as_of)
      # The acts of which no part applies yet, with their days, read once for all the rows (FutureLaw.pending_law_schedule).
      pending_laws = LegalChatbot::FutureLaw.pending_law_schedule(rows.map { |article| article[:numac] }, as_of: as_of)
      emitted = Set.new
      upcoming = Set.new
      rows.filter_map do |article|
        if (entry = reviewed[reviewed_key(article)])
          next unless emitted.add?([:reviewed, entry.numac, entry.language_id, entry.article_title])

          next reviewed_version(article, entry)
        end
        key = future_law_key(article)
        version = versions[key]
        if LegalChatbot::FutureLaw.variant_future?(article[:article_variant]) ||
           LegalChatbot::FutureLaw.title_future?(article[:article_title])
          next unless version && emitted.add?(key)

          next commenced_version(article, version[:title], version)
        end
        # A text that does not apply yet is kept as a coming rule, at most UPCOMING_LIMIT articles, under a header
        # that names its day or days (LegalChatbotService#upcoming_note; the owner, 11 December 2026: "chatbot could
        # quote future law as well"): a row of an act of which no part applies yet (1.3.36 left it out), and an
        # article inserted as a whole from a day still to come, future law without Justel's marker
        # (FutureLaw.pending_insertion_on; 1.3.37 left it out), art. 7ter of the pension decree of 1996 from
        # 1 July 2027 among them. A future-labelled version of an article in force stays out (above): its number is
        # the in-force article's, so a quote from it could pass for the current text.
        days = pending_laws[article[:numac].to_s]
        insertion_day = LegalChatbot::FutureLaw.pending_insertion_on(article[:article_text], as_of: as_of) unless days
        if days || insertion_day
          coming = [article[:numac].to_s, LegalChatbot::FutureLaw.title_key(article[:article_title])]
          next unless upcoming.include?(coming) || upcoming.size < UPCOMING_LIMIT

          upcoming << coming
          next article.merge(upcoming_days: days || [insertion_day])
        end

        if version && version[:status] == :newer
          next unless emitted.add?(key)

          next commenced_version(article, article[:article_title], version)
        end
        next if emitted.include?(key)

        in_force_article(article, as_of)
      end
    end

    # Open item 59: an article the law page shows in a reviewed wording (ReviewedWording, config/reviewed_wordings.json:
    # 48 VCRO articles whose Justel consolidation omits an amendment in force) reaches the model in that wording too,
    # once, under its plain title, in place of the Justel rows it was composed from. Those are the plain row and the
    # future-labelled row it folds in, which the future-law keys keep apart ("Art.6_2.1.TOEKOMSTIG_RECHT" is art6_21,
    # the plain row art621): until 9 December 2026 the model read the former wording of art. 6.2.1 and a future block
    # without the change of 3 July 2026 side by side, and neither is the text in force. As on the page, a wording
    # applies only while every row it pins is stored exactly as reviewed. Returns { reviewed_key => entry }.
    def reviewed_wordings_for(rows)
      found = {}
      rows.map { |article| [article[:numac].to_s, article[:language_id].to_i] }.uniq.each do |numac, language|
        entries = ReviewedWording.entries.select { |entry| entry.numac == numac && entry.language_id == language }
        next if entries.empty?

        stored = reviewed_rows_for(numac, language, entries.flat_map { |entry| entry.pins.keys }.uniq)
                 .group_by(&:article_title)
        entries.each do |entry|
          next unless entry.applies_to?(stored)

          ([entry.article_title] + entry.folds).each do |title|
            found[reviewed_key(numac: numac, language_id: language, article_title: title)] = entry
          end
        end
      end
      found
    end

    # The stored rows a reviewed wording pins (one query per law and language that has wordings).
    def reviewed_rows_for(numac, language, titles)
      Article.where(content_numac: numac, language_id: language, article_title: titles).to_a
    end

    def reviewed_key(article)
      [article[:numac].to_s, article[:language_id].to_i,
       LegalChatbot::FutureLaw.title_key(LegalChatbot::FutureLaw.base_title(article[:article_title]))]
    end

    # A reviewed wording that repeals the whole article ("Art. 6.2.3. <Opgeheven bij DVR 2024-04-26/52, ...>": 36 of
    # the 48, the VCRO's enforcement articles, which the framework decree replaced from 1 April 2026).
    # The French rows put no-break spaces before the repeal ("Art. 6.1.1.\n  <Abrogé par DCFL ..."), which \s does
    # not match.
    REVIEWED_REPEAL = /\A[[:space:]]*(?:Art(?:ikel|icle)?\.?[[:space:]]*)?[^[:space:]]+?\.?[[:space:]]*
                       (?:<[[:space:]]*(?:Opgeheven[[:space:]]+bij|Abrogé[[:space:]]+par)\b|
                          \([[:space:]]*(?:opgeheven|abrogé)[[:space:]]*\))/ix

    # The reviewed wording as the version in force since the day it took effect (the header line says so); a repeal is
    # flagged as Justel's consolidated repeals are, so it is no evidence and carries the repeal warning.
    def reviewed_version(article, entry)
      article.merge(article_title: entry.article_title, article_text: entry.text, article_variant: nil,
                    commenced_amendment: true, commenced_on: entry.since, future_amendment: false,
                    future_effective_date: nil, uncommenced_insertion: false, reviewed_wording: true,
                    is_abolished: entry.text.match?(REVIEWED_REPEAL))
    end

    # One row's text in force: its in-force half with the pending block flagged, a future block whose
    # commencement has passed as its text, and an insertion without a commencement flagged.
    def in_force_article(article, as_of)
      text, day, pending = LegalChatbot::FutureLaw.in_force_text(article[:article_text], as_of: as_of)
      return nil if text.blank?

      result = article
      result = result.merge(article_text: text, commenced_amendment: true, commenced_on: day) if day
      if pending
        result = result.merge(article_text: text, future_amendment: true,
                              future_effective_date: LegalChatbot::FutureLaw.effective_date(pending))
      end
      result = result.merge(uncommenced_insertion: true) if LegalChatbot::FutureLaw.uncommenced_insertion?(article[:article_text])
      result
    end

    # [numac, language_id, title key of the plain article] for a plain or a future row.
    def future_law_key(article)
      base = LegalChatbot::FutureLaw.base_title(article[:article_title])
      [article[:numac].to_s, article[:language_id], LegalChatbot::FutureLaw.title_key(base)]
    end

    # The version in force of an article whose newer text Justel still files as future law:
    # the given title, the newer text without its marker heading, and the day it took effect.
    # A further future block in it stays a pending change.
    def commenced_version(article, title, version)
      text, _day, pending = LegalChatbot::FutureLaw.in_force_text(
        LegalChatbot::FutureLaw.without_heading_marker(version[:text])
      )
      article.merge(
        article_title: title, article_text: text.to_s, article_variant: nil,
        commenced_amendment: true, commenced_on: version[:day],
        future_amendment: !pending.nil?,
        future_effective_date: pending && LegalChatbot::FutureLaw.effective_date(pending)
      )
    end

    # { future_law_key => { title:, text:, day:, status: :newer | :standalone } } for the commenced
    # future versions of the articles among the rows. One query per law and language, bounded by the
    # title index (future_rows_for); a plain row not among the rows is read for the comparison.
    def commenced_versions_for(rows, as_of:)
      wanted = Hash.new { |hash, law| hash[law] = Set.new }
      rows.each do |article|
        next if article[:numac].to_s.start_with?('FISCONET') || article[:article_title].blank?

        numac, language, key = future_law_key(article)
        wanted[[numac, language]] << key
      end
      wanted.each_with_object({}) do |((numac, language), keys), found|
        future_rows_for(numac, language).each do |title, text|
          base = LegalChatbot::FutureLaw.base_title(title)
          key = LegalChatbot::FutureLaw.title_key(base)
          next unless keys.include?(key) && LegalChatbot::FutureLaw.title_future?(title)

          day = LegalChatbot::FutureLaw.commenced_on(text, as_of: as_of)
          next unless day

          plain = plain_text_among(rows, numac, language, key) || plain_row_text_for(numac, language, key)
          status = if plain.nil? then :standalone
                   elsif LegalChatbot::FutureLaw.newer_than_plain?(text, plain, day) then :newer
                   end
          found[[numac, language, key]] = { title: base, text: text, day: day, status: status } if status
        end
      end
    rescue StandardError => e
      Rails.logger.warn("[FutureLaw] commenced versions skipped: #{e.class}")
      {}
    end

    FUTURE_TITLE_QUERY = 'article_title : (toekomstig OR futur)'

    # [[title, text], ...] of the law's rows filed as future law, through the title index: the
    # subquery stands on its own (the FTS join trap), and article_variant has no index.
    def future_rows_for(numac, language)
      ::Article.where(content_numac: numac, language_id: language)
               .where('articles.rowid IN (SELECT rowid FROM articles_fts WHERE articles_fts MATCH ?)', FUTURE_TITLE_QUERY)
               .pluck(:article_title, :article_text)
    end

    # The plain row's text by its title key, or nil.
    def plain_row_text_for(numac, language, key)
      ::Article.where(content_numac: numac, language_id: language)
               .where("LOWER(REPLACE(REPLACE(article_title, ' ', ''), '.', '')) = ?", key)
               .pick(:article_text)
    end

    def plain_text_among(rows, numac, language, key)
      rows.find do |article|
        article[:numac].to_s == numac && article[:language_id] == language &&
          !LegalChatbot::FutureLaw.title_future?(article[:article_title]) &&
          LegalChatbot::FutureLaw.title_key(article[:article_title]) == key
      end&.dig(:article_text)
    end

    # The governing group (governing_source?) is kept whole and once each. It
    # counts toward the limit and every other row, pins included, shares what
    # is left, so optional breadth stays capped. The kept pins, governing or
    # not, keep their search order ahead of the optional rows; without a
    # governing row, or when everything fits, this is the quota as before.
    def retain_final_search_quota(results, limit:, lexical_quota: 3)
      governing = results.select { |result| self.class.governing_source?(result) }
                         .uniq { |result| [result[:numac], result[:article_title], result[:language_id]] }
      rest = results.reject { |result| self.class.governing_source?(result) }
      room = [limit - governing.length, 0].max
      pins = rest.select { |result| result[:pinned] }.take(room)
      remaining = rest.reject { |result| pins.include?(result) }
      lexical = remaining.select { |result| result[:keyword_hit] }
                         .take([lexical_quota, room - pins.length].min)
      semantic = remaining.reject { |result| lexical.include?(result) }
                          .take(room - pins.length - lexical.length)
      pins = results.select { |result| governing.include?(result) || pins.include?(result) } if governing.any?

      (pins + semantic + lexical)
        .sort_by { |result| result[:pinned] ? -Float::INFINITY : -result[:similarity].to_f }
        .take(governing.length + room)
    end

    # Filter articles by title relevance to the question
    def filter_by_title_relevance(articles, question)
      telemarketing_scope_resolver.preload(articles) if TelemarketingPrivacyIntent.topic?(question)
      preload_annulments(articles, question)
      question_lower = question.downcase
      # scan (not split) strips punctuation so 'verkoop?' matches title word
      # 'verkoop'; keep important short legal tokens ('btw', 'cao', ...) that
      # the length cut used to discard; dropping 'btw' filtered every real
      # VAT hit out of context.
      question_words = meaningful_query_words(question_lower)
      topic_keywords = extract_topic_keywords(question_lower)
      matched_core_numacs = matching_core_law_numacs(question)
      context_numacs = @context_numacs.to_set

      lnk_articles = []
      substantive_articles = []

      articles.each do |article|
        # Headings used to bypass the subject gate in the low-hit fallback.
        # Lexical similarity may justify a heading, but cannot make an
        # inheritance/budget/railway heading relevant to another civil issue.
        next unless contextual_source_relevant?(article, question)

        article_title = article[:article_title] || ''
        if article_title.start_with?('LNK') || article_title =~ /^(HOOFDSTUK|CHAPITRE|AFDELING|SECTION|TITEL|TITRE)\b/i
          lnk_articles << article
        else
          substantive_articles << article
        end
      end

      filtered = substantive_articles.select do |article|
        title = (article[:law_title] || '').downcase
        next false unless contextual_source_relevant?(article, question)
        # Catalogue membership is not query relevance. Only an explicitly
        # matched law, a viewed law, or an article pin earns this exemption.
        next true if article[:pinned] || matched_core_numacs.include?(article[:numac]) || context_numacs.include?(article[:numac])
        next true if article[:numac].present? && question_lower.include?(article[:numac].to_s.downcase)

        title_words = title.scan(/[[:alnum:]]+/)
        has_topic_match = topic_keywords.any? { |kw| title.include?(kw) }
        has_word_overlap = question_words.intersect?(title_words)
        # A strong vector match bypasses lexical title filtering. Threshold is
        # cosine (0..1) since the 2026-07-13 metric-aware serve; the old 1.5
        # was a squared-L2 distance and, under cosine, unreachable (dead code
        # that let the LEAST similar articles through when it did the distance).
        high_similarity = article[:similarity] >= 0.55

        has_topic_match || has_word_overlap || high_similarity
      end

      if filtered.length >= 5
        filtered
      else
        filtered + lnk_articles.take(5 - filtered.length)
      end
    end

    # Build context from legislation articles
    def build_context(articles)
      seen_preambles = Set.new

      articles.take(12).map do |article|
        numac = article[:numac]
        window = CORE_LAW_NUMACS.key?(numac) ? 5000 : 3000
        context_text = ensure_utf8(article[:article_text])
        if (anchor = article[:context_excerpt_anchor].to_s).present?
          offset = context_text.index(/(?<![\d.])#{Regexp.escape(anchor)}(?!\d)/)
          context_text = context_text[offset..] if offset
        end
        text = ensure_utf8(extract_relevant_window(context_text, ensure_utf8(article[:article_title]), window_size: window))

        warnings = []
        warnings << '[OPGEHEVEN/ABROGÉ]' if article[:is_abolished]

        # Check article_modifications for specific article abolition.
        # The column stores title strings ("Art. 37/2"), so pass the real title;
        # the old digits-only key ("372") never matched and conflated Art. 37/2
        # with Art. 372.
        #
        # DORMANT: article_modifications holds 0 rows in production (measured
        # 2026-08-15) and nothing in the codebase writes it, so this warning has
        # never been emitted. The code is correct and kept for when a source
        # exists; per-article abolition dates would have to come from Justel,
        # which the updater does not extract today. Abolition is still surfaced
        # by the two coarser signals below - the text-marker regex and the
        # UpdatedLaw joins - so the gap is precision, not silence.
        art_title = article[:article_title].to_s.strip
        if art_title.present?
          begin
            abolition_date = ArticleModification.abolition_date(numac, art_title, @language_id)
            warnings << "[ARTIKEL OPGEHEVEN OP #{abolition_date}]" if abolition_date
          rescue StandardError => e
            Rails.logger.debug("ArticleModification check failed: #{e.class}")
          end
        end

        warnings << '[BEPALING MOGELIJK OPGEHEVEN - controleer actuele status]' if text =~ /\b(opgeheven|abrogé|afgeschaft|geschrapt|vervallen)\b/i

        exdec_count = begin
          Exdec.where(content_numac: numac, language_id: @language_id).count
        rescue StandardError
          0
        end
        warnings << "[HEEFT #{exdec_count} UITVOERINGSBESLUITEN]" if exdec_count.positive?

        begin
          updating_base = UpdatedLaw
                          .joins("LEFT JOIN legislation ON updated_laws.update_numac = legislation.numac AND legislation.language_id = #{@language_id}")
                          .where(content_numac: numac, language_id: @language_id)

          update_count = updating_base.count
          warnings << "[GEWIJZIGD DOOR #{update_count} WETTEN]" if update_count.positive?

          abolition_laws = updating_base.where("legislation.title LIKE '%ophef%' OR legislation.title LIKE '%afschaf%' OR legislation.title LIKE '%intrekk%'")
          warnings << '[BEVAT OPGEHEVEN BEPALINGEN - controleer actuele status]' if abolition_laws.any?
        rescue StandardError => e
          Rails.logger.debug("Error checking modifications: #{e.class}")
        end

        warning_str = warnings.any? ? " #{warnings.join(' ')}" : ''

        preamble_text = ''
        if article[:preamble].present? && !seen_preambles.include?(numac)
          seen_preambles.add(numac)
          preamble_text = "\n[PARLEMENTAIRE CONTEXT: #{article[:preamble].to_s[0..300]}]"
        end

        "[WET NUMAC #{numac}#{warning_str}] #{article[:law_title]}\n#{article[:article_title]}\n#{text}#{preamble_text}"
      end.join("\n\n---\n\n")
    end

    # Format legislation sources for response
    def format_sources(articles)
      sources = articles.map do |article|
        numac = article[:numac]
        article_anchor = article[:article_title].to_s.parameterize.presence
        path = "/laws/#{numac}#{edition_language_query(numac, article[:language_id])}"

        source = {
          numac: numac,
          law_title: ensure_utf8(article[:law_title]),
          article_title: ensure_utf8(article[:article_title]),
          url: article_anchor ? "#{path}##{article_anchor}" : path,
          language: LegalChatbot::SourceFormatter::SOURCE_LANGUAGE_LABELS.fetch(article[:language_id], 'FR'),
          relevance: [article[:similarity].round(3), 1.0].min
        }
        source[:abolished] = true if article[:is_abolished]

        if article[:article_text].present?
          clean_text = ensure_utf8(article[:article_text])
          excerpt = clean_text.gsub(/\s+/, ' ').strip[0..200]
          excerpt += '...' if clean_text.length > 200
          source[:excerpt] = excerpt
        end

        begin
          exdec_count = Exdec.where(content_numac: numac, language_id: @language_id).count
          source[:exdec_count] = exdec_count if exdec_count.positive?

          updating_laws = UpdatedLaw
                          .joins("LEFT JOIN legislation ON updated_laws.update_numac = legislation.numac AND legislation.language_id = #{@language_id}")
                          .where(content_numac: numac, language_id: @language_id)

          update_count = updating_laws.count
          source[:modification_count] = update_count if update_count.positive?

          abolition_laws = updating_laws.where("legislation.title LIKE '%ophef%' OR legislation.title LIKE '%afschaf%' OR legislation.title LIKE '%intrekk%'")
          source[:has_abolitions] = true if abolition_laws.any?
        rescue StandardError => e
          Rails.logger.debug("Error in format_sources: #{e.class}")
        end

        source
      end

      # Filter out noise sources below minimum relevance threshold.
      # relevance = min(boosted_similarity, 1.0) on the cosine scale (metric-
      # aware serve, 2026-07-13). Core laws are boosted (>=2x) so they cap at
      # 1.0 and clear MIN_SOURCE_RELEVANCE trivially; the non-core floor
      # (0.45 cosine) keeps genuinely relevant matches (~0.45-0.62) and drops
      # only noise. The old 0.8 was calibrated to a squared-L2 distance and,
      # once similarity became cosine, culled EVERY non-core source.
      good_sources = sources.select do |s|
        s[:relevance] >= if CORE_LAW_NUMACS.key?(s[:numac])
                           MIN_SOURCE_RELEVANCE
                         else
                           NONCORE_SOURCE_RELEVANCE
                         end
      end
      if good_sources.length >= 2
        dropped = sources.length - good_sources.length
        Rails.logger.info("Source relevance filter: dropped #{dropped} sources below threshold") if dropped.positive?
        good_sources
      else
        # A failed floor used to return EVERYTHING, so the filter waived
        # itself exactly when retrieval was noisiest. Degrade to the best two
        # instead: the user sees the least-bad candidates rather than a dozen
        # noise sources presented as support (decision A,
        # docs/ops/legal-merit-fixes-2026-08-03.md). Loud log on purpose: if a
        # future similarity-scale migration miscalibrates these floors again
        # (as the 2026-07-13 cosine switch did), this line is the tripwire,
        # where the old return-everything branch hid the regression.
        Rails.logger.warn(
          "Source relevance filter: only #{good_sources.length} of #{sources.length} " \
          'sources cleared the floor; returning the best 2 by relevance'
        )
        # Floor-passers first: a plain max_by(2) ranked by raw relevance and
        # could drop the one CORE source that cleared its 0.30 floor in favour
        # of two non-core sources that failed their 0.45 floor (review
        # finding, 2026-08-03). The degraded set must always contain every
        # survivor before any failer.
        (good_sources + (sources - good_sources).sort_by { |s| -s[:relevance].to_f }).first(2)
      end
    end

    # Inject abolished topic warnings into context
    def inject_abolished_warnings(question, context)
      q = question.downcase
      warnings = []

      if q.include?('proefperiode') || q.include?('proeftijd')
        warnings << <<~WARN
          [OPGELET] KRITIEKE CONTEXT VOOR DEZE VRAAG:
          De PROEFPERIODE voor gewone arbeidsovereenkomsten is AFGESCHAFT sinds 1 januari 2014 (Wet Eenheidsstatuut).
          De bronnen hieronder kunnen verwijzen naar een 3-dagen proefperiode, maar dit geldt ALLEEN voor:
          - Uitzendarbeid (interim)
          - Studentencontracten
          Dit is NIET de algemene regel. Begin je antwoord met de afschaffing in 2014, daarna pas de uitzonderingen.
        WARN
      end

      if q.include?('carensdag')
        warnings << <<~WARN
          [OPGELET] KRITIEKE CONTEXT VOOR DEZE VRAAG:
          De CARENSDAG is AFGESCHAFT sinds 1 januari 2014.
          Vroeger: eerste ziektedag onbetaald. Nu: eerste ziektedag WEL betaald (gewaarborgd loon vanaf dag 1).
          Begin je antwoord met deze afschaffing.
        WARN
      end

      # Regional topics
      regional_parts = build_regional_warnings(q)

      if regional_parts.any?
        warnings << <<~WARN
          [OPGELET] DIT IS EEN REGIONAAL ONDERWERP:
          België heeft 3 gewesten met verschillende wetgeving. Vermeld het relevante gewest.
          #{regional_parts.join("\n")}
        WARN
      end

      return context if warnings.empty?

      "#{warnings.join("\n")}\n\n---\nBRONNEN (let op: kunnen verouderde info bevatten):\n#{context}"
    end

    # Detect if a question is tax-related
    def tax_question?(question_lower)
      LegalChatbot::FisconetSearch.tax_question?(question_lower)
    end

    # Fetch specific articles BY NUMBER from laws that were already retrieved
    # for this question. This exists because retrieval routinely returns the
    # right law and misses the article the answer needs: of 89 citations
    # CitationGuard rejected in the 2026-07-29 sample, 77 (87%) were articles
    # that existed in a law the same search had returned - "Art. 37/2" of the
    # Arbeidsovereenkomstenwet for a dismissal question, for example.
    #
    # Deliberately narrow. `numacs` must be laws retrieved this turn, so this
    # can only deepen existing evidence, never introduce a new law the search
    # did not justify. Numbers are matched the same way article pins are
    # (spaces and dots removed), and the result hashes are the same shape as
    # search hits so the context builder, formatter and guards treat them
    # identically. A number that does not exist in any of those laws simply
    # yields nothing, leaving the citation unsupported and the guard's
    # rejection intact.
    def fetch_articles_by_number(numacs:, article_numbers:, limit: 5)
      numacs = Array(numacs).compact.uniq
      wanted = Array(article_numbers).compact.uniq.first(limit)
      return [] if numacs.empty? || wanted.empty?

      by_normalized = wanted.to_h { |number| [normalized_article_key(number), number] }
      rows = ::Article
             .select('articles.*, COALESCE(legislation.short_title, legislation.title) as law_title, ' \
                     'legislation.is_abolished, legislation.is_modification')
             .joins('LEFT JOIN contents ON articles.content_numac = contents.legislation_numac AND articles.language_id = contents.language_id')
             .joins('LEFT JOIN legislation ON contents.legislation_numac = legislation.numac AND contents.language_id = legislation.language_id')
             .where(content_numac: numacs, language_id: @language_id)
             .where(
               "LOWER(REPLACE(REPLACE(articles.article_title, ' ', ''), '.', '')) IN (?)",
               by_normalized.keys.map { |key| key.delete('.') }
             )
             .limit(limit * numacs.length)
             .to_a

      # Keep retrieval order: the earliest-ranked law wins a number, and each
      # requested number contributes at most one article.
      rank = numacs.each_with_index.to_h
      rows.sort_by! { |row| [rank.fetch(row.content_numac, numacs.length), row.id] }
      seen = {}
      rows.each do |row|
        key = normalized_article_key(row.article_title)
        next unless by_normalized.key?(key)
        next if seen.key?(key)

        seen[key] = {
          id: row.id, numac: row.content_numac,
          law_title: row.law_title || lookup_law_title(row.content_numac, @language_id) ||
                     "Wetgeving #{row.content_numac}",
          article_title: row.article_title, article_text: row.article_text,
          article_variant: row.try(:article_variant),
          language_id: row.language_id, similarity: 0.0, cited_repair: true,
          is_abolished: row.try(:is_abolished) == 1,
          is_modification: row.try(:is_modification) == 1
        }
      end
      # Second pass for the numbers the exact-title SQL could not resolve.
      # Real titles carry suffixes the equality match can never see -
      # "Art. 37/2, par. 1", annotation tails, separator variants - so a
      # repairable citation stayed rejected even though the article sits in a
      # retrieved law (2026-08-04 withheld-answer mining: the largest wrong-
      # withhold cluster). This sweep reads TITLES ONLY for the same laws,
      # extracts each title's own number token, and compares through the same
      # normalization - an exact compare, never prefix matching, so "Art. 37"
      # cannot resolve to "Art. 370". TOEKOMSTIG RECHT variants are excluded:
      # citing future-law text as current law is the obsolete-version hazard,
      # not a repair.
      unresolved = by_normalized.keys.reject { |key| seen.key?(key) }
      if unresolved.any?
        title_rows = ::Article
                     .select(:id, :article_title, :content_numac)
                     .where(content_numac: numacs, language_id: @language_id)
                     .to_a
        rank = numacs.each_with_index.to_h
        matches = title_rows.filter_map do |row|
          key = article_number_key_from_title(row.article_title)
          next if key.nil? || !unresolved.include?(key)

          [key, row]
        end
        matches.sort_by! { |_key, row| [rank.fetch(row.content_numac, numacs.length), row.id] }
        chosen = {}
        matches.each { |key, row| chosen[key] ||= row.id }
        # Internal anchors spell separators as dashes (37/2 -> art-37-2,
        # 8.20 -> art-8-20). Only try that alias AFTER exact title/token
        # matching, and only when the literal number is unambiguous within
        # the selected law. A real Art. 100-16 must not become Art. 100/16.
        unresolved.each do |key|
          next if chosen.key?(key)

          alias_key = citation_article_alias_key(by_normalized.fetch(key))
          candidates = title_rows.select do |row|
            !article_number_key_from_title(row.article_title).nil? &&
              citation_article_alias_key(row.article_title) == alias_key
          end
          candidates.group_by(&:content_numac).sort_by { |numac, _| rank.fetch(numac) }.each do |_numac, same_law|
            literal_numbers = same_law.map { |row| citation_article_number_token(row.article_title).downcase }.uniq
            next unless literal_numbers.one?

            chosen[key] = same_law.min_by(&:id).id
            break
          end
        end
        if chosen.any?
          ::Article
            .select('articles.*, COALESCE(legislation.short_title, legislation.title) as law_title, ' \
                    'legislation.is_abolished, legislation.is_modification')
            .joins('LEFT JOIN contents ON articles.content_numac = contents.legislation_numac AND articles.language_id = contents.language_id')
            .joins('LEFT JOIN legislation ON contents.legislation_numac = legislation.numac AND contents.language_id = legislation.language_id')
            .where(id: chosen.values)
            .each do |row|
              key = chosen.key(row.id)
              next if key.nil? || seen.key?(key)

              seen[key] = {
                id: row.id, numac: row.content_numac,
                law_title: row.law_title || lookup_law_title(row.content_numac, @language_id) ||
                           "Wetgeving #{row.content_numac}",
                article_title: row.article_title, article_text: row.article_text,
                article_variant: row.try(:article_variant),
                language_id: row.language_id, similarity: 0.0, cited_repair: true,
                is_abolished: row.try(:is_abolished) == 1,
                is_modification: row.try(:is_modification) == 1
              }
            end
        end
      end

      Rails.logger.info(
        "[CitationRepair] resolved #{seen.size}/#{wanted.length} cited articles from #{numacs.length} retrieved laws"
      )
      # Not optional. This method never passes through #search, and the orchestrator splices
      # its output straight into leg_articles AFTER the quality filters have run. It is also
      # the likeliest path to surface a future variant, precisely because it goes looking for
      # articles retrieval did not return.
      sanitize_future_law(seen.values)
    rescue StandardError => e
      Rails.logger.warn("[CitationRepair] lookup skipped: #{e.class}")
      []
    end

    def normalized_article_key(value)
      value.to_s.sub(/\A\s*Art(?:ikel|icle)?s?\.?\s*/i, '')
           .then { |number| "art#{number}" }
           .delete(' ')
           .sub(/\.+\z/, '')
           .downcase
    end

    # Public seam for the title-token extraction the repair fallback relies
    # on, so the exact-compare guarantee is unit-testable without a database.
    def article_number_key_from_title(title)
      return nil if title.to_s.match?(/TOEKOMSTIG\s+RECHT/i)

      token = title.to_s[/\bArt(?:ikel|icle)?\.?\s*([[:alnum:]][\w\/.:\-]*)/i, 1]
      return nil if token.blank?

      normalized_article_key(token)
    end

    def citation_article_number_token(value)
      value.to_s.sub(/\A\s*Art(?:ikel|icle)?s?\.?\s*/i, '')
           .then { |number| number[/\A[[:alnum:]][\w\/.:\-]*/] }
           .to_s.sub(/[.:\-]+\z/, '')
    end

    def citation_article_alias_key(value)
      citation_article_number_token(value).downcase.gsub(/[\/.:]/, '-')
    end

    private

    # ------------------------------------------------------------------
    # FAISS SEARCH
    # ------------------------------------------------------------------

    def legislation_faiss_enabled?
      ENV.fetch(FAISS_ENABLED_ENV, 'false').strip.casecmp?('true')
    end

    # Call FAISS service for fast article similarity search
    def search_faiss(question_embedding, limit)
      require 'net/http'
      require 'json'

      uri = URI("#{FAISS_URL}/search")
      request = Net::HTTP::Post.new(uri, 'Content-Type' => 'application/json')
      request.body = { embedding: question_embedding, limit: limit }.to_json

      # Keep the guard's ledger reads and source hydration in one SQLite read
      # snapshot. Otherwise an updater could change an approved ID between
      # freshness validation and reading the current article body.
      Article.connection_pool.with_connection do |connection|
        connection.transaction(requires_new: true) do
          checked = SemanticSourceFreshness.new(faiss_url: FAISS_URL).with_verified_response do
            response = Net::HTTP.start(uri.hostname, uri.port,
                                       use_ssl: uri.scheme == 'https',
                                       open_timeout: 5, read_timeout: 10) do |http|
              http.request(request)
            end
            raise SemanticSourceFreshness::Unavailable, :search_unavailable unless response.is_a?(Net::HTTPSuccess)

            JSON.parse(response.body)
          end
          unless checked.available?
            Rails.logger.warn("[Legislation FAISS] unavailable, keyword search only: #{checked.failure}")
            next nil
          end

          hydrate_faiss_response(checked.response)
        end
      end
    rescue StandardError => e
      # Class only: a message can echo response-body text.
      Rails.logger.warn("[Legislation FAISS] unavailable, keyword search only: #{e.class}")
      nil
    end

    def hydrate_faiss_response(data)
      Rails.logger.info("FAISS article search completed in #{data['search_time_ms']&.round(1)}ms (searched #{data['total_indexed']} articles)")

      article_ids = data['results'].map { |r| r['article_id'] }
      articles_by_id = Article
                       .select('articles.*, COALESCE(legislation.short_title, legislation.title) as law_title, legislation.date, legislation.is_abolished, legislation.is_modification')
                       .joins('LEFT JOIN contents ON articles.content_numac = contents.legislation_numac AND articles.language_id = contents.language_id')
                       .joins('LEFT JOIN legislation ON contents.legislation_numac = legislation.numac AND contents.language_id = legislation.language_id')
                       .where(id: article_ids, language_id: CANONICAL_LANGUAGE_IDS)
                       .index_by(&:id)

      hits = data['results'].map do |result|
        article = articles_by_id[result['article_id']]
        next unless article

        adjusted_similarity = article.language_id == @language_id ? result['similarity'] * 1.20 : result['similarity']

        {
          id: article.id,
          numac: article.content_numac,
          law_title: article.law_title || lookup_law_title(article.content_numac, article.language_id) || "Wetgeving #{article.content_numac}",
          article_title: article.article_title,
          article_text: article.article_text,
          article_variant: article.try(:article_variant),
          language_id: article.language_id,
          similarity: adjusted_similarity,
          is_abolished: article.try(:is_abolished) == 1,
          is_modification: article.try(:is_modification) == 1
        }
      end.compact
      self.class.without_review_holds(hits).sort_by { |a| -a[:similarity] }
    end

    # ------------------------------------------------------------------
    # KEYWORD SEARCH
    # ------------------------------------------------------------------

    def find_by_keywords_fts(keywords, limit)
      match_expr = fts_exact_match_expression(keywords)
      return [] if match_expr.blank?

      article_ids = nil
      fts_search_database_paths.each do |search_path|
        begin
          db = fts_search_database(search_path)
          # A dedicated search database intentionally contains only the
          # extracted FTS/ngram tables, not `articles`. Pull a bounded BM25
          # window from FTS, then filter its rowids through the primary laws DB
          # while preserving rank. The helper expands the window when one
          # language dominates the top.
          article_ids = fts_ranked_article_ids(db, match_expr, limit * 3)

          # Exact phrase terms are precise, but Belgian legal vocabulary often
          # differs only by inflection (verjaring/verjaren, belaging/belaagd).
          # Supplement sparse exact results with conservative FTS prefix terms.
          if article_ids.length < limit
            stem_expr = fts_stemmed_match_expression(keywords)
            if stem_expr.present?
              stem_ids = fts_ranked_article_ids(db, stem_expr, limit * 3)
              added = stem_ids.reject { |id| article_ids.include?(id) }
              article_ids.concat(added)
              Rails.logger.info("[Search] FTS5 stem supplement added #{added.length} candidates") if added.any?
            end
          end
          break if article_ids.any?

          Rails.logger.info("[Search] No FTS5 hits in #{File.basename(search_path)}, trying fallback")
        rescue StandardError => e
          close_fts_search_database
          Rails.logger.warn("[Search] FTS5 error in #{File.basename(search_path)} (#{e.class}), trying fallback")
        end
      end

      if article_ids.nil?
        Rails.logger.warn('[Search] No usable FTS5 database found, falling back to LIKE')
        return []
      end

      return [] if article_ids.empty?

      keyword_hits_for(article_ids, limit)
    end

    # Keyword rows for FTS rowids in rank order, in the search's language, with the BM25 stand-in score.
    def keyword_hits_for(article_ids, limit)
      articles_by_id = keyword_articles_with_metadata
                       .where(articles: { id: article_ids, language_id: @language_id })
                       .index_by(&:id)
      articles = article_ids.filter_map { |id| articles_by_id[id] }

      Rails.logger.info("[Search] FTS5 keyword search found #{articles.length} articles")

      hits = articles.each_with_index.filter_map do |article, rank|
        {
          id: article.id,
          numac: article.content_numac,
          law_title: article.law_title || lookup_law_title(article.content_numac, article.language_id) || "Wetgeving #{article.content_numac}",
          article_title: article.article_title,
          article_text: article.article_text,
          article_variant: article.try(:article_variant),
          language_id: article.language_id,
          # Without these, a keyword-retrieved REPEALED article reached the
          # answer without the [OPGEHEVEN/ABROGÉ] warning the FAISS path adds.
          is_abolished: article.try(:is_abolished) == 1,
          is_modification: article.try(:is_modification) == 1,
          # Keep BM25 order meaningful when results are fused with FAISS.
          # This is intentionally below article pins (99.0) and conservative
          # versus a strong semantic match, while retaining lexical recall.
          similarity: [0.82 - (rank * 0.02), 0.65].max,
          keyword_rank: rank + 1
        }
      end
      self.class.without_review_holds(hits).take(limit)
    end

    # Prefer an explicitly configured search DB. Without one, prefer the
    # primary laws DB because current importers build articles_fts there; a
    # historical storage/search.sqlite3 file is the final compatibility
    # fallback and must not silently shadow the current laws database.
    def fts_search_database_paths
      configured_path = ENV.fetch('SEARCH_DB_PATH', nil).presence
      primary_path = primary_fts_search_database_path
      # An external FTS has no corpus generation or change ledger. After a
      # reviewed activation only the transactionally maintained primary FTS
      # can rank the corrected text or exclude a hit on withdrawn wording.
      # If primary FTS is unavailable, the ordinary LIKE fallback reads the
      # corrected primary articles.
      if ReviewedArticleEdition.reviewed_articles(ReviewedArticleEdition::VCRO, @language_id)
        return [primary_path].compact.select { |path| File.file?(path) }
      end

      [configured_path, primary_path, default_fts_search_database_path]
        .compact
        .map { |path| File.expand_path(path) }
        .select { |path| File.file?(path) }
        .uniq
    rescue StandardError => e
      Rails.logger.warn("[Search] Could not resolve FTS5 database paths: #{e.class}")
      []
    end

    def default_fts_search_database_path
      Rails.root.join('storage', 'search.sqlite3').to_s
    end

    def primary_fts_search_database_path
      Article.connection_db_config.database.to_s.presence
    end

    # Puma reuses worker threads. Bind the cached read-only connection to both
    # its resolved path and the file generation. Updaters install databases by
    # atomic rename, so a path-only cache can otherwise keep querying the old
    # inode after the pathname starts referring to the replacement database.
    def fts_search_database(path)
      resolved_path = File.expand_path(path)
      generation = fts_search_database_generation(resolved_path)
      cached_db = Thread.current[:search_db]
      cached_path = Thread.current[:search_db_path]
      cached_generation = Thread.current[:search_db_generation]
      if cached_db && cached_path == resolved_path && cached_generation == generation
        return cached_db
      end

      close_fts_search_database
      Thread.current[:search_db] = SQLite3::Database.new(resolved_path, readonly: true)
      Thread.current[:search_db_path] = resolved_path
      Thread.current[:search_db_generation] = generation
      Thread.current[:search_db]
    end

    def fts_search_database_generation(path)
      stat = File.stat(path)
      [
        stat.dev,
        stat.ino,
        stat.size,
        (stat.mtime.to_i * 1_000_000_000) + stat.mtime.nsec
      ]
    end

    def close_fts_search_database
      Thread.current[:search_db]&.close
    rescue StandardError
      nil
    ensure
      Thread.current[:search_db] = nil
      Thread.current[:search_db_path] = nil
      Thread.current[:search_db_generation] = nil
    end

    # Build a safe exact-phrase FTS expression. Tokenizing first avoids FTS5
    # treating punctuation in user input (e.g. parentheses or apostrophes) as
    # query operators.
    def fts_exact_match_expression(keywords)
      keywords.filter_map do |keyword|
        phrase = fts_tokens(keyword).join(' ')
        "\"#{phrase}\"" if phrase.present?
      end.uniq.join(' OR ')
    end

    # The dedicated search DB has no `articles` table, so language cannot be
    # filtered in the FTS SQL itself. Expand a small ranked window until enough
    # rowids survive a language lookup in the primary laws DB. This keeps BM25
    # order, avoids the former invalid cross-database JOIN, and prevents an NL
    # or FR-heavy top window from starving the requested language.
    def fts_ranked_article_ids(db, match_expr, desired)
      fetch_limit = [desired * 2, 30].max
      max_fetch = [desired * 32, 480].max

      loop do
        rows = db.execute(
          'SELECT rowid FROM articles_fts WHERE articles_fts MATCH ? ORDER BY rank LIMIT ?',
          [match_expr, fetch_limit]
        )
        ranked_ids = rows.map { |row| row[0] }
        language_ids = article_ids_in_language(ranked_ids)
        filtered = ranked_ids.select { |id| language_ids.include?(id) }
        return filtered.take(desired) if filtered.length >= desired || rows.length < fetch_limit || fetch_limit >= max_fetch

        fetch_limit = [fetch_limit * 2, max_fetch].min
      end
    end

    def article_ids_in_language(article_ids)
      return Set.new if article_ids.empty?

      Article.where(id: article_ids, language_id: @language_id).pluck(:id).to_set
    end

    # Prefix fallback for inflectional vocabulary mismatch. It runs only when
    # the exact search produced fewer than the requested result count.
    def fts_stemmed_match_expression(keywords)
      prefixes = keywords.flat_map do |keyword|
        fts_tokens(keyword).flat_map { |token| fts_prefixes_for(token) }
      end.uniq
      prefixes.map { |prefix| "#{prefix}*" }.join(' OR ')
    end

    def fts_tokens(value)
      value.to_s.downcase.scan(/[\p{L}\p{N}]+/)
    end

    def fts_prefixes_for(token)
      prefixes = FTS_IRREGULAR_PREFIXES.fetch(token, []).dup
      suffix = FTS_STEM_SUFFIXES.find { |candidate| token.end_with?(candidate) }
      if suffix
        stem = token.delete_suffix(suffix)
        prefixes << stem if stem.length >= 5
      end
      prefixes.uniq
    end

    def find_by_keywords_like(keywords, limit)
      conditions = []
      params = []
      keywords.each do |kw|
        # Parameterized bind: no manual quote-doubling (that made "d'office"
        # match the literal string "d''office", i.e. never). Escape only the
        # LIKE wildcards, with an explicit ESCAPE char for SQLite.
        conditions << "article_text LIKE ? ESCAPE '\\'"
        params << "%#{ActiveRecord::Base.sanitize_sql_like(kw)}%"
      end

      articles = nil
      begin
        Timeout.timeout(5) do
          articles = keyword_articles_with_metadata
                     .where(conditions.join(' OR '), *params)
                     .where(articles: { language_id: @language_id })
                     .limit(limit * 3)
                     .to_a
        end
      rescue Timeout::Error
        Rails.logger.warn('[Search] Keyword LIKE search timed out after 5s, skipping')
        return []
      end

      hits = articles.map do |article|
        {
          id: article.id,
          numac: article.content_numac,
          law_title: article.law_title || lookup_law_title(article.content_numac, article.language_id) || "Wetgeving #{article.content_numac}",
          article_title: article.article_title,
          article_text: article.article_text,
          article_variant: article.try(:article_variant),
          language_id: article.language_id,
          is_abolished: article.try(:is_abolished) == 1,
          is_modification: article.try(:is_modification) == 1,
          similarity: 0.75
        }
      end
      self.class.without_review_holds(hits).take(limit)
    end

    KEYWORD_CONTENT_JOIN = 'LEFT JOIN contents ON articles.content_numac = contents.legislation_numac ' \
                           'AND articles.language_id = contents.language_id'
    KEYWORD_LEGISLATION_JOIN = 'LEFT JOIN legislation ON contents.legislation_numac = legislation.numac ' \
                               'AND contents.language_id = legislation.language_id'

    # Article's legacy `belongs_to :content` is keyed only by NUMAC. With NL
    # and FR Content rows for the same law, `includes(:content)` can attach the
    # other language's legislation metadata. Hydrate lexical results through
    # explicit composite (NUMAC + language) joins instead.
    def keyword_articles_with_metadata
      Article
        .select('articles.*, COALESCE(legislation.short_title, legislation.title) AS law_title, ' \
                'legislation.is_abolished AS is_abolished, legislation.is_modification AS is_modification')
        .joins(KEYWORD_CONTENT_JOIN)
        .joins(KEYWORD_LEGISLATION_JOIN)
    end

    # ------------------------------------------------------------------
    # BOOSTING & FILTERING
    # ------------------------------------------------------------------

    # A judgment of the Constitutional Court the question names by its number
    def constitutional_judgment_named?(question)
      JurisprudenceSearch.named_references(question).any? { |ecli, _labels| ecli.start_with?('ECLI:BE:GHCC:') }
    end

    def matching_core_law_numacs(question)
      question_lower = question.downcase
      relevant_core_numacs = Set.new
      KEYWORD_TO_CORE_LAWS.each do |keyword, numacs|
        kw = keyword.to_s.downcase
        # Prefix word-boundary match: the keyword must START at a word
        # boundary but may continue into a compound ('huur' still matches
        # 'huurcontract'). Plain include? made 'koop' match inside
        # 'verkoop', injecting+boosting Oud BW articles to the top of the
        # ranking for e.g. VAT questions about online sales.
        right_boundary = EXACT_CORE_LAW_KEYWORDS.include?(kw) ? '(?![[:alnum:]])' : ''
        pattern = /(?<![[:alnum:]])#{Regexp.escape(kw)}#{right_boundary}/
        next unless question_lower.match?(pattern)
        # Several short catalogue keys are ordinary words or abbreviations in
        # other contexts. Keep explicit legal phrases, but do not let an
        # everyday use inject a neighbouring regime.
        next if kw == 'tax' && question_lower.match?(/\btaxi\w*/i)
        next if kw == 'aangifte' && MarketplaceCivilClaimIntent.topic?(question) &&
                !MarketplaceCivilClaimIntent.tax_question?(question)
        next if kw == 'bv' && !company_context?(question_lower)
        next if kw == 'cv' && !company_context?(question_lower)
        next if kw == 'garde' && (!custody_context?(question_lower) || police_custody_context?(question_lower))
        next if kw == 'ziekte' && !workplace_context?(question_lower)
        next if kw == 'prescription' && medical_context?(question_lower)
        next if %w[camera caméra].include?(kw) && question_lower.match?(TECHNICAL_CAMERA_PATTERN) &&
                !question_lower.match?(SURVEILLANCE_CAMERA_PATTERN)
        next if ['acte constitutif', 'acte de constitution'].include?(kw) && !formation_deed_entity_context?(question)
        next if kw == 'congé' && rental_context?(question_lower) && !workplace_context?(question_lower)
        next if %w[veiligheid preventie sécurité prévention].include?(kw) && !workplace_context?(question_lower)
        # "Wer" is the German interrogative, not necessarily the Belgian
        # Economic Law code. Preserve explicit WER (or its spelled-out legal
        # context) without turning every German "Who...?" into economic law.
        next if kw == 'wer' && @language == 'de' &&
                !question.match?(/(?<![[:alnum:]])WER(?![[:alnum:]])/) &&
                !question_lower.match?(/wirtschafts(?:gesetzbuch|recht)|gesetzbuch\s+des\s+wirtschaftsrechts|wetboek\s+(?:van\s+)?economisch\s+recht|code\s+de\s+droit\s+[eé]conomique|economic\s+law\s+code/)

        # "verblijf" is ambiguous in family, hospital and childcare
        # questions; only the immigration sense should promote the Aliens Act.
        next if AMBIGUOUS_RESIDENCE_KEYS.include?(kw) && !immigration_context?(question_lower)
        next if kw == 'verfassung' && question.match?(PERSONAL_CONDITION_VERFASSUNG)
        next if CONSTITUTION_CORE_KEYS.include?(kw) && constitutional_judgment_named?(question) &&
                !question_lower.gsub(CONSTITUTIONAL_COURT_NAME, ' ').match?(pattern)

        numacs.each do |n|
          # "Terugbetaling" is deliberately mapped to both consumer and
          # health-insurance law. In a clearly medical-insurance question,
          # keep ZIV but do not inject WER merely because reimbursement was
          # mentioned.
          next if kw == 'terugbetaling' && n == '2013A11134' && health_insurance_context?(question_lower)

          relevant_core_numacs.add(n)
        end
      end
      # "de Franse grondwet" or "naar Frans recht" does not ask for the Belgian
      # Constitution or Book 4 (ForeignLegalSystemScope; Sol 2026-11-18 13:42:47Z).
      relevant_core_numacs.subtract(ForeignLegalSystemScope.belgian_core_laws_to_skip(question))

      # Card-payment questions have no dedicated short catalogue key. The
      # economic code remains the safe consumer-law source for payment-card
      # rights, but only when the question actually names a card/payment
      # instrument; never infer it from a generic "betalen".
      relevant_core_numacs.add('2013A11134') if payment_card_context?(question_lower)
      if patient_rights_context?(question_lower)
        relevant_core_numacs.merge(%w[2002022737 2002S82909])
      end
      relevant_core_numacs.add('2018015087') if question_lower.match?(FLANDERS_RESIDENTIAL_RENTAL_PATTERN)
      relevant_core_numacs.add('1804032154') if question_lower.match?(CONSUMER_GOODS_WARRANTY_PATTERN)
      relevant_core_numacs.add('2022A32058') if question_lower.match?(PROFESSIONAL_REPAIR_DAMAGE_PATTERN)
      relevant_core_numacs.add('1804032154') if question_lower.match?(HOUSE_PURCHASE_HIDDEN_DEFECT_PATTERN)
      relevant_core_numacs.add('1967101053') if question_lower.match?(LAWYER_FEE_PATTERN)
      relevant_core_numacs.add('2014011239') if question_lower.match?(LEGAL_EXPENSE_INSURANCE_PATTERN)
      relevant_core_numacs.add('1971031602') if question_lower.match?(OFFICE_COMMUTE_WORK_PATTERN)
      relevant_core_numacs.add('2013A11134') if TelemarketingPrivacyIntent.topic?(question)
      relevant_core_numacs.merge(%w[2013A11134 2018040581]) if CommercialWebsiteIntent.topic?(question)
      relevant_core_numacs.add('2013000441') if MunicipalSanctionsSourceScope.topic?(question)
      relevant_core_numacs.merge(MarketplaceCivilClaimIntent.article_targets(question).map(&:first))
      relevant_core_numacs.merge(vehicle_headlight_targets(question).map(&:first))
      if question.match?(HOUSE_PURCHASE_HIDDEN_DEFECT_PATTERN) && !question.match?(HOUSE_ECONOMIC_LAW_CONTEXT_PATTERN)
        relevant_core_numacs.delete('2013A11134')
      end

      # Safety and prevention are ordinary words outside employment law.
      # Their specific compounds (preventieadviseur, veiligheidscomité, ...)
      # remain mapped independently; only the generic catalogue keys require
      # an occupational context.

      relevant_core_numacs.subtract(INVALID_LEGISLATION_NUMACS)

      # The 1867 Criminal Code was replaced on 8 April 2026. Keep it available
      # only for explicitly historical facts; otherwise stale semantic hits
      # must not outrank the current 2024 Books I/II.
      if historical_criminal_exposition?(question_lower)
        relevant_core_numacs.subtract(CURRENT_CRIMINAL_CODE_NUMACS)
        relevant_core_numacs.add(LEGACY_CRIMINAL_CODE_NUMAC)
      elsif legacy_criminal_fact_question?(question_lower)
        # Facts before the 2026 cutover can require the more-favourable-law
        # comparison. Retrieve both the historical provisions and current
        # Books I/II; Book I Art. 2 is pinned below as the transition rule.
        relevant_core_numacs.add(LEGACY_CRIMINAL_CODE_NUMAC)
        relevant_core_numacs.merge(CURRENT_CRIMINAL_CODE_NUMACS)
      else
        relevant_core_numacs.delete(LEGACY_CRIMINAL_CODE_NUMAC)
      end


      if question_lower.match?(REGIONAL_FAMILY_BENEFIT_PATTERN)
        # 1967102704 was historically mislabeled as a family-benefit law in
        # this app. It is not a current family-benefit regime. Remove stale
        # semantic hits even though the keyword mapping itself is gone.
        relevant_core_numacs.delete('1967102704')
      end


      # Inheritance, donation, registration, and property taxes are regional.
      # VCF is Flemish; the consolidated W.Succ./W.Reg. texts serve Brussels
      # and Wallonia. Never mix those regimes or silently choose Flanders for
      # a question that did not identify a region.
      if (allowed_regional_tax_numacs = regional_tax_numacs_for(question_lower))
        relevant_core_numacs.delete_if do |numac|
          REGIONAL_TAX_NUMACS.include?(numac) && !allowed_regional_tax_numacs.include?(numac)
        end
      end


      if (allowed_housing_numacs = regional_housing_numacs_for(question_lower))
        relevant_core_numacs.delete_if do |numac|
          REGIONAL_HOUSING_NUMACS.include?(numac) && !allowed_housing_numacs.include?(numac)
        end
      end

      # Spatial planning and environmental permits are regional. The mapped
      # NUMACs below are Flemish and must never be injected for an unqualified
      # or explicitly Brussels/Walloon question.
      if (allowed_planning_numacs = regional_planning_numacs_for(question_lower))
        relevant_core_numacs.delete_if do |numac|
          FLANDERS_PLANNING_NUMACS.include?(numac) && !allowed_planning_numacs.include?(numac)
        end
      end

      relevant_core_numacs
    end

    def immigration_context?(question)
      question.match?(IMMIGRATION_CONTEXT_PATTERN) ||
        (question.match?(IMMIGRATION_VISA_PATTERN) && !question.match?(VISA_PAYMENT_PATTERN))
    end

    def workplace_context?(question)
      question.match?(WORKPLACE_CONTEXT_PATTERN)
    end

    def company_context?(question)
      return false if question.match?(NON_COMPANY_ABBREVIATION_CONTEXT_PATTERN)

      question.match?(COMPANY_CONTEXT_PATTERN) ||
        question.match?(COMPANY_ACTION_CONTEXT_PATTERN) ||
        question.strip.match?(/\A(?:bv|cv|nv|vzw|asbl|srl|sprl|gmbh|llc)\z/i) ||
        question.match?(COMPANY_DEFINITION_PATTERN)
    end

    def custody_context?(question)
      question.match?(CUSTODY_CONTEXT_PATTERN)
    end

    def police_custody_context?(question)
      question.match?(POLICE_CUSTODY_CONTEXT_PATTERN)
    end

    def medical_context?(question)
      question.match?(MEDICAL_CONTEXT_PATTERN)
    end

    def health_insurance_context?(question)
      question.match?(HEALTH_INSURANCE_CONTEXT_PATTERN)
    end

    def payment_card_context?(question)
      question.match?(PAYMENT_CARD_CONTEXT_PATTERN)
    end

    def patient_rights_context?(question)
      question.match?(PATIENT_RIGHTS_CONTEXT_PATTERN) || question.match?(TREATMENT_REFUSAL_PATTERN)
    end

    def rental_context?(question)
      question.match?(RENTAL_CONTEXT_PATTERN)
    end

    def apply_core_law_boosting(articles, question, profile: 'general')
      question_lower = question.downcase
      question_words = meaningful_query_words(question_lower)
      relevant_core_numacs = matching_core_law_numacs(question)

      # INJECTION: If core laws are relevant but missing, inject them
      if relevant_core_numacs.any?
        existing_numacs = articles.to_set { |a| a[:numac] }
        missing_numacs = relevant_core_numacs - existing_numacs - NO_WORD_INJECTION_NUMACS

        if missing_numacs.any?
          injected = inject_core_law_articles(missing_numacs, question_lower)
          if injected.any?
            Rails.logger.info("Core law injection: Added #{injected.length} articles")
            articles += injected
          end
        end
      end

      # CONTEXT LAW INJECTION: If user is viewing a specific law and FAISS didn't find it,
      # inject articles from that law so sources are relevant to the viewed page
      context_numacs_set = Set.new(@context_numacs)
      if context_numacs_set.any?
        existing_numacs = articles.to_set { |a| a[:numac] }
        missing_context = context_numacs_set - existing_numacs
        if missing_context.any?
          injected = inject_core_law_articles(missing_context, question_lower)
          if injected.any?
            Rails.logger.info("[ContextBoost] Injected #{injected.length} articles from viewed law(s)")
            articles += injected
          end
        end
      end

      # Scope once, after every source of candidates (semantic, lexical, core
      # injection, and viewed-law context) has been combined. This is the
      # fail-closed boundary that prevents later pipeline stages from
      # reintroducing an inapplicable law.
      articles = scope_articles_to_question(articles, question)

      # Resolve profile-preferred numacs (nudge, not restrict)
      profile_numacs = Set.new(PROFILE_PREFERRED_NUMACS[profile] || [])
      # Previously retrieved laws can break a near tie on a linked follow-up.
      # They never inject candidates or exempt them from the gates above.
      history_numacs = Array(@followup_numacs&.call).to_set

      boosted = articles.map do |article|
        numac = article[:numac]
        law_title = article[:law_title] || ''
        boost = 1.0

        if CORE_LAW_NUMACS.key?(numac)
          # A core-law label alone is not evidence that the law governs this
          # question. Preserve the strong promotion for an explicit keyword
          # match, but leave unrelated core neighbours neutral so they cannot
          # displace a semantically exact specialist act.
          boost = relevant_core_numacs.include?(numac) ? CORE_LAW_BOOST * 1.1 : CORE_LAW_UNMATCHED_BOOST
        elsif is_sector_cao?(law_title)
          boost = CAO_PENALTY
        end

        boost *= 1.05 if article[:modification_count].to_i > 50
        boost *= 0.7 if law_title =~ /covid|corona|pandemie|tijdelijke.*2020|tijdelijke.*2021/i
        boost *= 0.5 if article[:is_modification]
        boost *= 0.3 if article[:is_abolished]

        article_text = article[:article_text].to_s.downcase
        boost *= 0.5 if article_text =~ /\b(opgeheven|abrogé|afgeschaft|geschrapt)\b/

        boost *= FISCONET_PENALTY if is_fisconet_source?(numac, law_title) && !tax_question?(question_lower)

        # Profile-based nudge: preferred laws for the selected category get boosted
        # This stacks with core law boosting - a tax law in the 'tax' profile gets both boosts
        if profile_numacs.include?(numac)
          boost *= PROFILE_BOOST
        end

        # Context law boost: user is viewing this law - strongest boost to ensure relevance
        if context_numacs_set.include?(numac)
          boost *= CONTEXT_LAW_BOOST
        elsif history_numacs.include?(numac)
          boost *= 1.1
        end

        # Keyword overlap boost: articles containing more question words rank higher
        # Naturally handles years, specific terms, etc. without special-casing
        if question_words.any?
          combined_text = "#{law_title} #{article_text}"
          matches = question_words.count { |w| combined_text.include?(w) }
          if matches.positive?
            # Scale boost by overlap ratio: 1 of 3 words = small boost, 3 of 3 = strong boost
            overlap_ratio = matches.to_f / question_words.length
            boost *= 1.0 + (overlap_ratio * 0.4) # max +40% for full overlap
          end
        end

        article.merge(similarity: article[:similarity] * boost, boosted: boost > 1.0)
      end

      result = boosted.sort_by { |a| -a[:similarity] }
      core_in_top5 = result.take(5).count { |a| a[:boosted] }
      profile_in_top5 = result.take(5).count { |a| profile_numacs.include?(a[:numac]) }
      context_in_top5 = result.take(5).count { |a| context_numacs_set.include?(a[:numac]) }
      Rails.logger.info("Core law boosting: #{core_in_top5}/5 top results boosted, #{profile_in_top5}/5 profile-preferred") if core_in_top5.positive? || profile_in_top5.positive?
      Rails.logger.info("[ContextBoost] #{context_in_top5}/5 top results from viewed law") if context_in_top5.positive?
      Rails.logger.info("[KeywordOverlap] Boosted using #{question_words.size} normalized question terms") if question_words.any?
      result
    end

    # Judicial Code art. 591, 1° and 629, 1° govern leases of IMMOVABLES: a
    # hired bike, car or laptop gets neither (whether the justice of the peace
    # is otherwise competent is not decided here), and art. 629, 1° itself
    # excludes claims about an agricultural lease. Every other regime keeps
    # both: dwellings, commercial premises, student and social housing, and a
    # garage or parking space.
    def scope_peace_judge_rental_pins(matched, question)
      return matched unless matched.any? { |pattern, _numac, _article| pattern.equal?(RENTAL_DISPUTE_PEACE_JUDGE_PATTERN) }

      movable = self.class.movable_rental_only?(question)
      agricultural = self.class.rental_regime(question) == :agricultural
      matched.reject do |pattern, _numac, article|
        pattern.equal?(RENTAL_DISPUTE_PEACE_JUDGE_PATTERN) && (movable || (agricultural && article == '629'))
      end
    end

    # The filing rows keep the targets of the lease regime (rental_filing_targets).
    def scope_rental_filing_pins(matched, question)
      return matched unless matched.any? { |pattern, _numac, _article| pattern.equal?(RENTAL_FILING_PATTERN) }

      kept = self.class.rental_filing_targets(question)
      matched.reject { |pattern, numac, article| pattern.equal?(RENTAL_FILING_PATTERN) && !kept.include?([numac, article]) }
    end

    BELGIAN_CONSTITUTION_RIGHT_PATTERNS = [
      CONSTITUTION_EQUALITY_PATTERN, CONSTITUTION_HOME_INVIOLABILITY_PATTERN, CONSTITUTION_EDUCATION_PATTERN
    ].freeze
    BELGIAN_SUCCESSION_AND_AID_PATTERNS = [INTESTATE_SUCCESSION_PATTERN, INHERITANCE_RENUNCIATION_PATTERN, COUNSEL_AID_PATTERN, COURT_COST_AID_PATTERN].freeze

    # Belgian constitutional rights, succession and legal aid pins stay out of a question asked
    # under a foreign constitution or legal system (ForeignLegalSystemScope), and a civil
    # succession question (civil_succession_question?) gets no regional
    # tax-competence pins (Sol 2026-11-18 13:42:47Z and 2026-11-20 04:12:53Z).
    # An article asked for by number keeps its own pin.
    def scope_domestic_article_pins(matched, question)
      dropped = []
      if matched.any? { |pattern, _numac, _article| BELGIAN_CONSTITUTION_RIGHT_PATTERNS.any? { |right| pattern.equal?(right) } } &&
         (ForeignLegalSystemScope.foreign_constitution_only?(question) || ForeignLegalSystemScope.foreign_legal_system?(question))
        dropped.concat(BELGIAN_CONSTITUTION_RIGHT_PATTERNS)
      end
      if matched.any? { |pattern, _numac, _article| BELGIAN_SUCCESSION_AND_AID_PATTERNS.include?(pattern) } &&
         ForeignLegalSystemScope.foreign_legal_system?(question)
        dropped.concat(BELGIAN_SUCCESSION_AND_AID_PATTERNS)
      end
      dropped << REGIONAL_TAX_COMPETENCE_PATTERN if self.class.civil_succession_question?(question)
      return matched if dropped.empty?

      matched.reject { |pattern, _numac, _article| dropped.any? { |gone| pattern.equal?(gone) } }
    end

    # A pattern that runs out of time loses its own pin, not those of the whole question (Rails limits a match to one
    # second). The log names the row and the question's length, never its text.
    def article_pin_matches?(question, matcher, pin)
      question.match?(matcher)
    rescue Regexp::TimeoutError
      @retrieval_degradation ||= ARTICLE_PINS_UNAVAILABLE
      Rails.logger.warn("[ArticlePins] timed out: #{pin[1]} art. #{pin[2]} on #{question.length} characters")
      false
    end

    def matching_article_pins(question)
      # A legal form on a second line is still part of the same question.
      question = question.to_s.gsub(/[[:space:]]+/, ' ')
      matched = ARTICLE_PIN_MATCHERS.filter_map { |matcher, pin| pin if article_pin_matches?(question, matcher, pin) }
                                    .uniq { |_pattern, numac, article| [numac, article] }
      # An article the question asks for by number of a named instrument (NUMAC or the Constitution) is looked up
      # exactly, first (ExplicitArticleRequest); a number the corpus does not hold is skipped like any missing pin.
      explicit = ExplicitArticleRequest.targets(question).map { |numac, number| [ExplicitArticleRequest::ARTICLE, numac, number] }
      matched = (explicit + matched).uniq { |_pattern, numac, article| [numac, article] } if explicit.any?
      matched = scope_peace_judge_rental_pins(matched, question)
      matched = scope_rental_filing_pins(matched, question)
      matched = scope_domestic_article_pins(matched, question)
      commercial_targets = CommercialWebsiteIntent.article_targets(question)
      if commercial_targets.any?
        matched = (commercial_targets.map { |numac, number| [CommercialWebsiteIntent::QUESTION_PATTERN, numac, number] } + matched)
                  .uniq { |_pattern, numac, article| [numac, article] }
      end
      marketplace_targets = MarketplaceCivilClaimIntent.article_targets(question)
      if marketplace_targets.any?
        matched = (marketplace_targets.map { |numac, number| [MarketplaceCivilClaimIntent::CLAIM_PATTERN, numac, number] } + matched)
                  .uniq { |_pattern, numac, article| [numac, article] }
      end
      if question.match?(FORMATION_DEED_PATTERN) && formation_deed_entity_context?(question)
        forms = self.class.formation_deed_forms(question)
        if forms.length > 1
          # Comparisons keep the shared rule and each named form's primary
          # provision, without consuming the generic cluster or a full pack.
          wanted = Set.new(['2:5'] + forms.flat_map { |form| FORMATION_DEED_FORM_PRIMARY_ARTICLES.fetch(form) })
          matched = matched.select { |_pattern, numac, article| numac != '2019A40586' || wanted.include?(article) }
        elsif forms.empty? && !question.match?(FORMATION_DEED_GENERIC_PATTERN)
          # A comparison without a recognized form gets the bounded generic
          # cluster; dependency packs are only safe for one named form.
          generic = ARTICLE_PINS.select { |pattern, numac, _article| pattern.equal?(FORMATION_DEED_GENERIC_PATTERN) && numac == '2019A40586' }
          matched = (matched.reject { |_pattern, numac, _article| numac == '2019A40586' } + generic)
                    .uniq { |_pattern, numac, article| [numac, article] }
        end
      end
      matched.reject! { |_pattern, numac, _article| numac == '2019A40586' } unless formation_deed_entity_context?(question)
      foreign_succession_targets = self.class.foreign_succession_applicability_targets(question)
      if foreign_succession_targets.any?
        matched.reject! do |_pattern, numac, number|
          FOREIGN_SUCCESSION_APPLICABILITY_TARGETS.include?([numac, number]) &&
            !foreign_succession_targets.include?([numac, number])
        end
      end
      headlight_targets = vehicle_headlight_targets(question)
      if VehicleHeadlightGlareSourceScope.topic?(question)
        # Filter before source rows become :pinned; a later relevance gate
        # deliberately preserves user selections and cannot undo auto pins.
        matched.reject! do |_pattern, numac, number|
          VEHICLE_HEADLIGHT_PRIORITY.include?([numac, number]) && !headlight_targets.include?([numac, number])
        end
      end
      priority = if question.match?(HOUSE_PURCHASE_HIDDEN_DEFECT_PATTERN)
                   # Five-source searches must retain the additional subjects
                   # actually asked about. Keep the liability/time-limit pair
                   # first, then fees/insurance. Seller liability/exclusion is
                   # the fifth rule in that mixed query; remedies follow it.
                   asked_topics = []
                   asked_topics << %w[1967101053 446ter] if question.match?(LAWYER_FEE_PATTERN)
                   asked_topics << %w[2014011239 156] if question.match?(LEGAL_EXPENSE_INSURANCE_PATTERN)
                   HOUSE_HIDDEN_DEFECT_PRIORITY.take(2) + asked_topics + HOUSE_HIDDEN_DEFECT_PRIORITY.drop(2)
                 elsif question.match?(OFFICE_COMMUTE_WORK_PATTERN)
                   OFFICE_COMMUTE_PRIORITY
                 elsif TelemarketingPrivacyIntent.topic?(question)
                   TELEMARKETING_PRIORITY
                 elsif commercial_targets.any?
                   commercial_targets
                 elsif question.match?(GAS_FINE_CHALLENGE_PATTERN)
                   GAS_FINE_CHALLENGE_PRIORITY
                 elsif MunicipalSanctionsSourceScope.topic?(question)
                   MUNICIPAL_SANCTIONS_PRIORITY
                 elsif headlight_targets.any?
                   headlight_targets
                 elsif foreign_succession_targets.any?
                   foreign_succession_targets
                 end
      if priority
        matched = matched.each_with_index.sort_by do |((_pattern, numac, number), index)|
          [priority.index([numac, number]) || priority.length, index]
        end.map(&:first)
      end
      if question.match?(PROFESSIONAL_REPAIR_DAMAGE_PATTERN)
        # Five-source models still need fault, repair and formal-notice
        # evidence for the new damage. Keep the sales remedy as a separate
        # fifth source when there is also an original warranty issue; further
        # dependencies stay available under larger source budgets.
        priority = [%w[2022A32058 5.83], %w[2022A32058 5.86], %w[2022A32058 5.225],
                    %w[2022A32058 5.231], %w[1804032154 1649quinquies]]
        matched = matched.each_with_index.sort_by do |((_pattern, numac, number), index)|
          [priority.index([numac, number]) || priority.length, index]
        end.map(&:first)
      end
      return matched unless historical_criminal_exposition?(question)

      matched.reject { |_pattern, numac, _article| CURRENT_CRIMINAL_CODE_NUMACS.include?(numac) }
    end

    def vehicle_headlight_targets(question)
      scope = VehicleHeadlightGlareSourceScope
      return [] unless scope.topic?(question)

      VEHICLE_HEADLIGHT_PRIORITY.select do |numac, _number|
        case numac
        when '2026004490' then scope.temporal_companion_applicable?(question)
        when '1975120109' then scope.roadcode_applicable?(question)
        when '2024001600' then scope.book_six_applicable?(question)
        else true
        end
      end
    end

    def self.formation_deed_entity_context?(question)
      !question.match?(FORMATION_DEED_NON_ENTITY_PATTERN) ||
        question.match?(FORMATION_DEED_FORM_PATTERN) || question.match?(COMPANY_CONTEXT_PATTERN)
    end

    def self.formation_deed_explicit_form(question)
      forms = formation_deed_forms(question)
      forms.one? ? forms.first : nil
    end

    def self.formation_deed_forms(question)
      FORMATION_DEED_FORM_PATTERNS.filter_map do |form, pattern|
        form if question.match?(pattern)
      end
    end

    def self.formation_deed_dependency_pack(question)
      normalized = question.to_s.gsub(/[[:space:]]+/, ' ')
      return nil unless normalized.match?(FORMATION_DEED_PATTERN)
      return nil unless formation_deed_entity_context?(normalized)

      form = formation_deed_explicit_form(normalized)
      return nil unless %i[bv cv nv].include?(form)

      FORMATION_DEED_DEPENDENCY_PACKS[form]
    end

    def self.formation_deed_pack_size(question)
      formation_deed_dependency_pack(question)&.length
    end

    def formation_deed_explicit_form(question)
      self.class.formation_deed_explicit_form(question)
    end

    def formation_deed_dependency_pack(question)
      self.class.formation_deed_dependency_pack(question)
    end

    def formation_deed_pack_size(question)
      self.class.formation_deed_pack_size(question)
    end

    def formation_deed_entity_context?(question)
      self.class.formation_deed_entity_context?(question)
    end

    def legacy_criminal_code_question?(question)
      historical_criminal_exposition?(question) || legacy_criminal_fact_question?(question)
    end

    def legacy_criminal_fact_question?(question)
      question.match?(LEGACY_CRIMINAL_FACT_PATTERN)
    end

    def historical_criminal_exposition?(question)
      question.match?(LEGACY_CRIMINAL_CODE_NAME_PATTERN) && !legacy_criminal_fact_question?(question)
    end

    # Repair lookups must pass every subject/regional gate, not merely the
    # generic specialist check. Preserve deliberate source selection without
    # treating a cited_repair flag as evidence of applicability.
    def scope_repair_articles_to_question(articles, question)
      scoped = scope_articles_to_question(articles, question)
      context_numacs = @context_numacs.map(&:to_s)
      articles.select do |article|
        numac = (article[:numac] || article['numac']).to_s
        next false if INVALID_LEGISLATION_NUMACS.include?(numac)
        next false if GeneralNoiseScope.stale_current_row?(article, question)

        explicitly_selected = article[:pinned] || article['pinned'] || context_numacs.include?(numac) ||
                              (numac.present? && question.to_s.downcase.include?(numac.downcase))
        explicitly_selected || scoped.include?(article)
      end
    end

    def scope_articles_to_question(articles, question)
      telemarketing_scope_resolver.preload(articles) if TelemarketingPrivacyIntent.topic?(question)
      preload_annulments(articles, question)
      safe_articles = articles.reject do |article|
        numac = (article[:numac] || article['numac']).to_s
        explicitly_selected = article[:pinned] || article['pinned'] || @context_numacs.map(&:to_s).include?(numac)
        # A known-stale general row is no current law, selected or not.
        INVALID_LEGISLATION_NUMACS.include?(article[:numac]) || GeneralNoiseScope.stale_current_row?(article, question) ||
          (!explicitly_selected && !contextual_source_relevant?(article, question))
      end
      scoped = if historical_criminal_exposition?(question)
                 safe_articles.reject { |article| CURRENT_CRIMINAL_CODE_NUMACS.include?(article[:numac]) }
               elsif legacy_criminal_fact_question?(question)
                 safe_articles
               else
                 safe_articles.reject { |article| article[:numac] == LEGACY_CRIMINAL_CODE_NUMAC }
               end

      if question.match?(REGIONAL_FAMILY_BENEFIT_PATTERN)
        scoped = scoped.reject { |article| article[:numac] == '1967102704' }
      end

      if (allowed = regional_tax_numacs_for(question))
        scoped = scoped.reject do |article|
          REGIONAL_TAX_NUMACS.include?(article[:numac]) && !allowed.include?(article[:numac]) &&
            !self.class.foreign_succession_applicability_source?(article, question)
        end
      end

      if (allowed = regional_housing_numacs_for(question))
        scoped = scoped.reject do |article|
          REGIONAL_HOUSING_NUMACS.include?(article[:numac]) && !allowed.include?(article[:numac])
        end
        scoped = scoped.reject do |article|
          HOUSING_CONTEXT_EXCLUDED_NUMACS.include?(article[:numac]) && !employment_context_question?(question)
        end
      end

      # Do this after the regional choice above, so this is a relevance gate
      # for all remaining lanes (semantic, lexical, core injection and viewed
      # law), not a replacement for jurisdiction selection. A source selected
      # explicitly by the user through the current law view, or deliberately
      # pinned for a verified rule, remains available.
      if question.match?(FLANDERS_RESIDENTIAL_RENTAL_PATTERN)
        scoped = scoped.select { |article| focused_residential_tenancy_source?(article, question) }
      end

      if (allowed = regional_short_commercial_numacs_for(question))
        scoped = scoped.reject do |article|
          %w[2016036108 2018201406 2019041090].include?(article[:numac]) && !allowed.include?(article[:numac])
        end
      end

      if (allowed = regional_planning_numacs_for(question))
        scoped = scoped.reject do |article|
          FLANDERS_PLANNING_NUMACS.include?(article[:numac]) && !allowed.include?(article[:numac])
        end
      end

      scoped
    end

    def focused_residential_tenancy_source?(article, question)
      numac = (article[:numac] || article['numac']).to_s
      return true if article[:pinned] || @context_numacs.map(&:to_s).include?(numac)
      return true if numac.present? && question.include?(numac)
      return true if numac == '2018015087'
      return true if specialist_source_matches_question?(article, question)

      source_text = [article[:law_title], article['law_title'], article[:title], article['title'],
                     article[:article_title], article['article_title'], article[:article_text], article['article_text']].compact.join(' ')
      source_text.match?(RESIDENTIAL_HOUSING_SOURCE_PATTERN) ||
        source_text.match?(RESIDENTIAL_TENANCY_RELATIONSHIP_PATTERN)
    end

    def specialist_source_matches_question?(article, question)
      title = (article[:law_title] || article[:title] || article['law_title'] || article['title']).to_s
      CONTEXTUAL_SPECIALIST_SOURCE_GATES.any? do |source_pattern, query_pattern|
        title.match?(source_pattern) && question.match?(query_pattern)
      end
    end

    def contextual_source_relevant?(article, question)
      numac = (article[:numac] || article['numac']).to_s
      return false if GeneralNoiseScope.stale_current_row?(article, question)
      return true if article[:pinned] || article['pinned'] || @context_numacs.map(&:to_s).include?(numac)

      self.class.contextual_source_relevant?(article, question, telemarketing_scope_resolver: telemarketing_scope_resolver,
                                                                selected_law: @selected_law_numac,
                                                                viewing: @context_numacs.present?,
                                                                annulment_resolver: annulment_resolver)
    end

    def telemarketing_scope_resolver
      @telemarketing_scope_resolver ||= TelemarketingLawEnforcementScope::Resolver.new
    end

    # The annulment status of the acts of a candidate set (FocusedTopicSourceScope, flexi-job questions): their titles
    # are read once per search, in one query at the list boundaries (Sol 2026-11-30 19:29:12Z, decision 4).
    def annulment_resolver
      @annulment_resolver ||= LawAnnulment::Resolver.new
    end

    def preload_annulments(articles, question)
      annulment_resolver.preload(articles) if question.to_s.match?(FocusedTopicSourceScope::FLEXI_QUARTER)
    end

    # Shared by the federal candidate routes and the regional-result boundary.
    # RegionalSearch emits :title rather than :law_title; neither lane should
    # acquire a specialist exception just because its adapter uses another key.
    def self.contextual_source_relevant?(article, question, telemarketing_scope_resolver: nil, selected_law: nil, viewing: false,
                                         annulment_resolver: nil)
      question = question.to_s
      numac = article[:numac] || article['numac']
      # Before the selection shortcuts: a named law does not make its
      # known-stale general row current (GeneralNoiseScope::STALE_GENERAL_ROWS).
      return false if GeneralNoiseScope.stale_current_row?(article, question)
      return true if numac.present? && question.downcase.include?(numac.to_s.downcase)
      return true if article[:pinned] || article['pinned']

      return false unless TelemarketingLawEnforcementScope.source_relevant?(article, question, resolver: telemarketing_scope_resolver)

      return false unless MunicipalSanctionsSourceScope.source_relevant?(article, question: question)
      return false unless FocusedTopicSourceScope.source_relevant?(article, question, annulment_resolver: annulment_resolver)
      return false unless VehicleHeadlightGlareSourceScope.source_relevant?(article, question)
      return false unless CommercialWebsiteIntent.source_relevant?(article, question)
      return false unless AirPassengerSourceScope.source_relevant?(article, question)
      return false unless GeneralNoiseScope.source_relevant?(article, question, selected_law: selected_law)
      return false unless MarketplaceCivilClaimIntent.source_relevant?(article, question)
      return false unless PlatformModerationSourceScope.source_relevant?(article, question)
      # Card relevance (Sol 2026-11-22 13:15:02Z): a law of a narrow subject the question does not raise
      return false unless SpecialistSubjectScope.source_relevant?(article, question, viewing: viewing || selected_law.present?)
      # #1591 (Sol 2026-11-23 09:24:52Z): the parts of the Belgian data-protection act for the police and the courts, the
      # intelligence services and recorded calls, only when the question raises them
      return false unless DataProtectionPartScope.source_relevant?(article, question)
      # #2797 (Sol 2026-11-26 07:05:47Z): Books XX and XVII of the Economic Law Code under a collective debt settlement
      # question that raises no enterprise, bankruptcy or collective redress
      return false unless DebtSettlementSourceScope.source_relevant?(article, question)
      # Sol 2026-11-27 06:39:23Z (#2534, #304): an article of a relevant law that answers another question, unless the
      # question raises its subject or names it
      return false unless ArticleSubjectScope.source_relevant?(article, question)
      # The State Gazette's extract of another Constitutional Court judgment than the one the question names
      return false unless JudgmentExtractScope.source_relevant?(article, question)
      # A later act under a question about the reasons of an act of a date the question names
      return false unless HistoricalReasonsScope.source_relevant?(article, question)
      return false if withdrawal_borrowed_from_specialist_regime?(article, question)
      return false if equality_question_borrows_peripheral_rule?(article, question)
      return false if civil_intestacy_borrows_tax_competence?(article, question)
      # Old Civil Code Art. 1743 (a sale does not end the lease) answers no
      # step of a rental filing (held-out 2432); a sale, a buyer or the
      # article named keeps it, and nothing changes outside a filing question.
      return false if lease_sale_rule_in_pure_filing?(article, question)

      title = (article[:law_title] || article[:title] || article['law_title'] || article['title']).to_s
      technical_camera = question.match?(TECHNICAL_CAMERA_PATTERN) && !question.match?(SURVEILLANCE_CAMERA_PATTERN)
      return false if numac == '2007000528' && technical_camera

      house_defect = question.match?(HOUSE_PURCHASE_HIDDEN_DEFECT_PATTERN)
      commuter_work = question.match?(OFFICE_COMMUTE_WORK_PATTERN)
      foreign_succession = question.match?(FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN)
      telemarketing_privacy = TelemarketingPrivacyIntent.topic?(question)
      if telemarketing_privacy
        source_text = [title, article[:article_text], article['article_text']].compact.join(' ').gsub(/\s+/, ' ')
        # These calls fund heat installations; their title may say only
        # "ondersteuning", without the old grant/application vocabulary.
        energy_support_call = title.match?(TELEMARKETING_ENERGY_CALL_PATTERN) &&
                              title.match?(TELEMARKETING_ENERGY_SUPPORT_PATTERN) &&
                              title.match?(TELEMARKETING_ENERGY_SUPPORT_SUBJECT_PATTERN)
        energy_support_requested = energy_support_call &&
                                   question.split(/[.!?;\n]+/).any? do |clause|
                                     financial_request = clause.match?(TELEMARKETING_FINANCIAL_SUPPORT_PATTERN)
                                     only_other_support = clause.match?(TELEMARKETING_NONFUNDING_SUPPORT_PATTERN) ||
                                                          clause.match?(TELEMARKETING_DIRECT_PRIVACY_PAIR_PATTERN)
                                     clause.match?(TELEMARKETING_ENERGY_SUPPORT_SUBJECT_PATTERN) &&
                                       clause.match?(TELEMARKETING_ENERGY_SUPPORT_PATTERN) && clause.match?(TELEMARKETING_TOPIC_REQUEST_PATTERN) &&
                                       (financial_request || !only_other_support)
                                   end
        return false if energy_support_call && !energy_support_requested
        return false if TELEMARKETING_SPECIALIST_SOURCE_GATES.any? do |source_pattern, query_pattern|
          # A real energy-support request also qualifies when the same title
          # uses older grant terminology in another language.
          next false if source_pattern.equal?(TELEMARKETING_GRANT_CALL_SOURCE_PATTERN) && energy_support_requested

          source_text.match?(source_pattern) && !question.match?(query_pattern)
        end

        # A general contractual-performance remedy is not a GDPR right.
        # Inspect the article's own text, not the whole Civil Code title;
        # actual data-right evidence and a mixed contract-remedy question
        # still earn relevance without a law-id exception.
        article_text = [article[:article_title], article['article_title'], article[:article_text], article['article_text']].compact.join(' ').gsub(/\s+/, ' ')
        contract_remedy = article_text.match?(TELEMARKETING_CONTRACT_SUBJECT_PATTERN) &&
                          article_text.match?(TELEMARKETING_CONTRACT_REMEDY_PATTERN)
        if contract_remedy && !article_text.match?(TELEMARKETING_DIRECT_PRIVACY_PAIR_PATTERN)
          contract_question = question.match?(TELEMARKETING_CONTRACT_SUBJECT_PATTERN) &&
                              question.match?(TELEMARKETING_CONTRACT_REMEDY_PATTERN)
          return false unless contract_question
        end
      end
      return false if foreign_succession && !ForeignSuccessionCivilDevolutionScope.source_relevant?(article, question)
      return false if foreign_succession && !ForeignSuccessionTaxSourceScope.source_relevant?(article, question)

      if commuter_work
        article_heading = (article[:article_title] || article['article_title']).to_s
        article_body = (article[:article_text] || article['article_text']).to_s
        source_text = [title, article_heading, normalize_occupational_source_layout(article_body)].join("\n")
        return false unless office_commute_specialist_source_relevant?(source_text, question, source_subject: [title, article_heading].join(' '))
      end
      return false if foreign_succession && !foreign_succession_regional_source_relevant?(article, question)

      if foreign_succession && REGIONAL_TAX_NUMACS.include?(numac) &&
         !question.match?(FLANDERS_REGION_PATTERN) && !question.match?(BRUSSELS_WALLONIA_REGION_PATTERN) &&
         !foreign_succession_applicability_source?(article, question)
        return false
      end

      gates = []
      gates.concat(HOUSE_PURCHASE_SPECIALIST_SOURCE_GATES) if house_defect
      gates.concat(HOUSE_PURCHASE_SOURCE_FAMILY_GATES) if house_defect
      gates.concat(OFFICE_COMMUTE_SPECIALIST_SOURCE_GATES) if commuter_work
      gates.concat(FOREIGN_SUCCESSION_SPECIALIST_SOURCE_GATES) if foreign_succession
      gates.concat(PARALLEL_EMPLOYMENT_SPECIALIST_SOURCE_GATES) if question.match?(PARALLEL_EMPLOYMENT_PATTERN)
      return false if gates.any? do |numacs, source_pattern, query_pattern|
        (numacs.include?(numac) || title.match?(source_pattern)) && !question.match?(query_pattern)
      end
      return false if house_defect && numac == '2013A11134' && !question.match?(HOUSE_ECONOMIC_LAW_CONTEXT_PATTERN)

      if house_defect && !question.match?(COURT_ORGANISATION_QUERY_PATTERN)
        # The French Judicial Code's law-level title itself contains
        # "organisation judiciaire". Only this article's own heading/body
        # can establish an institutional subtopic, not the whole-code label.
        source_text = [article[:article_title], article['article_title'],
                       article[:article_text], article['article_text']].compact.join(' ').gsub(/\s+/, ' ')
        return false if source_text.match?(COURT_ORGANISATION_SOURCE_PATTERN)
      end
      if commuter_work && numac == '1971031602'
        number = (article[:article_title] || article['article_title']).to_s.delete(' .').sub(/\Aart(?:icle|ikel)?/i, '').downcase
        return false if number == '15' && !question.match?(/\b(?:zondag\w*|dimanche\w*|Sunday\w*|Sonntag\w*)\b/iu)
        return false if %w[20bis/1 20quater].include?(number) && !question.match?(WORK_SCHEDULE_QUERY_PATTERN)
        return false if number == '28' && !question.match?(/\b(?:lagere\s+(?:arbeidsduur|uurgrens\w*|grens\w*)|sectorale\s+(?:arbeidsduur|uurgrens\w*|grens\w*)|lower\s+(?:working[-\s]?time|hour\w*|limit\w*)|sectoral\s+(?:working[-\s]?time|hour\w*|limit\w*)|durée\s+(?:réduite|inférieure)|limites?\s+(?:réduites?|sectorielles?)|niedrigere\w*\s+(?:Arbeitszeit|Grenz\w*))\b/iu)
      end

      # Do not globally censor these statutes: disability integration, school
      # employment, recalls and disaster compensation are valid specialist
      # questions. The additional boundary applies only to a focused civil
      # intent that caused generic lexical/boost matches in the Reddit tests.
      # Reuse the pin intent for colloquial tenancy wording as well, including
      # "rent a home" / "loue un appartement" without tenant/landlord terms.
      housing = question.match?(REGIONAL_HOUSING_SUBJECT_PATTERN) || question.match?(FLANDERS_RESIDENTIAL_RENTAL_PATTERN)
      focused = question.match?(CONSUMER_GOODS_DISPUTE_PATTERN) || housing ||
                question.match?(EMPLOYMENT_OFFER_REVIEW_PATTERN) ||
                question.match?(EMPLOYMENT_NOTICE_SICKNESS_PATTERN) ||
                question.match?(PARALLEL_EMPLOYMENT_PATTERN) ||
                house_defect || commuter_work || foreign_succession || telemarketing_privacy ||
                MortgageFinanceSources.topic?(question)
      return true unless focused

      # The 1936 succession-duties code can share generic terms with a notice
      # question, but it cannot answer whether a sick employee may resign or
      # whether that employee's notice is extended. Keep it for an actual
      # inheritance/succession issue, including a deliberately mixed query;
      # explicit NUMACs and viewed/pinned sources returned above also remain
      # available.
      return false if numac == '1936033102' && question.match?(EMPLOYMENT_NOTICE_SICKNESS_PATTERN) &&
                      !question.match?(REGIONAL_TAX_SUCCESSION_TERM_PATTERN)

      return false if CONTEXTUAL_SPECIALIST_SOURCE_GATES.any? do |source_pattern, query_pattern|
        title.match?(source_pattern) && !question.match?(query_pattern)
      end

      if numac == '1804032154'
        number = (article[:article_title] || article['article_title']).to_s.delete(' .').sub(/\Aart(?:icle|ikel)?/i, '').downcase
        return false if number.match?(/\A(?:171\d|172\d|173\d|174\d|175\d|176\d|177\d)/) &&
                        !housing && !question.match?(/\b(?:huur|bail|lease|tenancy|miet\w*)\b/i)
        return false if number.start_with?('1701/') && !question.match?(DIGITAL_CONTENT_SERVICE_CONTEXT_PATTERN)
      end
      if numac == '2018015087' && question.match?(FLANDERS_SHORT_RENTAL_TERMINATION_PATTERN)
        number = (article[:article_title] || article['article_title']).to_s.delete(' .').sub(/\Aart(?:icle|ikel)?/i, '').downcase
        return false if number == '19' && !question.match?(LANDLORD_TERMINATION_QUERY_PATTERN)

        # A factual statement that no deposit was requested must not make the
        # deposit article a source for an early-departure penalty. Preserve it
        # when another clause actually asks about a deposit, and preserve all
        # explicitly requested NUMACs via the early return above.
        without_absence = question.gsub(RENTAL_DEPOSIT_ABSENCE_CLAUSE_PATTERN, '')
        return false if number == '37' && without_absence != question &&
                        !without_absence.match?(RENTAL_DEPOSIT_SUBJECT_PATTERN)
      end
      if question.match?(CONSUMER_GOODS_WARRANTY_PATTERN)
        # Book 9 surety is not the legal conformity guarantee of a consumer
        # purchase. Keep it when the question actually raises a financial
        # guarantee, and preserve explicit source requests above.
        if numac == '2025A05089' && !question.match?(/\b(?:borgtocht|borgsteller|zekerheidsrecht|(?:zakelijke|persoonlijke|financiële)\s+zekerheid|cautionnement|surety|guarantor|Bürgschaft)\b/i)
          return false
        end

        if numac == '1804032154'
          number = (article[:article_title] || article['article_title']).to_s.delete(' .').sub(/\Aart(?:icle|ikel)?/i, '').downcase
          return true if number.match?(/\A1649(?:bis|ter|quater|quinquies|sexies|septies|octies|nonies)\z/)
          return true if question.match?(CONSUMER_HIDDEN_DEFECT_PATTERN) && number.match?(/\A164[1-8]\z/)
          return true if number.start_with?('1701/') && question.match?(DIGITAL_CONTENT_SERVICE_CONTEXT_PATTERN)
          return true if number.match?(/\A165[0-4]\z/) && question.match?(BUYER_PAYMENT_CONTEXT_PATTERN)

          # A tenancy or other neighbouring article from the same enormous
          # code is not made relevant by code-level boosting. Specific digital
          # and buyer-payment contexts have been admitted above.
          return false unless question.match?(/\b(?:huur|bail|lease|tenancy|miet\w*|dier\w*|animaux|animal\w*|Tier\w*)\b/i)
        end
      end
      true
    end

    # Shared across legislation and case-law retrieval, before context/cards.
    # A meaningful ordinary-office heading outranks a detached comparison in
    # its body. A generic court-number heading does not suppress actual staff
    # employment evidence, such as an employer's 32-urenstelsel decision.
    def self.office_commute_specialist_source_relevant?(text, question, source_subject: nil)
      return true unless question.to_s.match?(OFFICE_COMMUTE_WORK_PATTERN)

      subject = source_subject.to_s
      scoped = if subject.match?(ORDINARY_OFFICE_SOURCE_SUBJECT_PATTERN) &&
                  !subject.match?(VICINAL_RAILWAY_STAFF_PATTERN) && !subject.match?(MILITARY_PERSONNEL_PATTERN) &&
                  !subject.match?(CIVIL_SERVICE_POPULATION_PATTERN)
                 subject
               else
                 text.to_s.split(/(?<=[.!?])\s+|\n/).grep_v(
                   /\b(?:ter\s+vergelijking|vergeleken\s+met|niet\s+van\s+toepassing|for\s+comparison|compared\s+with|not\s+applicable|does\s+not\s+apply|[àa]\s+titre\s+de\s+comparaison|compar[ée]\p{L}*\s+[àa]|pas\s+applicable|zum\s+Vergleich|nicht\s+anwendbar)\b/iu
                 ).join("\n")
               end
      # The occupation and its rule must share a heading or sentence. A
      # detached institutional citation in an ordinary case is not its scope.
      units = scoped.split(/(?<=[.!?])\s+|\n/)
      transport_work = units.any? { |unit| unit.match?(TRANSPORT_WORK_ROLE_PATTERN) && unit.match?(OCCUPATIONAL_RULE_PATTERN) }
      if transport_work
        transport_role = Regexp.union(TRANSPORT_WORK_ROLE_PATTERN, ROAD_DRIVER_SUBJECT_PATTERN,
                                      /\b(?:transportpersoneel|transport\s+(?:staff|employees?|workers?))\b/iu)
        return false unless occupational_topic_requested?(question, transport_role, direct_identity: true)
      end

      if units.any? { |unit| unit.match?(COMMUTER_FARE_SOURCE_PATTERN) }
        clauses = question.to_s.split(/(?<=[.!?;])\s+|\n+|\b(?:but|however|maar|echter|cependant|toutefois|aber|jedoch)\b/iu).map(&:strip).reject(&:empty?)
        # A season ticket for a concert/football match is not a train pass.
        fare_clauses = clauses.map do |clause|
          clause.gsub(/\b(?:football|cinema|theatre|concert|sports?)\s+(?:season\s+)?(?:tickets?|pass)\b|\bseason\s+(?:tickets?|pass)\s+(?:for|to)\s+(?:(?:the|a)\s+)?(?:football|cinema|theatre|concert|sports?)\b/iu, '')
        end
        requested_fare = clauses.each_with_index.any? do |clause, index|
          fare = fare_clauses[index].match?(COMMUTER_FARE_QUERY_PATTERN)
          reimbursement = clause.match?(FARE_REIMBURSEMENT_QUERY_PATTERN)
          anaphor_reimbursement = clause.match?(/\b(?:dat|dit|die|it|that|this|ce|cela|ça|das|dies|es)\s+(?:(?:wordt|worden|is|be|also|auch|aussi|ook|wel|then|dan|[ée]galement|être|werden|wird|not|niet|nicht|pas)\s+){0,3}(?:#{FARE_REIMBURSEMENT_QUERY_PATTERN.source})/iu)
          (fare && (clause.match?(SPECIALIST_QUESTION_REQUEST_PATTERN) || clause.include?('?') || reimbursement)) ||
            (anaphor_reimbursement && index.positive? && fare_clauses[index - 1].match?(COMMUTER_FARE_QUERY_PATTERN))
        end
        return false unless requested_fare
      end

      railway_staff = units.any? do |unit|
        unit.match?(OCCUPATIONAL_RULE_PATTERN) &&
          (unit.match?(VICINAL_RAILWAY_STAFF_PATTERN) || unit.match?(RAILWAY_PERSONAL_EMPLOYMENT_PATTERN) ||
           unit.match?(RAILWAY_OCCUPATIONAL_SUBJECT_PATTERN))
      end
      if railway_staff
        subject_pattern = Regexp.union(VICINAL_RAILWAY_EMPLOYER_PATTERN, RAILWAY_EMPLOYMENT_PATTERN, /\b(?:NMBS|SNCB)\b/iu)
        request_scope = Regexp.union(VICINAL_RAILWAY_STAFF_PATTERN, RAILWAY_EMPLOYMENT_PATTERN)
        requested_contract = units.any? { |unit| unit.match?(MANAGEMENT_CONTRACT_PATTERN) && unit.match?(RAILWAY_TRANSPORT_SUBJECT_PATTERN) } &&
                             question.to_s.split(/[\n.!?;]+/).any? do |clause|
                               clause.match?(SPECIALIST_QUESTION_REQUEST_PATTERN) && clause.match?(MANAGEMENT_CONTRACT_PATTERN) &&
                                 clause.match?(RAILWAY_TRANSPORT_SUBJECT_PATTERN)
                             end
        return false unless requested_contract || occupational_topic_requested?(question, subject_pattern, request_scope: request_scope)
      end

      strike_service = units.any? do |unit|
        unit.match?(RAILWAY_TRANSPORT_SUBJECT_PATTERN) && unit.match?(PASSENGER_SERVICE_PATTERN) && unit.match?(RAILWAY_STRIKE_PATTERN)
      end
      if strike_service
        requested_service = question.to_s.split(/[\n.!?;]+/).any? do |clause|
          clause.match?(SPECIALIST_QUESTION_REQUEST_PATTERN) && clause.match?(RAILWAY_STRIKE_PATTERN) &&
            (clause.match?(RAILWAY_TRANSPORT_SUBJECT_PATTERN) || clause.match?(PASSENGER_SERVICE_PATTERN))
        end
        return false unless requested_service
      end

      driver_regime = units.any? do |unit|
        road_driver = unit.match?(ROAD_DRIVER_SUBJECT_PATTERN)
        (unit.match?(TACHOGRAPH_SUBJECT_PATTERN) &&
          (road_driver || unit.match?(DRIVING_REST_SCOPE_PATTERN) || unit.match?(DRIVER_REGULATORY_RULE_PATTERN))) ||
          (road_driver && (unit.match?(DRIVING_REST_SCOPE_PATTERN) || unit.match?(OCCUPATIONAL_RULE_PATTERN)))
      end
      if driver_regime && !occupational_topic_requested?(question, Regexp.union(ROAD_DRIVER_SUBJECT_PATTERN, TACHOGRAPH_SUBJECT_PATTERN),
                                                         regulatory: true, identity_scope: ROAD_DRIVER_SUBJECT_PATTERN)
        return false
      end

      military = units.any? { |unit| unit.match?(MILITARY_PERSONNEL_PATTERN) && unit.match?(OCCUPATIONAL_RULE_PATTERN) }
      if military
        request_scope = Regexp.union(MILITARY_PERSONNEL_PATTERN, /\b(?:militair|military\s+(?:worker|employee|staff)|militaire|Soldat\p{L}*)\b/iu)
        return false unless occupational_topic_requested?(question, MILITARY_EMPLOYER_PATTERN, request_scope: request_scope)
      elsif units.any? { |unit| unit.match?(CIVIL_SERVICE_POPULATION_PATTERN) && unit.match?(OCCUPATIONAL_RULE_PATTERN) }
        subject_pattern = Regexp.union(CIVIL_SERVICE_POPULATION_PATTERN, PUBLIC_EMPLOYER_QUERY_PATTERN)
        public_staff = /#{OCCUPATIONAL_PERSONNEL_PATTERN.source}\s+(?:van|bij|door|de|du|des|of|for|at|chez|bei|der)\s+(?:(?:de|het|een|the|a|an|my|our|mijn|onze|le|la|les|ma|mon|der|die|dem)\s+)?(?:#{PUBLIC_EMPLOYER_QUERY_PATTERN.source})/iu
        return false unless occupational_topic_requested?(question, subject_pattern, request_scope: Regexp.union(CIVIL_SERVICE_POPULATION_PATTERN, public_staff))
      end
      true
    end

    # PDF extraction wraps one sentence across physical lines. Join those
    # soft wraps for scope matching, keeping paragraphs separate. Callers
    # retain their title/summary/body boundaries and all original source text
    # for quotations and display; this normalization is admission-only.
    def self.normalize_occupational_source_layout(text)
      text.to_s.split(/\r?\n[\t ]*\r?\n/).map { |paragraph| paragraph.gsub(/\r?\n/, ' ') }.join("\n")
    end

    def self.occupational_topic_requested?(question, subject_pattern, regulatory: false, request_scope: subject_pattern, identity_scope: request_scope, direct_identity: false)
      question.to_s.split(/[\n.!?;]+|\b(?:but|however|maar|echter|cependant|toutefois|aber|jedoch)\b/iu).any? do |clause|
        next false unless clause.match?(subject_pattern)
        next false if clause.match?(NEGATED_OCCUPATION_PATTERN)

        if direct_identity
          comparison = clause.match?(/\b(?:vergelij\p{L}*|compar(?:e|ed|ing)|comparison|comparaison|compar[ée]\p{L}*|Vergleich\p{L}*|verglichen)\b/iu)
          comparison_request = clause.match?(SPECIALIST_QUESTION_REQUEST_PATTERN) ||
                               clause.match?(/\A\s*(?:(?:could|can|would)\s+you\s+|please\s+|(?:kun|kan)\s+je\s+|(?:pouvez|pourriez)[-\s]vous\s+|(?:können|könnten)\s+Sie\s+)?(?:compare|vergelijk|comparez|vergleiche\p{L}*)\b/iu)
          incidental_comparison = clause.match?(/\b(?:HR|werkgever\p{L}*|employer\p{L}*|employeur\p{L}*|Arbeitgeber\p{L}*)\s+(?:vergelij\p{L}*|compares?|compar[ée]\p{L}*|vergleicht)\b/iu)
          comparative_request = comparison && comparison_request && !incidental_comparison &&
                                (clause.match?(OCCUPATIONAL_RULE_PATTERN) || clause.match?(/\bworking[-\s]+time\b/iu))
          next true if comparative_request && clause.match?(request_scope)
          next false if comparison
        end

        requested = clause.match?(SPECIALIST_QUESTION_REQUEST_PATTERN)
        scope = clause.match?(OCCUPATIONAL_RULE_PATTERN) || clause.match?(OCCUPATIONAL_PERSONNEL_PATTERN) ||
                (regulatory && clause.match?(DRIVER_REGULATORY_RULE_PATTERN))
        next true if requested && scope && clause.match?(request_scope)

        identity = if direct_identity
                     clause.match?(/\b(?:ik\s+ben|I\s+am|je\s+suis|ich\s+bin)\s+(?:(?:ook|also|aussi|auch)\s+)?(?:(?:een|a|an|un|une|ein\p{L}*)\s+)?(?:#{identity_scope.source})/iu)
                   else
                     clause.match?(/\b(?:ik\s+ben|I\s+am|je\s+suis|ich\s+bin)\b.{0,80}(?:#{identity_scope.source})/iu)
                   end
        identity ||
          clause.match?(/\b(?:ik\s+(?:ook\s+)?werk|I\s+(?:also\s+)?work|je\s+(?:aussi\s+)?travaille|ich\s+(?:auch\s+)?arbeite)\s+(?:(?:ook|also|aussi|auch)\s+)?(?:bij|voor|als|for|at|as|chez|pour|comme|bei|f[uü]r)\s+(?:(?:de|het|een|the|a|an|le|la|les|un|une|der|die|dem|einer?)\s+)?(?:#{subject_pattern.source})/iu)
      end
    end

    def self.foreign_succession_applicability_targets(question)
      return [] unless question.to_s.match?(FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN)

      flanders = question.match?(FLANDERS_REGION_PATTERN)
      brussels_or_wallonia = question.match?(BRUSSELS_WALLONIA_REGION_PATTERN)
      FOREIGN_SUCCESSION_APPLICABILITY_TARGETS.reject do |numac, _number|
        (numac == '1936033102' && flanders && !brussels_or_wallonia) ||
          (numac == '2013036154' && brussels_or_wallonia && !flanders)
      end
    end

    def self.foreign_succession_applicability_source?(article, question)
      numac = (article[:numac] || article['numac']).to_s
      number = (article[:article_title] || article['article_title']).to_s.delete(' ').sub(/\Aart(?:icle|ikel)?\.?/i, '').sub(/\.\z/, '')
      foreign_succession_applicability_targets(question).include?([numac, number])
    end

    # A spouse receiving her cousin's estate is not the deceased's surviving
    # spouse. Estate-tax headings for survivor exemptions/cohabitant rates must
    # earn relevance from that actual relationship, not a bare "my wife".
    # Likewise, a standalone regional reform is not the applicable tariff just
    # because the query says "inheritance tax". Keep all explicit/viewed/pinned
    # exceptions in the callers, and keep the exact scope-first pack untouched.
    def self.foreign_succession_regional_source_relevant?(article, question)
      return true if foreign_succession_applicability_source?(article, question)

      title = (article[:law_title] || article[:title] || article['law_title'] || article['title']).to_s
      return true unless title.match?(SUCCESSION_TAX_SOURCE_SUBJECT_PATTERN)

      named_region = question.match?(FLANDERS_REGION_PATTERN) || question.match?(BRUSSELS_WALLONIA_REGION_PATTERN)
      partner_subject = succession_partner_inheritance_query?(question)
      reform_or_history = question.match?(SUCCESSION_REFORM_HISTORY_QUERY_PATTERN) ||
                          (question.match?(SUCCESSION_REGIONAL_INSTRUMENT_PATTERN) &&
                           question.match?(SUCCESSION_INSTRUMENT_STATUS_QUERY_PATTERN))
      return true if named_region || partner_subject || reform_or_history

      !title.match?(SUCCESSION_PARTNER_SOURCE_PATTERN) && !title.match?(SUCCESSION_REGIONAL_INSTRUMENT_PATTERN)
    end

    def self.succession_partner_inheritance_query?(question)
      return true if question.match?(SUCCESSION_SURVIVOR_COHABITANT_QUERY_PATTERN)

      partner = SUCCESSION_PARTNER_RELATIONSHIP_PATTERN.source
      death = SUCCESSION_PARTNER_DEATH_PATTERN.source
      deceased_partner = question.scan(/#{partner}(?<between>[^\n.!?;]{0,65})(?:#{death})/iu).any? do |captures|
        between = captures.first
        !between.match?(SUCCESSION_NON_PARTNER_RELATIVE_PATTERN) && !between.match?(/\A\s*['’]s\b/iu)
      end
      # In "she died and my wife inherits", wife is the beneficiary, not
      # the deceased. Only a direct attribution admits the reversed order.
      deceased_partner ||
        question.match?(/#{partner}[^\n.!?;]{0,35}\b(?:will|would|may|might|could|were\s+to)\s+die\b/iu) ||
        question.match?(/(?:#{death})\s+(?:(?:mijn|uw|haar|zijn|de|my|your|her|his|the|mon|ma|son|sa|le|la|mein\p{L}*|ihr\p{L}*|der|die)\s+){0,3}#{partner}/iu) ||
        question.match?(/\b(?:erf(?:t|de|den|en)?|erven|inherit(?:s|ed|ing)?|hérit(?:e|er|era|ent|é)|erb(?:e|t|en|te|ten))\b[^\n.!?;]{0,40}\b(?:van|from|de|von)\s+(?:(?:mijn|uw|haar|zijn|de|my|your|her|his|the|mon|ma|son|sa|le|la|mein\p{L}*|ihr\p{L}*|der|die)\s+){0,3}#{partner}(?!\s*['’]s\b)/iu)
    end

    def regional_tax_numacs_for(question)
      return nil unless question.match?(REGIONAL_TAX_SUBJECT_PATTERN) ||
                        question.match?(REGIONAL_TAX_GIFT_CONTEXT_PATTERN) ||
                        question.match?(REGIONAL_TAX_SUCCESSION_CONTEXT_PATTERN) ||
                        question.match?(FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN)

      # Owner rule (2026-10-17): always mention all regions. Every regional
      # regime of the tax asked about stays in scope, whichever region the
      # question names (the prompt puts that one first); until then a named
      # Brussels question lost the Flemish code and an unqualified one lost
      # every native code, so an answer could not compare what the corpus
      # holds. Which regime applies to the user remains the sources' own
      # connecting factor (domicile, location of the property): the foreign-
      # deceased applicability pins and their exemption are unchanged.
      non_flemish = Set.new
      non_flemish << '1936033102' if question.match?(SUCCESSION_TAX_PATTERN) || question.match?(FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN)
      non_flemish << '1939113002' if question.match?(REGISTRATION_TAX_PATTERN)
      return FLANDERS_TAX_NUMACS | non_flemish unless question.match?(FOREIGN_DECEASED_SUCCESSION_TAX_PATTERN)

      # A deceased living abroad: which region taxes the estate is the
      # question itself, so the applicability pack leads and no tariff of an
      # unestablished region is offered as the answer.
      flanders = question.match?(FLANDERS_REGION_PATTERN)
      brussels_or_wallonia = question.match?(BRUSSELS_WALLONIA_REGION_PATTERN)
      return FLANDERS_TAX_NUMACS | non_flemish if flanders && brussels_or_wallonia
      return FLANDERS_TAX_NUMACS if flanders
      return non_flemish if brussels_or_wallonia

      Set.new
    end

    def regional_housing_numacs_for(question)
      return nil unless question.match?(REGIONAL_HOUSING_SUBJECT_PATTERN)

      allowed = Set.new
      allowed << '2018015087' if question.match?(FLANDERS_REGION_PATTERN)
      allowed << '2013A31614' if question.match?(BRUSSELS_REGION_PATTERN)
      allowed << '2018201408' if question.match?(WALLONIA_REGION_PATTERN)
      allowed
    end

    # The three short-commercial-lease statutes are not the residential
    # tenancy statutes above. Scope every candidate route, including viewed
    # laws, but preserve an unqualified overview's explicitly regional
    # sources. Named comparisons keep precisely the named jurisdictions.
    # Verified against Vlaamse Codex 1027051, WALLEX 2018201406 and the
    # Brussels ordinance of 25 April 2019 (NUMAC 2019041090).
    def regional_short_commercial_numacs_for(question)
      return nil unless question.match?(SHORT_COMMERCIAL_SUBJECT_PATTERN)

      allowed = Set.new
      allowed << '2016036108' if question.match?(FLANDERS_REGION_PATTERN)
      allowed << '2018201406' if question.match?(WALLONIA_REGION_PATTERN)
      allowed << '2019041090' if question.match?(BRUSSELS_REGION_PATTERN)
      allowed.presence
    end

    def regional_short_commercial_candidates(question)
      return [] unless question.match?(SHORT_COMMERCIAL_SUBJECT_PATTERN)
      return [] if question.match?(RegionalSearch::UNSUPPORTED_GERMAN_COMMUNITY_PATTERN)

      allowed = regional_short_commercial_numacs_for(question)
      labels = REGIONAL_SHORT_COMMERCIAL_LABELS.fetch(@language, REGIONAL_SHORT_COMMERCIAL_LABELS.fetch('nl'))
      REGIONAL_SHORT_COMMERCIAL_TARGETS.filter_map do |numac, number|
        next if allowed && !allowed.include?(numac)

        # This mixed-purpose Walloon decree also establishes its own substantive
        # short-lease regime. Its French scope article is literally Art.1er.
        # Keep that exception local: citation repair must not globally alias
        # ordinal article numbers or accept arbitrary amending acts.
        walloon_scope = numac == '2018201406' && number == '1'
        requested_number = walloon_scope && @language_id == 2 ? '1er' : number
        # Fetch one law at a time: citation repair intentionally deduplicates
        # a requested article number across laws, while Art. 2 here belongs
        # to two independent regional regimes and both must remain visible.
        article = fetch_articles_by_number(numacs: [numac], article_numbers: [requested_number], limit: 1).first
        next if article.nil? || article[:numac] != numac || article[:language_id] != @language_id
        next unless article_number_key_from_title(article[:article_title]) == normalized_article_key(requested_number)
        next if article[:article_text].blank? || article[:is_abolished]
        next if article[:is_modification] && !walloon_scope

        article.merge(
          law_title: "#{labels.fetch(numac)}: #{article[:law_title]}",
          regional_candidate: true, pinned: true, similarity: 0.85
        )
      end
    end

    # The verified residential lease provisions of every topic the question
    # raises (REGIONAL_HOUSING_TOPIC_TARGETS), for all three regions; a named
    # region only comes first. Within the topics, each region's first provision
    # precedes the second ones. Text comes from Article, fetched one law at a
    # time; a missing, other-language, repealed or amending row fails closed
    # rather than standing in for the provision.
    def regional_housing_topic_candidates(question)
      return [] if question.match?(RegionalSearch::UNSUPPORTED_GERMAN_COMMUNITY_PATTERN)

      topics = REGIONAL_HOUSING_TOPIC_TARGETS.select { |kind, _targets| self.class.housing_topic?(question, kind) }
      return [] if topics.empty?
      # Another regime (student, social, commercial, agricultural) or object
      # (car, machine, parking) keeps every region through the regional lane
      # and the prompt, but never with these private-rental provisions.
      return [] unless self.class.rental_regime(question) == :residential

      named = Set.new
      named.merge(%w[2018015087 2022033702 2020A43545]) if question.match?(FLANDERS_REGION_PATTERN)
      named << '2013A31614' if question.match?(BRUSSELS_REGION_PATTERN)
      named << '2018201408' if question.match?(WALLONIA_REGION_PATTERN)
      ordered = topics.each_with_index.flat_map do |(_pattern, targets), topic|
        targets.each_with_index.map do |target, index|
          [target, [named.include?(target.first) ? 0 : 1, index / 3, topic, index]]
        end
      end
      labels = REGIONAL_HOUSING_LABELS.fetch(@language, REGIONAL_HOUSING_LABELS.fetch('nl'))
      ordered.sort_by(&:last).map(&:first).uniq.filter_map do |numac, number|
        article = fetch_articles_by_number(numacs: [numac], article_numbers: [number], limit: 1).first
        next if article.nil? || article[:numac] != numac || article[:language_id] != @language_id
        next unless article_number_key_from_title(article[:article_title]) == normalized_article_key(number)
        next if article[:article_text].blank? || article[:is_abolished] || article[:is_modification]

        article.merge(
          law_title: "#{labels.fetch(numac)}: #{article[:law_title]}",
          regional_candidate: true, pinned: true, similarity: 0.85, governing_group: true
        )
      end
    end

    # The general-noise governing group (GeneralNoiseScope.targets), each row
    # under its scope label. Fetched one law at a time like the housing
    # provisions; a missing, other-language, repealed or amending row fails
    # closed rather than standing in for the provision.
    def general_noise_candidates(question)
      return [] if question.match?(RegionalSearch::UNSUPPORTED_GERMAN_COMMUNITY_PATTERN)

      GeneralNoiseScope.targets(question, @language_id, selected_law: @selected_law_numac).filter_map do |numac, number, label|
        labelled_group_row(numac, number, label)
      end
    end

    # The three regional versions of the traffic code's speed article for a
    # road speed question (RoadSpeedSources), each under its region's name.
    # Live v1.1.70 lost the Brussels version (30 km/h) to ordinary ranking
    # (Sol 2026-11-19 07:43:14Z); fetched by exact title like the noise group.
    def road_speed_candidates(question)
      RoadSpeedSources.targets(question, @language_id).filter_map do |numac, number, label|
        labelled_group_row(numac, number, label)
      end
    end

    # One governing-group row by its exact title in the search language, under
    # its label. A missing, other-language, repealed or amending row fails
    # closed rather than standing in for the provision.
    def labelled_group_row(numac, number, label)
      article = fetch_articles_by_number(numacs: [numac], article_numbers: [number], limit: 1).first
      return if article.nil? || article[:numac] != numac || article[:language_id] != @language_id
      return unless article_number_key_from_title(article[:article_title]) == normalized_article_key(number)
      return if article[:article_text].blank? || article[:is_abolished] || article[:is_modification]

      article.merge(
        law_title: "#{label}: #{article[:law_title]}",
        regional_candidate: true, pinned: true, similarity: 0.85, governing_group: true
      )
    end

    def employment_context_question?(question)
      question.match?(/\b(?:arbeidsovereenkomst|arbeidscontract|werknemer|werkgever|tewerkstelling|job|ontslag|contrat\s+de\s+travail|travailleur|employeur|licenciement|employment\s+contract|employee|employer|dismissal)\b/i)
    end

    def regional_planning_numacs_for(question)
      return nil unless question.match?(REGIONAL_PLANNING_SUBJECT_PATTERN)

      question.match?(FLANDERS_REGION_PATTERN) ? FLANDERS_PLANNING_NUMACS : Set.new
    end

    def inject_core_law_articles(numacs, question_lower)
      keywords = meaningful_query_words(question_lower)
      stop_roots = %w[belg belgi straf recht wetbo]
      roots = keywords.select { |w| w.length >= 6 }.map { |w| w[0, 5] }
      roots.reject! { |r| stop_roots.include?(r) }
      search_terms = (keywords + roots).uniq

      injected = []
      numacs.each do |numac|
        base_query = Article
                     .select('articles.*, COALESCE(legislation.short_title, legislation.title) as law_title, legislation.date, legislation.is_abolished, contents.preamble')
                     .joins('LEFT JOIN contents ON articles.content_numac = contents.legislation_numac AND articles.language_id = contents.language_id')
                     .joins('LEFT JOIN legislation ON contents.legislation_numac = legislation.numac AND contents.language_id = legislation.language_id')
                     .where(content_numac: numac, language_id: @language_id)

        # Strategy 1: Targeted text search
        targeted_articles = []
        if keywords.any?
          like_conditions = keywords.map { 'article_text LIKE ? OR article_title LIKE ?' }
          like_params = keywords.flat_map { |k| ["%#{k}%", "%#{k}%"] }
          begin
            Timeout.timeout(3) do
              targeted_articles = base_query.where(like_conditions.join(' OR '), *like_params).limit(20).to_a
            end
          rescue Timeout::Error
            Rails.logger.warn("Core law injection: text search timed out for #{numac}")
            targeted_articles = []
          end
        end

        # Strategy 2: Fallback to first N articles
        targeted_articles = base_query.limit(10).to_a if targeted_articles.empty?

        scored = targeted_articles.map do |article|
          text = "#{article.article_title} #{article.article_text}".downcase
          matches = search_terms.count { |term| text.include?(term) }
          base_similarity = matches.positive? ? 0.82 : 0.70

          {
            id: article.id,
            numac: article.content_numac,
            law_title: article.law_title || lookup_law_title(article.content_numac, article.language_id) || "Wetgeving #{article.content_numac}",
            article_title: article.article_title,
            article_text: article.article_text,
            article_variant: article.try(:article_variant),
            language_id: article.language_id,
            similarity: base_similarity + (matches * 0.02),
            injected: true,
            match_count: matches,
            is_abolished: article.try(:is_abolished) == 1,
            preamble: article.try(:preamble)
          }
        end

        injected += scored.sort_by { |a| [-a[:match_count], -a[:similarity]] }.take(3)
      end

      injected
    end

    # ------------------------------------------------------------------
    # HELPERS
    # ------------------------------------------------------------------

    def is_sector_cao?(law_title)
      return false if law_title.blank?

      title_lower = law_title.downcase
      cao_patterns = [
        /paritair comit[eé]/i, /paritair subcomit[eé]/i,
        /collectieve arbeidsovereenkomst/i, /convention collective/i,
        /commission paritaire/i, /sous-commission paritaire/i,
        /pc\s*\d+/i, /cp\s*\d+/i
      ]
      sector_keywords = %w[hardsteengroeven kwartsietgroeven zandsteen warenhuizen groothandelaar
                           voedingsnijverheid bakkerijen textielnijverheid kleding metaal garage carrosserie
                           bouw hout meubel haven scheepvaart luchtvaart hotels horeca toerisme]

      return true if cao_patterns.any? { |p| title_lower.match?(p) }
      return true if (title_lower.include?('overeenkomst') || title_lower.include?('convention')) && sector_keywords.any? { |k| title_lower.include?(k) }

      false
    end

    def is_fisconet_source?(numac, law_title)
      return true if numac.to_s.start_with?('fisconet')

      title = law_title.to_s.downcase
      # Explicit tax law titles (NOT the broad W.Reg. which also covers griffierechten)
      return true if title =~ /\b(fiscaal|btw|belasting|accijns|tva|impôt|taxe)\b/i
      # Specific tax codes within W.Reg. – only if title mentions tax-specific sections
      return true if title =~ /\b(successierecht|schenkbelasting|erfbelasting)\b/i

      false
    end

    def extract_topic_keywords(question)
      topic_map = {
        'ontslag' => %w[arbeid ontslag werk], 'opzeg' => %w[arbeid ontslag opzeg],
        'vakantie' => %w[vakantie arbeid werk verlof], 'huur' => %w[huur woning woon verhuur],
        'belasting' => %w[belasting fiscaal btw inkomsten], 'echtscheiding' => %w[echtscheiding huwelijk burgerlijk],
        'btw' => %w[belasting btw toegevoegde omzet], 'tva' => ['taxe', 'valeur ajoutée', 'impôt'],
        'erfenis' => %w[erfenis successie nalatenschap burgerlijk], 'vennootschap' => %w[vennootschap onderneming economisch],
        'straf' => %w[straf boete sanctie verkeer], 'rijbewijs' => %w[verkeer rijbewijs wegverkeer],
        'werkloosheid' => %w[werkloosheid uitkering sociale], 'pensioen' => %w[pensioen sociale zekerheid],
        'kinderbijslag' => %w[kind gezin groeipakket], 'garantie' => %w[consument garantie economisch]
      }

      keywords = []
      topic_map.each { |topic, title_keywords| keywords.concat(title_keywords) if question.include?(topic) }
      keywords.concat(meaningful_query_words(question).select { |word| word.length >= 5 })
      keywords.uniq
    end

    def extract_relevant_window(full_text, _article_title, window_size: 3000)
      return full_text if full_text.length <= window_size

      data_patterns = [
        /\d+[°º]\s/, /§\s*\d+/,
        /\b\d+\s*(dagen|jours|days|Tage|weken|semaines|weeks|Wochen|maanden|mois|months|Monate|jaar|ans|years|Jahre|euro|EUR|%)\b/i,
        /\b(bedraagt|égale?|equals?|beträgt|maximum|minimum|ten\s+minste|au\s+moins|at\s+least|mindestens)\b/i
      ]

      best_start = nil
      data_patterns.each do |pattern|
        match = full_text.match(pattern)
        if match
          pos = match.begin(0)
          best_start = pos if best_start.nil? || pos < best_start
        end
      end

      if best_start && best_start > 500
        start_pos = [best_start - 300, 0].max
        newline_pos = full_text.rindex("\n", start_pos + 50)
        start_pos = newline_pos + 1 if newline_pos && newline_pos >= start_pos - 100
        return full_text[start_pos, window_size]
      end

      full_text[0, window_size]
    end

    def build_regional_warnings(q)
      parts = []

      if q.include?('registratierecht')
        parts << "REGISTRATIERECHTEN (regionaal!):\nTarieven verschillen per gewest (Vlaanderen, Wallonie, Brussel). " \
                 'Vermeld het toepasselijke gewest en gebruik de tarieven uit de bronnen hieronder.'
      end

      if q.include?('kinderbijslag') || q.include?('groeipakket')
        parts << "KINDERBIJSLAG/GROEIPAKKET (regionaal!):\nBedragen verschillen per gewest. " \
                 'Vlaanderen: "Groeipakket", Wallonie: allocations familiales, Brussel: eigen regeling. ' \
                 'Gebruik de bedragen uit de bronnen hieronder.'
      end

      if q.include?('huur') || q.include?('woninghuur')
        parts << "HUURRECHT (regionaal!):\nVermeld welke gewestelijke regeling van toepassing is " \
                 '(Vlaams Woninghuurdecreet 2018, Brusselse Huisvestingscode, of Waalse Woninghuurwet).'
      end

      if q.include?('erfbelasting') || q.include?('successie')
        parts << "ERFBELASTING/SUCCESSIERECHTEN (regionaal!):\nTarieven en vrijstellingen verschillen per gewest. " \
                 'Vermeld welk gewest van toepassing is en gebruik de tarieven uit de bronnen.'
      end

      if q.include?('onroerende voorheffing')
        parts << "ONROERENDE VOORHEFFING (regionaal!):\nFederale basispercentage KI, " \
                 'maar opcentiemen zijn regionaal en gemeentelijk verschillend. Vermeld het toepasselijke gewest.'
      end

      if q.include?('premie') || q.include?('renovatie') || q.include?('vergunning')
        parts << "PREMIES/VERGUNNINGEN (regionaal!):\nVoorwaarden en bedragen zijn gewestelijk bepaald. " \
                 'Vermeld het toepasselijke gewest.'
      end

      parts
    end

    # The legal term map is huge - extracted to its own method for readability
    def build_legal_term_map
      {
        /vakantiedagen|jaarlijks.*vakantie/i => ['vakantiedagen', 'jaarlijkse vakantie', 'wettelijke vakantie', 'verlof'],
        'ontslag' => %w[ontslag opzeg beëindiging ontslaan opzegtermijn opzegvergoeding],
        'zelfstandig' => %w[zelfstandig zelfstandige freelance independent schijnzelfstandigheid],
        'deeltijd' => %w[deeltijd deeltijds part-time parttime],
        'proef' => ['proef', 'proeftijd', 'proefperiode', 'trial period', 'testperiode'],
        'concurrentie' => %w[concurrentiebeding niet-concurrentiebeding concurrentie non-compete],
        'arbeider' => ['arbeider', 'arbeiders', 'blue collar', 'handarbeider'],
        'bediende' => ['bediende', 'bedienden', 'white collar', 'kantoorwerk'],
        'loon' => %w[loon salaris verloning minimumloon bezoldiging],
        'overuren' => ['overuren', 'meeruren', 'extra uren', 'overtime'],
        PARALLEL_EMPLOYMENT_PATTERN => ['parallelle arbeid', 'andere werkgever', 'gehele beroepsactiviteit', 'nevenactiviteit', 'bijberoep', 'exclusiviteitsbeding', 'transparante en voorspelbare arbeidsvoorwaarden', 'parallel employment', 'other employer', 'another employer', 'side job', 'professional activity', 'activité professionnelle parallèle', 'activité accessoire', 'autre employeur', 'Nebenbeschäftigung', 'Nebentätigkeit', 'parallele Beschäftigung'],
        EMPLOYMENT_OFFER_REVIEW_PATTERN => ['employment contract', 'job offer', 'employment offer', 'full-time job', 'offer letter', 'compensation package', 'employment terms', 'arbeidsovereenkomst', 'contrat de travail', 'Arbeitsvertrag'],
        /arbeidsovereenkomst|arbeidscontract|werkcontract/i => %w[arbeidsovereenkomst arbeidscontract dienstverband tewerkstelling],
        /deeltijds.*werk|parttime/i => ['deeltijds', 'part-time', 'gedeeltelijke arbeid', 'halftijds'],
        /overuren|over.*uren|meeruren/i => ['overuren', 'meeruren', 'aanvullende prestaties', 'extra uren'],
        /ontslag|afdanking/i => %w[ontslag afdanking beëindiging arbeidsbeëindiging],
        /dringende.*reden|dringend.*ontslag/i => ['dringende reden', 'dringend ontslag', 'onmiddellijke beëindiging'],
        /zelfstandige|ondernemer/i => ['zelfstandige', 'zelfstandig ondernemer', 'vrij beroep'],
        /sociale.*bijdrage|rsz/i => ['sociale bijdragen', 'RSZ', 'socialezekerheidsbijdrage'],
        /werkloosheid|werkloosheidsuitkering/i => %w[werkloosheid werkloosheidsuitkering werkloosheidsvergoeding],
        /minimumloon|minimum.*loon/i => ['minimumloon', 'minimum loon', 'gewaarborgd loon'],
        /loon|salaris|bezoldiging/i => %w[loon salaris bezoldiging wedde],
        /eindejaar.*premie|13.*maand/i => ['eindejaarspremie', '13de maand', 'dertiende maand'],
        /ziekteverlof|ziek/i => %w[ziekteverlof ziekte arbeidsongeschiktheid],
        /zwangerschapsverlof|moederschaps/i => %w[zwangerschapsverlof moederschapsverlof bevallingsrust],
        /vaderschapsverlof|vaderschaps/i => ['vaderschapsverlof', 'geboorteverlof', 'verlof geboorte'],
        /congé.*paternel|congé.*paternité|paternité/i => ['congé de paternité', 'congé paternel', 'congé de naissance'],
        /paternity.*leave|paternity/i => ['paternity leave', 'birth leave', 'paternal leave'],
        /vaterschaftsurlaub|vaterschaft/i => %w[vaterschaftsurlaub geburtsurlaub väterurlaub],
        /congé.*maternité|maternité/i => ['congé de maternité', 'congé maternité', 'repos de maternité'],
        /maternity.*leave|maternity/i => ['maternity leave', 'maternal leave', 'pregnancy leave'],
        /mutterschaftsurlaub|mutterschaft/i => %w[mutterschaftsurlaub mutterschutz schwangerschaftsurlaub],
        /durée.*travail|temps.*travail|heures.*travail/i => ['durée du travail', 'temps de travail', 'heures de travail', 'semaine de travail'],
        /working.*hours|work.*hours|maximum.*hours/i => ['working hours', 'work hours', 'maximum hours', 'working time'],
        /arbeitszeit|arbeitsstunden|wochenarbeitszeit/i => %w[arbeitszeit arbeitsstunden wochenarbeitszeit höchstarbeitszeit],
        /discriminatie|ongelijke.*behandeling/i => ['discriminatie', 'ongelijke behandeling', 'gelijke behandeling'],
        /pesten|pestgedrag|intimidatie|harassment/i => ['pestgedrag', 'pesten', 'intimidatie', 'psychosociale risicos'],
        /thuiswerk|telewerk|remote/i => %w[thuiswerk telewerk thuiswerken afstandswerk],
        /arbeidsduur|werkuren|arbeidstijd/i => %w[arbeidsduur arbeidstijd werkuren arbeidstijdvermindering],
        /concurrentiebeding|concurrentie/i => %w[concurrentiebeding niet-concurrentiebeding concurrentieclausule],
        /burnout/i => ['burnout', 'overspanning', 'psychische belasting', 'arbeidsongeval'],
        /alcohol.*driv|drink.*driv|blood.*alcohol/i => ['alcoholgrens', 'rijden onder invloed', 'promille', 'alcool au volant', 'taux alcool'],
        /alkohol.*fahr|alkoholgrenze/i => ['alcoholgrens', 'rijden onder invloed', 'promille', 'alcool au volant'],
        /driving.*licen[sc]e|driving.*ban/i => ['rijbewijs', 'rijverbod', 'permis de conduire', 'retrait permis'],
        /führerschein|fahrverbot/i => ['rijbewijs', 'rijverbod', 'permis de conduire', 'retrait permis'],
        /traffic.*(?:fine|offence|violation)/i => ['verkeersboete', 'verkeersovertreding', 'infraction routière', 'amende'],
        /verkehrsstrafe|bußgeld/i => ['verkeersboete', 'verkeersovertreding', 'infraction routière'],
        /marriage.*age|minimum.*marriage/i => ['huwelijksleeftijd', 'huwelijk', 'meerderjarig', 'âge mariage', 'mariage', 'majeur'],
        /mindestalter.*heirat|heiratsalter/i => ['huwelijksleeftijd', 'huwelijk', 'âge mariage', 'mariage'],
        /child.*support|alimony/i => ['onderhoudsgeld', 'alimentatie', 'pension alimentaire', 'obligation alimentaire'],
        /kindesunterhalt|unterhaltspflicht/i => ['onderhoudsgeld', 'alimentatie', 'pension alimentaire'],
        /divorce|separation/i => %w[echtscheiding scheiding divorce séparation],
        # "their role" and "real estate" in a private house-sale question
        # are not inheritance vocabulary. Keep actual heirs/probate and
        # estate-tax/planning terms without expanding those incidental words.
        /\b(?:inheritance|heirs?|probate)\b|(?<!real[\s-])\bestate\s+(?:tax(?:es)?|dut(?:y|ies)|planning|administration|distribution)\b/i => %w[erfenis erfrecht nalatenschap succession héritage héritier],
        /rental.*deposit|security.*deposit/i => ['huurwaarborg', 'waarborg', 'garantie locative', 'caution', 'bail'],
        /mietkaution|kaution.*miete/i => ['huurwaarborg', 'waarborg', 'garantie locative', 'caution'],
        /notice.*period.*(?:tenant|landlord|rent)/i => ['opzegtermijn', 'huur', 'opzeg huur', 'préavis', 'locataire', 'bailleur'],
        /kündigungsfrist.*miet|mieter.*kündigung/i => %w[opzegtermijn huur préavis locataire],
        /annual.*accounts?.*filing/i => ['jaarrekening', 'neerlegging', 'comptes annuels', 'dépôt', 'WVV'],
        /jahresabschluss/i => ['jaarrekening', 'neerlegging', 'comptes annuels', 'dépôt'],
        /general.*(?:meeting|assembly)|shareholder.*meeting/i => ['algemene vergadering', 'aandeelhouder', 'assemblée générale', 'actionnaire'],
        /hauptversammlung/i => ['algemene vergadering', 'assemblée générale', 'actionnaire'],
        /minimum.*capital|share.*capital/i => ['minimumkapitaal', 'kapitaal', 'capital minimum', 'capital social', 'BV', 'NV'],
        /\bvat\b.*(?:rate|percent|standard)/i => ['BTW', 'BTW-tarief', 'TVA', 'taux TVA', 'taxe sur la valeur ajoutée'],
        /mwst.*(?:satz|prozent)/i => ['BTW', 'BTW-tarief', 'TVA', 'taux TVA'],
        /reduced.*vat|vat.*(?:food|renovation)/i => ['verlaagd BTW-tarief', 'BTW', '6%', 'taux réduit TVA', 'TVA'],
        /ermäßigt.*mwst/i => ['verlaagd BTW-tarief', 'BTW', 'taux réduit TVA'],
        /corporate.*tax.*(?:rate|percent)/i => ['vennootschapsbelasting', 'ISOC', 'impôt des sociétés', 'KMO-tarief', 'taux PME'],
        /körperschaftsteuer/i => ['vennootschapsbelasting', 'ISOC', 'impôt des sociétés'],
        /(?:legal|statutory).*(?:guarantee|warranty)/i => ['wettelijke garantie', 'garantie', 'garantie légale', 'consommateur', 'conformiteit'],
        /gesetzliche.*garantie/i => ['wettelijke garantie', 'garantie légale', 'consommateur'],
        /hidden.*defect|latent.*defect/i => ['verborgen gebrek', 'verborgen gebreken', 'vice caché', 'vices cachés'],
        /versteckte.*mängel/i => ['verborgen gebrek', 'vice caché', 'vices cachés'],
        /withdrawal.*(?:right|period)|cooling.*off/i => ['herroepingsrecht', 'bedenktijd', 'droit de rétractation', 'délai de réflexion'],
        /widerrufsrecht|widerrufsfrist/i => ['herroepingsrecht', 'bedenktijd', 'droit de rétractation'],
        /public.*holiday|bank.*holiday/i => ['feestdag', 'feestdagen', 'wettelijke feestdag', 'jour férié', 'jours fériés'],
        /feiertag/i => ['feestdag', 'feestdagen', 'jour férié', 'jours fériés'],
        /(?:minimum|gross).*(?:wage|salary)/i => ['minimumloon', 'GGMMI', 'salaire minimum', 'RMMMG'],
        /mindestlohn/i => ['minimumloon', 'GGMMI', 'salaire minimum', 'RMMMG'],
        /bereavement.*leave|compassionate.*leave/i => ['rouwverlof', 'klein verlet', 'overlijden', 'congé de deuil', 'décès'],
        /trauerurlaub/i => ['rouwverlof', 'klein verlet', 'congé de deuil'],
        /diefstal|stelen|gestolen/i => %w[diefstal ontvreemding wegnemen heling roof],
        /drugs|drugsbezit|verdovende/i => ['drugs', 'verdovende middelen', 'bezit', 'handel', 'stupéfiants'],
        /geweld|slagen|verwondingen|mishandeling/i => ['slagen', 'verwondingen', 'geweld', 'opzettelijk', 'lichamelijke integriteit'],
        /fraude|oplichting|bedrog/i => %w[fraude oplichting valsheid bedrog misleiding],
        /moord|doodslag/i => ['moord', 'doodslag', 'opzettelijke doding', 'levensberoving'],
        /verkrachting|aanranding/i => ['verkrachting', 'aanranding', 'eerbaarheid', 'seksueel geweld'],
        /stalking|belaging/i => %w[belaging stalking hinderlijk lastigvallen],
        /inbraak|braak/i => ['inbraak', 'braak', 'diefstal met braak', 'inklimming'],
        /vol.*qualifié|cambriolage/i => ['vol', 'vol qualifié', 'effraction', 'cambriolage', 'diefstal'],
        /coups.*blessures|violence/i => %w[coups blessures violence slagen verwondingen],
        /stupéfiants|drogue|détention.*drogue/i => ['stupéfiants', 'drogue', 'détention', 'drugs', 'verdovende middelen'],
        /meurtre|homicide/i => %w[meurtre homicide moord doodslag],
        /escroquerie|fraude/i => %w[escroquerie fraude oplichting tromperie],
        /huurwaarborg|waarborg/i => %w[huurwaarborg waarborg borgsom garantie teruggave],
        /opzeg.*huur|huur.*opzeg/i => ['opzegtermijn', 'opzeg', 'huurovereenkomst', 'beëindiging huur'],
        /renovatie|verbouwing/i => %w[renovatie verbouwing herstellingswerken onderhoud],

        # Colloquial / branded scheme names → the formal statutory vocabulary
        # the corpus is actually indexed on (added 2026-07-15 after the 3k
        # coverage run showed these named schemes hedged despite being in the
        # legislation, just under formal names the question never uses).
        /\bwco\b|continu[iï]teit.*ondernem|gerechtelijke.*reorganisatie/i =>
          ['continuïteit ondernemingen', 'gerechtelijke reorganisatie', 'insolventie', 'Boek XX economisch recht'],
        /flexi.?job/i => ['flexi-job', 'flexijob', 'gelegenheidsarbeid', 'bijkomende tewerkstelling'],
        /plus.?minus.?conto/i => ['plus-minus conto', 'arbeidsduur op jaarbasis', 'arbeidstijdregeling'],
        /niet.?recurrente.*bonus|cao.?90/i => ['niet-recurrente resultaatsgebonden voordelen', 'loonbonus', 'cao 90'],
        /bonus.?malus/i => ['bonus-malus', 'premiegraad', 'verzekering burgerlijke aansprakelijkheid motorrijtuigen'],
        /renault.?procedure|wet.?renault/i => ['collectief ontslag', 'informatie en raadpleging', 'sluiting onderneming'],
        /kaasroute/i => ['registratierecht schenking', 'buitenlandse schenkingsakte', 'notariële schenking'],
        /rijbewijs.*proef|voorlopig.*rijbewijs/i => ['rijbewijs op proef', 'proefperiode rijbewijs', 'terugkommoment'],
        /enkelband|elektronisch.*toezicht/i => ['elektronisch toezicht', 'enkelband', 'strafuitvoering'],
        /probatie/i => ['probatie', 'probatieuitstel', 'opschorting met voorwaarden'],
        /\bipt\b|individuele.*pensioentoezegging/i => ['individuele pensioentoezegging', 'aanvullend pensioen', 'tweede pensioenpijler'],
        /groepsverzekering/i => ['groepsverzekering', 'aanvullend pensioen', 'pensioentoezegging'],
        /single.?permit|gecombineerde.*vergunning/i => ['gecombineerde vergunning', 'single permit', 'verblijf en arbeid'],
        /schengen.?visum|kort.*verblijf.*visum/i => ['visum kort verblijf', 'Schengenvisum', 'visumcode'],
        /inreisverbod/i => ['inreisverbod', 'terugkeerbesluit', 'verwijdering vreemdeling'],
        /epc|energieprestatie/i => ['energieprestatiecertificaat', 'EPC', 'energieprestatie gebouwen'],
        /bindend.*studieadvies|\bbsa\b/i => ['bindend studieadvies', 'studievoortgang', 'inschrijving hoger onderwijs'],
        /reservefonds|\bvme\b|mede.?eigendom/i => ['reservefonds', 'vereniging van mede-eigenaars', 'gedwongen mede-eigendom'],
        /informed.?consent|geïnformeerde.?toestemming/i => ['geïnformeerde toestemming', 'patiëntenrechten', 'toestemming behandeling'],
        /extralegale.?voordelen|extra.?legaal/i => ['extralegale voordelen', 'voordelen alle aard', 'aanvullende voordelen'],
        /aanrijdingsformulier|europees.*aanrijding/i => ['aanrijdingsformulier', 'aangifte schadegeval', 'verkeersongeval'],
        /wapenvergunning|wapenwit/i => ['wapenvergunning', 'vergunning wapen', 'wapenwet'],
        /phishing|internetfraude/i => ['phishing', 'informaticabedrog', 'oplichting', 'computercriminaliteit'],
        /bemiddeling|mediation/i => ['bemiddeling', 'mediation', 'minnelijke schikking', 'alternatieve geschillenbeslechting'],
        /incasso|onbetaalde.*factuur|invordering/i => ['invordering', 'onbetaalde schuld', 'IOS-procedure', 'betalingsachterstand']
      }
    end
  end
end
