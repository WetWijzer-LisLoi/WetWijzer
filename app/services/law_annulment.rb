# frozen_string_literal: true

# The judicial annulment status of an act (Sol 2026-11-30 19:29:12Z, decisions 1 to 4): one evidence-bearing resolver
# for the law page, the legislation result rows and the flexi-job source scope of the assistant.
#
# The evidence is the act's two current full titles (NL and FR), whose Justel notes record an annulment, and a short
# list of annulments read in the judgment itself (VERIFIED). A note annuls the act as a whole when it opens with the
# annulment, or with the judgment and names the act itself, and no note in either language limits it to articles,
# words, another act or a suspension. Only a note that names a court gives the status: an annulment by another act
# ("Vernietigd door KB van 01-12-1975", 1954040805) or a republication notice ("annulé par le texte paru au M.B.",
# 1993003046) gets none. A clause that maintains effects stays in the note and is never read as a limit. The titles of
# a page or candidate set are read in one query (Resolver#preload).
#
# Ported from the rule checked on the 1,647 acts whose NL or FR production title holds an annulment word (2026-11-30;
# Sol 19:43:17Z reproduced its counts), with the wordings found since: the preamble of a later decree (1998016197,
# 1998016198), a French "Note :" without its opening bracket (2015000100, 2017010773) and a Dutch note that opens with
# "Arrest van de Raad van State" (2017011765). Python's \w, \b and \s are Unicode-aware and Ruby's are ASCII, so W
# (a letter, digit or underscore), B_START and B_END (word boundaries on that class) and S ([[:space:]]) spell them out.
module LawAnnulment
  W = '[\p{L}\p{N}_]'
  B_START = "(?<!#{W})".freeze
  B_END = "(?!#{W})".freeze
  S = '[[:space:]]'
  LANGUAGES = [1, 2].freeze

  def self.rx(source)
    Regexp.new(source, Regexp::IGNORECASE)
  end

  KIND_NL = "(?:wet|programmawet|besluit|koninklijk#{S}+besluit|kb|regentsbesluit|ministerieel#{S}+besluit|decreet|" \
            'ordonnantie|verordening|belsuit|beluit|tekst)'.freeze
  QUALIFIER_NL = "(?:(?:onderhavige?|huidige?|voornoemde?|genoemde?|bovenvermelde?)#{S}+)?".freeze
  KIND_FR = "(?:loi|arrêté(?:#{S}+royal|#{S}+ministériel)?|décret|ordonnance|règlement|texte)".freeze
  # A note opens with a bracket, "<" or "&lt;", or with "Note :" glued to the title ("des étrangersNote : annulé ...").
  LEAD = "(?:(?:\\(|<|&lt;)#{S}*(?:nota|note)?#{S}*\\d*#{S}*:?|(?:nota|note)#{S}*:)#{S}*".freeze
  OPEN = rx(
    "#{LEAD}(?<a>(?:vernietigd|vernietiging|geannuleerd|nietig#{S}+verklaard)#{S}+(?:door|bij)#{B_END}|" \
    "annul(?:é|e|ée|és|ées|ation)#{S}+par#{B_END}|" \
    "(?:arrêté|besluit|wet|loi|décret|decreet)#{S}+(?:annulée?|vernietigd)#{S}+(?:par|door|bij)#{B_END})" \
    "|#{LEAD}(?<b>bij#{S}+(?:zijn#{S}+|het#{S}+)?arrest(?:en)?#{B_END}|par#{S}+(?:son#{S}+|ses#{S}+|un#{S}+)?arr[êe]t[ée]?s?#{B_END}|" \
    "het#{S}+arrest#{B_END}|l['’]#{S}*arr[êe]t#{B_END}|arrest#{B_END}|" \
    "(?:volgens|d['’]après)#{S}+(?:de|le)#{S}+pr[ée]ambule#{B_END})"
  )
  NEXT_NOTE = rx("\\((?:nota|note)#{B_END}")
  EFFECTS = rx(
    "(?:(?:,#{S}*)?(?:maar|en|mais|et)#{S}+)?(?:handhaaft#{S}+(?:de#{S}+)?gevolgen|(?:de#{S}+)?gevolgen#{S}+(?:worden|zijn|blijven)#{B_END}" \
    "|maintient#{S}+(?:les#{S}+)?effets|(?:les#{S}+)?effets#{S}+(?:de#{S}+[^.;]{0,80}?)?(?:sont|seront|restent)#{S}+" \
    "(?:[àa]#{S}+considérer#{S}+comme#{S}+)?maintenus)[^.;)]*"
  )
  LIMITS = rx(
    "gedeeltelijk|in#{S}*zoverre|in#{S}+de#{S}+mate|voor#{S}+zover|behalve|met#{S}+uitzondering|" \
    "#{B_START}wat#{B_END}[^.;]{0,80}#{B_START}betreft|#{B_START}inzake#{B_END}|" \
    "en#{S}+ce#{S}+qu|en#{S}+tant#{S}+(?:seulement#{S}+)?qu|dans#{S}+la#{S}+mesure|partiel|#{B_START}sauf#{B_END}|" \
    "[àa]#{S}+l['’]#{S}*exception|pour#{S}+autant|" \
    "#{B_START}artikel(?:en)?#{B_END}|#{B_START}art\\.#{S}*\\d|#{B_START}l['’]#{S}*article#{B_END}|#{B_START}les#{S}+articles#{B_END}|" \
    "#{B_START}divers#{S}+articles#{B_END}|#{B_START}verschillende#{S}+artikelen#{B_END}|#{B_START}de#{S}+woorden#{B_END}|" \
    "#{B_START}les#{S}+mots#{B_END}|#{B_START}suspendu|#{B_START}suspend#{B_END}|#{B_START}geschorst#{B_END}"
  )
  # A sentence ends only after a word of three letters or a number, so "B.S." and "M.B." never cut a note.
  SENTENCE_BREAK = Regexp.new("(?:(?<=[a-zà-ÿ]{3}\\.)|(?<=\\d\\.))#{S}*(?=[A-ZÀ-Ý])")
  EFFECTS_WORD = rx("#{B_START}(?:les#{S}+effets|de#{S}+gevolgen)#{B_END}[^.]{0,160}?#{B_START}(?:sont|seront|restent|worden|zijn|blijven)#{B_END}" \
                    "[^.]{0,60}?#{B_START}(?:maintenus|gehandhaafd)")
  # Justel's citation of the judgment's own article ("du 07-04-1950, art. 1 ;") is no article of the act.
  SOURCE_ARTICLE = rx("((?:\\d{1,2}-\\d{1,2}-\\d{4}|\\d{4}-\\d{2}-\\d{2}/\\d+))#{S}*,#{S}*art\\.#{S}*(?:\\d+|M)#{B_END}" \
                      "(?=#{S}*(?:[;)>]|&gt;|\\z))")
  REPLACED = rx("#{B_START}(?:vervangen|vervangt|remplac[ée]e?s?|remplace)#{B_END}")
  OBJECT_NL = rx("#{B_START}(?:dit|deze)#{S}+#{KIND_NL}#{B_END}[^.;()]{0,30}?#{B_START}vernietigdt?#{B_END}|" \
                 "#{B_START}(?:de|het)#{S}+#{QUALIFIER_NL}#{KIND_NL}#{S}+vernietigdt?#{B_END}|" \
                 "#{B_START}vernietigt#{S}+(?:dit|deze|de|het)#{S}+#{QUALIFIER_NL}#{KIND_NL}#{B_END}|" \
                 "#{B_START}onderhavige?#{S}+#{KIND_NL}#{B_END}[^.;()]{0,30}?#{B_START}vernietigd#{B_END}")
  OBJECT_FR = rx(
    "#{B_START}annul#{W}*#{S}+(?:la#{S}+présente#{S}+(?:loi|ordonnance)|le#{S}+présent#{S}+(?:arrêté|décret|règlement|texte)|" \
    "(?:cet|cette|ce)#{S}+#{KIND_FR}#{B_END}|(?:ledit|ladite)#{S}+#{KIND_FR}#{B_END}|" \
    "(?:la#{S}+loi|le#{S}+décret|l['’]#{S}*arrêté|l['’]#{S}*ordonnance)#{B_END}(?!#{S}+(?:du|de#{S}+la|royal|ministériel|n°|\\d)))|" \
    "#{B_START}(?:le#{S}+présent|la#{S}+présente)#{S}+(?:#{KIND_FR}|arr[êe]?t[ée])#{B_END}[^.;()]{0,40}?" \
    "#{B_START}(?:a|ont)#{S}+été#{S}+annul"
  )
  MONTHS = { 'januari' => 1, 'janvier' => 1, 'februari' => 2, 'février' => 2, 'fevrier' => 2, 'maart' => 3, 'mars' => 3,
             'april' => 4, 'avril' => 4, 'mei' => 5, 'mai' => 5, 'juni' => 6, 'juin' => 6, 'juli' => 7, 'juillet' => 7,
             'augustus' => 8, 'août' => 8, 'aout' => 8, 'september' => 9, 'septembre' => 9, 'oktober' => 10,
             'octobre' => 10, 'november' => 11, 'novembre' => 11, 'december' => 12, 'décembre' => 12,
             'decembre' => 12 }.freeze
  DATE = rx("#{B_START}(\\d{1,2})(?:er)?#{S}+(#{MONTHS.keys.join('|')})#{S}+(\\d{4})#{B_END}")
  NUMERIC_DATE = %r{(?<![\d/.-])(\d{1,2})[-./](\d{1,2})[-./](\d{4})(?![\d/])}
  OWN_DATE_OBJECT = "#{B_START}(?:het|de|l['’])#{S}*(?:besluit|arrêté|wet|loi|decreet|décret|ordonnantie|ordonnance)#{B_END}" \
                    "[^.;()]{0,60}?#{B_START}(?:van|du)#{S}+".freeze
  OWN_DATE_OBJECT_AT_END = rx("#{OWN_DATE_OBJECT}\\z")
  COURT = rx("#{B_START}arr(?:est|êt|et|êté)#{W}*|#{B_START}ARVS#{S}*\\d|#{B_START}ACE#{S}*\\d|#{B_START}AGH#{S}*\\d|" \
             "#{B_START}ACC#{S}*\\d|#{B_START}CE#{S}+n°|raad#{S}+van#{S}+state|conseil#{S}+d['’]#{S}*[ée]tat|" \
             "grondwett#{W}*#{S}+hof|arbitragehof|cour#{S}+(?:constitutionnelle|d['’]#{S}*arbitrage)")
  COUNCIL_OF_STATE = rx("raad#{S}+van#{S}+state|conseil#{S}+d['’]#{S}*[ée]tat|#{B_START}A?RVS#{S}*\\d|#{B_START}ACE#{S}*\\d|" \
                        "#{B_START}CE#{S}+n°")
  CONSTITUTIONAL_COURT = rx("grondwett#{W}*#{S}+hof|arbitragehof|cour#{S}+(?:constitutionnelle|d['’]#{S}*arbitrage)|" \
                            "#{B_START}AGH#{S}*\\d|#{B_START}ACC#{S}*\\d")
  BY_ACT = rx("(?:vernietigd|vernietiging|geannuleerd)#{S}+(?:door|bij)#{S}+(?:het#{S}+)?" \
              "(?:#{B_START}KB#{B_END}|koninklijk#{S}+besluit|ministerieel#{S}+besluit)|" \
              "annul(?:é|e|ée|és|ées|ation)#{S}+par#{S}+(?:le#{S}+|l['’]#{S}*)?" \
              "(?:#{B_START}AR#{B_END}|arr[êe]t[ée]#{S}+royal|arr[êe]t[ée]#{S}+minist|texte#{B_END})")
  JUDGMENT_NUMBER = rx("#{B_START}(?:nr\\.?|n°|no\\.?|nrs\\.?)#{S}*(\\d{1,3}(?:\\.\\d{3})+|\\d{4,6}|\\d{1,3}/\\d{2,4})")
  ANNULMENT_WORD = rx('vernietig|annul|nietig|geannuleerd')

  # Read in the judgment itself, in full, from the production jurisprudence corpus (2026-11-30). The titles of the first
  # two give the annulment only through the preamble of a later decree; the Dutch title of the third says "gewijzigd"
  # where the French says "annulé"; the notes of the fourth say nothing about the effects the Court maintained.
  Judgment = Data.define(:court, :number, :date, :ecli, :effects)
  Effects = Data.define(:text, :lang)
  # Constitutional Court 53/2020, 23 April 2020: annuls the law of 18 July 2018 and the law of 30 October 2018 that
  # amended it (2018205624; Sol 21:55:34Z), and maintains the effects for the services performed until 31 December 2020.
  JUDGMENT_53_2020 = Judgment.new(
    court: :constitutional_court, number: '53/2020', date: Date.new(2020, 4, 23), ecli: 'ECLI:BE:GHCC:2020:ARR.053',
    effects: Effects.new(text: 'maintient les effets des dispositions annulées pour les prestations fournies jusqu’au ' \
                               '31 décembre 2020 inclus', lang: 'fr')
  )
  VERIFIED = {
    # Council of State 78.998, 26 February 1999, Artikel 1: both decrees of 10 and 19 August 1998 "worden vernietigd".
    '1998016197' => Judgment.new(court: :council_of_state, number: '78.998', date: Date.new(1999, 2, 26),
                                 ecli: 'ECLI:BE:RVSCE:1999:ARR.78.998', effects: nil),
    '1998016198' => Judgment.new(court: :council_of_state, number: '78.998', date: Date.new(1999, 2, 26),
                                 ecli: 'ECLI:BE:RVSCE:1999:ARR.78.998', effects: nil),
    # Council of State 112.537, 13 November 2002, Article 1er: the royal decree of 18 December 1998 as a whole, although
    # the requests aimed in particular at its article 14.
    '1998121850' => Judgment.new(court: :council_of_state, number: '112.537', date: Date.new(2002, 11, 13),
                                 ecli: 'ECLI:BE:RVSCE:2002:ARR.112.537', effects: nil),
    '2018040291' => JUDGMENT_53_2020,
    '2018205624' => JUDGMENT_53_2020
  }.freeze

  # A note of the act's own title that annuls it as a whole by a court. date_conflict: the first date after the
  # judgment's number comes before the act's own date (1989014229, 2006011340), so the date is not shown.
  Note = Data.define(:language_id, :text, :number, :date_conflict)
  Status = Data.define(:numac, :annulled, :court, :notes, :judgment) do
    def annulled? = annulled
  end

  module_function

  def own_date(title)
    match = DATE.match(title[0, 40].to_s)
    match && [match[1].to_i, MONTHS.fetch(match[2].downcase), match[3].to_i]
  end

  def note_end(title, start)
    limit = [title.length, start + 600].min
    if title[start, 4].casecmp?('&lt;')
      found = title.downcase.index('&gt;', start)
      return found && found < limit ? found + 4 : limit
    end
    if title[start] == '<'
      found = title.index('>', start)
      return found && found < limit ? found + 1 : limit
    end
    # A "Note :" without its opening bracket ends at the first closing one.
    return [title.index(')', start)&.+(1) || limit, limit].min unless title[start] == '('

    depth = 0
    (start...limit).each do |index|
      case title[index]
      when '(' then depth += 1
      when ')'
        depth -= 1
        return index + 1 if depth.zero?
      end
    end
    limit
  end

  def notes(title)
    finished = 0
    title.to_enum(:scan, OPEN).map { Regexp.last_match }.filter_map do |match|
      start = match.begin(0)
      next if start < finished # an opening inside a note already read

      finished = note_end(title, start)
      body = title[start...finished]
      following = body.index(NEXT_NOTE, match.end(0) - start)
      body = body[0...following] if following
      [match[:a] ? :a : :b, body]
    end
  end

  def without_effects(body)
    body = body.gsub(SOURCE_ARTICLE, '\1')
    sentences = body.split(SENTENCE_BREAK)
    kept = sentences.first(1) + sentences.drop(1).grep_v(EFFECTS_WORD)
    kept.join(' ').gsub(EFFECTS, ' ')
  end

  def names_itself?(body, date)
    return true if body.match?(OBJECT_NL) || body.match?(OBJECT_FR)
    return false unless date && body.match?(ANNULMENT_WORD)

    body.to_enum(:scan, DATE).map { Regexp.last_match }.any? do |mentioned|
      [mentioned[1].to_i, MONTHS.fetch(mentioned[2].downcase), mentioned[3].to_i] == date &&
        body[[mentioned.begin(0) - 90, 0].max...mentioned.begin(0)].match?(OWN_DATE_OBJECT_AT_END)
    end
  end

  def verdict(form, body, date)
    return :unclear if form == :b && !names_itself?(body, date)
    return :limited if without_effects(body).match?(LIMITS)

    :whole
  end

  def authority(body)
    return :replaced_publication if body.match?(REPLACED)
    return :another_act if body.match?(BY_ACT)

    body.match?(COURT) ? :court : :unnamed
  end

  def language_verdict(found)
    return :no_note if found.empty?

    kinds = found.map { |note| note[:verdict] }
    return :limited if kinds.include?(:limited)
    return :whole if kinds.include?(:whole)

    :unclear
  end

  # titles: { 1 => the Dutch title, 2 => the French title }
  def classify(titles)
    found = titles.to_h do |language, title|
      title = title.to_s
      date = own_date(title)
      [language, notes(title).map { |form, body| { form: form, body: body, verdict: verdict(form, body, date), by: authority(body) } }]
    end
    per = LANGUAGES.to_h { |language| [language, language_verdict(found.fetch(language, []))] }
    annulled = per.value?(:whole) && !per.value?(:limited)
    by = found.values.flatten.select { |note| note[:verdict] == :whole }.map { |note| note[:by] }.uniq.sort
    { nl: per[1], fr: per[2], annulled: annulled, by: by, notes: found }
  end

  def judicial?(classified) = classified[:annulled] && classified[:by] == [:court]

  def status(numac, titles)
    classified = classify(titles)
    judgment = VERIFIED[numac.to_s]
    notes = classified[:notes].flat_map do |language, found|
      date = own_date(titles[language].to_s)
      found.select { |note| note[:verdict] == :whole && note[:by] == :court }
           .map { |note| whole_note(language, note[:body], date) }
    end
    annulled = !judgment.nil? || judicial?(classified)
    court = judgment&.court || (court_of(notes.map(&:text).join(' ')) if annulled)
    Status.new(numac: numac.to_s, annulled: annulled, court: court, notes: annulled ? notes : [], judgment: judgment)
  end

  def whole_note(language, body, date)
    number = body[JUDGMENT_NUMBER, 1]
    Note.new(language_id: language, text: body.gsub(/&lt;/i, '<').gsub(/&gt;/i, '>').squish, number: number,
             date_conflict: judgment_before_act?(body, date))
  end

  # The first date within 60 characters after the judgment's number is the judgment's date.
  def judgment_before_act?(body, date)
    number = body.match(JUDGMENT_NUMBER)
    return false unless number && date

    after = body[number.end(0), 60].to_s
    spelled = after.match(DATE)
    numeric = after.match(NUMERIC_DATE)
    first = [spelled, numeric].compact.min_by { |match| match.begin(0) }
    return false unless first

    judged = first == spelled ? [first[3].to_i, MONTHS.fetch(first[2].downcase), first[1].to_i] : [first[3].to_i, first[2].to_i, first[1].to_i]
    (judged <=> date.reverse).negative?
  end

  def court_of(text)
    return :council_of_state if text.match?(COUNCIL_OF_STATE)

    :constitutional_court if text.match?(CONSTITUTIONAL_COURT)
  end

  def numac_of(item)
    value = case item
            when Hash then item[:numac] || item['numac'] || item[:content_numac] || item['content_numac']
            when String then item
            else item.respond_to?(:numac) ? item.numac : nil
            end
    value.to_s.strip.presence
  end

  # The statuses of a page or candidate set: one query for the titles of all its NUMACs, each NUMAC read once.
  class Resolver
    def initialize
      @statuses = {}
    end

    def preload(items)
      missing = Array(items).filter_map { |item| LawAnnulment.numac_of(item) }.uniq - @statuses.keys
      return if missing.empty?

      titles = ::Legislation.where(numac: missing, language_id: LANGUAGES).pluck(:numac, :language_id, :title).group_by(&:first)
      missing.each do |numac|
        # NL before FR whatever the order of the rows, so the notes read in that order
        by_language = Array(titles[numac]).sort_by { |row| row[1] }
                                          .each_with_object({}) { |(_numac, language, title), memo| memo[language] ||= title.to_s }
        @statuses[numac] = LawAnnulment.status(numac, by_language)
      end
    rescue StandardError => e
      Rails.logger.warn("[LawAnnulment] titles unavailable: #{e.class}")
      missing&.each { |numac| @statuses[numac] ||= LawAnnulment.status(numac, {}) }
    end

    def status(item)
      numac = LawAnnulment.numac_of(item)
      return unless numac

      preload([numac]) unless @statuses.key?(numac)
      @statuses[numac]
    end

    def annulled?(item) = status(item)&.annulled? || false
  end
end
