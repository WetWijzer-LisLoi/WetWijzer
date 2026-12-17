# frozen_string_literal: true

# Justel's notes that a provision, a table, a figure or an annex was left out of the consolidated text and stands only
# in the Belgian Official Gazette. 2018012985 (ministerial decree of 22 June 2018) holds its annex as one row per
# language: "Art. N." and, after two no-break spaces, "(Beeld niet opgenomen om technische redenen, zie B.St. van
# 05-07-2018, p. 54108)", or "(Image non reprise pour des raisons techniques, voir M.B. du 05-07-2018, p. 54108)".
#
# WetWijzer holds no text of what such a note stands for. The reader says so beside the row, the law summary says so
# before its extracts, and the chatbot reads the note as text that is not available: never as the provision, and
# never as a sign that a rule is absent (Astra 2026-12-16 12:03:51Z). The rows stay as they are and stay searchable;
# only the note is kept out of the evidence, and everything beside a note stays.
#
# A note is recognised positively, in full, as Justel words it. The forms were read on all 39,354 rows the corpus
# holds with the wording and a pointer (2026-12-16; 54,780 bracketed notes with a dated pointer): what it is (one of
# the nouns of SUBJECT, alone, plural or two joined by "en"/"et", or nothing: the 40 commonest subjects cover 96.5%),
# the not-included wording, the reason (REASON: the 25 commonest cover 99.6%), the pointer to the Gazette and a
# reference in a bounded grammar (the Gazette, a date that ends where its number does, the pages, an erratum, Justel's
# amendment marker). It is a bracketed segment that is nothing else, or a line (after a line break or a <br>) that
# opens with one after its article head and ends with its reference. Anything else, an amount in the clause, a sentence
# before the pointer, a longer year, is uncertain: no note, the text stays (Astra 2026-12-16 15:00:49Z, 15:37:08Z).
#
# Only short windows are folded (fold_text in lib/wetwijzer_updater: accent-free, case-free, whitespace and <br> as one
# space), each folded character mapped to its place in the stored text, so a note is an exact span, across line wraps
# too; a row is first checked, on the stored text, for the wording and a pointer. The German-text wording of the
# updater marks a translation, not a missing text, and is left out.
module LawNotIncludedNotices
  # On folded text.
  WORDING = '(?:niet opgenomen|non reprise?s?|pas reprise?s?)'
  # The nouns of a note, by kind, singular and plural.
  PICTURES = '(?:beeld(?:en)?|images?|figuur|figuren|figures?|schemas?|grafiek(?:en)?|graphiques?|plans?|kaart(?:en)?|' \
             'cartes?|dessins?|tekening(?:en)?|signal|signaux|symboles?)'
  TABLES = '(?:tabel(?:len)?|tables?|tableaux?)'
  ANNEXES = '(?:bijlage[ns]?|annexes?)'
  FORMS = '(?:formulier(?:en)?|formulaires?|model(?:len)?|modeles?|formules?|attest(?:en)?|attestations?|fiches?|' \
          'certificats?|taalkundige formules?|formules? linguistiques?)'
  LISTS = '(?:lijst(?:en)?|listes?)'
  TEXTS = '(?:tekst(?:en)?|textes?|wijziging(?:en)?|modifications?)'
  NOUN = "(?:#{PICTURES}|#{TABLES}|#{ANNEXES}|#{FORMS}|#{LISTS}|#{TEXTS})".freeze
  SUBJECT = "#{NOUN}(?: (?:en|et) #{NOUN})?(?: \\d+)?(?: (?:werd|wordt|est|is|sont|zijn))? ".freeze
  LABELLED = '(?:(?:bijlage[ns]?|annexes?|tekst(?:en)?|textes?)(?: \d+)? ?[.:-]? ?)+(?:werd |wordt |est |is )?'
  REASON = '(?: ?,? ?(?:(?:om|wegens|voor) (?:technische|praktische) reden(?:en)?|omwille (?:van )?technische ' \
           '(?:redenen|problemen)|pour (?:des )?(?:raisons?|motifs) (?:techniques?|pratiques?)|in het systeem|' \
           'dans le systeme))?(?: ?, ?(?:1e|1 ?ere|eerste|premiere) publi(?:catie|cation))? ?[,.;:]? ?'
  POINTER = '\b(?:zie|voir)\.? ?:? ?(?:het |le |au )?'
  GAZETTE = '(?:b\.? ?st?\.?|m\.? ?b\.?|belgisch staatsblad|moniteur belge)'
  # The reference ends where the segment does, or at the line's boundary (LINE_NOTE), so a longer number ("20231",
  # "76225/3") is no shorter valid reference.
  DATE = '(?:\d{1,2}[-./]\d{1,2}[-./]\d{4}(?:-\d{4})?|\d{4}-\d{2}-\d{2}(?:/\d+)?|\d{1,2}(?:er)? [a-z]+ \d{4})'
  # The page labels, one list for the pages a note reads and for those after it that it did not (UNREAD_AFTER).
  PAGE_LABEL = '(?:pp?|blz|bl|bz|pages?|folio)'
  # In a bracketed note, which its bracket bounds: a page number with or without thousands separators ("12.755",
  # "14 282"), a range with a hyphen (a page label may repeat after it) or with a connective before a bare page number
  # of three digits or more ("2135 a 2138", "16422 tot en met 16820", never "en 3"); a connective before another page
  # label is no range here.
  NUMBER = '(?:\d{1,3}(?:[. ]\d{3})+|\d+)'
  PAGE = "#{PAGE_LABEL}[.,]? ?#{NUMBER}(?: ?- ?(?:p[.,]? ?)?#{NUMBER}| " \
         '(?:a|tot(?: en met)?|et|en) (?:\d{1,3}(?:[. ]\d{3})+|\d{3,}))?'.freeze
  # On a line, which nothing bounds but its reference, a plain page number or a hyphen range only: a grouped number or
  # a connective range there may be the prose after the note ("p. 123 en 456 kg"), so the note declines, intact
  # (UNREAD_AFTER; Astra 2026-12-16 19:04:39Z).
  LINE_PAGE = "#{PAGE_LABEL}[.,]? ?\\d+(?: ?- ?(?:p[.,]? ?)?\\d+)?".freeze
  # %<page>s: the page grammar of a bracketed note or of a line note.
  REFERENCE_FORM = "(?<reference>#{GAZETTE} ?,? ?(?:van |du |des |vom )?#{DATE}(?: ?,? ?(?:van )?%<page>s)?" \
                   "(?: ?,? ?err(?:atum)?\\.? (?:van |du )?#{DATE}(?: ?,? ?%<page>s)?)?)".freeze
  # Justel's amendment marker after the reference: "gewijzigd bij : <MB 2024-10-11/09, art. 9, 009; ...>".
  AMENDED = '(?: (?:gewijzigd|vervangen|ingevoegd|modifie|remplace|insere)[a-z]* (?:bij|door|par) ?: ?<[^<>]{1,300}>)'
  # Never ends on a space, so a note never takes the line break after it.
  TAIL = "#{AMENDED}?(?: ?[.;])?".freeze
  NOTE = "#{WORDING}\\b#{REASON}#{POINTER}#{format(REFERENCE_FORM, page: PAGE)}#{TAIL}".freeze
  LINE_BODY = "#{WORDING}\\b#{REASON}#{POINTER}#{format(REFERENCE_FORM, page: LINE_PAGE)}#{TAIL}".freeze
  # What it is, or nothing when the wording opens the bracket ("(Non reprise pour raison technique, voir MB, ...)").
  SEGMENT_NOTE = /\A[(<] ?(?:#{SUBJECT})?#{NOTE} ?[)>]?\z/o
  # What a line note opens with, read on the folded opening of the line: the same labels and nouns as LINE_NOTE.
  LINE_OPENING = /\A(?:#{LABELLED}|#{SUBJECT})/o
  # Ends where its reference does, or with the closing bracket of a note whose opening one is missing (the updater's
  # NOTICE_WHOLE_LINE_NOTE allows it too): the line goes on with a space or not at all.
  LINE_NOTE = /\A(?:#{LABELLED}|#{SUBJECT})#{LINE_BODY}(?: ?\)\.?)?(?= |\z)/o
  # A note's kind: by the first noun of its subject (an annex by its label too), :text without one.
  KINDS = { table: /\A[(<]? ?#{TABLES}\b/o, picture: /\A[(<]? ?#{PICTURES}\b/o, form: /\A[(<]? ?#{FORMS}\b/o,
            list: /\A[(<]? ?#{LISTS}\b/o, annex: /\A[(<]? ?#{ANNEXES}\b/o }.freeze
  # On the stored text. Ruby's \s is ASCII only; the rows put no-break spaces before a note.
  RAW_WORDING = %r{(?:niet|non|pas)(?:[[:space:]]|<br\s*/?>)+(?:opgenomen|repris)}i
  RAW_POINTER = /\b(?:zie|voir)\b/i
  BR = %r{<br\s*/?>}i
  LINE_STARTS = %r{\n|<br\s*/?>}i
  OPENING = 40
  WINDOW = 2800
  # What may follow a line note in the stored text: its end, whitespace or a <br>, and after those no page, erratum,
  # range (any dash) or slash the note did not read, so a reference never stops short ("p. 54108bis", "p. 54108/2",
  # "p. 54108 - 54110bis", an en dash range) and a window's end is no boundary of the text (Astra 2026-12-16 16:12:16Z,
  # 16:42:03Z). A bracketed note ends with its bracket, so nothing may follow its reference there.
  # A <br> is whitespace in every gap, and "van" may stand before the page as REFERENCE allows (Astra 2026-12-16
  # 17:06:05Z). A connective ("en", "et", "tot", "tot en met", "a" with or without its grave accent) before another
  # page label and digits is a second page the note did not read; before anything else it is prose (17:35:14Z). The
  # accent is read composed or as a combining mark after the "a" (17:56:30Z); the stored text is never normalised.
  # A line note reads no grouped number and no connective range (LINE_PAGE), so a number on its own line after it, or
  # a connective before a number on any line, is content it did not read: the note declines (19:04:39Z).
  GAP = '(?:[[:space:]]|<br\s*/?>)*'
  SPACE = '(?:[[:space:]]|<br\s*/?>)+'
  CONNECTIVE = "(?:en|et|tot(?:#{SPACE}en#{SPACE}met)?|#{0xE0.chr(Encoding::UTF_8)}|a#{0x300.chr(Encoding::UTF_8)}?)".freeze
  CONTINUES = %r{\G(?:\z|[[:space:]]|<br\s*/?>)}i
  # A page of one to three digits whose thousands group goes on after a break ("p. 54<br>108") is a page the note did
  # not read whole: the note declines. A new numbered paragraph ("108. De minister ...") is no such group (Astra
  # 2026-12-16 20:01:13Z).
  # The reference must end with a page, not with a date's day or an issue number (Astra 2026-12-16 20:33:04Z), and only
  # a capital opens a numbered paragraph: a lower-case start is left uncertain. No word boundary before the page label:
  # REFERENCE_FORM lets a page follow its date directly ("05-07-2018p. 54", 21:08:16Z).
  SHORT_PAGE_END = /(?<!\d)\d{1,3}\z/
  PAGE_END = /#{LINE_PAGE}\z/o
  SPLIT_GROUP = %r{\G(?:[[:space:]]|<br\s*/?>)+\d{3}(?!\d)(?![.)#{0xB0.chr(Encoding::UTF_8)}][[:blank:]]+(?-i:\p{Lu}))}io
  UNREAD_AFTER = %r{\G(?:[[:blank:]]*(?:,[[:blank:]]*)?\d|
                    #{GAP}(?:,#{GAP})?(?:#{CONNECTIVE}#{SPACE}(?:#{PAGE_LABEL}[.,]?#{GAP})?\d|
                    (?:van#{SPACE})?#{PAGE_LABEL}[.,]?#{GAP}\d|err|
                    [-\p{Pd}/]#{GAP}(?:#{PAGE_LABEL}[.,]?#{GAP})?\d|bis\b))}ixo
  # A <br> inside an angle-bracket note is whitespace, not its end (Astra 2026-12-16 16:12:16Z).
  SEGMENTS = %r{\([^()]{0,800}\)|<(?:[^<>]|<br\s*/?>){0,800}>|\([^()]{0,800}\z}i
  FOLD_TOKEN = %r{<br\s*/?>|[[:space:]]|.}im
  BREAK = /\A(?:[[:space:]]|<br)/i
  BLANK = %r{\A(?:[[:space:]]|<br\s*/?>)*\z}i
  ARTICLE_HEAD = /\A[[:space:]]*(?:artikel|article|art)\b[[:space:]]*\.?[[:space:]]*
                  (?:[a-z]\d*(?:-[a-z]?\d+)?(?=[[:space:].:]|\z)|\d+(?:er|e)?[a-z]*)?
                  [[:space:]]*[.:]?[[:space:]]*(?:\p{Pd}[[:space:]]*)?/ix
  ANNEX_LABEL = /\A[[:space:]]*(?:bijlage|annexe)(?:[[:space:]]+\d+)?[[:space:]]*[.:]?[[:space:]]*(?:\p{Pd}[[:space:]]*)?/i
  APOSTROPHE = 0x2019.chr(Encoding::UTF_8)

  # The model's marker for a row that is only notes, and for a note beside other text.
  WHOLE_MARKER = '[Text not available: this part was published in the Belgian Official Gazette (%s) and is not in ' \
                 'the consolidated text. Its content is not in this source, so this source cannot show whether a ' \
                 'rule is absent.]'
  PART_MARKER = '[not available as text: %s]'

  # from...to: the note in the stored text; kind: :table, :picture, :form, :list, :annex or :text (by the first noun of
  # its subject; :text without one); reference: the printed Gazette
  # reference as stored, a <br> in it read as a space ("B.St. van 05-07-2018, p. 54108").
  Note = Data.define(:from, :to, :kind, :reference)

  module_function

  # The brackets that hold the wording are read first, a note or uncertain, and no line start inside one is read
  # (Astra 2026-12-16 16:12:16Z: a break after the opening bracket let a line rule take the note and leave the bracket).
  def notes(text)
    text = text.to_s
    return [] unless text.match?(RAW_WORDING) && text.match?(RAW_POINTER)

    segments = text.to_enum(:scan, SEGMENTS).map { Regexp.last_match }.select { |segment| segment[0].match?(RAW_WORDING) }
    found = segments.filter_map do |segment|
      folded, origins = fold(segment[0])
      hit = SEGMENT_NOTE.match(folded)
      note(segment[0], origins, hit, segment.begin(0), segment.end(0)) if hit
    end
    (found + line_notes(text, segments.map { |segment| segment.begin(0)...segment.end(0) })).sort_by(&:from)
  end

  # :whole when nothing but whitespace, article heads and annex labels stands beside the notes, :mixed when anything
  # else does (a table's figures too), nil without a note.
  def classify(text, found = notes(text))
    return if found.empty?

    rest = replace(text, found) { "\n" }
    rest.split(LINE_STARTS).all? { |line| line.sub(ARTICLE_HEAD, '').sub(ANNEX_LABEL, '').match?(BLANK) } ? :whole : :mixed
  end

  # The distinct Gazette references of the notes of these texts, in order.
  def references(texts)
    Array(texts).flat_map { |text| notes(text).map(&:reference) }.uniq
  end

  # The text without its notes: what a quoted extract shows.
  def without_notes(text)
    replace(text, notes(text)) { ' ' }
  end

  # What the model reads: a row of notes only becomes its article head and the marker; a note beside other text
  # becomes a short marker in its place; a row without a note is returned as it is.
  def evidence_text(text)
    found = notes(text)
    return text if found.empty?
    return replace(text, found) { |note| format(PART_MARKER, note.reference) } if classify(text, found) == :mixed

    "#{text.to_s[ARTICLE_HEAD].to_s.squish} #{format(WHOLE_MARKER, found.map(&:reference).uniq.join('; '))}".strip
  end

  # Each note replaced by what the block gives it, from the last one back, by its span: never by searching for its
  # text (an earlier copy) and never through a replacement pattern (a backslash stays a backslash).
  def replace(text, found)
    found.sort_by(&:from).reverse.reduce(text.to_s) { |memo, note| memo[0...note.from] + yield(note) + memo[note.to..] }
  end
  private_class_method :replace

  # The notes that open a line: at the text's start, after a line break or after a <br>, past the article head, a
  # window of WINDOW characters folded only where the line opens with what a note is and the wording follows within 120
  # characters; never one that runs into a bracket holding the wording (`brackets`, read first), and never one the
  # stored text goes on from with anything but its end, whitespace or a <br>, or with a page, erratum, range or slash
  # it did not read (CONTINUES, UNREAD_AFTER): a window that ends inside a reference leaves it uncertain.
  def line_notes(text, brackets)
    found = []
    starts = [0] + text.to_enum(:scan, LINE_STARTS).map { Regexp.last_match.end(0) }
    starts.each do |start|
      next if found.any? { |note| start < note.to }

      from = start + text[start, 80].to_s[ARTICLE_HEAD].to_s.length
      from += text[from, 40].to_s[/\A[[:space:]]*/].length
      next unless text[from, 120].to_s.match?(RAW_WORDING) && fold(text[from, OPENING].to_s).first.match?(LINE_OPENING)

      folded, origins = fold(text[from, WINDOW].to_s)
      hit = LINE_NOTE.match(folded)
      next unless hit

      to = from + origins[hit.end(0) - 1] + 1
      next unless text.match?(CONTINUES, to) && !text.match?(UNREAD_AFTER, to)
      next if hit[:reference].match?(PAGE_END) && hit[:reference].match?(SHORT_PAGE_END) && text.match?(SPLIT_GROUP, to)
      next if brackets.any? { |bracket| bracket.begin < to && from < bracket.end }

      # The note starts at its first character: fold skips a <br> or blank line before it, and so does its span
      # (Astra 2026-12-16 20:01:13Z), while the reference is still read through the same window.
      found << note(text[from, to - from], origins, hit, from + origins.first, to)
    end
    found
  end
  private_class_method :line_notes

  def note(source, origins, hit, from, to)
    reference = source[origins[hit.begin(:reference)]..origins[hit.end(:reference) - 1]].gsub(BR, ' ').squish
    kind = KINDS.find { |_, pattern| pattern.match?(hit[0]) }&.first || :text
    Note.new(from: from, to: to, kind: kind, reference: reference)
  end
  private_class_method :note

  # [folded, origins]: a short window as fold_text folds it, and for each folded character the index of the stored
  # character it comes from. A run of whitespace or <br> is one space; none at either end.
  def fold(text)
    folded = +''
    origins = []
    text.to_enum(:scan, FOLD_TOKEN).map { Regexp.last_match }.each do |token|
      if token[0].match?(BREAK)
        next if folded.empty? || folded.end_with?(' ')

        folded << ' '
        origins << token.begin(0)
      else
        piece = token[0].ascii_only? ? token[0].downcase : folded_char(token[0])
        piece.each_char do |char|
          folded << char
          origins << token.begin(0)
        end
      end
    end
    if folded.end_with?(' ')
      folded.chop!
      origins.pop
    end
    [folded, origins]
  end
  private_class_method :fold

  def folded_char(char)
    char.tr(APOSTROPHE, "'").unicode_normalize(:nfkd).gsub(/\p{Mn}/, '').downcase(:fold)
  end
  private_class_method :folded_char
end
