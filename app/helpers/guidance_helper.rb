# frozen_string_literal: true

# Helpers for the official guidance pages (GuidanceController).
module GuidanceHelper
  # The builder already reduced the HTML to these; the page sanitizes again so a bad artifact cannot inject markup.
  GUIDANCE_TAGS = %w[p br ul ol li table thead tbody tfoot tr th td caption h2 h3 h4 h5 h6 strong b em i u sup sub
                     blockquote a dl dt dd pre code].freeze
  GUIDANCE_ATTRIBUTES = %w[href colspan rowspan].freeze

  def guidance_body(html)
    sanitize(html.to_s, tags: GUIDANCE_TAGS, attributes: GUIDANCE_ATTRIBUTES)
  end

  # A search snippet: escaped text with the hits marked.
  def guidance_snippet(text)
    escaped = ERB::Util.html_escape(text.to_s).to_str
    escaped.gsub(GuidanceCorpus::HIT_START, '<mark>').gsub(GuidanceCorpus::HIT_END, '</mark>')
           .then { |marked| balance_marks(marked) }.html_safe
  end

  def guidance_document_path(row, language: row['language'], edition: nil)
    params = { lang: language }
    params[:edition] = edition if edition.present?
    guidance_path(source: row['source'], key: row['work_key'], **params)
  end

  def guidance_language_name(code)
    t("guidance.languages.#{code}", default: code.to_s.upcase)
  end

  private

  # snippet() can cut a hit in two; never leave an unclosed or stray mark.
  def balance_marks(html)
    depth = 0
    html = html.gsub(%r{</?mark>}) do |tag|
      if tag == '<mark>'
        depth += 1
        depth == 1 ? tag : ''
      elsif depth.positive?
        depth = 0
        tag
      else
        ''
      end
    end
    depth.positive? ? "#{html}</mark>" : html
  end
end
