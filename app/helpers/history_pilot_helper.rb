# frozen_string_literal: true

# The article-history pilot on the law page (ArticleHistoryPilot, LawsController#set_history_pilot): labels, dates
# and the links that carry its state. Every link keeps the language, the archive date (as_of) and the other
# articles' chosen versions, so Back and a shared link restore what the reader saw.
module HistoryPilotHelper
  HISTORY_LABELS = {
    nl: {
      ongoing_since: 'Van kracht sinds %{date}', article_commencement: 'Oorspronkelijk artikel in werking op %{date}',
      general_commencement: 'Oorspronkelijk artikel algemeen van toepassing vanaf %{date}',
      code_commencement: 'Algemene inwerkingtreding van het Wetboek op %{date}',
      limited_commencement: 'Beperkte toepassing vanaf %{date}.', original_print: 'Oorspronkelijke tekst in het Belgisch Staatsblad',
      close: 'Sluiten', details: 'Bron en wijziging', shown_live: 'Getoonde tekst: de huidige tekst van WetWijzer.',
      live_same: 'Gelijk aan de bewaarde %{source}-versie (opgehaald op %{captured}).',
      live_differs: 'Wijkt af van de laatst bewaarde %{source}-versie (opgehaald op %{captured}); de vergelijking toont het verschil.',
      gazette: 'Belgisch Staatsblad',
      version_label: 'versie %{period}', off_date: 'gold niet op %{date}',
      undetermined: 'Inwerkingtreding niet bepaald: Justel vermeldt de wijziging, maar niet wanneer ze in werking treedt.',
      caveat_composed: 'Samengestelde weergave: geen bewaarde versie van Justel is op deze datum de volledige wet. Volgorde en opschriften komen uit %{page}.',
      caveat_unresolved: 'Onopgeloste data voor:', return_current: 'Huidige wet',
      archive: 'Archief op datum', history: 'Geschiedenis', history_of: 'Geschiedenis van artikel %{article}',
      back_to_law: 'Terug naar de versie van de wet', back_to_current: 'Terug naar de huidige wet',
      compare: 'Vergelijk met vorige versie', hide_compare: 'Vergelijking sluiten',
      compare_current: 'Vergelijk met de huidige tekst', comparison_direction: 'Gekozen versie → huidige tekst',
      current_unavailable: 'De huidige tekst van dit artikel is niet beschikbaar voor vergelijking.',
      from: 'van', until: 'tot en met', until_only: 'tot en met', open: 'nog van kracht',
      period_unknown: 'Periode onbekend', commencement_pending: 'Inwerkingtreding nog niet bepaald', end_unknown: 'einddatum onbekend',
      annex_coverage: 'Voor deze wet bevat dit archief alleen afzonderlijk geverifieerde bijlagen.',
      source: 'Bekijk op Justel', version: 'gearchiveerde versie',
      current: 'huidige tekst', archived_on: 'Archiefweergave op', no_snapshot: 'Voor deze datum toont het archief geen volledige versie.',
      available: 'Beschikbare data', justel_archive: 'Archief van Justel', show: 'Toon', date: 'Datum',
      window: 'geldig', toc: 'Inhoudstafel', act_law: 'Wet van %{date}', act_law_published: 'gepubliceerd op %{date}',
      act_walloon_decree: 'Decreet van het Waalse Gewest van %{date}', act_walloon_decree_published: 'gepubliceerd op %{date}',
      act_published: 'gepubliceerd op %{date}',
      not_in_archive: 'Tekst niet in het archief', notes_only: 'enkel de nota\'s van Justel verschillen',
      wording_unchanged: 'de bewoording is ongewijzigd',
      superseded: 'vervangen voor de inwerkingtreding', no_change: 'in alle gearchiveerde versies ongewijzigd',
      earliest: 'De oudste tekst die het archief toont; de inwerkingtreding ervan vermeldt het archief niet.',
      authentic: 'Justel: geconsolideerde tekst zonder authentiek karakter; enkel het Belgisch Staatsblad is authentiek.',
      selected_version: 'Gekozen versie', removed: 'geschrapt', added: 'toegevoegd', or: 'of', not_before: 'niet vóór',
      exact_page: 'Op deze datum is %{page} van Justel de volledige wet.',
      composed: 'Geen bewaarde versie van Justel is op deze datum de volledige wet. Elk artikel toont de tekst die het archief voor deze datum geeft; volgorde en opschriften komen uit %{page}.',
      ambiguous: 'Het archief laat voor deze datum meer dan één tekst toe, omdat een begin- of einddatum niet vermeld is. Getoond: de tekst met de laatst gekende begindatum.',
      gap: 'Het archief toont de tekst van dit artikel voor deze datum niet',
      disputed: 'Inwerkingtreding betwist', disputed_days: 'Justel vermeldt twee data van inwerkingtreding',
      disputed_on: 'Of deze tekst op deze datum gold, staat niet vast; hij wordt hier niet als geldende tekst getoond.'
    },
    fr: {
      ongoing_since: 'En vigueur depuis le %{date}', article_commencement: 'Entrée en vigueur de l’article d’origine le %{date}',
      general_commencement: 'Application générale de l’article d’origine à partir du %{date}',
      code_commencement: 'Date générale d’entrée en vigueur du Code : le %{date}',
      limited_commencement: 'Application limitée dès le %{date}.', original_print: 'Texte d’origine au Moniteur belge',
      close: 'Fermer', details: 'Source et modification', shown_live: 'Texte affiché : le texte actuel de WetWijzer.',
      live_same: 'Identique à la version %{source} conservée (relevée le %{captured}).',
      live_differs: "Diffère de la dernière version %{source} conservée (relevée le %{captured}) ; la comparaison montre l'écart.",
      gazette: 'Moniteur belge',
      version_label: 'version %{period}', off_date: "n'était pas en vigueur le %{date}",
      undetermined: "Entrée en vigueur non fixée : Justel mentionne la modification, mais pas sa date d'entrée en vigueur.",
      caveat_composed: "Vue composée : aucune version conservée de Justel n'est la loi complète à cette date. L'ordre et les intitulés viennent de %{page}.",
      caveat_unresolved: 'Dates non résolues pour :', return_current: 'Loi actuelle',
      archive: 'Archives par date', history: 'Historique', history_of: "Historique de l'article %{article}",
      back_to_law: 'Revenir à la version de la loi', back_to_current: 'Revenir à la loi actuelle',
      compare: 'Comparer avec la version précédente', hide_compare: 'Fermer la comparaison',
      compare_current: 'Comparer avec le texte actuel', comparison_direction: 'Version sélectionnée → texte actuel',
      current_unavailable: 'Le texte actuel de cet article est indisponible pour la comparaison.',
      from: 'du', until: 'au', until_only: 'jusqu’au', open: 'toujours en vigueur',
      period_unknown: 'Période inconnue', commencement_pending: 'Entrée en vigueur à déterminer', end_unknown: 'date de fin inconnue',
      annex_coverage: 'Pour cet acte, ces archives couvrent uniquement des annexes vérifiées séparément.',
      source: 'Voir sur Justel', version: 'version archivée',
      current: 'texte actuel', archived_on: 'Vue des archives au', no_snapshot: "Pour cette date, l'archive ne montre aucune version complète.",
      available: 'Dates disponibles', justel_archive: 'Archives de Justel', show: 'Afficher', date: 'Date',
      window: 'en vigueur', toc: 'Table des matières', act_law: 'Loi du %{date}', act_law_published: 'publiée le %{date}',
      act_walloon_decree: 'Décret de la Région wallonne du %{date}', act_walloon_decree_published: 'publié le %{date}',
      act_published: 'publié le %{date}',
      not_in_archive: "Texte absent de l'archive", notes_only: 'seules les notes de Justel diffèrent',
      wording_unchanged: 'le texte est inchangé',
      superseded: 'remplacé avant son entrée en vigueur', no_change: 'inchangé dans toutes les versions archivées',
      earliest: "Le plus ancien texte que montre l'archive ; son entrée en vigueur n'y figure pas.",
      authentic: 'Justel : texte consolidé sans caractère authentique ; seul le Moniteur belge fait foi.',
      selected_version: 'Version choisie', removed: 'supprimé', added: 'ajouté', or: 'ou', not_before: 'pas avant le',
      exact_page: 'À cette date, %{page} de Justel est la loi complète.',
      composed: "Aucune version conservée de Justel n'est la loi complète à cette date. Chaque article montre le texte que l'archive donne pour cette date ; l'ordre et les intitulés viennent de %{page}.",
      ambiguous: "L'archive admet plus d'un texte pour cette date, faute de date de début ou de fin. Affiché : le texte dont la date de début connue est la plus récente.",
      gap: "L'archive ne montre pas le texte de cet article pour cette date",
      disputed: 'Entrée en vigueur contestée', disputed_days: "Justel mentionne deux dates d'entrée en vigueur",
      disputed_on: "Il n'est pas établi que ce texte était en vigueur à cette date ; il n'est pas présenté ici comme le texte en vigueur."
    },
    en: {
      ongoing_since: 'In force since %{date}', article_commencement: 'The original article took effect on %{date}',
      general_commencement: 'The original article applied generally from %{date}',
      code_commencement: 'General commencement of the Code on %{date}',
      limited_commencement: 'Limited application from %{date}.', original_print: 'Original wording in the Belgian Official Gazette',
      close: 'Close', details: 'Source and amendment', shown_live: 'Text shown: the current WetWijzer text.',
      live_same: 'Same as the saved %{source} version (captured on %{captured}).',
      live_differs: 'Differs from the last saved %{source} version (captured on %{captured}); the comparison shows the difference.',
      gazette: 'Belgian Official Gazette',
      version_label: 'version %{period}', off_date: 'not in force on %{date}',
      undetermined: 'Commencement not fixed: Justel names the change but not when it takes effect.',
      caveat_composed: 'Composed view: no saved Justel version is the complete law on this date. Order and headings come from %{page}.',
      caveat_unresolved: 'Unresolved dates for:', return_current: 'Current law',
      archive: 'Archive by date', history: 'History', history_of: 'History of Article %{article}',
      back_to_law: 'Return to the law version', back_to_current: 'Return to current law',
      compare: 'Compare with the previous version', hide_compare: 'Close the comparison',
      compare_current: 'Compare with the current text', comparison_direction: 'Selected version → current text',
      current_unavailable: 'The current text of this article is unavailable for comparison.',
      from: 'from', until: 'to', until_only: 'through', open: 'still in force',
      period_unknown: 'Period unknown', commencement_pending: 'Commencement date pending', end_unknown: 'end date unknown',
      annex_coverage: 'This archive covers individually verified annexes of this act.',
      source: 'View on Justel', version: 'archived version',
      current: 'current text', archived_on: 'Archive view for', no_snapshot: 'The archive shows no complete version for this date.',
      available: 'Available dates', justel_archive: 'Justel archive', show: 'Show', date: 'Date',
      window: 'in force', toc: 'Table of contents', act_law: 'Act of %{date}', act_law_published: 'published on %{date}',
      act_walloon_decree: 'Decree of the Walloon Region of %{date}', act_walloon_decree_published: 'published on %{date}',
      act_published: 'published on %{date}',
      not_in_archive: 'Text not in the archive', notes_only: "only Justel's notes differ",
      wording_unchanged: 'the wording is unchanged',
      superseded: 'replaced before it took effect', no_change: 'unchanged in every archived version',
      earliest: 'The oldest text the archive shows; the archive does not state when it took effect.',
      authentic: 'Justel: consolidated text without official force; only the Belgian Official Gazette is authentic.',
      selected_version: 'Selected version', removed: 'removed', added: 'added', or: 'or', not_before: 'not before',
      exact_page: 'On this date, Justel %{page} is the complete law.',
      composed: 'No saved Justel version is the complete law on this date. Each article shows the text the archive gives for this date; order and headings come from %{page}.',
      ambiguous: 'The archive allows more than one text for this date because a start or end date is not stated. Shown: the text with the latest known start.',
      gap: "The archive does not show this article's text for this date",
      disputed: 'Entry into force disputed', disputed_days: 'Justel states two entry-into-force dates',
      disputed_on: 'Whether this text was in force on this date is not established; it is not shown here as the text in force.'
    }
  }.freeze

  # The regions of the pilot's variant keys, by the names their own language gives them.
  HISTORY_REGION_NAMES = {
    'WAALS_GEWEST' => 'Waals Gewest', 'VLAAMS_GEWEST' => 'Vlaams Gewest',
    'BRUSSELS_HOOFDSTEDELIJK_GEWEST' => 'Brussels Hoofdstedelijk Gewest', 'REGION_WALLONNE' => 'Région wallonne',
    'REGION_FLAMANDE' => 'Région flamande', 'REGION_DE_BRUXELLES-CAPITALE' => 'Région de Bruxelles-Capitale',
    'REGION_BRUXELLES-CAPITALE' => 'Région de Bruxelles-Capitale'
  }.freeze

  HISTORY_MONTHS = {
    nl: %w[januari februari maart april mei juni juli augustus september oktober november december],
    fr: %w[janvier février mars avril mai juin juillet août septembre octobre novembre décembre],
    en: %w[January February March April May June July August September October November December]
  }.freeze
  # The amending acts as the archive names them (read in db/article_history on 2026-11-23: "WET 2015-10-19", "LOI
  # 2015-10-19", "DECREET WAALSE GEWEST 2019-04-04", "DECRET REGION WALLONNE 2019-04-04", each with "(archived version
  # NNN)"), by the label that writes them out
  HISTORY_AMENDING_ACTS = { 'WET' => :act_law, 'LOI' => :act_law, 'DECREET WAALSE GEWEST' => :act_walloon_decree,
                            'DECRET REGION WALLONNE' => :act_walloon_decree }.freeze

  # The interface language: Dutch and French as on those sites, English for the English and German interfaces.
  def history_label(key)
    labels = HISTORY_LABELS.fetch(I18n.locale.to_sym) { HISTORY_LABELS[:en] }
    labels.fetch(key)
  end

  def history_annex_source(version, locale = I18n.locale)
    case version&.valid_from_basis
    when 'codex_annex' then 'Vlaamse Codex'
    when 'gazette_annex' then HISTORY_LABELS.fetch(locale.to_sym, HISTORY_LABELS[:en]).fetch(:gazette)
    end
  end

  # The history control's name and tooltip (the owner, via Sol 2026-11-20 16:42:25Z; History since the owner's wording,
  # via Sol 2026-11-21 06:57:27Z): "Geschiedenis van artikel 20", "Historique de l'article 3 (Région wallonne)".
  def history_control_label(key)
    article, variant = ArticleHistoryPilot.split_variant(key)
    number = article.to_s.sub(/\AArt\.?[[:space:]]*/i, '')
    region = HISTORY_REGION_NAMES[variant]
    format(history_label(:history_of), article: region ? "#{number} (#{region})" : number)
  end

  def history_day(iso)
    iso.present? ? Date.iso8601(iso).strftime('%d-%m-%Y') : nil
  end

  # "19 oktober 2015", "1er octobre 2015", "19 October 2015"
  def history_long_day(iso)
    return nil if iso.blank?

    date = Date.iso8601(iso)
    language = HISTORY_MONTHS.key?(I18n.locale.to_sym) ? I18n.locale.to_sym : :en
    day = language == :fr && date.day == 1 ? '1er' : date.day.to_s
    "#{day} #{HISTORY_MONTHS.fetch(language)[date.month - 1]} #{date.year}"
  end

  # The owner, via Sol 2026-11-23 14:13:13Z: "Wet van 19 oktober 2015 (gepubliceerd op 22 oktober 2015)", in the source
  # disclosure. An act the archive names in another form keeps its own words; a missing publication date is left out.
  def history_amending_act(version)
    named = version.introduced_by.to_s.sub(/\s*\(archived version \d+\)\z/, '')
    kind, date = named.match(/\A(.+?)\s+(\d{4}-\d{2}-\d{2})\z/)&.captures
    label = HISTORY_AMENDING_ACTS[kind]
    act = label ? format(history_label(label), date: history_long_day(date)) : named
    return act if version.published.blank?

    published = label ? :"#{label}_published" : :act_published
    "#{act} (#{format(history_label(published), date: history_long_day(version.published))})"
  end

  # In a list of dated wordings the next start can imply the preceding end. When the start is
  # unknown, keep any known end and distinguish the current text from a verified effective date.
  def history_period(version, following: nil)
    return t('reviewed_history.annex_effective_review', date: history_long_day(version.valid_from)) if version.current_under_review

    if version.valid_from_basis == 'commencement' && version.current? && version.valid_from.present?
      return format(history_label(:ongoing_since), date: history_long_day(version.valid_from))
    end

    if version.valid_from.blank?
      label = if version.valid_until.present?
                "#{history_label(:until_only)} #{history_day(version.valid_until)}"
              elsif version.valid_from_basis == 'undetermined'
                history_label(:commencement_pending)
              else
                history_label(version.current? ? :current : :period_unknown).upcase_first
              end
      return label unless version.not_before.present?

      return "#{label} (#{history_label(:not_before)} #{history_day(version.not_before)})"
    end

    start = "#{history_label(:from)} #{history_day(version.valid_from)}"
    return "#{start}, #{history_label(:open)}" if version.current?
    return start if history_adjacent?(version, following)
    return "#{start} (#{history_label(:end_unknown)})" if version.valid_until.blank?

    "#{start} #{history_label(:until)} #{history_day(version.valid_until)}"
  end

  def history_version_label(version)
    period = history_period(version)
    return period if (version.valid_from.blank? && version.valid_until.blank?) || (version.valid_from_basis == 'commencement' && version.current?)

    format(history_label(:version_label), period: period).upcase_first
  end

  def history_commencement_link(rule, language:)
    label = rule.fetch('citation').fetch(I18n.locale.to_s) { rule.fetch('citation').fetch('en') }
    link_to label, rule.fetch('source_urls').fetch(language), target: '_blank', rel: 'noopener', class: 'underline'
  end

  def history_commencement_date(rule)
    label = if rule['scope'] == 'code'
              :code_commencement
            elsif rule.fetch('partial_applications').any?
              :general_commencement
            else
              :article_commencement
            end
    format(history_label(label), date: history_long_day(rule.fetch('date')))
  end

  def history_adjacent?(version, following)
    return false unless following && version.valid_until.present? && following.valid_from.present?

    Date.iso8601(following.valid_from) == Date.iso8601(version.valid_until) + 1
  rescue Date::Error
    false
  end

  def history_snapshot_label(snapshot)
    name = snapshot.current? ? history_label(:current) : "#{history_label(:version)} #{snapshot.label}"
    window = [history_day(snapshot.window_from), history_day(snapshot.window_until) || history_label(:open)]
    "#{name}: #{history_label(:window)} #{history_label(:from)} #{window[0]} #{history_label(:until)} #{window[1]}"
  end

  # The law page's address with the pilot's state changed: as_of: nil drops the date, versions: replaces the
  # per-article choices, compare: the compared articles.
  # focus: [key, step] keeps that article's Versions control open with the focus on the step (see LawsController).
  def history_law_path(law, as_of: @history_as_of, versions: @history_versions, compare: @history_compare, # rubocop:disable Metrics/ParameterLists
                       anchor: nil, focus: nil)
    law_path(law, **history_state_params(as_of: as_of, versions: versions, compare: compare, focus: focus), anchor: anchor)
  end

  def history_state_params(as_of: @history_as_of, versions: @history_versions, compare: @history_compare, focus: nil)
    if focus&.last == 'close'
      versions = versions.except(focus.first)
      compare -= [focus.first]
    end
    state = { language_id: @language_id }
    state[:as_of] = as_of if as_of.present?
    state[:art_version] = versions if versions.present?
    state[:art_compare] = compare.index_with { '1' } if compare.present?
    state[:history_focus] = focus.join(':') if focus
    state
  end

  # The frame's own address: the same state, so the articles render as the page says.
  def history_frame_params
    return {} unless @history_pilot

    history_state_params(focus: @history_focus).except(:language_id)
  end

  def reader_articles_frame_path(law)
    options = history_frame_params.merge(language_id: @language_id, show_article_exdecs: params[:show_article_exdecs])
    return logies_annex_history_articles_path(**options) if @history_pilot && law.numac == LogiesAnnex6::NUMAC

    # A browser can reuse this frame for an hour without revalidating its ETag.
    # Change its address when the rendered reader changes, keeping law permalinks stable.
    articles_law_path(law, **options, v: CacheVersionHelper.render_code_version)
  end

  def history_focus?(key, step = nil)
    @history_focus.present? && @history_focus[0] == key && (step.nil? || @history_focus[1] == step)
  end

  def history_permalink(key, body)
    article_permalink_for(Struct.new(:article_title, :article_text, :article_type).new(key, body, 'ART'))
  end

  # The pilot's state of one article key on the page:
  #   versions   its wordings (text periods), oldest first;
  #   selected   the wording the archive gives: the reader's choice (chosen true) when it names one, else, with an
  #              archive date, the wording that applies that day, else the current wording; nil for a gap;
  #   live_body  on the live page, the live row's text (shown unless the reader chose a wording);
  #   shown_body the text displayed outside comparison mode; compare_base: the historical wording to redline
  #              against the live article, including the oldest available wording;
  #   disputes   its disputed stretches; dispute: the one holding the archive date (not presented as in force);
  #   gap        an 'unknown' period holding the date; ambiguous: covering periods disagree and no page settles it;
  #   undetermined the shown wording's commencement is 'onbepaald'; off_date: a chosen wording does not apply on the
  #              archive date; absent: no period covers the date;
  #   date_unresolved the archive date itself is unresolved for the key (a dispute, a gap, an ambiguous date, an
  #              undetermined commencement), whatever wording the reader chose: the caveat above the archive states
  #              the law's dates, and a reader's choice does not settle them (Sol 2026-11-21 06:56:33Z: the caveat
  #              kept an article after an inline choice and dropped it on a fresh visit of the same address).
  # A choice that names no wording is ignored, so the date's own state, dispute included, still shows.
  ArticleState = Struct.new(:key, :versions, :selected, :chosen, :disputes, :dispute, :gap, :ambiguous, :absent,
                            :undetermined, :off_date, :live_body, :shown_body, :compare_base, :date_unresolved,
                            keyword_init: true) do
    def live? = !live_body.nil? && !chosen
    def unresolved? = dispute.present? || gap.present? || ambiguous || undetermined || selected&.current_under_review
  end

  # page / page_text_id: the archive view's structure page and its wording for the key (evidence for
  # ArticleHistoryPilot#day_state, the day resolver the chatbot shares).
  # live_body: the live row's text on the current-law page.
  def history_article_state(key, page: nil, page_text_id: nil, live_body: nil)
    return unless @history_pilot && key.to_s.match?(LawsController::HISTORY_KEY)

    numac = params[:numac].to_s
    @history_article_versions ||= {}
    versions = @history_article_versions[key] ||= @history_pilot.article_versions(numac, @history_language, key)
    return if versions.empty?

    @history_article_disputes ||= {}
    disputes = @history_article_disputes[key] ||= @history_pilot.article_disputes(numac, @history_language, key)
    state = ArticleState.new(key: key, versions: versions, disputes: disputes, chosen: false, ambiguous: false,
                             absent: false, undetermined: false, off_date: false, live_body: live_body)
    chosen = @history_versions[key]
    state.selected = versions.find { |version| ArticleHistoryPilot.version_name(version) == chosen } if chosen
    if state.selected
      state.chosen = true
      state.off_date = @history_as_of.present? && !state.selected.covers?(@history_as_of)
      state.date_unresolved = history_date_unresolved?(numac, key, page, page_text_id) if @history_as_of.present?
    elsif @history_as_of.present?
      day = @history_pilot.day_state(numac, @history_language, key, @history_as_of,
                                     page: page, page_text_id: page_text_id)
      return state.tap { state.absent = true } if day.absent

      found = day.found
      state.ambiguous = day.ambiguous
      case found.status
      when 'text' then state.selected = found
      when 'disputed'
        state.dispute = found
        state.selected = versions.rfind { |version| version.text_id == found.text_id }
      else state.gap = found
      end
    else
      state.selected = versions.find(&:current?) || versions.last
    end
    state.undetermined = state.selected&.valid_from_basis == 'undetermined' && !state.chosen
    state.date_unresolved = state.unresolved? unless state.chosen
    history_texts(state)
  end

  # The archive date's own state for the key, as history_article_state reads it when no wording is chosen.
  def history_date_unresolved?(numac, key, page, page_text_id)
    day = @history_pilot.day_state(numac, @history_language, key, @history_as_of, page: page, page_text_id: page_text_id)
    return false if day.absent

    found = day.found
    day.ambiguous || found.status != 'text' || found.valid_from_basis == 'undetermined'
  end

  def history_texts(state)
    if state.live?
      state.shown_body = state.live_body
      same = state.selected && ArticleHistoryPilot.plain(state.live_body) == ArticleHistoryPilot.plain(state.selected.body)
      index = state.versions.index(state.selected)
      previous = state.versions[index - 1] if index&.positive?
      state.compare_base = same ? previous : state.selected
    else
      state.shown_body = state.selected&.body
      state.compare_base = state.selected
    end
    state
  end

  # Date snapshots contain archive rows. Resolve the current side for the requested comparisons
  # from the same law, document language and article key as the normal live reader.
  def history_current_body(history)
    return if @reviewed_article_holds&.include?(history.key)
    return history.live_body unless history.live_body.nil?

    @history_current_bodies ||= Article.where(content_numac: params[:numac], language_id: @language_id)
                                       .where('TRIM(article_title) IN (?)', @history_compare)
                                       .order(:id).pluck(:article_title, :article_text)
                                       .each_with_object({}) { |(title, body), rows| rows[title.strip] ||= body }
    @history_current_bodies[history.key]
  end

  def history_open?(key) = history_focus?(key) && @history_focus[1] != 'close'

  # The article's visible identifier, from its key, as the law's text writes it: "Art. 20.", "Art. 53bis.",
  # "Art. 42_REGION_WALLONNE." (Sol 2026-11-21 10:09:36Z: one menu trigger from the known article key). It stands
  # outside the compared words in a comparison (laws/_history_diff), and alone where the archive date has no wording
  # (a gap), so the article's menu, with its History, is always at hand.
  def history_identifier(key) = "#{key.to_s.sub(/\AArt\.?[[:space:]]*/i, 'Art. ')}."

  # The two wordings of a comparison without the article's identifier, each taken off on its own when that wording
  # starts with exactly it, with or without a space after its dot ("Art. 20.Les", "Art. 20. Les": live 1.1.85 kept
  # both and showed the number as a changed word), and in the full forms "Artikel 20." and "Article 20." too. A longer
  # number ("Art. 20/1.", "Art. 20.1.") or any other leading text is kept whole. [identifier, old words, new words].
  def history_diff_parts(key, old_body, new_body)
    identifier = history_identifier(key)
    [identifier, history_without_identifier(old_body, identifier), history_without_identifier(new_body, identifier)]
  end

  def history_without_identifier(body, identifier)
    text = body.to_s
    number = Regexp.escape(identifier.delete_suffix('.').delete_prefix('Art. '))
    match = /\A[[:space:]\u00A0\u202F]*Art(?:ikel|icle)?\.?[[:space:]\u00A0\u202F]*#{number}[[:space:]\u00A0\u202F]*\.(?![0-9])/i.match(text)
    match ? text[match.end(0)..].to_s.lstrip : text
  end

  # The comparison of a wording with the wording before it, inside the wording's normal presentation
  # (HistoryInlineComparison): both are printed as the law page prints them, and the result is the newer wording's
  # own HTML with the added words marked and the removed words struck where they stood. [html, counts in words].
  def history_inline_comparison(key, old_body, new_body, numac)
    old_html = print_article(old_body, key, 'ART', source_numac: numac)
    new_html = print_article(new_body, key, 'ART', source_numac: numac)
    html, counts = HistoryInlineComparison.compare(old_html, new_html, removed_label: history_label(:removed),
                                                                       added_label: history_label(:added))
    # print_article's own HTML, parsed and serialized again; the two labels are ours
    [html.html_safe, counts]
  end

  # What an article's frame shows, in the form the address asks for it (utils/history_links.js
  # requestedHistoryState): the archive date, the chosen wording, a comparison, the picker open. After Back or Forward
  # a frame showing something else than its address asks is visited again (history_links_controller.js).
  def history_rendered_state(key)
    [@history_as_of.to_s, @history_versions[key].to_s, @history_compare.include?(key) ? '1' : '', history_open?(key) ? '1' : ''].join('|')
  end

  # "01-06-2022 (gearchiveerde versie 024) of 30-04-2023 (gearchiveerde versie 027)": a disputed stretch's days, each
  # with the page that states it.
  def history_dispute_days(stretch)
    ArticleHistoryPilot.dispute_days(stretch.note).map do |day, version|
      source = version == 'current' ? history_label(:current) : "#{history_label(:version)} #{version}"
      "#{history_day(day)} (#{source})"
    end.join(" #{history_label(:or)} ")
  end

  # The article keys of the archive view of a day, in the structure page's order: its headings and articles, the
  # articles absent on the day left out, and keys that apply on the day but are not on that page put in number order.
  # [[key, kind, body, text_id]]: body and text_id are the page's own (an article's is used only when the pilot holds no period for
  # it; nil for an article added because it applies on the day).
  def history_snapshot_entries(snapshot)
    numac = params[:numac].to_s
    items = @history_pilot.items(snapshot)
    on_day = @history_pilot.keys_on(numac, @history_language, @history_as_of)
    entries = items.map { |item| [item.key, item.kind, item.body, item.text_id] }
    (on_day - items.map(&:key)).each do |key|
      position = entries.rindex { |entry_key, kind, _| kind == 'article' && (history_order(entry_key) <=> history_order(key)) <= 0 }
      entries.insert(position ? position + 1 : entries.size, [key, 'article', nil, nil])
    end
    entries
  end

  # [[key, kind, body, state]]: the entries with each article's state on the archive date (nil for a heading, or
  # for an article the pilot holds no period for).
  def history_snapshot_rows(structure)
    history_snapshot_entries(structure).map do |key, kind, body, page_text_id|
      next [key, kind, body, nil] if kind == 'heading'

      [key, kind, body, history_article_state(key, page: structure, page_text_id: page_text_id)]
    end
  end

  # The one article a history frame request asks for (LawsController#render_history_frame), as the full view gives
  # it: on an archive date its state from the date's structure page (as history_snapshot_rows), on the current law
  # its live row ([history, live]); nil when the page holds no such article. One row is read, not the law's articles.
  def history_frame_state(key)
    numac = params[:numac].to_s
    return history_frame_state_on_date(numac, key) if @history_as_of.present?

    row = Article.where(content_numac: numac, language_id: @language_id).where('TRIM(article_title) = ?', key).first
    history = row && history_article_state(key, live_body: row.article_text.to_s)
    [history, [row.article_text, row.article_title, row.article_type]] if history
  end

  def history_frame_state_on_date(numac, key)
    structure = @history_pilot.structure_on(numac, @history_language, @history_as_of)
    if !structure && @history_pilot.annex_keys(numac, @history_language).include?(key)
      history = history_article_state(key)
      return [history, nil] if history && (!history.absent || history.chosen)
    end
    entry = structure && history_snapshot_entries(structure).find { |entry_key, kind, _| entry_key == key && kind == 'article' }
    history = entry && history_article_state(key, page: structure, page_text_id: entry[3])
    [history, nil] if history && (!history.absent || history.chosen)
  end

  def history_order(key)
    article, variant = ArticleHistoryPilot.split_variant(key)
    match = article.match(/\AArt\.(\d+)(.*)\z/)
    match ? [match[1].to_i, match[2], variant] : [10**6, article, variant]
  end

  # The other language's key of a regional or future-law variant (Art.42_WAALS_GEWEST <-> Art.42_REGION_WALLONNE).
  HISTORY_VARIANT_PAIRS = { 'WAALS_GEWEST' => 'REGION_WALLONNE', 'VLAAMS_GEWEST' => 'REGION_FLAMANDE',
                            'BRUSSELS_HOOFDSTEDELIJK_GEWEST' => 'REGION_DE_BRUXELLES-CAPITALE',
                            'TOEKOMSTIG RECHT' => 'DROIT FUTUR' }.freeze

  def self.history_key_for(key, language)
    article, variant = ArticleHistoryPilot.split_variant(key)
    return key if variant.empty?

    target = language == 'fr' ? HISTORY_VARIANT_PAIRS.fetch(variant, variant) : HISTORY_VARIANT_PAIRS.invert.fetch(variant, variant)
    "#{article}#{target.include?(' ') ? ' ' : '_'}#{target}"
  end
end
