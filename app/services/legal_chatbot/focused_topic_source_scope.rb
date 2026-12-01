# frozen_string_literal: true

module LegalChatbot
  # Three built-in questions (Sol 2026-11-18 21:35:34Z, live v1.1.65) missed
  # the instrument that answers them, and their source cards filled with
  # unrelated rows:
  #
  # - "Kan ik een GAS-boete aanvechten?" had no GAS law; the cards were
  #   social-penalty, posting, energy and tourism fines.
  # - "Mag ik een foto van internet gebruiken?" had no copyright article; the
  #   answer leaned on the immigration tribunal's hearing rules.
  # - "Mag mijn werkgever camera's plaatsen op de werkplek?" had no CAO nr. 68
  #   and showed a Maritime Code card.
  #
  # The answering articles are pinned in LegislationSearch::ARTICLE_PINS. This
  # scope keeps the other cards to the topic's own family of instruments
  # while the question is on that topic. A source the question names by a
  # distinctive word of its title stays. Pinned and NUMAC-named sources are
  # admitted earlier by LegislationSearch.contextual_source_relevant?.
  module FocusedTopicSourceScope
    # French speakers also write "amende SAC".
    GAS_FINE_PATTERN = /#{MunicipalSanctionsSourceScope::MUNICIPAL_FINE_PATTERN}|\b(?:amendes?|sanctions?)\s+SAC\b/iu
    CHALLENGE_PATTERN = /\b(?:aanvecht\p{L}*|aan\s+te\s+vechten|aangevochten|betwist\p{L}*|beroep|bezwaar|verweer|contest\p{L}*|recours|appel|appeal\p{L}*|challeng\p{L}*|dispute\p{L}*|anfecht\p{L}*|Einspruch|Widerspruch|Berufung|Beschwerde)\b/iu
    # Municipal wording only: "sanctionerend ambtenaar" also names the
    # officials of regional regimes (the Walloon Tourism Code, Sol 22:09:03Z).
    GAS_FAMILY_PATTERN = /\b(?:gemeentelijke\s+administratieve\s+sanct\p{L}*|GAS[-\s]?(?:boete|sanctie|wet)\p{L}*|sanctions?\s+administratives?\s+communales?|amendes?\s+administratives?\s+communales?|kommunalen?\s+Verwaltungssanktion\p{L}*)/iu

    IMAGE_PATTERN = /\b(?:foto(?:'s|s)?|afbeelding(?:en)?|plaatjes?|illustratie(?:s)?|images?|photos?|illustrations?|pictures?|Bild(?:er|ern|es)?|Fotos?|Abbildung(?:en)?)\b/iu
    ONLINE_ORIGIN_PATTERN = /(?:\b(?:van|uit|from|off|de|aus|von)\s+|\bd['’]\s*)(?:(?:het|the|dem)\s+|l['’]\s*)?(?:internet|web|google|een\s+website|a\s+website|un\s+site|einer\s+(?:Webseite|Website)|website|instagram|facebook|pinterest|sociale\s+media|social\s+media)\b|
                             \b(?:gevonden|found|trouv[ée]e?s?|gefunden)\s+(?:op|on|sur|im)\s+(?:(?:het|the|le)\s+)?(?:internet|web|google|online)\b|
                             \bonline\s+gevonden\b/iux
    COPYRIGHT_FAMILY_PATTERN = /\b(?:auteursrecht\p{L}*|naburige\s+rechten|droits?\s+d['’]auteur|droits?\s+voisins|Urheberrecht\p{L}*|copyright|werk(?:en)?\s+van\s+letterkunde\s+of\s+kunst|[œo]e?uvres?\s+litt[ée]raires?\s+ou\s+artistiques?|auteur\s+zich\s+niet\s+verzetten|auteur\s+ne\s+peut\s+interdire|portret\p{L}*|portraits?|Bildnis\p{L}*)/iu

    # "Wanneer mag mijn foto of afbeelding gebruikt worden?" (Sol 2026-11-20
    # 04:12:53Z, #2450) showed scratch-card lottery decrees, whose tickets
    # carry an "afbeelding", and an immigration badge. Using a picture of a
    # person is the portrait right (WER Art. XI.174, pinned): the question
    # names the right itself ("droit à l'image", "Recht am eigenen Bild") or a
    # picture of a person ("mijn foto", "une photo de moi") with its use.
    PORTRAIT_IMAGE_WORD = "(?:foto(?:'s|s)?|afbeelding(?:en)?|beeltenis(?:sen)?|portret(?:ten)?|photos?|images?|portraits?|Fotos?|Bild(?:er|nis)?|Bildnisse?|pictures?|photographs?)"
    PORTRAIT_USE_PATTERN = /
      (?<![[:alnum:]])(?:portretrecht\p{L}*|recht\s+op\s+(?:de\s+|het\s+|zijn\s+|mijn\s+)?(?:eigen\s+)?(?:afbeelding|beeld|portret|beeltenis)|droit\s+[àa]\s+l['’]\s*image|Recht\s+am\s+eigenen\s+Bild|right\s+to\s+(?:one['’]s|my|your|his|her|their)\s+(?:own\s+)?image|image\s+rights?)(?![[:alnum:]])
      |
      \A
      (?=.*(?:
          (?<![[:alnum:]])(?:mijn|zijn|haar|onze|iemands|ma|mon|mes|sa|son|ses|notre|nos|mein[emnrs]?|sein[emnrs]?|ihr[emnrs]?|my|his|her|our|their|someone['’]s)\s+(?:eigen\s+|own\s+|propres?\s+|eigen[emnrs]?\s+)?#{PORTRAIT_IMAGE_WORD}(?![[:alnum:]])
        |
          (?<![[:alnum:]])#{PORTRAIT_IMAGE_WORD}\s+(?:van|de|d['’]|von|of)\s+(?:mij|mezelf|iemand|een\s+persoon|personen|mijn\s+\p{L}+|moi|quelqu['’]un|une\s+personne|mon\s+\p{L}+|ma\s+\p{L}+|mir|mich|jemand\p{L}*|einer\s+Person|meine[mnrs]?\s+\p{L}+|me|myself|someone|a\s+person|people|my\s+\p{L}+)(?![[:alnum:]])
      ))
      (?=.*(?<![[:alnum:]])(?:gebruik\p{L}*|publice\p{L}*|gepubliceerd|verspreid\p{L}*|online|delen|deelt|gedeeld|posten|gepost|plaatsen|geplaatst|zetten|gezet|toestemming|utilis\p{L}*|publi\p{L}*|diffus\p{L}*|partag\p{L}*|poster|consentement|autoris\p{L}*|verwend\p{L}*|ver[öo]ffentlich\p{L}*|teilen|geteilt|Einwilligung|use[ds]?|using|publish\p{L}*|share[ds]?|sharing|post(?:ed|ing)?|consent)(?![[:alnum:]]))
      .*\z
    /imxu

    # A quarter or custom work alone also matches tax, employment and training legislation.
    FLEXI_QUARTER = /\A(?=.*\bflexi[-\s]?job\p{L}*)(?=.*(?:\b(?:kwartaal|trimestre|quarter|Quartal)\s+["“«']?T\b|\bT\s*[-−]\s*3\b))/imu
    # Sol 2026-11-30 15:41:26Z (replay turn 3, "En als ik gepensioneerd ben?"): Art. 4 § 3 of the flexi-job law exempts
    # a pensioner "als bedoeld in artikel 3, 7°", and the answer said it lacked that definition (Art. 3, 7°: a person
    # drawing a pension, the transition benefit excluded). A flexi-job question that names a pensioner gets Art. 3 too.
    FLEXI_PENSIONER = /\A(?=.*\bflexi[-\s]?job\p{L}*)(?=.*(?:\bgepensioneerd\p{L}*|\bpensioen\p{L}*|\bpensionn[ée]\p{L}*|
                       \bretrait[ée]\p{L}*|\bRentner\p{L}*|\bRuhestand|\bpensioner\p{L}*|\bretire[ds]?\b|\bretirees?\b))/imxu
    CUSTOM_GOODS = /\b(?:maatwerk|op\s+maat|gepersonaliseer\p{L}*|sur\s+mesure|personnalis[ée]\p{L}*|custom[-\s]made|made[-\s]to[-\s]order|personalized|personalised|Ma[ßs]anfertigung\p{L}*)\b/iu
    DISTANCE_SALE = /\b(?:webshop\p{L}*|webwinkel\p{L}*|online\s+(?:aankoop|aankopen|gekocht|bestel\p{L}*|purchase\p{L}*|shop\p{L}*)|(?:koop|aankoop|overeenkomst)\s+op\s+afstand|afstandsovereenkomst\p{L}*|(?:vente|achat|contrat)\s+(?:[àa]\s+distance|en\s+ligne)|distance\s+(?:sale|contract)\p{L}*|Fernabsatz\p{L}*)/iu

    CAMERA_PATTERN = /\b(?:camera\p{L}*|cam[ée]ra\p{L}*|kamera\p{L}*|videobewaking|vid[ée]osurveillance|Video[üu]berwachung\p{L}*)/iu
    WORKPLACE_PATTERN = /\b(?:werkgever\p{L}*|werknemer\p{L}*|werkplek\p{L}*|werkvloer|arbeidsplaats\p{L}*|op\s+(?:het|mijn|zijn|haar)\s+werk|personeel\p{L}*|employeur\p{L}*|travailleur\p{L}*|lieu\s+de\s+travail|au\s+travail|employer\p{L}*|employee\p{L}*|workplace|at\s+work|Arbeitgeber\p{L}*|Arbeitnehmer\p{L}*|Arbeitsplatz\p{L}*|Mitarbeiter\p{L}*)/iu
    CAMERA_FAMILY_PATTERN = /\b(?:camerabewaking|bewakingscamera\p{L}*|videobewaking|cam[ée]ras?\s+de\s+surveillance|surveillance\s+par\s+cam[ée]ras?|vid[ée]osurveillance|Video[üu]berwachung\p{L}*|[ÜU]berwachungskamera\p{L}*|persoonlijke\s+levenssfeer|vie\s+priv[ée]e|Privatsph[äa]re)/iu
    # Camera regimes of their own (ports and the sea, football grounds, the
    # police and civil protection, medical imaging) are not the employer's.
    CAMERA_SPECIALIST_TITLE_PATTERN = /\b(?:scheepvaart\p{L}*|maritie\p{L}*|maritime\p{L}*|Seeschifffahrt\p{L}*|voetbal\p{L}*|football|Fu[ßs]ball\p{L}*|politieambt|politiediensten|fonction\s+de\s+police|services\s+de\s+police|civiele\s+veiligheid|s[ée]curit[ée]\s+civile|gamma[-\s]?cam[ée]ra\p{L}*|scintillation|nucle[aï]\p{L}*|nucl[ée]aire)/iu

    # "Wanneer en hoe moet ik een datalek melden?" also showed an animal
    # by-products card. GDPR Arts. 33 and 34 come from the official EUR-Lex
    # pack (GdprBreachSources); the Belgian cards stay data-protection rules.
    DATA_PROTECTION_FAMILY_PATTERN = /\b(?:persoonsgegevens|gegevensbescherming|bescherming\s+van\s+de\s+persoonlijke\s+levenssfeer|donn[ée]es\s+[àa]\s+caract[èe]re\s+personnel|protection\s+des\s+donn[ée]es|personenbezogen\p{L}*\s+Daten|Datenschutz\p{L}*|personal\s+data|data\s+protection|AVG|GDPR|RGPD|DSGVO)\b/iu
    # A portrait question keeps the copyright family (it carries "portret"),
    # data protection and the right to private life.
    PORTRAIT_FAMILY_PATTERN = Regexp.union(
      COPYRIGHT_FAMILY_PATTERN, DATA_PROTECTION_FAMILY_PATTERN,
      /\b(?:persoonlijke\s+levenssfeer|priv[ée]leven|vie\s+priv[ée]e|Privatsph[äa]re|Privatleben|private\s+life|privacy)\b/iu
    )

    # Guaranteed pay during illness (Sol 2026-11-20 07:32:27Z, #1732): the answers headlined Art. 52's 60% and the
    # cards showed broadcaster and public-staff statutes, whose texts also say "gewaarborgd loon". The question names
    # guaranteed pay, or pay together with illness; a sick child is another subject. The other cards stay in the
    # family read from the law's title: employment contracts, collective agreements and the sickness insurance.
    GUARANTEED_PAY_PATTERN = /
      (?<![[:alnum:]])(?:gewaarborgd\p{L}*\s+(?:week|maand)?loon|salaire\s+garanti|r[ée]mun[ée]ration\s+garantie|garantiert\p{L}*\s+(?:Lohn|Gehalt|Entgelt|Entlohnung)|Lohnfortzahlung\p{L}*|guaranteed\s+(?:pay|salary|wages?|remuneration)|sick\s+pay)(?![[:alnum:]])
      |
      \A
      (?!.*(?<![[:alnum:]])(?:kind\p{L}*|zoon|dochter|enfants?|fils|fille|Kind\p{L}*|Sohn|Tochter|child\p{L}*|daughter)(?![[:alnum:]]))
      (?=.*(?<![[:alnum:]])(?:loon|salaris|wedde|salaire|r[ée]mun[ée]ration|Lohn|Gehalt|pay|salary|wages?)(?![[:alnum:]]))
      (?=.*(?<![[:alnum:]])(?:ziek\p{L}*|arbeidsongeschikt\p{L}*|maladie|malade|incapacit[ée]\p{L}*|krank\p{L}*|arbeitsunf[äa]hig\p{L}*|sick\p{L}*|illness)(?![[:alnum:]]))
      .*\z
    /imxu
    GUARANTEED_PAY_TITLE_FAMILY_PATTERN = /(?:arbeidsovereenkomst\p{L}*|contrats?\s+de\s+travail|Arbeitsvertr[äa]g\p{L}*|employment\s+contracts?|conventions?\s+collectives?\s+de\s+travail|kollektive\p{L}*\s+Arbeitsabkommen|geneeskundige\s+verzorging\s+en\s+uitkeringen|soins\s+de\s+sant[ée]\s+et\s+(?:d['’]\s*)?indemnit[ée]s|ziekte-\s*en\s+invaliditeitsverzekering|assurance\s+maladie-invalidit[ée]|Kranken-\s*und\s+Invalidit[äa]tsversicherung)/iu

    # "Wat is de maximumsnelheid in de bebouwde kom?" (Sol 2026-11-18
    # 21:35:34Z) led with one national 50 km/h beside the regional Art. 11
    # cards of the Wegcode (Brussels 30) and showed the Brussels-Scheldt
    # canal's shipping regulation, whose Art. 9 slows vessels "bij de
    # doorvaart van de bebouwde kommen". A road speed question is a regional
    # subject (RegionalSearch.regional_subject_question?, all regions in the
    # prompt); its other cards stay road-traffic law. Vessels, trains,
    # aircraft and an internet connection's speed are not road speed.
    SPEED_LIMIT_PATTERN = /\b(?:maximum\s*snelheid\p{L}*|maximale\s+snelheid|toegelaten\s+snelheid|snelheidsbeperking\p{L}*|snelheidslimiet\p{L}*|snelheidsgrens\p{L}*|hoe\s+snel\s+mag\s+(?:ik|je|men|u)|vitesses?\s+maximales?|limitations?\s+de\s+vitesse|limites?\s+de\s+vitesse|vitesses?\s+autoris[ée]es?|H[öo]chstgeschwindigkeit\p{L}*|Tempolimit\p{L}*|Geschwindigkeitsbegrenzung\p{L}*|zul[äa]ssige\s+Geschwindigkeit|speed\s+limits?|maximum\s+speed)/iu
    NON_ROAD_PATTERN = /\b(?:vaartuig\p{L}*|schip|schepen|boot|boten|kanaal|kanalen|waterweg\p{L}*|scheepvaart\p{L}*|bateaux?|navires?|canal|canaux|voies?\s+navigables?|Schiff\p{L}*|Boot(?:e|en)?|Kanal|Wasserstra[ßs]e\p{L}*|ships?|boats?|vessels?|waterways?|trein\p{L}*|trains?|Zug|Z[üu]ge|vliegtuig\p{L}*|drones?|avions?|Flugzeug\p{L}*|aircraft|internet\p{L}*|verbinding\p{L}*|breedband\p{L}*|download\p{L}*|upload\p{L}*|wifi|wi-fi|Mbps|Mbit\p{L}*|connexion|d[ée]bit|Verbindung\p{L}*|Breitband\p{L}*|broadband|bandwidth|computer\p{L}*|processor\p{L}*)\b/iu
    ROAD_TRAFFIC_FAMILY_PATTERN = /\b(?:wegverkeer\p{L}*|verkeersreglement\p{L}*|wegcode|verkeersveiligheid|verkeersbord\p{L}*|snelheidsbeperking\p{L}*|circulation\s+routi[èe]re|code\s+de\s+la\s+route|police\s+de\s+la\s+circulation|s[ée]curit[ée]\s+routi[èe]re|limitations?\s+de\s+vitesse|Stra[ßs]enverkehr\p{L}*|Geschwindigkeitsbegrenzung\p{L}*|road\s+traffic|speed\s+limits?)/iu
    SHIPPING_TITLE_PATTERN = /\b(?:scheepvaart\p{L}*|navigation|Schifffahrt\p{L}*|shipping)\b/iu

    # "Hoe is het recht op onderwijs gewaarborgd in België?" showed advocates'
    # ethics cards (Sol 2026-11-19 07:20:42Z): the Codex Deontologie's
    # continuing-education articles say "hoger onderwijs" in their text. The
    # education family is therefore read from the law's title only: the
    # Constitution, education law, and human rights and children's rights
    # treaties (Protocol 1 Art. 2 of the ECHR).
    EDUCATION_TITLE_FAMILY_PATTERN = /\b(?:grondwet|constitution|Verfassung|\p{L}*onderwijs\p{L}*|enseignement\p{L}*|Unterricht\p{L}*|education|[ée]ducation|\p{L}*school\p{L}*|[ée]coles?|\p{L}*Schul\p{L}*|leerplicht\p{L}*|scolaire\p{L}*|Bildung\p{L}*|universit\p{L}*|rechten\s+van\s+de\s+mens|droits\s+de\s+l['’]\s*homme|Menschenrechte\p{L}*|human\s+rights|rechten\s+van\s+het\s+kind|droits\s+de\s+l['’]\s*enfant|Rechte\s+des\s+Kindes|rights\s+of\s+the\s+child|economische,\s+sociale\s+en\s+culturele\s+rechten|droits\s+[ée]conomiques,\s+sociaux\s+et\s+culturels)\b/iu
    # "Onschendbaarheid woning?" quoted Constitution Art. 15 but also showed
    # swine brucellosis, African swine fever and the estate agents' code of
    # ethics (Sol 2026-11-19 10:16:45Z, live 1.1.71): each of those articles
    # lets an inspector or an agent enter "behoudens de onschendbaarheid van de
    # woning". The family is read from the law's title only: the Constitution
    # and human rights treaties, criminal law and procedure with the search
    # laws, the police function, and diplomatic and consular premises.
    HOME_TITLE_FAMILY_PATTERN = /\b(?:grondwet|constitution|Verfassung|rechten\s+van\s+de\s+mens|droits\s+de\s+l['’]\s*homme|Menschenrechte\p{L}*|human\s+rights|burgerrechten\s+en\s+politieke\s+rechten|droits\s+civils\s+et\s+politiques|strafwetboek|code\s+p[ée]nal|Strafgesetzbuch|criminal\s+code|strafvordering|instruction\s+criminelle|proc[ée]dure\s+p[ée]nale|Strafprozess\p{L}*|criminal\s+procedure|huiszoeking\p{L}*|opsporing\p{L}*\s+ten\s+huize|visites?\s+domiciliaires?|perquisitions?|Hausdurchsuchung\p{L}*|politieambt|fonction\s+de\s+police|Polizeiamt|diplomati\p{L}*|consul\p{L}*|Konsular\p{L}*)\b/iu
    # "Wat is een privacyverklaring?" (Sol 2026-11-23 09:24:52Z, #1591) showed art. 6.32 of the decree implementing the
    # Flemish Housing Code (in its Book 6, social rental: the landlord hands the tenant a privacy statement) and art. 5
    # of the Coronalert cooperation agreement (the app's privacy statement is published), beside the GDPR. A privacy
    # notice is GDPR arts. 12 to 14 (EuTopicIntent :privacy_notice); its Belgian cards stay data-protection law, read
    # from the law's title, and a law of another subject stays when the question raises that subject: renting for the
    # housing decree, the app or the pandemic for the cooperation agreement.
    PRIVACY_NOTICE_SUBJECTS = [
      [/(?<![[:alnum:]])(?:wonen|woning\p{L}*|huur\p{L}*|logement\p{L}*|bail\p{L}*|wohn\p{L}*|miet\p{L}*|housing|tenan\p{L}*)(?![[:alnum:]])/iu,
       /(?<![[:alnum:]])(?:huur\p{L}*|verhuur\p{L}*|woning\p{L}*|wonen|bail\p{L}*|bailleu\p{L}*|locataire\p{L}*|logement\p{L}*|miet\p{L}*|
          vermiet\p{L}*|wohnung\p{L}*|rent|rental|rented|renting|tenant\p{L}*|landlord\p{L}*|housing)(?![[:alnum:]])/iux],
      [/(?<![[:alnum:]])(?:contactopsporing\p{L}*|tra[çc]age|kontaktverfolgung\p{L}*|contact\s+tracing)(?![[:alnum:]])/iu,
       /(?<![[:alnum:]])(?:corona\p{L}*|covid\p{L}*|contactopsporing\p{L}*|tra[çc]age|kontaktverfolgung\p{L}*|contact\s*tracing|tracing)(?![[:alnum:]])/iu]
    ].freeze

    # Topics whose family is read from the law's title alone.
    # Sol 2026-11-26 08:49:45Z (#2548, live 1.1.109): beside art. 38 of the law of 29 June 1981 the cards held an annual
    # holidays decree (1967033001), a 1968 wage subsidy for disabled workers (1968012301), a pension decree (1962040401) and
    # the 2014 competitiveness pact law (2014203009), "tangential candidates where support for the generic rate is already
    # complete". Under a question on a contribution rate (LegislationSearch::SOCIAL_CONTRIBUTION_RATE_PATTERN, art. 38
    # pinned) the other cards stay social security law, read from the law's title: the social security acts, the RSZ, the
    # work bonus, and the programme and recovery laws and acts of diverse provisions that set or change the contributions.
    SOCIAL_SECURITY_TITLE_FAMILY_PATTERN = /(?<![[:alnum:]])(?:sociale\s+zekerheid|maatschappelijke\s+zekerheid|s[ée]curit[ée]\s+sociale|
                                            soziale\p{L}*\s+sicherheit|social\s+security|\p{L}*zekerheidsbijdrage\p{L}*|
                                            bijdragen\s+van\s+sociale\s+zekerheid|cotisations?\s+de\s+s[ée]curit[ée]\s+sociale|
                                            werkbonus|bonus\s+[àa]\s+l['’]\s*emploi|besch[äa]ftigungsbonus|programmawet\p{L}*|
                                            loi-programme|loi\s+programme|programmgesetz\p{L}*|herstelwet\p{L}*|
                                            loi\s+de\s+redressement|diverse\s+bepalingen|dispositions\s+diverses|
                                            verschiedene\s+bestimmungen|rijksdienst\s+voor\s+sociale\s+zekerheid|
                                            office\s+national\s+de\s+s[ée]curit[ée]\s+sociale|(?-i:RSZ|ONSS))(?![[:alnum:]])/iux

    # Sol 2026-11-26 15:54:36Z (#2548 "Hoeveel RSZ werknemer?", live 1.1.111): art. 38 first of three. The other two cards
    # were social security law that does not carry the worker's rate: art. 53 of the law of 25 April 2014 (2014203619)
    # "changes employer rates in art. 38 §3", and art. 1 of the royal decree of 18 December 2002 (2002023088) "concerns a
    # 2002 wage-band reduction with amounts in francs". "Please keep the first source and cover those two negatives in the
    # source-card tests." A question on the worker's contribution alone (a worker word, no employer word) keeps the law of
    # 29 June 1981 itself, read from its own title (an instrument that cites it names it after "wet van 29 juni 1981"), and
    # the work bonus, which lowers the worker's own contribution.
    WORKER_ONLY_PATTERN = /\A(?=.*(?<![[:alnum:]])(?:werknemer\p{L}*|persoonlijke|bediende\p{L}*|arbeider\p{L}*|salari[ée]\p{L}*|
                           salariale\p{L}*|personnelle\p{L}*|travailleur\p{L}*|employee\p{L}*|worker\p{L}*|arbeitnehmer\p{L}*)(?![[:alnum:]]))
                          (?!.*(?<![[:alnum:]])(?:werkgever\p{L}*|patronal\p{L}*|employeur\p{L}*|employer\p{L}*|
                           arbeitgeber\p{L}*)(?![[:alnum:]]))/imxu
    WORKER_CONTRIBUTION_TITLE_FAMILY_PATTERN = /(?<![[:alnum:]])(?:wet\s+houdende\s+de\s+algemene\s+beginselen\s+van\s+de\s+sociale\s+
                                                zekerheid\s+voor\s+werknemers|loi\s+[ée]tablissant\s+les\s+principes\s+g[ée]n[ée]raux\s+
                                                de\s+la\s+s[ée]curit[ée]\s+sociale\s+des\s+travailleurs\s+salari[ée]s|werkbonus|
                                                bonus\s+[àa]\s+l['’]\s*emploi|besch[äa]ftigungsbonus)(?![[:alnum:]])/iux
    # Sol 2026-11-26 15:54:36Z (#2534 "Kan ik ontslagen worden tijdens de proeftijd?", live 1.1.111): after the staff
    # decrees, "Two replacement cards still concern different legal questions": art. 116 of the Social Penal Code
    # (2010A09589), the deferral of an administrative fine, whose probation term is a "proeftijd", and art. 5 of the
    # food-industry agreement of 17 May 1995 (1995051765), no year-end bonus after a dismissal during the trial period.
    # "Please test source relevance for these near-matches along with the previously excluded cards." A question on an
    # employment trial period keeps employment contract law, read from the law's title: the employment contracts and
    # temporary work acts, the agreements of the National Labour Council, the unified status and the dismissal and notice
    # rules. The Social Penal Code and a joint committee's agreement leave, unless the question names them. A question on
    # penal probation, a fine, a driving licence, public staff or a free trial of a subscription is not judged here; the
    # catalogue's 19 questions on a trial period or probation were read on 2026-11-26 ("Hoe werkt probatie bij een
    # veroordeling?", "Permis probatoire ?").
    EMPLOYMENT_TRIAL_PERIOD_PATTERN = /\A(?=.*(?<![[:alnum:]])(?:proeftijd\p{L}*|proefperiode\p{L}*|(?:tijdens|gedurende)\s+(?:de\s+)?proef|
                                       p[ée]riodes?\s+d['’]essai|clauses?\s+d['’]essai|probezeit\p{L}*|probationary\s+periods?|
                                       probation\s+periods?|trial\s+periods?)(?![[:alnum:]]))
                                      (?!.*(?<![[:alnum:]])(?:straf\p{L}*|\p{L}*strafwetboek|veroordel\p{L}*|probatie\p{L}*|
                                       uitstel\p{L}*|opschorting\p{L}*|misdrij\p{L}*|gevangenis\p{L}*|reclassering\p{L}*|
                                       inbreuk\p{L}*|\p{L}*boete\p{L}*|crimin\p{L}*|p[ée]na\p{L}*|sursis|condamn\p{L}*|
                                       infraction\p{L}*|d[ée]lit\p{L}*|amendes?|probatoire\p{L}*|bew[äa]hrung\p{L}*|
                                       straftat\p{L}*|verurteil\p{L}*|geldbu[ßs]e\p{L}*|bu[ßs]geld\p{L}*|convict\p{L}*|
                                       sentenc\p{L}*|(?:re)?offen[cds]\p{L}*|crimes?|parole|rijbewijs\p{L}*|
                                       permis\s+de\s+conduire|f[üu]hrerschein\p{L}*|licen[cs]e\p{L}*|\p{L}*abonnement\p{L}*|
                                       gratis|gratuit\p{L}*|kostenlos\p{L}*|free|subscription\p{L}*|consument\p{L}*|
                                       consommat\p{L}*|verbraucher\p{L}*|consumer\p{L}*|
                                       #{SpecialistSubjectScope::PUBLIC_STAFF_WORDS})(?![[:alnum:]]))/imxu
    EMPLOYMENT_CONTRACT_TITLE_FAMILY_PATTERN = /\A(?!.*(?<![[:alnum:]])(?:paritair\p{L}*|paritaire\p{L}*|parit[äa]tisch\p{L}*)(?![[:alnum:]]))
                                               (?=.*(?<![[:alnum:]])(?:arbeidsovereenkomst\p{L}*|contrats?\s+de\s+travail|
                                               arbeitsvertr[äa]g\p{L}*|employment\s+contracts?|uitzendarbeid|tijdelijke\s+arbeid|
                                               travail\s+int[ée]rimaire|travail\s+temporaire|leiharbeit|zeitarbeit|
                                               nationale\s+arbeidsraad|conseil\s+national\s+du\s+travail|nationaler\s+arbeitsrat|
                                               eenheidsstatuut|statut\s+unique|einheitsstatut\p{L}*|ontslag\p{L}*|licenci\p{L}*|
                                               k[üu]ndigung\p{L}*|dismissal\p{L}*|opzeggingstermijn\p{L}*|
                                               d[ée]lais?\s+de\s+pr[ée]avis)(?![[:alnum:]]))/imxu

    TITLE_TOPICS = { education_right: EDUCATION_TITLE_FAMILY_PATTERN, home_inviolability: HOME_TITLE_FAMILY_PATTERN,
                     guaranteed_pay: GUARANTEED_PAY_TITLE_FAMILY_PATTERN,
                     social_contribution_rate: SOCIAL_SECURITY_TITLE_FAMILY_PATTERN,
                     worker_contribution_rate: WORKER_CONTRIBUTION_TITLE_FAMILY_PATTERN,
                     employment_trial_period: EMPLOYMENT_CONTRACT_TITLE_FAMILY_PATTERN }.freeze

    # Sol 2026-11-24 10:26:43Z (live 1.1.98): under the doorstep deadline question the slot WER art. VII.87 left went
    # to art. 3 of the royal decree of 7 December 2016 on price indication in the hospitality sector (2016011534), which
    # shares only "van buiten" and "verkoopruimte" with it. An off-premises withdrawal question keeps the consumer
    # contract codes, whose own rules decide their articles (book VII and old Civil Code arts. 1701/x in
    # LegislationSearch), the specialist withdrawal regimes (decided there too) and any source on withdrawal or on
    # contracts made away from the business premises; a source the question names by its title stays.
    CONSUMER_CONTRACT_TITLE_PATTERN = /(?<![[:alnum:]])(?:wetboek\s+van\s+economisch\s+recht|code\s+de\s+droit\s+[ée]conomique|
                                       wirtschaftsgesetzbuch|gesetzbuch\s+des\s+wirtschaftsrechts|burgerlijk\s+wetboek|code\s+civil|
                                       zivilgesetzbuch|b[üu]rgerliches\s+gesetzbuch)(?![[:alnum:]])/iux
    # Consumer withdrawal, not the bare verb (Sol 2026-11-24 13:50:41Z: "de vergunning kan worden herroepen" is no
    # withdrawal from a contract): the withdrawal right or period, contracts away from the premises, or the consumer
    # who withdraws in the same sentence.
    WITHDRAWAL_FAMILY_PATTERN = /(?<![[:alnum:]])(?:herroepingsrecht\p{L}*|herroepingstermijn\p{L}*|recht\s+(?:van|op)\s+herroeping|
                                 bedenk(?:ing)?s?(?:tijd|termijn)\p{L}*|buiten\s+(?:de\s+)?verkoopruimte\p{L}*|
                                 droit\s+de\s+r[ée]tractation|d[ée]lai\s+de\s+r[ée]tractation|hors\s+(?:de\s+l['’]\s*|des\s+)?[ée]tablissement\p{L}*|
                                 widerrufsrecht\p{L}*|widerrufsfrist\p{L}*|au[ßs]erhalb\s+von\s+gesch[äa]ftsr[äa]umen|
                                 right\s+of\s+withdrawal|withdrawal\s+period|off[-\s]premises|cooling[-\s]off|
                                 consument\p{L}*[^.;]{0,120}?herroep\p{L}*|herroep\p{L}*[^.;]{0,120}?consument\p{L}*|
                                 consommat\p{L}*[^.;]{0,120}?r[ée]tract\p{L}*|verbraucher\p{L}*[^.;]{0,120}?widerruf\p{L}*|
                                 consumer\p{L}*[^.;]{0,120}?withdraw\p{L}*)/iux

    # Sol 2026-11-30 15:41:26Z (replay turns 4 and 5): a question on withdrawing from an online purchase showed Art.
    # VII.83 (withdrawing from a credit agreement) and Art. VI.58 (from a distance contract for a financial service) of
    # the Code of Economic Law. That withdrawal is another contract's; such a source stays only when the question
    # raises credit or a financial service.
    CREDIT_OR_FINANCIAL_SERVICE = /(?<![[:alnum:]])(?:kredietovereenkomst\p{L}*|financi[ëe]le\s+dienst\p{L}*|contrats?\s+de\s+cr[ée]dit|
                                   services?\s+financiers?|kreditvertr[äa]g\p{L}*|finanzdienstleistung\p{L}*|
                                   credit\s+agreements?|financial\s+services?)(?![[:alnum:]])/ixu
    CREDIT_OR_FINANCE_QUESTION = /(?<![[:alnum:]])(?:krediet\p{L}*|lening\p{L}*|financi[ëe]le\s+dienst\p{L}*|verzekering\p{L}*|
                                  cr[ée]dit\p{L}*|prêts?|services?\s+financiers?|assurances?|kredit\p{L}*|darlehen\p{L}*|
                                  finanzdienstleistung\p{L}*|versicherung\p{L}*|credit|loans?|financial\s+services?|
                                  insurance)(?![[:alnum:]])/ixu
    # Sol 2026-11-30 21:32:40Z (production 1.1.131, turns 4 to 6) and 21:41:58Z: an online purchase showed Art. VI.64,
    # VI.67 and VI.70, the rules of the contract concluded outside the trader's premises. Book VI, title 3, chapter 3 of
    # the Code of Economic Law, "Buiten verkoopruimten gesloten overeenkomsten", holds Art. VI.63/1 and VI.64 to VI.74
    # (the stored table of contents of 2013A11134, read 2026-11-30; VI.74 is itinerant trade, VI.75 opens chapter 4).
    # They leave a distance purchase; a question that raises that channel keeps them through the off-premises
    # withdrawal topic.
    CODE_OF_ECONOMIC_LAW = '2013A11134'
    OFF_PREMISES_CHAPTER_ARTICLE = %r{\AArt\.?VI\.(?:63/\d+|6[4-9]|7[0-4])(?:/\d+)?\z}i

    TOPICS = {
      gas_fine_challenge: GAS_FAMILY_PATTERN,
      internet_image: COPYRIGHT_FAMILY_PATTERN,
      portrait_use: PORTRAIT_FAMILY_PATTERN,
      workplace_camera: CAMERA_FAMILY_PATTERN,
      data_breach: DATA_PROTECTION_FAMILY_PATTERN,
      road_speed: ROAD_TRAFFIC_FAMILY_PATTERN,
      # "Hoe betwist ik een verkeersboete?" showed filiation cards (Sol 2026-11-20 10:14:49Z, #2231): art. 332bis of
      # the old Civil Code and the co-maternity act, which contest paternity. The fine's own articles are pinned.
      traffic_fine_challenge: ROAD_TRAFFIC_FAMILY_PATTERN
    }.freeze

    # Sol 2026-11-30 15:42:38Z: on all three flexi-job turns the cards held Art. 4 (association work) and Art. 21
    # (occasional services between citizens) of the law of 18 July 2018 on economic recovery and the strengthening of
    # social cohesion (2018040291). Both state the T-3 condition and name the flexi-job, but only as work their own
    # regimes leave out, and the Constitutional Court annulled the act (judgment 53/2020 of 23 April 2020, read in full
    # 2026-11-30). A flexi-job question is about the law in force, so the articles of an act annulled as a whole by a
    # court leave its cards. Since 1.1.132 (Sol 19:29:12Z, decision 4) that is LawAnnulment's status, the one the law
    # page and the result rows show: the act's full NL and FR titles and the judgments read in full decide, not the
    # Dutch short title the search shows, which lacks the note. A question that names the act (by its title or its own
    # date), asks about the annulment or the effects the Court maintained, or about work done before 2021 keeps those
    # articles (work_before_2021?).
    HISTORY_OR_ANNULMENT_QUESTION = /(?<![[:alnum:]])(?:vernietig\p{L}*|nietigverklaring\p{L}*|nietig\s+verklaard|annul\p{L}*|
                                     nichtig\p{L}*|gehandhaafd|handhaving|maintenu\p{L}*|maintien|maintient|
                                     aufrechterhalten|maintained|destijds|vroeger|toentertijd|historisch\p{L}*|
                                     historique\p{L}*|autrefois|[àa]\s+l['’]\s*[ée]poque|damals|früher|historical\p{L}*|
                                     at\s+the\s+time|back\s+then)(?![[:alnum:]])/ixu
    # The time of the work: a year with the preposition of a period ("in 2019", "en 2019") or a full date (Dutch, French
    # and German day first, English month first, numeric). It counts when the work stands within 60 characters on either
    # side of it, or when the question asks in the past tense and not about today ("Wat gold op 31 december 2020 voor
    # mijn prestaties", "Au 31 décembre 2020, quelles étaient les conditions de travail", "applied to work on December
    # 31, 2020"; Sol 21:59:44Z and 22:50:40Z). A date that cites an instrument ("de wet van 16 november 2015", 21:55:34Z)
    # or follows another event ("opgericht in 2019", "fondé en 2019") does not count, nor 1 January 2021 or later:
    # judgment 53/2020 maintains the effects for the services performed until 31 December 2020 inclusive.
    PERIOD_YEAR = /(?<![[:alnum:]])(?:in|en|im|tijdens|gedurende|pendant|w[äa]hrend|during|au\s+cours\s+de)\s+
                   (?:(?:het\s+jaar|l['’]\s*ann[ée]e|dem\s+jahr|the\s+year)\s+)?(\d{4})(?![[:alnum:]])/ixu
    QUESTION_MONTHS = LawAnnulment::MONTHS.merge(
      'january' => 1, 'januar' => 1, 'february' => 2, 'februar' => 2, 'march' => 3, 'märz' => 3, 'maerz' => 3,
      'may' => 5, 'june' => 6, 'july' => 7, 'august' => 8, 'october' => 10, 'dezember' => 12
    ).freeze
    QUESTION_DATE = /(?<![[:alnum:]])(\d{1,2})(?:er|\.)?\s+(#{QUESTION_MONTHS.keys.join('|')})\s+(\d{4})(?![[:alnum:]])/iu
    ENGLISH_DATE = /(?<![[:alnum:]])(january|february|march|april|may|june|july|august|september|october|november|december)\s+
                    (\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})(?![[:alnum:]])/ixu
    WORK_WORD = /(?<![[:alnum:]])(?:prestatie\p{L}*|gewerkt|gepresteerd|tewerkstelling\p{L}*|prestations?|travail\p{L}*|
                 travaill[ée]\p{L}*|leistung\p{L}*|gearbeitet|arbeit\p{L}*|work\p{L}*|services?)(?![[:alnum:]])/ixu
    PAST_TENSE = /(?<![[:alnum:]])(?:gold|golden|was|waren|galt|galten|war|[ée]tait|[ée]taient|s['’]appliquai(?:t|ent)|
                  appliquai(?:t|ent)|applied|were)(?![[:alnum:]])/ixu
    PRESENT_TIME = /(?<![[:alnum:]])(?:vandaag|nu|momenteel|thans|heden|aujourd['’]hui|actuellement|today|now|currently|
                    heute|derzeit|jetzt)(?![[:alnum:]])/ixu
    INSTRUMENT_BEFORE_DATE = /(?<![[:alnum:]])(?:wet|besluit|decreet|ordonnantie|verordening|loi|arr[êe]t[ée]|d[ée]cret|
                              ordonnance|gesetz\p{L}*|erlass|act|law|decree)\s+(?:van|du|vom|of)\s*\z/ixu
    OTHER_EVENT_BEFORE_DATE = /(?<![[:alnum:]])(?:opgericht|gesticht|geboren|ingeschreven|fond[ée]e?s?|cr[ée][ée]e?s?|née?|
                               founded|established|incorporated|born|gegr[üu]ndet|errichtet)\s+(?:\p{L}+\s+){0,2}\z/ixu
    FIRST_DAY_AFTER_THE_MAINTAINED_EFFECTS = Date.new(2021, 1, 1)

    def self.annulled_title?(title)
      LawAnnulment.judicial?(LawAnnulment.classify(1 => title.to_s))
    end

    def self.annulled_act?(numac, resolver: nil)
      return false if numac.blank?

      (resolver || LawAnnulment::Resolver.new).annulled?(numac)
    end

    def self.off_premises_chapter_article?(article)
      field(article, :numac, :content_numac) == CODE_OF_ECONOMIC_LAW &&
        field(article, :article_title).delete(' ').match?(OFF_PREMISES_CHAPTER_ARTICLE)
    end

    def self.road_speed_question?(question)
      text = question.to_s
      text.match?(SPEED_LIMIT_PATTERN) && !text.match?(NON_ROAD_PATTERN)
    end

    # Title words too common to say which instrument the question names. The worker is named in most titles of social
    # law, as in the royal decree of 18 December 2002 on a wage-band reduction (2002023088, "voor werknemers", "des
    # travailleurs salariés"), a card Sol named on #2548 (2026-11-26 15:54:36Z): "Wat is de werknemersbijdrage RSZ?" or
    # "à la charge du travailleur" names none of them.
    GENERIC_TITLE_WORDS = %w[
      administratieve administratives betreffende bepalingen bescherming collectieve communales concernant
      dispositions gemeentelijke hoofdstedelijke koninklijk modification ordonnantie organisatie
      persoonlijke toepassing uitvoering vaststelling verordening wijziging arbeidsovereenkomst
      travailleur travailleurs werknemers
    ].freeze
    TITLE_WORD_MIN = 10

    def self.topics(question)
      text = question.to_s
      found = []
      found << :gas_fine_challenge if text.match?(GAS_FINE_PATTERN) && text.match?(CHALLENGE_PATTERN)
      found << :internet_image if text.match?(IMAGE_PATTERN) && text.match?(ONLINE_ORIGIN_PATTERN)
      found << :portrait_use if text.match?(PORTRAIT_USE_PATTERN)
      found << :guaranteed_pay if text.match?(GUARANTEED_PAY_PATTERN)
      found << :flexi_quarter if text.match?(FLEXI_QUARTER)
      found << :distance_withdrawal if text.match?(LegislationSearch::DISTANCE_WITHDRAWAL_PATTERN)
      if text.match?(LegislationSearch::SOCIAL_CONTRIBUTION_RATE_PATTERN)
        found << (text.match?(WORKER_ONLY_PATTERN) ? :worker_contribution_rate : :social_contribution_rate)
      end
      found << :employment_trial_period if text.match?(EMPLOYMENT_TRIAL_PERIOD_PATTERN)
      found << :workplace_camera if text.match?(CAMERA_PATTERN) && text.match?(WORKPLACE_PATTERN)
      found << :data_breach if GdprBreachSources.topic?(text)
      found << :road_speed if road_speed_question?(text)
      found << :traffic_fine_challenge if text.match?(LegislationSearch::TRAFFIC_FINE_CONTEST_PATTERN)
      found << :education_right if text.match?(LegislationSearch::CONSTITUTION_EDUCATION_PATTERN)
      found << :home_inviolability if text.match?(LegislationSearch::CONSTITUTION_HOME_INVIOLABILITY_PATTERN)
      found << :privacy_notice if EuTopicIntent.plan(text)&.fetch(:topic, nil) == :privacy_notice
      found << :off_premises_withdrawal if off_premises_withdrawal_question?(text)
      found
    end

    # annulment_resolver: the LawAnnulment::Resolver of the candidate set, preloaded once for its NUMACs (Sol 19:29:12Z:
    # batch-loaded per candidate set); without one, each act is read on its own.
    def self.source_relevant?(article, question, annulment_resolver: nil)
      found = topics(question)
      return true if found.empty?

      title = field(article, :law_title, :title)
      return true if named_by_title?(title, found.include?(:off_premises_withdrawal) ? asked_text(question) : question)

      source = [title, field(article, :article_title), field(article, :article_text)].join("\n")
      found.any? do |topic|
        next false if topic == :workplace_camera && title.match?(CAMERA_SPECIALIST_TITLE_PATTERN)
        next false if topic == :road_speed && title.match?(SHIPPING_TITLE_PATTERN)
        next privacy_notice_source?(title, question) if topic == :privacy_notice
        next flexi_quarter_source?(article, source, question, annulment_resolver) if topic == :flexi_quarter

        if topic == :distance_withdrawal
          next false if source.match?(CREDIT_OR_FINANCIAL_SERVICE) && !question.to_s.match?(CREDIT_OR_FINANCE_QUESTION)
          next false if off_premises_chapter_article?(article)

          next source.match?(WITHDRAWAL_FAMILY_PATTERN) ||
            (source.match?(DISTANCE_SALE) && source.match?(/\b(?:consument\p{L}*|consommateur\p{L}*|consumer\p{L}*|Verbraucher\p{L}*)\b/iu))
        end
        next off_premises_withdrawal_source?(article, title, source) if topic == :off_premises_withdrawal
        next title.match?(TITLE_TOPICS.fetch(topic)) if TITLE_TOPICS.key?(topic)

        source.match?(TOPICS.fetch(topic))
      end
    end

    def self.flexi_quarter_source?(article, source, question, resolver)
      return false unless source.match?(FLEXI_QUARTER)
      return true if question.to_s.match?(HISTORY_OR_ANNULMENT_QUESTION) || work_before_2021?(question)
      return true if names_act_date?(question, field(article, :law_title, :title))

      !annulled_act?(field(article, :numac, :content_numac), resolver: resolver)
    end
    private_class_method :flexi_quarter_source?

    # Work done before 2021: a time of the question before 1 January 2021 that cites no instrument, follows no other
    # event, and has the work beside it or a question in the past tense about it (see PERIOD_YEAR).
    def self.work_before_2021?(question)
      text = question.to_s
      past = text.match?(PAST_TENSE) && !text.match?(PRESENT_TIME)
      question_times(text).any? do |date, start, finish|
        next false unless date < FIRST_DAY_AFTER_THE_MAINTAINED_EFFECTS

        before = text[[start - 40, 0].max...start]
        next false if before.match?(INSTRUMENT_BEFORE_DATE) || before.match?(OTHER_EVENT_BEFORE_DATE)

        past || "#{text[[start - 60, 0].max...start]} #{text[finish, 60]}".match?(WORK_WORD)
      end
    end
    private_class_method :work_before_2021?

    # The question gives the act's own date, the one its title opens with ("de wet van 18 juli 2018", "18.07.2018").
    def self.names_act_date?(question, law_title)
      own = LawAnnulment.own_date(law_title.to_s)
      own && question_dates(question.to_s).any? { |date, _start, _finish| date == own }
    end
    private_class_method :names_act_date?

    # [Date, where it starts, where it ends] for each period year and full date of the question.
    def self.question_times(text)
      years = text.to_enum(:scan, PERIOD_YEAR).map { Regexp.last_match }.map do |found|
        [[1, 1, found[1].to_i], found.begin(0), found.end(0)]
      end
      (years + question_dates(text)).filter_map do |(day, month, year), start, finish|
        [Date.new(year, month, day), start, finish]
      rescue Date::Error
        nil
      end
    end
    private_class_method :question_times

    # [[day, month, year], where it starts, where it ends] for each full date of the question: spelled day first,
    # English month first, or numeric.
    def self.question_dates(text)
      spelled = text.to_enum(:scan, QUESTION_DATE).map { Regexp.last_match }.map do |found|
        [[found[1].to_i, QUESTION_MONTHS.fetch(found[2].downcase), found[3].to_i], found.begin(0), found.end(0)]
      end
      english = text.to_enum(:scan, ENGLISH_DATE).map { Regexp.last_match }.map do |found|
        [[found[2].to_i, QUESTION_MONTHS.fetch(found[1].downcase), found[3].to_i], found.begin(0), found.end(0)]
      end
      numeric = text.to_enum(:scan, LawAnnulment::NUMERIC_DATE).map { Regexp.last_match }.map do |found|
        [[found[1].to_i, found[2].to_i, found[3].to_i], found.begin(0), found.end(0)]
      end
      spelled + english + numeric
    end
    private_class_method :question_dates

    # What the question asks: its sentences that end in a question mark or open with a request verb ("Pas het besluit ...
    # toe en leg ... uit", Sol 2026-11-24 15:43:06Z). Under a doorstep question a source named by a word of its title
    # must be asked about, not share a word with the facts (Sol 13:50:41Z: "een etentje in de horecasector" kept the
    # hospitality price decree).
    REQUEST_VERB = /\A[[:space:][:punct:]]*(?:leg|geef|bespreek|vergelijk|licht|analyseer|verklaar|beschrijf|noem|toon|zeg|
                    schrijf|controleer|beoordeel|bereken|explain|apply|describe|compare|list|give|tell|analy[sz]e|assess|check|
                    calculate|expliquez|explique|appliquez|applique|d[ée]cri\p{L}*|comparez|donnez|donne|indiquez|indique|
                    analysez|erkl[äa]r\p{L}*|wende|beschreib\p{L}*|vergleich\p{L}*|nenne|gib|pr[üu]fe|berechne)(?![[:alnum:]])/iux
    # "Pas ... toe" asks to apply; "Pas na de levering ..." states a fact
    APPLY_REQUEST = /\A[[:space:][:punct:]]*pas(?![[:alnum:]]).*(?<![[:alnum:]])toe(?![[:alnum:]])/iu

    def self.asked_text(question)
      sentences(question.to_s).select do |sentence|
        sentence.rstrip.end_with?('?') || sentence.match?(REQUEST_VERB) || sentence.match?(APPLY_REQUEST)
      end.join(' ')
    end
    private_class_method :asked_text

    # Sol 2026-11-24 20:11:39Z: the full stop of "art. 3" ended the request "Leg uit hoe art. 3 van het horecabesluit hier
    # werkt.", so its source was no longer asked about. A sentence ends at . ! ? or ; before a capital, a quotation mark
    # or the end, and never after an abbreviation or a single letter ("art. VII.87", "nr. 5", "J. Peeters").
    SENTENCE_END_CANDIDATE = /[.!?;](?=\s+(?:\p{Lu}|["'«„(\[])|\s*\z)/u
    ABBREVIATIONS = %w[art artt nr nrs bv vb al par lid blz enz cf vgl resp jo dhr mevr mr prof dr st parl kb bs zie
                       p pp ca ong o.a e.a i.e e.g t.a.v n.a.v].to_set.freeze

    def self.sentences(text)
      parts = []
      start = 0
      text.to_enum(:scan, SENTENCE_END_CANDIDATE).each do
        match = Regexp.last_match
        word = text[start...match.begin(0)][/([[:alpha:].]+)\z/, 1].to_s.downcase
        next if match[0] == '.' && (ABBREVIATIONS.include?(word) || word.length == 1)

        parts << text[start...match.end(0)]
        start = match.end(0)
      end
      parts << text[start..] if start < text.length
      parts.reject { |part| part.strip.empty? }
    end
    private_class_method :sentences

    def self.off_premises_withdrawal_question?(text)
      text.match?(LegislationSearch::OFF_PREMISES_PATTERN) && text.match?(LegislationSearch::WITHDRAWAL_RIGHT_QUERY_PATTERN)
    end

    def self.off_premises_withdrawal_source?(article, title, source)
      numac = field(article, :numac)
      title.match?(CONSUMER_CONTRACT_TITLE_PATTERN) || source.match?(WITHDRAWAL_FAMILY_PATTERN) ||
        LegislationSearch::WITHDRAWAL_SPECIALIST_REGIMES.any? { |regime, pattern, _asked| numac == regime || title.match?(pattern) }
    end
    private_class_method :off_premises_withdrawal_source?

    def self.privacy_notice_source?(title, question)
      title.match?(DATA_PROTECTION_FAMILY_PATTERN) ||
        PRIVACY_NOTICE_SUBJECTS.any? { |law, asked| title.match?(law) && question.to_s.match?(asked) }
    end
    private_class_method :privacy_notice_source?

    # A plural title word also names its singular: "een vastgoedmakelaar"
    # names the "Beroepsinstituut van Vastgoedmakelaars".
    def self.named_by_title?(title, question)
      asked = question.to_s.downcase
      title_words = title.downcase.scan(/\p{L}+/).uniq
      named = title_words.any? do |word|
        next false if GENERIC_TITLE_WORDS.include?(word)

        [word, word.sub(/(?:en|s)\z/, '')].uniq.any? do |form|
          form.length >= TITLE_WORD_MIN && !GENERIC_TITLE_WORDS.include?(form) && asked.include?(form)
        end
      end
      named || named_by_compound?(title_words, asked.scan(/\p{L}+/).to_set)
    end
    private_class_method :named_by_title?

    # Sol 2026-11-24 20:11:39Z: "het horecabesluit" names the "Koninklijk besluit betreffende de prijsaanduiding in de
    # horecasector". An asked word names the instrument when it joins the leading part (COMPOUND_STEM_MIN letters at
    # least) of a significant title word, or the whole word with a linking s, to the kind of instrument the title is.
    INSTRUMENT_KINDS = %w[besluit decreet wet wetboek ordonnantie reglement verordening code loi décret arrêté ordonnance].freeze
    COMPOUND_STEM_MIN = 6

    def self.named_by_compound?(title_words, asked_words)
      kinds = INSTRUMENT_KINDS.select { |kind| title_words.include?(kind) }
      return false if kinds.empty?

      title_words.any? do |word|
        next false if word.length < TITLE_WORD_MIN || GENERIC_TITLE_WORDS.include?(word)

        stems = (COMPOUND_STEM_MIN..word.length).map { |length| word[0, length] } << "#{word}s"
        stems.any? { |stem| kinds.any? { |kind| asked_words.include?("#{stem}#{kind}") } }
      end
    end
    private_class_method :named_by_compound?

    def self.field(article, *keys)
      keys.each do |key|
        value = article[key] || article[key.to_s]
        return value.to_s if value.present?
      end
      ''
    end
    private_class_method :field
  end
end
