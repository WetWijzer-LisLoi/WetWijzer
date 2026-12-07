# frozen_string_literal: true

module ChatbotHelper
  def chatbot_launch_details(document, context)
    kind, reference, language = context.values_at(:context_kind, :context_reference, :context_language)
    language_id = LegalChatbot::ViewedDocument::LANGUAGE_IDS.fetch(language)
    case kind
    when 'legislation'
      identity = html_to_plain_text(document.title)
      path = law_path(reference, language_id: language_id)
      data = { context_type: 'law', law_numac: reference, law_title: identity.truncate(200), law_url: path }
    when 'jurisprudence'
      identity = [document[:court], reference].compact_blank.join(' · ')
      path = jurisprudence_path(reference, language_id: language_id)
      data = { context_type: kind, case_number: reference, case_court: document[:court], case_date: document[:decision_date] }
    when 'parliamentary'
      heading = parliamentary_record_heading(document)
      identity = parliamentary_record_identity(document, heading)
      path = parliamentary_path(reference, same_language: 1)
      data = { context_type: kind, doc_title: html_to_plain_text(heading[:full_title]).truncate(200),
               doc_parliament: parliamentary_institution_label(document),
               doc_type: heading[:display_type]&.gsub('_', ' ')&.capitalize, doc_number: document[:dossier_number] }
    end
    { identity: identity, path: path, data: data.merge(context_reference: reference, context_language: language, doc_identity: identity) }
  end
end
