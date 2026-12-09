# frozen_string_literal: true

# Open item 57 (owner, 7 December 2026: "laws mentioned in laws clickable?"). An act that a law's text names by its
# kind and date ("de wet van 3 juli 1978 betreffende de arbeidsovereenkomsten", "l'arrêté royal du 1er décembre 1975
# portant règlement général ...") becomes a link to that act, and an article named right before it ("artikel 39 van de
# wet van ...") a link to that article. A link is made only when the corpus holds exactly one act of that kind and
# date in the page's language whose title agrees with the subject the text gives; anything else stays text.
#
# The page loads what it needs once (prefetch_law_citations: the acts of every date its texts cite, then the article
# titles of the acts an article reference resolves to), and each article's HTML is linked from that index
# (linkify_law_citations). Text inside a tag or an existing link is never touched, and a citation that a tag cuts
# in two stays text.
module References
  module LawCitationLinking
    extend ActiveSupport::Concern

    MONTHS = {
      'januari' => 1, 'februari' => 2, 'maart' => 3, 'april' => 4, 'mei' => 5, 'juni' => 6, 'juli' => 7,
      'augustus' => 8, 'september' => 9, 'oktober' => 10, 'november' => 11, 'december' => 12,
      'janvier' => 1, 'février' => 2, 'fevrier' => 2, 'mars' => 3, 'avril' => 4, 'mai' => 5, 'juin' => 6,
      'juillet' => 7, 'août' => 8, 'aout' => 8, 'septembre' => 9, 'octobre' => 10, 'novembre' => 11,
      'décembre' => 12, 'decembre' => 12,
      # German (1.3.20), beside the names it shares with Dutch or French.
      'januar' => 1, 'februar' => 2, 'märz' => 3, 'maerz' => 3, 'august' => 8, 'dezember' => 12
    }.freeze

    # "#" is escaped: the patterns below are extended (/x), where a bare "#" opens a comment.
    APOSTROPHE = %q{(?:'|’|&\#39;|&\#x27;|&apos;)}
    SPACE = '[[:space:]]+'

    # The kinds of act a citation can name, as written (accents optional), longest first so that "koninklijk
    # besluit" is not read as "besluit". The canonical form is the kind without accents, in lower case.
    KINDS = [
      'besluit van de vlaamse regering', 'besluit van de vlaamse executieve',
      'besluit van de brusselse hoofdstedelijke regering', 'besluit van de waalse regering',
      'besluit van de regering van de duitstalige gemeenschap', 'besluit van het verenigd college',
      'koninklijk besluit', 'ministerieel besluit', 'bijzondere wet', 'programmawet', 'herstelwet', 'kaderwet',
      'bijzonder decreet', 'samenwerkingsakkoord', 'ordonnantie', 'decreet', 'besluit', 'wet',
      'arrêté du gouvernement wallon', 'arrêté du gouvernement flamand',
      'arrêté du gouvernement de la région de bruxelles-capitale', 'arrêté du gouvernement de la communauté française',
      'arrêté du collège réuni', 'arrêté royal', 'arrêté ministériel', 'loi spéciale', 'loi-programme',
      'accord de coopération', 'décret spécial', 'ordonnance', 'décret', 'arrêté', 'loi',
      # German, as the text inflects it ("des Königlichen Erlasses vom"); GERMAN_KINDS gives the form a title opens with.
      'erlass der regierung der deutschsprachigen gemeinschaft', 'erlasses der regierung der deutschsprachigen gemeinschaft',
      'erlass der wallonischen regierung', 'erlasses der wallonischen regierung', 'erlass der regierung',
      'erlasses der regierung', 'königlicher erlass', 'königlichen erlasses', 'königlichen erlass', 'königliche erlass',
      'königlichem erlass', 'ministerieller erlass', 'ministeriellen erlasses', 'ministeriellen erlass',
      'ministerielle erlass', 'ministeriellem erlass',
      'sondergesetz', 'sondergesetzes', 'programmgesetz', 'programmgesetzes', 'sonderdekret', 'sonderdekrets',
      'sonderdekretes', 'programmdekret', 'programmdekrets', 'programmdekretes', 'zusammenarbeitsabkommen',
      'zusammenarbeitsabkommens', 'ordonnanz', 'dekret', 'dekrets', 'dekretes', 'gesetz', 'gesetzes', 'erlass', 'erlasses'
    ].freeze
    # The German kinds as a title gives them (the kind without accents, in lower case): "3. JULI 1978 - Gesetz über die
    # Arbeitsverträge", "Königlicher Erlass über ...", "Erlass der Regierung zur ...".
    GERMAN_KINDS = {
      'erlass der regierung der deutschsprachigen gemeinschaft' => 'erlass der regierung',
      'erlasses der regierung der deutschsprachigen gemeinschaft' => 'erlass der regierung',
      'erlasses der regierung' => 'erlass der regierung',
      'erlasses der wallonischen regierung' => 'erlass der wallonischen regierung',
      'koniglichen erlasses' => 'koniglicher erlass', 'koniglichen erlass' => 'koniglicher erlass',
      'konigliche erlass' => 'koniglicher erlass', 'koniglichem erlass' => 'koniglicher erlass',
      'ministeriellen erlasses' => 'ministerieller erlass', 'ministeriellen erlass' => 'ministerieller erlass',
      'ministerielle erlass' => 'ministerieller erlass', 'ministeriellem erlass' => 'ministerieller erlass',
      'sondergesetzes' => 'sondergesetz', 'programmgesetzes' => 'programmgesetz', 'sonderdekrets' => 'sonderdekret',
      'sonderdekretes' => 'sonderdekret', 'programmdekrets' => 'programmdekret', 'programmdekretes' => 'programmdekret',
      'zusammenarbeitsabkommens' => 'zusammenarbeitsabkommen', 'dekrets' => 'dekret', 'dekretes' => 'dekret',
      'gesetzes' => 'gesetz', 'erlasses' => 'erlass'
    }.freeze

    # A kind as a pattern: accented letters also unaccented, spaces any run of white space, an apostrophe any form.
    def self.kind_pattern(kind)
      kind.chars.map do |char|
        case char
        when ' ' then SPACE
        when 'ê', 'é', 'è' then '[eéèê]'
        when 'ç' then '[cç]'
        when "'" then APOSTROPHE
        else Regexp.escape(char)
        end
      end.join
    end

    # The German day takes a dot ("vom 3. Juli 1978").
    DAY = '(?<day>[123]?\d)(?:er|ste|de|e|\.)?'
    MONTH = "(?<month>#{MONTHS.keys.sort_by { |month| -month.length }.map { |month| Regexp.escape(month) }.join('|')})"
            .freeze
    DATE = "#{DAY}#{SPACE}#{MONTH}#{SPACE}(?<year>1[789]\\d\\d|20\\d\\d)(?!\\d)".freeze

    # The core of a citation is the kind, "van"/"du"/"de la ..." and the date. A text is searched for dates first,
    # which start with a digit and are rare, and the kind is then read at the end of the text before each date
    # (KIND_BEFORE): searching for the kinds themselves tried every one of them at every character, 0.5 ms a kilobyte
    # (measured on 492 KB of production articles, 8 December 2026). The determiner and an article reference before the
    # kind are read the same way (CITATION_LEAD).
    DATE_FOUND = /#{DATE}/i
    # Most dates in a law ("op 1 januari 2020", "le 1er janvier") follow no "van" or "du": a short look rules them out.
    CONNECTOR_BEFORE = /(?:van|du|la|l#{APOSTROPHE}|vom)#{SPACE}\z/i
    # "Not right after a letter", read without /i: in a case-insensitive pattern Ruby's lookbehind fails when a "ß"
    # stands one or two characters before ("gemäß Artikel 5 des ..." read no article; measured 8 December 2026).
    NOT_AFTER_LETTER = '(?-i:(?<![[:alpha:]]))'
    KIND_BEFORE = /
      #{NOT_AFTER_LETTER}
      (?<kind>#{KINDS.map { |kind| kind_pattern(kind) }.join('|')})
      #{SPACE}(?:van|du|de#{SPACE}la|de#{SPACE}l#{APOSTROPHE}|vom)#{SPACE}\z
    /ix

    # An article's number, also with the book in Roman numerals before it, as the Code of Economic Law numbers its
    # articles ("XI.66") and the Code on Well-being at Work ("IX.2-2", the hyphen part of the number), and as the
    # Walloon codes do: a part's letter and the book ("D.IV.4", "R.IV.113/1-1"), the Code of Local Democracy's "L"
    # ("L1122-30"), or a letter alone ("D.53", "D. 325", "D-4" of the Water Code), their letters as written. A number
    # without a letter or a book takes no hyphen part ("5-7" is a range).
    # The Latin suffixes run to vicies ("112duodecies"), the longer ones first.
    NUMBER = '(?:(?-i:[A-Z]{1,2}\.[IVXLC]+)\.\d+(?:[.\-\/]\d+)*|(?-i:L)\d+(?:-\d+)+|(?-i:[IVXL]+)\.\d+(?:[.:\-\/]\d+)*|' \
             '(?-i:[A-Z])(?:\.[[:space:]]?|-)?\d+(?:[.\-]\d+)*|\d+(?:[.:\/]\d+)*)' \
             '(?:quinquiesdecies|sexiesdecies|septiesdecies|octiesdecies|noviesdecies|quaterdecies|novodecies|' \
             'octodecies|septdecies|duodecies|terdecies|quindecies|sexdecies|undecies|quinquies|quater|sexies|' \
             'septies|octies|novies|decies|vicies|bis|ter)?(?:\/\d+)?'
    # The parts that may stand between an article's number and the act: "§ 1", "1°", "eerste lid", "alinéa 2", "a)",
    # and in German "Absatz 2", "Nr. 3" (with its capital), "Buchstabe a)", "Satz 1".
    PARTS = '(?:,?[[:space:]]*(?:§+[[:space:]]*\d+(?:er)?|\d+°(?:\/\d+)?|[a-z]\)|' \
            '(?:eerste|tweede|derde|vierde|vijfde|zesde|\d+(?:ste|de|e))[[:space:]]+lid|' \
            '(?:alinéa|al\.)[[:space:]]*\d+(?:er)?|inleidende[[:space:]]+zin|phrase[[:space:]]+liminaire|' \
            '(?:Absatz|Abs\.)[[:space:]]*\d+|(?-i:Nr\.)[[:space:]]*\d+|Buchstabe[[:space:]]+[a-z]\)?|Satz[[:space:]]+\d+))*'
    # What may come right before the kind, read at the end of the text before the core: an optional article reference
    # with its parts and connector, then the determiner. Only one article ("artikel", "article", "art.") is linked.
    # "der" is German ("Artikel 2 der Ordonnanz") and old Dutch ("artikel 2 der wet van ..."), "dem" German.
    CITATION_LEAD = /
      (?:
        (?<article>#{NOT_AFTER_LETTER}(?:artikel|article|art\.)[[:space:]]+(?<number>#{NUMBER}))(?:er)?\.?
        (?<parts>#{PARTS})
        ,?[[:space:]]+(?:van|de|du|des|der|dem)[[:space:]]*
      )?
      (?:(?:de|het|la|le|een|une?)[[:space:]]+|l#{APOSTROPHE}[[:space:]]?)?
      \z
    /ix
    # Before a code's abbreviation the connector may be left out: "artikel 432 Ger. W.", "art. 574, 2° Ger. W.",
    # "artikel 488, eerste lid, Ger.W.", beside "l'article 275 du CoBAT" and "artikel 7:87 van het WVV".
    ABBREVIATION_LEAD = /
      (?:
        (?<article>#{NOT_AFTER_LETTER}(?:artikel|article|art\.)[[:space:]]+(?<number>#{NUMBER}))(?:er)?\.?
        (?<parts>#{PARTS})
        ,?[[:space:]]+(?:(?:van|de|du|des)[[:space:]]+)?
      )?
      (?:(?:de|het|la|le)[[:space:]]+|l#{APOSTROPHE}[[:space:]]?)?
      \z
    /ix

    # The words that open the subject after the date in a title or a citation. Anything else after the date ("en",
    # "et", a comma) means the citation gives no subject.
    SUBJECT_OPENERS = %w[
      betreffende tot houdende op inzake over met waarbij omtrent aangaande ter voor
      relative relatif relatives relatifs portant concernant sur visant modifiant instituant fixant creant organisant
      reglant determinant etablissant contenant de pour approuvant coordonnant reglementant
      uber zur zum betreffend bezuglich hinsichtlich fur zwecks mit
    ].to_set.freeze

    # Rows that are not the act itself.
    NOT_THE_ACT = /duitse vertaling|vertaling in het duits|officieuze coordinatie|traduction (?:en langue )?allemande|coordination officieuse|erratum/

    # Words left out when a citation's subject is compared with a title: articles and the like, which the two often
    # write differently ("sur le financement des Communautés", "relative au financement des Communautés").
    STOP_WORDS = %w[
      de het een der den des du la le les l d au aux et en van the a die das dem und ein eine einer eines einem im vom von
    ].to_set.freeze
    # How many of the subject's other words, in order, the title must hold among its first ten (the text often runs on
    # into the sentence after the subject: "tot hervorming der instellingen kunnen die personeelsleden ...").
    SUBJECT_WORDS = 2

    # Codes cited by name, with the acts that make them up in the corpus: their parts or books, read on production on
    # 8 December 2026, translations, coordinations and separately cited sections (the lease and mortgage laws inside
    # the old Civil Code) left out. A reference to one of their articles leads to the one part whose page has that
    # article; an article two parts have, or one no part has, stays text. A code named without an article ("de Vlaamse
    # Codex Ruimtelijke Ordening") leads to the code when it is one act (Index#code_act). The Criminal Code is not
    # here: the code of 1867 is repealed from 1 September 2026, and the code of 2024 is held inside the acts that
    # enacted its books, beside their own articles, so an article number a text gives may belong to either code.
    JUDICIAL_CODE = %w[1967101052 1967101053 1967101054 1967101055 1967101056 1967101057 1967101063 1967101064].freeze
    CIVIL_CODE = %w[1804032150 1804032151 1804032152 1804032153 1804032154 1804032155 1804032156 2022A32057 2022A30600
                    2022B30600 2020A20347 2022A32058 2024A01600 2026A05775 2019A12168 2025A05089].freeze
    CRIMINAL_PROCEDURE_CODE = %w[1808111701 1808111901 1808120950 1808121050 1808121250 1808121450 1808121650].freeze
    # The coordinated Constitution of 17 February 1994 renumbered every article: an act from before then cites the
    # former numbers (its article 6 is today's article 10), so its references are not linked (see Index#code_part).
    CONSTITUTION = %w[1994021048].freeze
    # The Walloon Code of Social Action and Health: its part made by decree and its regulatory part, both numbered
    # from article 1.
    WALLOON_SOCIAL_ACTION_CODE = %w[2011A27223 2013A27132].freeze
    # The codes added on 8 December 2026, the most often named in production articles after those above (a full-text
    # count of the articles that name each), read on production that day: the act whose page holds the code's
    # articles, not the act that enacted it. Left out: the Nieuwe Gemeentewet (a general, a Flemish and a Brussels
    # version, 1988062450, 1988062453 and 1988062452), the Brussels Housing Code (two versions) and the Walloon
    # Environment Code (parts that share article numbers).
    # The Walloon Code of Territorial Development and the Walloon Tourism Code (added in 1.3.15, once their pages
    # kept the numbers "D.IV.4" and "R.IV.4-9" in their anchors, open item 61): their decretal and regulatory parts,
    # told apart by the "D." or "R." of the article.
    TERRITORIAL_DEVELOPMENT_CODE = %w[2016A05561 2017A70033].freeze
    TOURISM_CODE = %w[2024A03183 2024A11316].freeze
    # Added in 1.3.18, once the anchors of their pages kept the hyphen part of a number (open item 61): the Code on
    # Well-being at Work ("I.1-1" to "X.6-8"; named in 460 Dutch and 441 French production articles, its Dutch name
    # often in lower case), the Walloon Water Code, which is Book II of the Environment Code (its decretal and
    # regulatory parts, "D.53" and "R.115"; 973 and 925), and the Walloon Housing Code under its successive names
    # (about 1,050). The Environment Code itself stays out: its books share their numbers ("D.2" is in Book I and in
    # Book II) and its name.
    WELLBEING_CODE = %w[2017A10461].freeze
    WATER_CODE = %w[2004A02818 2005A27314].freeze
    WALLOON_HOUSING_CODE = %w[1998A27652].freeze
    # The Brussels Housing Code (added in 1.3.19; named in 684 production articles): the ordinance of 17 July 2003 as
    # the ordinance of 11 July 2013 rewrote it (its article 2 replaced articles 1 to 198 with new ones), which
    # Justel holds as "version 2013", 2013A31614. Its "version 2003", 2003031392, has no article, only a French note
    # that the text was rewritten. Acts until 2022 give former numbers or former texts (RENUMBERED_UNTIL): the
    # ordinance of 31 March 2022 replaced articles 15 to 23 and that of 22 June 2023 article 11, so the solidarity
    # fund that an act of 2021 places in article 16, § 1, is now article 11. Of the 320 article links that acts from
    # 2014 on would give, 73 led to an article replaced after the act's year, none from an act of 2023 on (measured
    # on production, 8 December 2026). Their articles of the code are not linked, its name is.
    BRUSSELS_HOUSING_CODE = %w[2013A31614].freeze
    # The codes whose articles were renumbered or rewritten, and the last year of the acts that cite the former ones.
    RENUMBERED_UNTIL = { CONSTITUTION => 1993, BRUSSELS_HOUSING_CODE => 2022 }.freeze
    # Acts whose text Justel holds under another NUMAC, as the names of the code that text is: a citation by date
    # leads there. "ordonnantie van 17 juli 2003" finds only the empty "version 2003", since the title of "version
    # 2013" names the erratum that replaced its text (NOT_THE_ACT).
    REPLACED_BY = { '2003031392' => ['Brusselse Huisvestingscode', 'Code bruxellois du Logement'] }.freeze
    # The codes of two parts whose first part, made by decree, is the code itself, the second its regulatory part: the
    # code named without an article leads to the first (Index#code_act).
    MAIN_PART_CODES = [WALLOON_SOCIAL_ACTION_CODE, TERRITORIAL_DEVELOPMENT_CODE, TOURISM_CODE, WATER_CODE].freeze
    CODES = {
      'Gerechtelijk Wetboek' => JUDICIAL_CODE, 'Code judiciaire' => JUDICIAL_CODE,
      'Burgerlijk Wetboek' => CIVIL_CODE, 'Code civil' => CIVIL_CODE,
      'Wetboek van strafvordering' => CRIMINAL_PROCEDURE_CODE, "Code d'instruction criminelle" => CRIMINAL_PROCEDURE_CODE,
      'Grondwet' => CONSTITUTION, 'Constitution' => CONSTITUTION,
      'Vlaamse Codex Ruimtelijke Ordening' => %w[2009A35738],
      "Code flamand de l'aménagement du territoire" => %w[2009A35738],
      'Wetboek van vennootschappen en verenigingen' => %w[2019A40586],
      'Code des sociétés et des associations' => %w[2019A40586],
      'Sociaal Strafwetboek' => %w[2010A09589], 'Code pénal social' => %w[2010A09589],
      'Wetboek van economisch recht' => %w[2013A11134], 'Code de droit économique' => %w[2013A11134],
      # The Companies Code of 1999, repealed from 1 May 2019 by the code above; the longer name is read first.
      'Wetboek van vennootschappen' => %w[1999A09646], 'Code des sociétés' => %w[1999A09646],
      'Kieswetboek' => %w[1894041255], 'Code électoral' => %w[1894041255],
      # Another act ("Code électoral communal bruxellois"): read so that it is not taken for the Electoral Code.
      'Code électoral communal' => [],
      'Spoorcodex' => %w[2013014641], 'Code ferroviaire' => %w[2013014641],
      'Wetboek van internationaal privaatrecht' => %w[2004009511], 'Code de droit international privé' => %w[2004009511],
      'Wetboek van de Belgische nationaliteit' => %w[1984900065], 'Code de la nationalité belge' => %w[1984900065],
      'Consulair Wetboek' => %w[2014A15009], 'Code consulaire' => %w[2014A15009],
      'Militair Strafwetboek' => %w[1870052751], 'Code pénal militaire' => %w[1870052751],
      'Veldwetboek' => %w[1886100750], 'Code rural' => %w[1886100750],
      # Its articles ("L1122-30") have their own anchor on its page since 1.3.15 (open item 61).
      'Wetboek van de plaatselijke democratie en de decentralisatie' => %w[2004A27184],
      'Wetboek van de plaatselijke democratie en decentralisatie' => %w[2004A27184],
      'Code de la démocratie locale et de la décentralisation' => %w[2004A27184],
      'Brussels Wetboek van Ruimtelijke Ordening' => %w[2004A31182],
      "Code bruxellois de l'aménagement du territoire" => %w[2004A31182],
      'Waals Wetboek van Sociale Actie en Gezondheid' => WALLOON_SOCIAL_ACTION_CODE,
      "Code wallon de l'action sociale et de la santé" => WALLOON_SOCIAL_ACTION_CODE,
      "Code réglementaire wallon de l'action sociale et de la santé" => %w[2013A27132],
      'Code wallon du Développement territorial' => TERRITORIAL_DEVELOPMENT_CODE,
      'Code du Développement territorial' => TERRITORIAL_DEVELOPMENT_CODE,
      'Waals Wetboek van Ruimtelijke Ontwikkeling' => TERRITORIAL_DEVELOPMENT_CODE,
      'Waalse Wetboek van Ruimtelijke Ontwikkeling' => TERRITORIAL_DEVELOPMENT_CODE,
      'Wetboek van Ruimtelijke Ontwikkeling' => TERRITORIAL_DEVELOPMENT_CODE,
      'Code wallon du Tourisme' => TOURISM_CODE, 'Waals Toerismewetboek' => TOURISM_CODE,
      'Waalse Toerismewetboek' => TOURISM_CODE,
      'Codex over het welzijn op het werk' => WELLBEING_CODE, 'codex over het welzijn op het werk' => WELLBEING_CODE,
      'Code du bien-être au travail' => WELLBEING_CODE, 'code du bien-être au travail' => WELLBEING_CODE,
      "Code de l'Eau" => WATER_CODE, "Code wallon de l'Eau" => WATER_CODE, 'Waterwetboek' => WATER_CODE,
      'Waals Waterwetboek' => WATER_CODE, 'Waalse Waterwetboek' => WATER_CODE,
      "Code wallon de l'habitation durable" => WALLOON_HOUSING_CODE,
      "Code wallon du logement et de l'habitat durable" => WALLOON_HOUSING_CODE,
      'Code wallon du logement' => WALLOON_HOUSING_CODE, 'Waalse Huisvestingscode' => WALLOON_HOUSING_CODE,
      'Waalse Wetboek van Duurzame Wonen' => WALLOON_HOUSING_CODE, 'Waals Wetboek van Duurzame Wonen' => WALLOON_HOUSING_CODE,
      'Wetboek van de Huisvesting en het Duurzame Wonen' => WALLOON_HOUSING_CODE,
      'Brusselse Huisvestingscode' => BRUSSELS_HOUSING_CODE, 'Code bruxellois du Logement' => BRUSSELS_HOUSING_CODE,
      # German (1.3.26): the names of the translation service's texts (scta.be, open item 62), with the genitive forms
      # German cites them in ("Artikel 2 des Sozialstrafgesetzbuches"). A German page links a code to its German text
      # only: an article the German page of a part holds (Index#code_part), a code named alone that has a German text
      # (Index#code_act). The codes without one yet stay text until item 62 loads them.
      'Verfassung' => CONSTITUTION,
      'Gerichtsgesetzbuch' => JUDICIAL_CODE, 'Gerichtsgesetzbuches' => JUDICIAL_CODE, 'Gerichtsgesetzbuchs' => JUDICIAL_CODE,
      'Zivilgesetzbuch' => CIVIL_CODE, 'Zivilgesetzbuches' => CIVIL_CODE, 'Zivilgesetzbuchs' => CIVIL_CODE,
      'Strafprozessgesetzbuch' => CRIMINAL_PROCEDURE_CODE, 'Strafprozessgesetzbuches' => CRIMINAL_PROCEDURE_CODE,
      'Strafprozessgesetzbuchs' => CRIMINAL_PROCEDURE_CODE,
      'Wirtschaftsgesetzbuch' => %w[2013A11134], 'Wirtschaftsgesetzbuches' => %w[2013A11134],
      'Wirtschaftsgesetzbuchs' => %w[2013A11134],
      'Sozialstrafgesetzbuch' => %w[2010A09589], 'Sozialstrafgesetzbuches' => %w[2010A09589],
      'Sozialstrafgesetzbuchs' => %w[2010A09589],
      'Wahlgesetzbuch' => %w[1894041255], 'Wahlgesetzbuches' => %w[1894041255], 'Wahlgesetzbuchs' => %w[1894041255],
      'Gesetzbuch der Gesellschaften und Vereinigungen' => %w[2019A40586],
      'Gesetzbuches der Gesellschaften und Vereinigungen' => %w[2019A40586],
      'Gesetzbuchs der Gesellschaften und Vereinigungen' => %w[2019A40586]
    }.freeze
    # The codes most often cited by an abbreviation in production articles (8 December 2026: "BWRO" or "CoBAT" 839,
    # "CoDT" 268, "VCRO" 225, "Gw." 178, "BW" 177, "Sv." 127, "Ger.W." 106, "CDLD" 106, "W.Venn." 23, "WVV" 20,
    # "C. jud." 16, "C. civ." 7, "C.i.cr." 3; a full-text count of the articles that hold the word, in any case), read
    # only as written, and often after the article with nothing between ("artikel 432 Ger. W.", "art. 2.6.18 VCRO";
    # see ABBREVIATION_LEAD). "KB WVV" is the royal decree that implements the code, and "VCRO-besluit" another act:
    # neither is read. Each abbreviation stands for the code's Dutch and French names above, which give its acts and
    # the tooltip of its links.
    ABBREVIATIONS = {
      'VCRO' => ['Vlaamse Codex Ruimtelijke Ordening', "Code flamand de l'aménagement du territoire"],
      'BWRO' => ['Brussels Wetboek van Ruimtelijke Ordening', "Code bruxellois de l'aménagement du territoire"],
      'CoBAT' => ['Brussels Wetboek van Ruimtelijke Ordening', "Code bruxellois de l'aménagement du territoire"],
      'CoDT' => ['Waals Wetboek van Ruimtelijke Ontwikkeling', 'Code wallon du Développement territorial'],
      'CDLD' => ['Wetboek van de plaatselijke democratie en de decentralisatie',
                 'Code de la démocratie locale et de la décentralisation'],
      'Ger.W.' => ['Gerechtelijk Wetboek', 'Code judiciaire'], 'C.jud.' => ['Gerechtelijk Wetboek', 'Code judiciaire'],
      'WVV' => ['Wetboek van vennootschappen en verenigingen', 'Code des sociétés et des associations'],
      'W.Venn.' => ['Wetboek van vennootschappen', 'Code des sociétés'],
      'Sv.' => ['Wetboek van strafvordering', "Code d'instruction criminelle"],
      'C.i.cr.' => ['Wetboek van strafvordering', "Code d'instruction criminelle"],
      'Gw.' => %w[Grondwet Constitution],
      'BW' => ['Burgerlijk Wetboek', 'Code civil'], 'B.W.' => ['Burgerlijk Wetboek', 'Code civil'],
      'C.civ.' => ['Burgerlijk Wetboek', 'Code civil']
    }.freeze
    # A code's name as a pattern: its first letter as written ("Constitution", not "la constitution d'une société"),
    # the rest in any case.
    def self.code_pattern(name)
      "(?-i:#{Regexp.escape(name[0])})(?i:#{kind_pattern(name[1..].downcase)})"
    end

    # An abbreviation as a pattern: as written, with or without a space after an inner dot ("Ger. W.").
    def self.abbreviation_pattern(abbreviation)
      abbreviation.split(/(?<=\.)(?=.)/).map { |part| Regexp.escape(part) }.join('[[:space:]]?')
    end
    ABBREVIATION_PATTERNS = ABBREVIATIONS.keys.sort_by { |key| -key.length }.map { |key| abbreviation_pattern(key) }
    # "Kieswetboek", "Spoorcodex", "Sozialstrafgesetzbuch": the hint is read in any case.
    CODE_HINT = /wetboek|code|grondwet|constitution|codex|verfassung|gesetzbuch|#{ABBREVIATION_PATTERNS.join('|')}/i
    CODE_FOUND = %r{
      (?<![[:alpha:]])(?<code>#{CODES.keys.sort_by { |name| -name.length }.map { |name| code_pattern(name) }.join('|')})(?![[:alpha:]])
      |
      (?<![[:alpha:].\-/])(?<!KB[[:space:]])(?<!K\.B\.[[:space:]])
      (?<code>#{ABBREVIATION_PATTERNS.join('|')})(?![[:alpha:]\-/])
    }x
    # A code named without an article is read only after a determiner ("van de Grondwet", "à la Constitution", "du Code
    # des sociétés et des associations", "gemäß der Verfassung"): "Constitution d'une société" at the start of a
    # sentence is not the code.
    DETERMINER_BEFORE = /#{NOT_AFTER_LETTER}(?:de|het|la|le|du|au|der|die|das|des|dem|den|l#{APOSTROPHE})[[:space:]]*\z/i

    LINK_CLASSES = 'text-(--link-color) hover:text-(--link-hover-color) hover:underline'
    MONTH_WORD = /#{MONTHS.keys.map { |month| Regexp.escape(month) }.join('|')}/i
    # The acts whose article titles one page reads for its article links, at most.
    MAX_ANCHOR_ACTS = 60

    # The acts of one language by date, and the article anchors of the acts whose articles are cited. rows: [numac,
    # date (YYYY-MM-DD), title]; anchors: { numac => Set of article ids such as "art-39" }; own_numac: the page's act,
    # whose own articles are linked on the page and which is not linked to itself.
    class Index
      # held: on a German page, the cited codes that have a German text (prefetch_law_citations), for #code_act.
      attr_accessor :anchors, :own_numac, :language_id, :held

      def initialize(rows, anchors: {}, own_numac: nil, language_id: 1)
        @by_date = rows.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |(numac, date, title), hash|
          normalized = LawCitationLinking.normalize(title)
          next if normalized.match?(NOT_THE_ACT)

          hash[date.to_s] << [numac.to_s, title.to_s, LawCitationLinking.title_rest(normalized)]
        end
        @anchors = anchors
        @own_numac = own_numac.to_s
        @language_id = language_id
      end

      # The one part of a cited code whose page has the article, as [numac, the code's name], or nil.
      def code_part(name, anchor)
        numacs = LawCitationLinking.code_numacs(name)
        return if renumbered_constitution?(numacs)
        # A renumbered code's former number: the code, without the article (renumbered_act?).
        return code_act(name) if renumbered?(numacs)

        holding = numacs.select { |numac| article_id(numac, anchor) }
        holding.size == 1 ? [holding.first, LawCitationLinking.code_title(name, language_id)] : nil
      end

      # The id the act's page gives the article, or nil: the anchor itself ("art-39"), or for a first article the
      # French "art-1er" (Justel titles it "Art. 1er", and the text cites "l'article 1er").
      def article_id(numac, anchor)
        ids = anchors.fetch(numac, nil)
        return unless ids
        return anchor if ids.include?(anchor)
        return 'art-1er' if anchor == 'art-1' && ids.include?('art-1er')

        # A letter's number cited with a dot or a hyphen ("D.53", "D-4") where Justel titles it without ("Art.D53"),
        # or the other way round.
        [anchor.sub(/\Aart-([a-z])-(?=\d)/, 'art-\1'), anchor.sub(/\Aart-([a-z])(?=\d)/, 'art-\1-')]
          .find { |other| other != anchor && ids.include?(other) }
      end

      # A code named without an article, as [numac, the code's name], when the code is one act (the Flemish Spatial
      # Planning Code, the Code of Companies and Associations, the Social Criminal Code, the Constitution), or a
      # Walloon code whose first part is the code itself (MAIN_PART_CODES). Another code in parts has no one page to
      # lead to.
      def code_act(name)
        numacs = LawCitationLinking.code_numacs(name)
        return if renumbered_constitution?(numacs) || !LawCitationLinking.named_alone?(numacs)
        # A German page leads only to a German text.
        return if language_id.to_i == 3 && !held.to_a.include?(numacs.first)

        [numacs.first, LawCitationLinking.code_title(name, language_id)]
      end

      # The page's act is from before the coordinated Constitution of 17 February 1994, which renumbered every article:
      # its references to the Constitution are not linked, its own text calls the former one by that name.
      def renumbered_constitution?(numacs)
        numacs.equal?(CONSTITUTION) && renumbered?(numacs)
      end

      # The page's act is from before a code's renumbering (RENUMBERED_UNTIL): the article numbers it gives are the
      # former ones, so its references to that code's articles are not linked.
      def renumbered?(numacs)
        until_year = RENUMBERED_UNTIL.find { |code, _year| code.equal?(numacs) }&.last
        !until_year.nil? && own_numac[/\A\d{4}/].to_i.between?(1800, until_year)
      end

      # The act is one of those codes, so the article a citation of it gives is not linked.
      def renumbered_act?(numac) = RENUMBERED_UNTIL.keys.any? { |code| code.include?(numac) && renumbered?(code) }

      # The one act a citation names, as [numac, title], or nil (dated_act); for an act whose text Justel holds under
      # another NUMAC (REPLACED_BY), that text with the code's name in the page's language.
      def resolve(kind, date, subject)
        found = dated_act(kind, date, subject)
        names = found && REPLACED_BY[found.first]
        return found unless names

        [LawCitationLinking.code_numacs(names.first).first, language_id.to_i == 2 ? names.last : names.first]
      end

      # The acts of the citation's date and kind; when the citation gives a subject, those whose title holds it. A
      # subject that opens with "betreffende", "relative" and the like must agree; other words after the date
      # ("précitée", "en") only help when they do. A German act needs a subject that agrees: the corpus holds German
      # texts of only some acts (of 173 dated citations in 186 random German articles, 61 named a date with no German
      # act of that kind; 8 December 2026), so the only German act of a date may not be the one cited.
      def dated_act(kind, date, subject)
        kind = LawCitationLinking.normalize(kind)
        kind = GERMAN_KINDS.fetch(kind, kind)
        family = (@by_date[date] || []).select { |_numac, _title, rest| LawCitationLinking.kind_matches?(kind, rest) }
        return if family.empty?

        words, opened = LawCitationLinking.subject_words(subject)
        # "betreffende de arbeidsovereenkomsten" gives one word; other text needs two ("précitée" is not a subject).
        if words.size >= (opened ? 1 : 2)
          agreeing = LawCitationLinking.agreeing(family, words, opened)
          return LawCitationLinking.only(agreeing, kind) if agreeing.any? || opened
        end
        LawCitationLinking.only(family, kind) unless language_id.to_i == 3
      end
    end

    # Reads, once per render of a page's articles, what their citations need: the acts of every date the texts cite
    # (one query on the language and date index), then the article titles of the acts an article reference resolves
    # to. Sets @law_citation_index for linkify_law_citations; nil when the texts cite nothing or the tables cannot be
    # read, and then nothing is linked.
    def prefetch_law_citations(texts, language_id, own_numac: nil)
      @law_citation_index = nil
      citations = texts.flat_map { |text| LawCitationLinking.scan_citations(text.to_s) }
      codes = texts.flat_map { |text| LawCitationLinking.scan_code_citations(text.to_s) }
      return if citations.empty? && codes.empty?

      dates = citations.map { |cite| cite[:date] }.uniq
      rows = if dates.empty?
               []
             else
               Legislation.where(language_id: language_id, date: dates)
                          .pluck(:numac, :date, Arel.sql('substr(title, 1, 600)'))
             end
      index = Index.new(rows, own_numac: own_numac, language_id: language_id)
      cited = citations.filter_map do |cite|
        cite[:lead]&.[](:number) && index.resolve(cite[:kind], cite[:date], cite[:subject])&.first
      end
      # A code named without an article needs no article titles; on a German page, only whether it has a German text.
      parts = codes.select { |cite| cite[:lead][:number] }.flat_map { |cite| LawCitationLinking.code_numacs(cite[:code]) }
      index.anchors = law_citation_anchors((cited.uniq.first(MAX_ANCHOR_ACTS) + parts).uniq, language_id)
      alone = codes.reject { |cite| cite[:lead][:number] }
                   .filter_map { |cite| LawCitationLinking.code_numacs(cite[:code]).first }.uniq
      index.held = Legislation.where(language_id: 3, numac: alone).pluck(:numac).to_set if language_id.to_i == 3 && alone.any?
      @law_citation_index = index
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("prefetch_law_citations: #{e.class}: #{e.message}")
      @law_citation_index = nil
    end

    # { numac => Set of the article ids its page gives, "art-39" } for the given acts, from the article titles, or the
    # opening of the text where a title names no article (as LawsHelper#article_permalink_for does), with the general
    # id a Community's version also answers to (ApplicationHelper#article_link_ids).
    def law_citation_anchors(numacs, language_id)
      return {} if numacs.empty?

      Article.where(language_id: language_id, content_numac: numacs).where("article_type IS NULL OR article_type <> 'LNK'")
             .pluck(:content_numac, :article_title, Arel.sql('substr(article_text, 1, 40)'))
             .each_with_object({}) do |(numac, title, head), anchors|
        ids = article_link_ids(title).presence || article_link_ids(head)
        (anchors[numac] ||= Set.new).merge(ids) if ids.any?
      end
    end

    # One article's HTML with its citations linked from @law_citation_index (see prefetch_law_citations). Text inside
    # a tag or an existing link is left as it is.
    def linkify_law_citations(html, index = @law_citation_index)
      return html if index.nil? || html.blank?

      source = html.to_str
      return html unless source.match?(MONTH_WORD) || source.match?(CODE_HINT)

      depth = 0
      linked = source.split(/(<[^>]*>)/).map do |part|
        if part.start_with?('<')
          depth += 1 if part.match?(/\A<a[[:space:]>]/i)
          depth -= 1 if depth.positive? && part.match?(%r{\A</a[[:space:]]*>}i)
          part
        else
          depth.zero? ? link_law_citations_in_text(part, index) : part
        end
      end.join
      html.html_safe? ? linked.html_safe : linked
    end

    # One run of text between tags, already escaped, with each citation the index resolves linked: the act from its
    # kind to its date ("wet van 3 juli 1978") or a code's name, and the article named before it ("artikel 39") when
    # that act's page has the article. A code in parts is linked only through one of its articles. On the page's own
    # act only the article is linked, as an anchor on the page.
    def link_law_citations_in_text(text, index)
      out = +''
      cursor = 0
      citations = LawCitationLinking.scan_citations(text) + LawCitationLinking.scan_code_citations(text)
      citations.sort_by { |cite| cite[:core].begin }.each do |cite|
        next if cite[:core].begin < cursor

        numac, title = law_citation_act(cite, index)
        next unless numac

        range, anchor = law_citation_article(cite, numac, index)
        if range && range.begin >= cursor
          out << text[cursor...range.begin] << law_citation_link(text[range], numac, title, index, anchor: anchor)
          cursor = range.end
        end
        next if numac == index.own_numac

        out << text[cursor...cite[:core].begin] << law_citation_link(text[cite[:core]], numac, title, index)
        cursor = cite[:core].end
      end
      out << text[cursor..].to_s
    end

    # The act a citation names, as [numac, title]: by its kind and date, the part of the code holding its article, or a
    # code named without an article.
    def law_citation_act(cite, index)
      return index.resolve(cite[:kind], cite[:date], cite[:subject]) unless cite[:code]

      number = cite[:lead][:number]
      return index.code_act(cite[:code]) unless number

      index.code_part(cite[:code], "art-#{normalize_article_token(number)}")
    end

    # The range of the article reference before a citation ("artikel 39") and its anchor on the act's page, when the
    # page has that article.
    def law_citation_article(cite, numac, index)
      lead = cite[:lead]
      number = lead && lead[:number]
      return if number.nil? || index.renumbered_act?(numac)

      anchor = index.article_id(numac, "art-#{normalize_article_token(number)}")
      return unless anchor

      [(cite[:lead_start] + lead.begin(:article))...(cite[:lead_start] + lead.end(:article)), anchor]
    end

    def law_citation_link(text, numac, title, index, anchor: nil)
      href = if anchor && numac == index.own_numac
               "##{anchor}"
             else
               "#{law_path(numac, language_id: index.language_id)}#{"##{anchor}" if anchor}"
             end
      %(<a href="#{ERB::Util.html_escape(href)}" class="#{LINK_CLASSES}" ) +
        %(title="#{ERB::Util.html_escape(LawCitationLinking.display_title(title))}" ) +
        %(data-law-citation="#{ERB::Util.html_escape(numac)}">#{text}</a>)
    end

    # The functions on text and titles, kept off the view: as module functions they would become private methods of
    # every view (one of them was named kind_of?).
    class << self
      # A title as a link's tooltip: without Justel's notes ("(NOTA : ...", "<Opschrift gewijzigd ...").
      def display_title(title)
        title.to_s.sub(/[[:space:]]*\((?:NOTA|NOTE)\b.*\z/mi, '').sub(/[[:space:]]*<.*\z/m, '').squish.truncate(200)
      end

      def normalize(text)
        I18n.transliterate(text.to_s.unicode_normalize(:nfc), replacement: '').downcase.gsub(/[[:space:]]+/, ' ').strip
      rescue StandardError
        text.to_s.downcase.gsub(/[[:space:]]+/, ' ').strip
      end

      # A title without its date: "3 juli 1978. - wet betreffende ...", "(1978-07-03) wet betreffende ..." and the
      # German "3. juli 1978 - gesetz uber ..." give "wet betreffende ..." and "gesetz uber ...".
      # Justel's notes after the title ("(nota : ...", "<opschrift gewijzigd ...") are left out too.
      def title_rest(normalized_title)
        normalized_title.sub(/\A\(\d{4}-\d{2}-\d{2}\)[[:space:]]*/, '')
                        .sub(/\A\d{1,2}(?:er|\.)?[[:space:]]+[[:alpha:]]+[[:space:]]+\d{4}\.?[[:space:]]*-[[:space:]]*/, '')
                        .sub(/[[:space:]]*(?:\((?:nota|note)\b|<).*\z/, '')
      end

      def exact_kind?(kind, rest) = rest.match?(/\A#{Regexp.escape(kind)}(?![[:alpha:]-])/)

      # The title is of the cited kind: exactly, or as one of its family. A generic kind ("besluit", "arrêté",
      # "Erlass") stands for every kind of decision; "wet", "loi" and "Gesetz" for every law ("organieke wet",
      # "programmawet", "loi spéciale", "loi-programme", "Programmgesetz"); "Dekret" for "Programmdekret".
      def kind_matches?(kind, rest)
        return true if exact_kind?(kind, rest)

        case kind
        when 'besluit' then rest.match?(/\A(?:[[:alpha:]]+[[:space:]]+)?besluit(?![[:alpha:]])/)
        when 'arrete' then rest.match?(/\Aarrete(?![[:alpha:]])/)
        when 'wet' then rest.match?(/\A(?:[[:alpha:]]+[[:space:]]+)?[[:alpha:]]*wet(?![[:alpha:]])/)
        when 'loi' then rest.match?(/\A(?:[[:alpha:]]+[[:space:]]+)?loi(?![[:alpha:]])/)
        when 'gesetz' then rest.match?(/\A(?:[[:alpha:]]+[[:space:]]+)?[[:alpha:]]*gesetz(?![[:alpha:]])/)
        when 'erlass' then rest.match?(/\A(?:[[:alpha:]]+[[:space:]]+)?erlass(?![[:alpha:]])/)
        when 'dekret' then rest.match?(/\A[[:alpha:]]*dekret(?![[:alpha:]])/)
        else false
        end
      end

      # One act out of pool: the only one, the only one of exactly the cited kind, or the act whose versions the pool
      # holds.
      def only(pool, kind)
        return pool.first.first(2) if pool.size == 1

        exact = pool.select { |_numac, _title, rest| exact_kind?(kind, rest) }
        return exact.first.first(2) if exact.size == 1

        versions_of_one(pool)
      end

      # The versions Justel keeps of one act for a region or a period carry a letter in its NUMAC (1976A70810,
      # 1976B70810, 1976C70810 beside 1976070810, the organic law on the public centres for social welfare): when the
      # pool is that act and its versions, the act.
      def versions_of_one(pool)
        bases = pool.map { |numac, _title, _rest| numac.sub(/\A(\d{4})[A-Z](\d{5})\z/, '\10\2') }.uniq
        return unless bases.size == 1

        pool.find { |numac, _title, _rest| numac == bases.first }&.first(2)
      end

      # The words a citation gives after its date, as [up to SUBJECT_WORDS words other than STOP_WORDS, whether they
      # open with a subject word such as "betreffende" or "relative" (left out)].
      def subject_words(subject)
        words = normalize(subject).split(/[^[:alnum:]]+/).reject(&:empty?)
        opened = SUBJECT_OPENERS.include?(words.first)
        words = words.drop(1) if opened
        [words.reject { |word| STOP_WORDS.include?(word) }.first(SUBJECT_WORDS), opened]
      end

      # The acts whose titles hold the subject: its first two words in order. When none does and the citation opened
      # its subject ("betreffende", "relative"), those whose own subject begins with its first word, since the text
      # often runs on into its sentence ("betreffende de arbeidsovereenkomsten wordt opgeheven"). A first word found
      # elsewhere in a title is not enough: "relative au statut des entreprises d'investissement" is not the law
      # "modifiant la loi du 22 décembre 1989 relative au statut des miliciens" (measured on the sample, 8 December).
      def agreeing(family, words, opened)
        if words.size >= 2
          both = family.select { |_numac, _title, rest| subject_agrees?(words.first(2), rest) }
          return both if both.any? || !opened
        end
        family.select { |_numac, _title, rest| subject_start(rest) == words.first }
      end

      # The first word of a title's subject: the first word after its first subject word, STOP_WORDS left out.
      def subject_start(rest)
        words = rest.split(/[^[:alnum:]]+/).reject(&:empty?)
        at = words.index { |word| SUBJECT_OPENERS.include?(word) }
        at && words.drop(at + 1).find { |word| !STOP_WORDS.include?(word) }
      end

      # The title holds the citation's words in order among its first ten words other than STOP_WORDS.
      def subject_agrees?(words, rest)
        title_words = rest.split(/[^[:alnum:]]+/).reject { |word| word.empty? || STOP_WORDS.include?(word) }.first(10)
        title_words.each_cons(words.size).include?(words)
      end

      # The acts of a code named as written in a text ("Code d&#39;instruction criminelle", "GERECHTELIJK WETBOEK", "Ger. W.").
      def code_numacs(name)
        @code_numacs ||= CODES.merge(ABBREVIATIONS.transform_values { |names| CODES.fetch(names.first) })
                              .transform_keys { |key| code_key(key) }
        @code_numacs.fetch(code_key(name), [])
      end

      def code_key(name) = normalize(name.to_s.gsub(/&#?[[:alnum:]]+;/, ' ')).gsub(/[^[:alnum:]]+/, '')

      def abbreviation?(name) = !abbreviation_names(name).nil?

      # A code that can be linked when named without an article: one act, or a Walloon code whose first part is the
      # code itself (Index#code_act).
      def named_alone?(numacs) = numacs.size == 1 || MAIN_PART_CODES.any? { |code| code.equal?(numacs) }

      # The Dutch and French names of the code an abbreviation stands for, or nil.
      def abbreviation_names(name)
        @abbreviation_names ||= ABBREVIATIONS.transform_keys { |key| code_key(key) }
        @abbreviation_names[code_key(name)]
      end

      # The tooltip of a code's link: the name as the text writes it, or for an abbreviation the code's name in the
      # page's language ("VCRO" shows "Vlaamse Codex Ruimtelijke Ordening").
      def code_title(name, language_id)
        names = abbreviation_names(name)
        return name unless names

        language_id.to_i == 2 ? names.last : names.first
      end

      # The codes a text names right after an article ("artikel 1.1.2, 7°, van de Vlaamse Codex Ruimtelijke Ordening",
      # "l'article 1382 du Code civil", "art. 404 Ger. W."), and the codes of one act named after a determiner ("het
      # Wetboek van vennootschappen en verenigingen", "de VCRO"): [{ core: range of the name, code:, lead:
      # (CITATION_LEAD or ABBREVIATION_LEAD match), lead_start: }].
      def scan_code_citations(text)
        return [] unless text.match?(CODE_HINT)

        found = []
        text.scan(CODE_FOUND) do
          name = Regexp.last_match
          before = text[[0, name.begin(0) - 160].max...name.begin(0)]
          lead = before.match(abbreviation?(name[:code]) ? ABBREVIATION_LEAD : CITATION_LEAD)
          next unless lead
          next unless lead[:number] || (named_alone?(code_numacs(name[:code])) && before.match?(DETERMINER_BEFORE))

          found << { core: name.begin(0)...name.end(0), code: name[:code], lead: lead,
                     lead_start: name.begin(0) - before.length }
        end
        found
      end

      # The citations in a text segment: [{ core: range of kind to date, kind:, date: (YYYY-MM-DD), subject: (the text
      # after the date to its first punctuation), lead: (CITATION_LEAD match in the text before), lead_start: }], in
      # order.
      def scan_citations(text)
        citations = []
        text.scan(DATE_FOUND) do
          found = Regexp.last_match
          citation = citation_at(text, found)
          citations << citation if citation
        end
        citations
      end

      def citation_at(text, found)
        month = MONTHS[found[:month].downcase]
        day = found[:day].to_i
        return unless month && day.between?(1, 31) && !text[found.begin(0) - 1].to_s.match?(/[[:alnum:]]/)
        return unless text[[0, found.begin(0) - 16].max...found.begin(0)].match?(CONNECTOR_BEFORE)

        window = [0, found.begin(0) - 120].max
        kind = text[window...found.begin(0)].match(KIND_BEFORE)
        return unless kind

        start = window + kind.begin(0)
        before = text[[0, start - 160].max...start]
        { core: start...found.end(0), kind: kind[:kind],
          date: format('%<year>04d-%<month>02d-%<day>02d', year: found[:year].to_i, month: month, day: day),
          subject: text[found.end(0), 160].to_s.sub(/\A[[:space:]]+/, '')[/\A[^,;:.()\[\]<>]*/].to_s,
          lead: before.match(CITATION_LEAD), lead_start: start - before.length }
      end
    end
  end
end
