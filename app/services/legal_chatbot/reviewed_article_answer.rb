# frozen_string_literal: true

module LegalChatbot
  # A request for the wording of one reviewed VCRO article on one day. The
  # reader and the chatbot resolve that wording through the same edition.
  module ReviewedArticleAnswer
    ACT = /\b(?:VCRO|Vlaamse Codex Ruimtelijke Ordening|Code flamand de l['’]aménagement du territoire|2009A35738)\b/i
    ACT_REFERENCE = /(?:van (?:de |het )?|du |de la |le |de )?#{ACT}/i
    DATE = Regexp.union(DatedArticleAnswer::DAY_PATTERNS.map(&:first))
    ARTICLE = %r{(?<![[:alnum:].])(?:l['’])?(?:(?:artikel|article|art\.)\s*)?(\d+\.\d+\.\d+)(?![[:alnum:]./])|\b(?:dit artikel|cet article)\b}i
    # Match the entire remaining request. Extra laws, dates, article numbers,
    # comparisons and requests about a case must reach the normal service.
    WORDING_INTRO = /\A
      (?:hoe\ luid(?:t|de)|wat\ (?:zei|zegt|bepaalde|bepaalt|stond\ er\ in|staat\ er\ in|stond\ in|staat\ in)|
       (?:wat\ (?:was|is)\ (?:de|het)|geef(?:\ me)?\ (?:de|het)|welke)\ (?:tekst|versie|bewoording)(?:\ van)?|
       que\s+(?:dit|disait|prévoyait|prévoit)|(?:quel(?:le)?\ (?:est|était)\ (?:le|la)|donnez(?:-moi)?\ (?:le|la))\ (?:texte|version|teneur|rédaction)\ de)?
      \z/ix
    WORDING_END = /\A(?:gold|was van kracht|van kracht was|était en vigueur)?\z/i
    PINNED_WORDING = /\A(?:welke (?:tekst|versie) (?:gold|was van kracht)|quelle (?:était|est) la version en vigueur)\z/i

    module_function

    def call(question, language:, context:)
      return unless %w[nl fr].include?(language)

      request = question.to_s.sub(/\A\[Context:[^\n]*\]\n\n/, '').squish.delete_suffix('?').rstrip
      on_vcro = context[:numac] == ReviewedArticleEdition::VCRO
      return unless on_vcro || request.match?(ACT)

      request = request.sub(ACT_REFERENCE, ' ')
      pinned_day = context[:as_of] if on_vcro
      day, request = dated_request(request, pinned_day)
      return unless day

      pinned = context[:article] if on_vcro
      key = requested_article(request.squish, pinned)
      return unless key

      source_language = on_vcro && %w[nl fr].include?(context[:language]) ? context[:language] : language
      edition = ReviewedArticleEdition.for_article(ReviewedArticleEdition::VCRO, source_language == 'fr' ? 2 : 1, key)
      answer(edition, day, language, source_language) if edition
    end

    def requested_article(request, pinned)
      reference = ARTICLE.match(request)
      return pinned if !reference && PINNED_WORDING.match?(request)
      return unless reference && WORDING_INTRO.match?(reference.pre_match.strip) && WORDING_END.match?(reference.post_match.strip)

      reference[1] ? "Art.#{reference[1]}" : pinned
    end

    def dated_request(request, pinned_day)
      first = DATE.match(request)
      unless first
        return unless DatedArticleAnswer.valid_day?(pinned_day)

        return [Date.iso8601(pinned_day.to_s), request]
      end

      return if DATE.match?(request, first.end(0))

      iso = DatedArticleAnswer.days_in(first[0]).first
      return unless iso

      [Date.iso8601(iso), request.sub(/(?:\b(?:op|au|le|en date du)\s+)?#{DATE}/i, ' ')]
    end

    def answer(edition, day, language, source_language)
      urls = Rails.application.routes.url_helpers
      archive = urls.reviewed_article_history_path(numac: ReviewedArticleEdition::VCRO, language_id: edition.language_id, article: edition.article_title, as_of: day.iso8601)
      decree = urls.law_path(ReviewedArticleEdition::AMENDING_DECREE, language_id: edition.language_id, anchor: "art-#{edition.basis_article}")
      wording = edition.text_on(day)
      date = I18n.l(day, locale: language.to_sym)
      law = language == 'fr' ? 'Code flamand de l’aménagement du territoire' : 'Vlaamse Codex Ruimtelijke Ordening'
      number = edition.article_title.delete_prefix('Art.')
      heading = language == 'fr' ? "Article #{number} du #{law} au #{date}" : "Artikel #{number} van de #{law} op #{date}"
      heading += language == 'fr' ? ' (texte néerlandais)' : ' (Franse tekst)' if source_language != language
      reference = I18n.t('reviewed_history.decree', locale: language, article: edition.basis_article)
      body = wording ? wording.lines.map { |line| "> #{line.chomp}" }.join("\n") : I18n.t('reviewed_history.unknown', locale: language, date: date)
      sources = [{ source: 'legislation', numac: ReviewedArticleEdition::VCRO, article_title: edition.article_title,
                   law_title: "#{law} (#{date})", language: source_language.upcase, url: archive },
                 { source: 'legislation', numac: ReviewedArticleEdition::AMENDING_DECREE, title: reference, language: source_language.upcase, url: decree }]
      { answer: "**#{heading}**\n\n#{body}\n\n[#{I18n.t('reviewed_history.history', locale: language)}](#{archive}) · [#{reference}](#{decree})",
        sources: sources, language: language, answer_provenance: AnswerMeta.provenance(status: 'no_model_answer') }
    end
  end
end
