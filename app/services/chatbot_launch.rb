# frozen_string_literal: true

require 'sqlite3'
require 'uri'

# 1.1.143 (Sol 2026-12-02 08:09:58Z and 09:40:12Z): the full chat opened from a parliamentary record keeps that record.
# A launch is the public tuple only: the kind (parliamentary), the record's positive row id and the row's own language
# (nl, fr or de), as the record page's chatbot-context meta gives them (LegalChatbot::ViewedDocument's shapes). It
# crosses the record page's call-to-action, the widget's full-chat link, the sign-in link of a chat message, the sign-in
# form and the second-factor challenge as three query parameters; no return URL, question or session key is stored.
# Each place that uses it resolves it against the chamber database again: the row must exist and be in the given
# language. Anything else is no launch, and the chat stays neutral.
module ChatbotLaunch
  KIND = 'parliamentary'
  ROW_ID = /\A[1-9]\d{0,9}\z/
  LANGUAGES = %w[nl fr de].freeze
  KEYS = %i[context_kind context_reference context_language].freeze
  COLUMNS = 'id, parliament, dossier_number, document_number, title, substr(content, 1, 4000), url, legislation_numac, ' \
            'legislature, document_type, document_date, language, pdf_url'

  module_function

  # The tuple of params-like input ({context_kind:, context_reference:, context_language:}), or nil for any other shape.
  def tuple(source)
    return nil unless source.respond_to?(:[])

    kind, reference, language = KEYS.map { |key| source[key] || source[key.to_s] }
    return nil unless [kind, reference, language].all?(String)
    return nil unless kind == KIND && reference.match?(ROW_ID) && LANGUAGES.include?(language)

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

  # The record a tuple names, as the record page reads it (ParliamentaryController#show), or nil: no tuple, no row, a row
  # in another language, or no database.
  def document(tuple, path: ENV.fetch('CHAMBER_DB') { Rails.root.join('storage', 'chamber.sqlite3').to_s })
    return nil unless tuple && File.file?(path)

    db = SQLite3::Database.new(path, readonly: true)
    db.busy_timeout = 3000
    row = db.get_first_row("SELECT #{COLUMNS} FROM documents WHERE id = ? LIMIT 1", [tuple[:context_reference].to_i])
    return nil unless row && row[11].to_s == tuple[:context_language]

    { id: row[0], parliament: row[1], dossier_number: row[2], document_number: row[3], title: row[4], content: row[5],
      url: row[6], legislation_numac: row[7], legislature: row[8], document_type: row[9], document_date: row[10],
      language: row[11], pdf_url: row[12] }
  rescue SQLite3::Exception => e
    Rails.logger.warn("Chatbot launch lookup unavailable: #{e.class}")
    nil
  ensure
    db&.close
  end

  # The tuple of a record that resolves, or nil.
  def resolved(tuple)
    tuple if document(tuple)
  end

  # The launch parameters of a record page's own row, for its call-to-action, or nil.
  def for_document(document)
    tuple(context_kind: KIND, context_reference: document[:id].to_s, context_language: document[:language].to_s)
  end
end
