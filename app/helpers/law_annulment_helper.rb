# frozen_string_literal: true

# The judicial annulment status on the law page and in the legislation result rows (1.1.132; Sol 2026-11-30 19:29:12Z,
# decision 3): one compact badge, labelled in the interface language, and on the law page the court, the Justel notes
# in their own language, the judgment read in full and the effects it maintained. LawAnnulment decides the status.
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
                de: 'Justel führt den Akt auch als aufgehoben.', en: 'Justel also lists the act as repealed.' }
  }.freeze
  NOTE_LANGUAGE = { 1 => %w[NL nl], 2 => %w[FR fr] }.freeze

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
end
