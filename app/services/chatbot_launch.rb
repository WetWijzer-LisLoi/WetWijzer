# frozen_string_literal: true

require 'sqlite3'
require 'uri'

# An exact, public document identity that a chat can carry through sign-in and 2FA.
# Each hop verifies the key and language against the same published records as the reader.
module ChatbotLaunch
  KIND = 'parliamentary'
  REFERENCES = {
    'parliamentary' => LegalChatbot::ViewedDocument::ROW_ID,
    'jurisprudence' => LegalChatbot::ViewedDocument::CASE_REFERENCE,
    'legislation' => /\A\d{4}[0-9A-Z]\d{5}\z/
  }.freeze
  KEYS = %i[context_kind context_reference context_language].freeze
  COLUMNS = 'id, parliament, dossier_number, document_number, title, substr(content, 1, 4000), url, legislation_numac, ' \
            'legislature, document_type, document_date, language, pdf_url'

  module_function

  def draft_tuple(params)
    source = params[:draft_source]
    identifier = params[:draft_id]
    language = params[:draft_language]
    return {} unless source.is_a?(String) && identifier.is_a?(String) && language.is_a?(String)
    return {} if source.bytesize > 20 || identifier.bytesize > 32 || language.bytesize > 1

    valid = case source
            when 'legislation'
              %w[1 2 3].include?(language) && identifier.match?(/\A(?:[0-9A-Z]{10}|FISCONET_[0-9]{1,6})\z/)
            when 'jurisprudence', 'parliamentary'
              %w[1 2].include?(language) && identifier.match?(/\A[1-9][0-9]{0,17}\z/)
            end
    valid ? { draft_source: source, draft_id: identifier, draft_language: language } : {}
  end

  # The tuple of params-like input ({context_kind:, context_reference:, context_language:}), or nil for any other shape.
  def tuple(source)
    return nil unless source.respond_to?(:[])

    kind, reference, language = KEYS.map { |key| source[key] || source[key.to_s] }
    return nil unless [kind, reference, language].all?(String)
    return nil unless REFERENCES[kind]&.match?(reference) && LegalChatbot::ViewedDocument::LANGUAGE_IDS.key?(language)

    { context_kind: kind, context_reference: reference, context_language: language }
  end

  # The tuple a relative return path names ("/chatbot?context_kind=...&context_reference=...&context_language=..."), or
  # nil: the sign-in form's redirect_to, carried across the second-factor step.
  def tuple_from_path(path)
    return nil unless path.is_a?(String) && path.bytesize <= 2048 && path.start_with?('/chatbot?')

    tuple(URI.decode_www_form(path.delete_prefix('/chatbot?')).to_h)
  rescue ArgumentError
    nil
  end

  # No fallback to a different document or language when a direct link no longer resolves.
  def document(tuple, path: ENV.fetch('CHAMBER_DB') { Rails.root.join('storage', 'chamber.sqlite3').to_s }, law_scope: Legislation.in_site_languages)
    return unless tuple

    case tuple[:context_kind]
    when 'legislation'
      language_id = LegalChatbot::ViewedDocument::LANGUAGE_IDS.fetch(tuple[:context_language])
      law_scope.select(:numac, :language_id, :title).find_by(numac: tuple[:context_reference], language_id: language_id)
    when 'jurisprudence'
      viewed = LegalChatbot::ViewedDocument.from_params({ kind: 'jurisprudence', reference: tuple[:context_reference], language: tuple[:context_language] })
      row = LegalChatbot::JurisprudenceSearch.new(embedding_service: nil).viewed_case_for(viewed, include_text: false)
      row if row && row[:source_language] == tuple[:context_language]
    when KIND
      parliamentary_document(tuple, path) if File.file?(path)
    end
  rescue SQLite3::Exception, ActiveRecord::StatementInvalid => e
    Rails.logger.warn("Chatbot launch lookup unavailable: #{e.class}")
    nil
  end

  def parliamentary_document(tuple, path)
    db = SQLite3::Database.new(path, readonly: true)
    db.busy_timeout = 3000
    row = db.get_first_row("SELECT #{COLUMNS} FROM documents WHERE id = ? LIMIT 1", [tuple[:context_reference].to_i])
    return nil unless row && row[11].to_s == tuple[:context_language]

    { id: row[0], parliament: row[1], dossier_number: row[2], document_number: row[3], title: row[4], content: row[5],
      url: row[6], legislation_numac: row[7], legislature: row[8], document_type: row[9], document_date: row[10],
      language: row[11], pdf_url: row[12] }
  ensure
    db&.close
  end

  # The tuple of a record that resolves, or nil.
  def resolved(tuple, law_scope: Legislation.in_site_languages)
    tuple if document(tuple, law_scope: law_scope)
  end

  # The launch parameters of a record page's own row, for its call-to-action, or nil.
  def for_document(document)
    tuple(context_kind: KIND, context_reference: document[:id].to_s, context_language: document[:language].to_s)
  end
end
