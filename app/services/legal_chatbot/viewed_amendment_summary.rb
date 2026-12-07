# frozen_string_literal: true

module LegalChatbot
  # Read a short amendment's operative wording and its stated reason as quotations.
  # Article numbers inside this extract describe the proposal, not independently verified law.
  module ViewedAmendmentSummary
    LABELS = {
      'nl' => ['Voorgestelde wijziging', 'Verantwoording van de indieners', 'Bekijk het amendement'],
      'fr' => ['Modification proposée', 'Justification des auteurs', 'Consulter l’amendement']
    }.freeze
    REASON_HEADING = /\A(?:VERANTWOORDING|JUSTIFICATION)\z/i
    ARTICLE_START = /\AArt(?:ikel|icle)?\.?\s+\d/i
    ARTICLE_HEADING = %r{\AArt(?:ikel|icle)?\.?\s+\d+[\w/.-]*\z}i
    AMENDMENT_NUMBER = /\A(?:Nr\.?|N[°ºo]\.?)\s*\d+\b/i
    COVER_METADATA = %r{\A(?:(?:amendements?|wetsontwerp|wetsvoorstel|projet\s+de\s+loi|proposition\s+de\s+loi|
                            doc(?:ument)?s?|dossier|stuk|zie|voir|nr|n[°º])|[\d[:space:].,:()/–—-])+\z}ix
    SIGNATURE = /\A\p{Lu}[\p{L}’' .-]+\s+\([\p{L}\d&+ .-]+\)\z/
    # Excerpts are put in Markdown blockquotes. More complex markup goes through the normal guarded path.
    UNSAFE_MARKUP = %r{[<>\[\]`*_\\|]|(?:https?://|www\.)}i

    module_function

    def call(viewed, row, question:, language:)
      return unless viewed.source == :parliamentary && row[:viewed_document] == true
      return unless row[:document_id].to_s == viewed.reference && row[:source_language] == viewed.language
      return unless language == viewed.language && LABELS.key?(language)
      return unless ViewedDocument.plain_summary?(question, kind: viewed.kind, language: language)
      return unless row[:parliament] == 'chamber' && row[:document_type].to_s.strip.casecmp?('amendement')

      excerpts = passages(row[:content].to_s, row[:title].to_s)
      return unless excerpts

      clause, reason = excerpts
      path = Rails.application.routes.url_helpers.parliamentary_path(row.fetch(:document_id), same_language: 1)
      change, justification, link = LABELS.fetch(language)
      { answer: "**#{change}**\n\n> #{clause}\n\n**#{justification}**\n\n> #{reason}\n\n[#{link}](#{path})",
        path: path }
    end

    def passages(body, title)
      return if body.blank? || body.size > 3_000

      # A separate article heading and justification heading distinguish the actual clause from
      # the cover, running references and author list. With multiple clauses, let generation summarize.
      lines = body.lines.map(&:squish).reject(&:empty?)
      articles = lines.each_index.select { |i| ARTICLE_START.match?(lines[i]) }
      reasons = lines.each_index.select { |i| REASON_HEADING.match?(lines[i]) }
      return unless articles.one? && reasons.one? && articles.first + 1 < reasons.first
      return unless ARTICLE_HEADING.match?(lines[articles.first])
      return unless lines.one? { |line| AMENDMENT_NUMBER.match?(line) }
      return unless articles.first.positive? && AMENDMENT_NUMBER.match?(lines[articles.first - 1])

      # Some attachments start directly at their amendment number. Other covers wrap their
      # catalogue title and docket over several lines or list them in a different order.
      title = title.squish.downcase
      return unless lines.take(articles.first - 1).all? { |line| COVER_METADATA.match?(line) || title.include?(line.downcase) }

      clause = lines[articles.first...reasons.first].join(' ')
      tail = lines.drop(reasons.first + 1)
      reason_lines, signatures = tail.partition { |line| !SIGNATURE.match?(line) }
      # Signatures may occur only at the end. Never splice a later provision into the justification.
      return unless tail == reason_lines + signatures

      reason = reason_lines.join(' ')
      return unless [clause, reason].all? { |part| part.size.between?(12, 550) && part.end_with?('.', '!', '?') && !UNSAFE_MARKUP.match?(part) }

      [clause, reason]
    end
    private_class_method :passages
  end
end
