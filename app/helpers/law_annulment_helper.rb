# frozen_string_literal: true

# The judicial annulment status on the law page and in the legislation result rows (1.1.132; Sol 2026-11-30 19:29:12Z,
# decision 3): one compact badge, labelled in the interface language, and on the law page the court, the Justel notes
# in their own language, the judgment read in full and the effects it maintained. LawAnnulment decides the status.
# 1.1.136: the Gazette notice of an annulment and the act it concerns (LawAnnulment::Notices) link each other.
module LawAnnulmentHelper
  ANNULMENT_TEXT = {
    badge: { nl: 'Vernietigd', fr: 'Annulé', de: 'Für nichtig erklärt', en: 'Annulled' },
    court: { nl: 'Rechtscollege', fr: 'Juridiction', de: 'Gericht', en: 'Court' },
    council_of_state: { nl: 'Raad van State', fr: 'Conseil d’État', de: 'Staatsrat', en: 'Council of State' },
    constitutional_court: { nl: 'Grondwettelijk Hof', fr: 'Cour constitutionnelle', de: 'Verfassungsgerichtshof',
                            en: 'Constitutional Court' },
    note: { nl: 'Volgens de Justel-titel (%<language>s)', fr: 'Selon le titre Justel (%<language>s)',
            de: 'Laut Justel-Titel (%<language>s)', en: 'According to the Justel title (%<language>s)' },
    date_withheld: { nl: 'arrest nr. %<number>s; de datum die de titel voor het arrest geeft, valt vóór de datum van de akte ' \
                         'en wordt niet getoond.',
                     fr: 'arrêt n° %<number>s ; la date que le titre donne pour l’arrêt précède celle de l’acte et n’est ' \
                         'pas affichée.',
                     de: 'Urteil Nr. %<number>s; das Datum, das der Titel für das Urteil nennt, liegt vor dem Datum des Akts ' \
                         'und wird nicht angezeigt.',
                     en: 'judgment no. %<number>s; the date the title gives for the judgment comes before the act itself ' \
                         'and is not shown.' },
    date_withheld_unnumbered: { nl: 'de datum die de titel voor het arrest geeft, valt vóór de datum van de akte en wordt niet getoond.',
                                fr: 'la date que le titre donne pour l’arrêt précède celle de l’acte et n’est pas affichée.',
                                de: 'das Datum, das der Titel für das Urteil nennt, liegt vor dem Datum des Akts und wird nicht angezeigt.',
                                en: 'the date the title gives for the judgment comes before the act itself and is not shown.' },
    judgment: { nl: 'Nagelezen in het arrest', fr: 'Vérifié dans l’arrêt', de: 'Im Urteil geprüft', en: 'Checked in the judgment' },
    # The quotation's language, as the notes give theirs (Sol 2026-12-01 01:57:13Z: "The quoted operative sentence on
    # the Dutch page is French."): WetWijzer holds judgment 53/2020 in French only, no other language version (cases
    # and case_documents, read 2026-12-01).
    effects: { nl: 'Gevolgen gehandhaafd volgens het arrest (%<language>s)', fr: 'Effets maintenus selon l’arrêt (%<language>s)',
               de: 'Laut Urteil aufrechterhaltene Wirkungen (%<language>s)', en: 'Effects maintained by the judgment (%<language>s)' },
    repealed: { nl: 'Justel vermeldt de akte ook als opgeheven.', fr: 'Justel mentionne aussi l’acte comme abrogé.',
                de: 'Justel führt den Akt auch als aufgehoben.', en: 'Justel also lists the act as repealed.' },
    # 1.1.136: a Gazette notice of an annulment by the Council of State and the act it concerns (LawAnnulment::Notices).
    notice_label: { nl: 'Bericht van vernietiging', fr: 'Avis d’annulation', de: 'Mitteilung einer Nichtigerklärung',
                    en: 'Annulment notice' },
    notice_is: { nl: 'Bericht in het Belgisch Staatsblad van een vernietiging door de Raad van State, bekendgemaakt op ' \
                     '%<date>s. Het betreft',
                 fr: 'Avis au Moniteur belge d’une annulation par le Conseil d’État, publié le %<date>s. Il concerne',
                 de: 'Mitteilung im Belgischen Staatsblatt über eine Nichtigerklärung durch den Staatsrat, veröffentlicht am ' \
                     '%<date>s. Sie betrifft',
                 en: 'Notice in the Belgian Official Gazette of an annulment by the Council of State, published on %<date>s. It ' \
                     'concerns' },
    # A line of its own: "publié le" after the heading of an act would have to agree with its kind ("ORDONNANCE ...,
    # publiée"; Sol 2026-12-01 11:11:00Z).
    notice_act_published: { nl: 'Datum van bekendmaking van de akte: %<date>s', fr: 'Date de publication de l’acte : %<date>s',
                            de: 'Veröffentlichungsdatum des Akts: %<date>s', en: 'Publication date of the act: %<date>s' },
    notice_for_act: { nl: 'Op %<date>s maakte het Belgisch Staatsblad een bericht bekend van een vernietiging door de Raad van ' \
                          'State dat deze akte betreft:',
                      fr: 'Le %<date>s, le Moniteur belge a publié un avis d’annulation par le Conseil d’État concernant cet ' \
                          'acte :',
                      de: 'Am %<date>s veröffentlichte das Belgische Staatsblatt eine Mitteilung über eine Nichtigerklärung durch ' \
                          'den Staatsrat, die diesen Akt betrifft:',
                      en: 'On %<date>s the Belgian Official Gazette published a notice of an annulment by the Council of State ' \
                          'concerning this act:' },
    notice_article: { nl: 'Volgens de kop van het bericht', fr: 'Selon l’intitulé de l’avis', de: 'Laut der Überschrift der Mitteilung',
                      en: 'According to the heading of the notice' },
    notice_extent: { nl: 'WetWijzer heeft van dit bericht geen tekst buiten de kop: hoever de vernietiging reikt, blijkt er niet uit.',
                     fr: 'WetWijzer ne dispose d’aucun texte de cet avis en dehors de son intitulé : l’étendue de l’annulation ' \
                         'n’en ressort pas.',
                     de: 'WetWijzer liegt von dieser Mitteilung kein Text außer der Überschrift vor; der Umfang der ' \
                         'Nichtigerklärung geht daraus nicht hervor.',
                     en: 'WetWijzer holds no text of this notice beyond its heading, so it does not show how far the annulment ' \
                         'reaches.' }
  }.freeze
  NOTE_LANGUAGE = { 1 => %w[NL nl], 2 => %w[FR fr] }.freeze
  NOTICE_DATE_FORMATS = { nl: '%-d %B %Y', fr: '%-d %B %Y', de: '%-d. %B %Y', en: '%B %-d, %Y' }.freeze

  def law_annulment_text(key, **values)
    texts = ANNULMENT_TEXT.fetch(key)
    format(texts.fetch(I18n.locale.to_sym, texts[:nl]), **values)
  end

  # The law page's status, read once per page (both full titles of its NUMAC in one query).
  def law_annulment_status(law)
    @law_annulment_status ||= {}
    return @law_annulment_status[law.numac] if @law_annulment_status.key?(law.numac)

    @law_annulment_status[law.numac] = LawAnnulment::Resolver.new.status(law.numac)
  end

  # The statuses of a page of result rows: one query for all of their NUMACs.
  def law_annulment_resolver(laws)
    LawAnnulment::Resolver.new.tap do |resolver|
      resolver.preload(Array(laws).reject { |law| law.respond_to?(:fisconet?) && law.fisconet? }.map { |law| LawAnnulment.numac_of(law) })
    end
  end

  def law_annulment_court(status)
    status&.court ? law_annulment_text(status.court) : nil
  end

  def law_annulment_row_title(status)
    court = law_annulment_court(status)
    court ? "#{law_annulment_text(:badge)} (#{court})" : law_annulment_text(:badge)
  end

  def law_annulment_note_language(note)
    NOTE_LANGUAGE.fetch(note.language_id, %w[NL nl])
  end

  # 1.1.136: the pair of a Gazette annulment notice and the act it concerns that this law belongs to
  # (LawAnnulment::Notices), or nil.
  def law_annulment_notice(law)
    LawAnnulment::Notices.for_notice(law.numac) || LawAnnulment::Notices.for_act(law.numac)
  end

  # The language of the text the notice section quotes and links: the page's own, Dutch or French (no German version of
  # these records is held).
  def law_annulment_notice_language(law) = law.language_id == 1 ? 1 : 2

  # The other record of the pair in that language: its NUMAC and its heading. An act's heading leaves out its notes in
  # brackets, such as "(abrogé par ADR 02-03-1950, art. 6)": its legal status stays on its own page (Sol 2026-12-01
  # 07:37:41Z). A notice's heading stays whole, with the article it names.
  def law_annulment_notice_other(pair, notice_page:, language_id:)
    numac = notice_page ? pair.act : pair.notice
    title = Legislation.where(numac: numac, language_id: language_id).pick(:title).to_s
    title = title.gsub(/[[:space:]]*(?:\([^()]*\)|\[[^\]]*\]|<[^<>]*>)/, '') if notice_page
    { numac: numac, heading: title.squish.presence || numac }
  end

  # A publication date in the interface language; the first of a month is "1er" in French.
  def law_annulment_notice_date(date)
    locale = I18n.locale.to_sym
    text = I18n.l(date, format: NOTICE_DATE_FORMATS.fetch(locale, NOTICE_DATE_FORMATS[:nl]))
    locale == :fr && date.day == 1 ? text.sub(/\A1 /, '1er ') : text
  end
end
