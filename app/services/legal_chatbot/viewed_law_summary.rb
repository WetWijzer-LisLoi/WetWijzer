# frozen_string_literal: true

module LegalChatbot
  # A local, extractive overview of the language edition open in the law reader.
  # Source headings and article extracts stay in the edition's own language.
  module ViewedLawSummary
    Context = Data.define(:reference, :language, :entitled) do
      def kind = 'legislation'
      def entitled? = entitled
    end

    LABELS = {
      'nl' => ['Opbouw van de wetgeving', 'Uit de artikelen', 'Brontekst', 'Open de wetgeving', %w[Nederlands Frans Duits]],
      'fr' => ['Structure du texte législatif', 'Extraits des articles', 'Texte source', 'Consulter le texte', %w[néerlandais français allemand]],
      'de' => ['Aufbau des Gesetzestextes', 'Auszüge aus den Artikeln', 'Quelltext', 'Gesetzestext öffnen', %w[Niederländisch Französisch Deutsch]],
      'en' => ['Structure of the legislation', 'Extracts from the articles', 'Source text', 'Read the legislation', %w[Dutch French German]]
    }.freeze
    LEVELS = [/\A#{LawTocEntries::ORDINAL}(?:boek|livre|buch|deel|partie|teil)\b/io,
              /\A#{LawTocEntries::ORDINAL}(?:titel|titre)\b/io,
              /\A#{LawTocEntries::ORDINAL}(?:hoofdstuk|chapitre|kapitel)\b/io].freeze
    # Keep editorial amendment brackets in legal text, but never let a source create
    # a link, HTML element, Markdown emphasis/code, or a misleading display direction.
    UNSAFE_TEXT = %r{\]\s*[\[(]|\[[^\]]+\]:|[<>`*\u202A-\u202E\u2066-\u2069]|https?://|www\.}i
    ARTICLE_LABEL = %r{\A(?:(?:art(?:ikel|icle)?\.?\s*|§\s*)\d[[:alnum:]./-]*|article\s+(?:unique|premier)\b|enig\s+artikel\b|einziger\s+artikel\b)}i
    # The rows of an edition that may hold a note that Justel left a part out; LawNotIncludedNotices decides.
    NOTE_CANDIDATES = "article_text LIKE '%opgenomen%' OR article_text LIKE '%repris%'"

    module_function

    def from_params(raw, entitled_sources: nil)
      return unless raw.is_a?(Hash) || (raw.is_a?(ActionController::Parameters) && raw.permitted?)

      fields = raw.to_h.stringify_keys
      return unless fields.keys.sort == %w[kind language reference] && fields['kind'] == 'legislation'
      return unless fields['reference'].is_a?(String) && fields['reference'].match?(/\A\d{4}[A-Z0-9]\d{5}\z/)
      return unless ViewedDocument::LANGUAGE_IDS.key?(fields['language'])

      allowed = entitled_sources.nil? || Array(entitled_sources).any? { |source| source.to_s == 'legislation' }
      Context.new(fields['reference'], fields['language'], allowed)
    end

    def request?(question, context:)
      context.is_a?(Context) && ViewedDocument.plain_summary?(question, kind: :legislation)
    end

    def fetch(context:, language:)
      return unless context.is_a?(Context) && context.entitled?

      language_id = ViewedDocument::LANGUAGE_IDS.fetch(context.language)
      law = Legislation.find_by(numac: context.reference, language_id: language_id)
      return unless law && law[:translation_missing].to_i.zero?

      rows = Article.for_language_and_content(language_id, context.reference)
      quotes = article_extracts(rows.where(article_type: 'ART'))
      # Astra 2026-12-16 12:03:51Z: before its extracts, an edition with a part that is not available as text says so,
      # even when that part is all there is to quote (2018012985: its one article refers to an annex in images).
      missing = missing_references(rows).filter_map { |reference| safe_text(reference, 120) }
      return if quotes.empty? && missing.empty?

      title = safe_text(Legislation.generate_short_title(law.title).to_s.sub(/\s*\(NOTE\s*:\s*Consultation des versions antérieures\b.*\)\s*\z/im, ''), 330)
      return if title.blank?

      headings = rows.where(article_type: 'LNK').pluck(Arel.sql('substr(article_text, 1, 600)'))
      if headings.empty?
        toc = Content.where(legislation_numac: context.reference, language_id: language_id).pick(:toc)
        headings = LawTocEntries.call(toc)
      end
      sections = section_headings(headings)
      path = Rails.application.routes.url_helpers.law_path(context.reference, language_id: language_id)
      outline, extracts, original, link, languages = LABELS.fetch(language.to_s, LABELS.fetch('en'))
      notice = missing_notice(missing, language) if missing.any?
      blocks = ["**#{title}**", "#{original} (#{languages.fetch(language_id - 1)}) · NUMAC #{context.reference}", *notice]
      blocks.push("**#{outline}**", sections.map { |heading| "- #{heading}" }.join("\n")) if sections.any?
      blocks.push("**#{extracts}**", quotes.map { |quote| "> #{quote}" }.join("\n\n")) if quotes.any?
      blocks.push("[#{link}](#{path})")
      source = { type: 'WETGEVING', source: 'legislation', source_kind: 'legislation', title: title, law_title: title,
                 numac: context.reference, language: context.language.upcase, url: path }
      { answer: blocks.join("\n\n"), source: source, context: [title, *notice, *sections, *quotes].join("\n") }
    end

    def missing_notice(references, language)
      locale = LABELS.key?(language.to_s) ? language.to_s : 'en'
      I18n.t('law_not_included_notice.summary', locale: locale, references: references.join('; '))
    end
    private_class_method :missing_notice

    # The Gazette references of the notes in the text that applies now, in every row, numbered or not, sampled or
    # not: the whole variant group of each row that may hold one is resolved first (a replacement can remove a note),
    # in one pass for the edition, then each version in force is read through its in-force text (Astra 2026-12-16
    # 15:04:17Z: a future-only note warned; 15:37:08Z: one pending-law lookup).
    def missing_references(rows)
      candidates = rows.where(NOTE_CANDIDATES).pluck(:id).to_set
      return [] if candidates.empty?

      ids = rows.pluck(:id, :article_title)
                .group_by { |_, title| FutureLaw.title_key(FutureLaw.base_title(title)) }.values
                .select { |group| group.any? { |id, _| candidates.include?(id) } }
                .flatten(1).map(&:first)
      texts = FutureLaw.in_force_versions(rows.where(id: ids).to_a)
                       .map { |article| FutureLaw.in_force_text(article.article_text).first }
      LawNotIncludedNotices.references(texts)
    end
    private_class_method :missing_references

    # For long acts pick examples across the whole act, including the end. Fetch full
    # text only for those provisions and their variants, so commencement checks can
    # see complete footnotes without loading an entire code.
    def article_extracts(rows)
      numbered = rows.pluck(:id, :article_title).select { |_, title| title.to_s.match?(ARTICLE_LABEL) }
      groups = numbered.group_by { |_, title| FutureLaw.title_key(FutureLaw.base_title(title)) }.values
      return extracts_for(rows, groups) if groups.size <= 5

      samples = spread(groups, 3)
      quotes = extracts_for(rows, samples)
      # Some older records have only a label or pending wording at a sampled position.
      # Try other positions before concluding that there is no usable article text.
      quotes.empty? ? extracts_for(rows, spread(groups - samples, 3)) : quotes
    end
    private_class_method :article_extracts

    def extracts_for(rows, groups)
      ids = groups.flatten(1).map(&:first)
      selected = rows.where(id: ids).index_by(&:id)
      groups.filter_map do |group|
        versions = FutureLaw.in_force_versions(group.filter_map { |id, _| selected[id] })
        article = versions.first
        next unless article

        text, = FutureLaw.in_force_text(article.article_text)
        # A note that a part is left out is no extract; the prose beside it is (the notice above names the part).
        body = LawNotIncludedNotices.without_notes(text).split(/^\s*[-_]{4,}\s*$/, 2).first.to_s.squish
        substance = body.sub(ARTICLE_LABEL, '').strip
        next unless substance.match?(/\p{L}{2,}/)
        next if substance.match?(%r{\A[.\s]*(?:N/?A|null)[.\s]*\z}i)

        label = FutureLaw.base_title(article.article_title)
        body = "#{label} — #{body}" if label.match?(ARTICLE_LABEL) && !body.match?(ARTICLE_LABEL)
        # Prefer an intact sentence to stopping halfway through a qualification.
        # Longer clauses with no sentence boundary are shown as explicit excerpts.
        first_sentences = body[/\A.{35,418}[.!?](?=\s+(?:[\p{Lu}§]|\d+°)|\z)/] if body.size > 420
        safe_text(first_sentences || body, 420)
      end
    end
    private_class_method :extracts_for

    def section_headings(lines)
      headings = lines.filter_map do |text|
        heading = safe_text(text, 400)
        heading if heading&.match?(LawTocEntries::HEADING_START) && !heading.match?(LawTocEntries::BARE_LABEL)
      end.uniq
      level = LEVELS.lazy.map { |pattern| headings.grep(pattern) }.find { |entries| entries.size >= 2 }
      spread(level || headings, 8)
    end
    private_class_method :section_headings

    def spread(items, limit)
      return items if items.size <= limit

      Array.new(limit) { |i| items[(i * (items.size - 1)).div(limit - 1)] }
    end
    private_class_method :spread

    def safe_text(text, size)
      part = text.to_s.squish.truncate(size, separator: /\s/, omission: '…')
      part if part.present? && !part.match?(UNSAFE_TEXT)
    end
    private_class_method :safe_text
  end
end
