# frozen_string_literal: true

module LegalChatbot
  # Return a labelled extract from the version of the decision on the reader's page.
  # A catalogue summary and the court's operative wording have different attributions.
  module ViewedJudgmentSummary
    LABELS = {
      'nl' => ['Samenvatting bij de uitspraak', 'Beslissing van het rechtscollege', 'Bekijk de uitspraak'],
      'fr' => ['Résumé associé à la décision', 'Dispositif de la décision', 'Consulter la décision'],
      'de' => ['Zusammenfassung zur Entscheidung', 'Tenor der Entscheidung', 'Entscheidung ansehen']
    }.freeze
    DECISION_WORDS = {
      'nl' => /\b(?:verwerp\w*|verworpen|vernietig\w*|nietigverklaring|veroord\w*|beveel\w*|bevolen|bevestig\w*|
                  vernietiging|verwerping|schorst|schorsing|ongegrond|gegrond|ontvankelijk|onontvankelijk|
                  bepaalt|vereist|geldt|moet|mag|houdt|betekent|beschermt|verzet|schendt|schending)\b/ix,
      'fr' => /\b(?:rejette|rejet|annul\p{L}*|condamn\p{L}*|ordonne|confirm\p{L}*|suspend|suspension|maintient|
                  recevab\p{L}*|irrecevab\p{L}*|fond[ée]\p{L}*|dispose|pr[ée]voit|exige|impose|permet|viole|violation)\b/ix,
      'de' => /\b(?:verwirft|verworfen|abgewiesen|weist|aufgehoben|hebt|verurteilt|ordnet|bestätigt|ausgesetzt|
                  zulässig|unzulässig|begründet|unbegründet|bestimmt|verlangt|erfordert|verletzt|verstößt|muss)\b/ix
    }.freeze
    PLACEHOLDER = /\A(?:ECLI:[^\s]+\.?\z|(?:arrest|vonnis|arrêt|jugement|urteil|beschluss)\s+(?:n[r°ºo]\.?(?:\s|\d)|\d)|
                     (?:geen\s+(?:tekst|samenvatting)|(?:texte|résumé)\s+(?:indisponible|non\s+disponible)|
                     (?:texte|résumé)\s+manquant|kein(?:e|en)?\s+(?:Text|Zusammenfassung)))\b/ix
    # The source formatter's broader operative-heading vocabulary also includes conclusions of an
    # advocate or a party. Use only a distinct heading for the judicial disposition here.
    OPERATIVE_HEADING = /\A(?:om\s+(?:die|deze)\s+redenen|door\s+deze\s+redenen|par\s+ces\s+motifs|aus\s+diesen\s+gründen|
                            dictum|dispositif|tenor|beschikkend\s+gedeelte)\s*[,.:]?\z/ix
    # Accept a court actually disposing of the claim, not a party asking it to do so.
    DECREE_OPENING = {
      'nl' => /\A(?:(?:het\s+(?:grondwettelijk\s+)?hof(?:\s+van\s+cassatie)?|de\s+raad(?:\s+van\s+state)?|de\s+rechtbank)\s*[,:]?\s*)?
                (?:[-–]|\d+[.)])?\s*(?:verwerpt|vernietigt|veroordeelt|schorst|verklaart|beveelt|zegt\s+voor\s+recht|
                                         handhaaft|bevestigt|beslist|wijst)\b/ix,
      'fr' => /\A(?:(?:la\s+cour(?:\s+de\s+cassation|\s+constitutionnelle)?|le\s+conseil\s+d['’][eé]tat|le\s+tribunal)\s*[,:]?\s*)?
                (?:[-–]|\d+[.)])?\s*(?:rejette|annule|condamne|ordonne|confirme|suspend|maintient|d[ée]clare|dit\s+pour\s+droit|
                                         d[ée]cide|casse)\b/ix,
      'de' => /\A(?:[-–]|\d+[.)])?\s*(?:(?:die\s+Klage|der\s+Antrag|die\s+Beschwerde|die\s+Berufung)\s+wird\b|
                (?:das\s+Gericht|der\s+(?:Verfassungs-?|Kassations)gerichtshof)\s+(?:verwirft|weist|hebt|ordnet)\b)/ix
    }.freeze
    UNSAFE_TEXT = %r{[<>`*_\\|]|\]\s*\(|(?:https?://|www\.)|[\u0000-\u0008\u000e-\u001f]}i

    module_function

    def call(viewed, row, question:, language:)
      return unless viewed.source == :jurisprudence && viewed.entitled? && row[:viewed_document] == true
      return unless row[:case_number] == viewed.reference && row[:language_id].to_i == viewed.language_id
      return unless row[:source_language] == viewed.language && language == viewed.language
      return if row[:authority_kind] == 'advisory'
      return unless ViewedDocument.plain_summary?(question, kind: :jurisprudence, language: language)

      summary_label, decision_label, link = LABELS.fetch(language)
      catalogue = row[:summary].to_s.squish
      decision = operative_part(row[:full_text].to_s, language)
      sections = {}
      sections[summary_label] = catalogue if quotable?(catalogue, language) && !(decision && normalized_words(catalogue) == normalized_words(decision))
      sections[decision_label] = decision if decision
      return if sections.empty?

      path = JurisprudenceSearch.page_path(viewed.reference, row[:page_language_id])
      quotations = sections.map { |label, text| "**#{label}**\n\n> #{text}" }
      { answer: (quotations << "[#{link}](#{path})").join("\n\n"), path: path, context: sections.values.join("\n\n") }
    end

    def normalized_words(text) = text.unicode_normalize.downcase.scan(/[[:alnum:]]+/)
    private_class_method :normalized_words

    # A long or more complex record can still support normal generation. A catalogue identifier,
    # date, court or empty-summary notice on its own cannot answer a request for the judgment's gist.
    def readable?(row)
      [row[:summary], row[:full_text]].any? do |field|
        text = field.to_s[0, 24_000].squish
        next false if text.empty?
        next true if quotable?(text, row[:source_language])

        # Headings and a title can introduce otherwise substantial body text. Test the prose
        # separately so leading docket details cannot rule out a real ruling.
        lines = field.to_s[0, 24_000].lines.map(&:squish).reject { |line| line.size < 180 && PLACEHOLDER.match?(line) }
        prose = lines.join(' ')
        quotable?(prose, row[:source_language]) || prose.scan(/\p{L}{3,}/).map(&:downcase).uniq.size >= 24
      end
    end

    def quotable?(text, language)
      return false unless text.length.between?(28, 1_300) && DECISION_WORDS[language]&.match?(text)
      return false if PLACEHOLDER.match?(text) || UNSAFE_TEXT.match?(text) || text.end_with?('...', '…', '[…]', '[...]')
      return false unless text.end_with?('.', ')', '»', '”', '!', '?')

      text.scan(/\p{L}+/).length >= 5
    end
    private_class_method :quotable?

    def operative_part(body, language)
      # Keep the entire operative part, including costs, reservations and temporal effects.
      # Do not clip it at a length limit or extract an isolated sentence from a compound order.
      return if body.blank? || body.bytesize > 1_000_000

      lines = body.lines.map(&:squish)
      headings = lines.each_index.select { |i| OPERATIVE_HEADING.match?(lines[i]) }
      return unless headings.one?

      following = lines.drop(headings.first + 1)
      signature = following.index { |line| ParliamentaryHelper::JURISPRUDENCE_SIGNATURE_OPENER.match?(line) }
      text = following.take(signature || following.size).join(' ').squish
      text if DECREE_OPENING.fetch(language).match?(text) && quotable?(text, language)
    end
    private_class_method :operative_part
  end
end
