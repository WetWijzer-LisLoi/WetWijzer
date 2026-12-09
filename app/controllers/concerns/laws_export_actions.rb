# frozen_string_literal: true

# == LawsExportActions Concern
#
# Extracted from LawsController (Product Evolution Target #2).
# Contains all Word export functionality: single law export, bilingual compare
# export, and Fisconet-specific export.
#
# @see LawsController
module LawsExportActions
  extend ActiveSupport::Concern

  # GET /laws/:numac/export_word
  #
  # Generates and downloads a Word (.docx) document containing all articles and section headings.
  def export_word
    # Fisconet exports use @fisconet_articles directly (set by set_law)
    return export_word_fisconet if @is_fisconet

    load_articles_data
    @articles = reviewed_export_articles(@articles, @language_id, plain: false, wordings: @reviewed_wordings)

    unless @articles.present?
      SecurityLog.warn('law_export_empty', request: request, format: 'word', numac: params[:numac])
      redirect_to root_path, alert: t('laws.no_articles_to_export', default: 'Deze wet heeft geen artikelen om te exporteren.')
      return
    end

    SecurityLog.info('law_export', request: request, format: 'word', numac: params[:numac], articles: @articles.size)

    law_title = @law.present? ? helpers.html_to_plain_text(@law.title) : params[:numac]
    citation_mode = params[:citation] == 'true'
    html_content = build_word_header(law_title)

    # Add Word's built-in TOC field
    section_headings = @articles.select { |a| a.article_type == 'LNK' }
    html_content += build_word_toc if section_headings.any?

    @articles.each do |article|
      html_content += render_article_html_for_word(article, citation_mode)
    end

    html_content += '</body></html>'

    base_name = law_title.parameterize.presence || params[:numac]
    filename = citation_mode ? "#{base_name}-citaat.doc" : "#{base_name}.doc"

    send_data html_content,
              filename: filename,
              type: 'application/msword',
              disposition: 'attachment'
  end

  # GET /laws/:numac/export_word_compare
  #
  # Generates a two-column Word document with NL and FR versions side by side.
  def export_word_compare
    law_nl = Legislation.find_by(numac: params[:numac], language_id: 1)
    law_fr = Legislation.find_by(numac: params[:numac], language_id: 2)
    rows, wordings = reviewed_comparison(params[:numac], Article.for_language_and_content(1, params[:numac]),
                                         Article.for_language_and_content(2, params[:numac]))
    articles_nl = reviewed_export_articles(rows[1], 1, plain: false, wordings: wordings[1])
    articles_fr = reviewed_export_articles(rows[2], 2, plain: false, wordings: wordings[2])

    unless articles_nl.present? || articles_fr.present?
      redirect_to root_path, alert: t('laws.no_articles_to_export', default: 'Deze wet heeft geen artikelen om te exporteren.')
      return
    end

    SecurityLog.info('law_export', request: request, format: 'word_compare', numac: params[:numac], nl: articles_nl.size, fr: articles_fr.size)

    is_dutch_site = I18n.locale == :nl
    left_lang = is_dutch_site ? 'NL' : 'FR'
    right_lang = is_dutch_site ? 'FR' : 'NL'
    left_law = is_dutch_site ? law_nl : law_fr
    right_law = is_dutch_site ? law_fr : law_nl
    left_articles = is_dutch_site ? articles_nl : articles_fr
    right_articles = is_dutch_site ? articles_fr : articles_nl

    law_title_left = left_law.present? ? helpers.html_to_plain_text(left_law.title) : params[:numac]
    law_title_right = right_law.present? ? helpers.html_to_plain_text(right_law.title) : params[:numac]

    citation_mode = params[:citation] == 'true'
    html_content = build_word_compare_header(law_title_left, left_lang, right_lang, law_title_right)

    max_articles = [left_articles.size, right_articles.size].max
    max_articles.times do |i|
      left_html = render_article_for_word(left_articles[i], citation_mode)
      right_html = render_article_for_word(right_articles[i], citation_mode)
      row_class = left_articles[i]&.article_type == 'LNK' || right_articles[i]&.article_type == 'LNK' ? ' class="section"' : ''
      html_content += "<tr#{row_class}><td>#{left_html}</td><td>#{right_html}</td></tr>\n"
    end

    html_content += '</table></body></html>'

    citation_suffix = citation_mode ? '_citaat' : ''
    filename = "#{params[:numac]}_#{left_lang}_#{right_lang}#{citation_suffix}.doc"

    send_data html_content,
              filename: filename,
              type: 'application/msword',
              disposition: 'attachment'
  end

  # GET /laws/:numac/export_typst
  #
  # Generates and downloads a Typst (.typ) document containing all articles and section headings.
  def export_typst
    return export_typst_fisconet if @is_fisconet

    load_articles_data
    @articles = reviewed_export_articles(@articles, @language_id, plain: true, wordings: @reviewed_wordings)

    unless @articles.present?
      SecurityLog.warn('law_export_empty', request: request, format: 'typst', numac: params[:numac])
      redirect_to root_path, alert: t('laws.no_articles_to_export', default: 'Deze wet heeft geen artikelen om te exporteren.')
      return
    end

    SecurityLog.info('law_export', request: request, format: 'typst', numac: params[:numac], articles: @articles.size)

    law_title = @law.present? ? helpers.html_to_plain_text(@law.title) : params[:numac]
    citation_mode = params[:citation] == 'true'

    typst_content = TypstGenerator.law_document(
      title: law_title,
      articles: @articles,
      citation_mode: citation_mode,
      locale: I18n.locale
    )

    base_name = law_title.parameterize.presence || params[:numac]
    filename = citation_mode ? "#{base_name}-citaat.typ" : "#{base_name}.typ"

    send_data typst_content,
              filename: filename,
              type: 'text/plain; charset=utf-8',
              disposition: 'attachment'
  end

  # GET /laws/:numac/export_typst_compare
  #
  # Generates a two-column Typst document with NL and FR versions side by side.
  def export_typst_compare
    law_nl = Legislation.find_by(numac: params[:numac], language_id: 1)
    law_fr = Legislation.find_by(numac: params[:numac], language_id: 2)
    rows, wordings = reviewed_comparison(params[:numac], Article.for_language_and_content(1, params[:numac]),
                                         Article.for_language_and_content(2, params[:numac]))
    articles_nl = reviewed_export_articles(rows[1], 1, plain: true, wordings: wordings[1])
    articles_fr = reviewed_export_articles(rows[2], 2, plain: true, wordings: wordings[2])

    unless articles_nl.present? || articles_fr.present?
      redirect_to root_path, alert: t('laws.no_articles_to_export', default: 'Deze wet heeft geen artikelen om te exporteren.')
      return
    end

    SecurityLog.info('law_export', request: request, format: 'typst_compare', numac: params[:numac], nl: articles_nl.size, fr: articles_fr.size)

    is_dutch_site = I18n.locale == :nl
    left_lang = is_dutch_site ? 'NL' : 'FR'
    right_lang = is_dutch_site ? 'FR' : 'NL'
    left_law = is_dutch_site ? law_nl : law_fr
    right_law = is_dutch_site ? law_fr : law_nl
    left_articles = is_dutch_site ? articles_nl : articles_fr
    right_articles = is_dutch_site ? articles_fr : articles_nl

    law_title_left = left_law.present? ? helpers.html_to_plain_text(left_law.title) : params[:numac]
    law_title_right = right_law.present? ? helpers.html_to_plain_text(right_law.title) : params[:numac]

    citation_mode = params[:citation] == 'true'

    typst_content = TypstGenerator.law_compare_document(
      title_left: law_title_left,
      title_right: law_title_right,
      left_lang: left_lang,
      right_lang: right_lang,
      left_articles: left_articles,
      right_articles: right_articles,
      citation_mode: citation_mode,
      locale: I18n.locale
    )

    citation_suffix = citation_mode ? '_citaat' : ''
    filename = "#{params[:numac]}_#{left_lang}_#{right_lang}#{citation_suffix}.typ"

    send_data typst_content,
              filename: filename,
              type: 'text/plain; charset=utf-8',
              disposition: 'attachment'
  end

  # GET /laws/:numac/export_odt
  #
  # Generates and downloads an OpenDocument Text (.odt) file containing all articles and section headings.
  def export_odt
    return export_odt_fisconet if @is_fisconet

    load_articles_data
    @articles = reviewed_export_articles(@articles, @language_id, plain: true, wordings: @reviewed_wordings)

    unless @articles.present?
      SecurityLog.warn('law_export_empty', request: request, format: 'odt', numac: params[:numac])
      redirect_to root_path, alert: t('laws.no_articles_to_export', default: 'Deze wet heeft geen artikelen om te exporteren.')
      return
    end

    SecurityLog.info('law_export', request: request, format: 'odt', numac: params[:numac], articles: @articles.size)

    law_title = @law.present? ? helpers.html_to_plain_text(@law.title) : params[:numac]
    citation_mode = params[:citation] == 'true'

    odt_content = OdtGenerator.law_document(
      title: law_title,
      articles: @articles,
      citation_mode: citation_mode,
      locale: I18n.locale
    )

    base_name = law_title.parameterize.presence || params[:numac]
    filename = citation_mode ? "#{base_name}-citaat.odt" : "#{base_name}.odt"

    send_data odt_content,
              filename: filename,
              type: 'application/vnd.oasis.opendocument.text',
              disposition: 'attachment'
  end

  # GET /laws/:numac/export_odt_compare
  #
  # Generates a two-column ODT document with NL and FR versions side by side.
  def export_odt_compare
    law_nl = Legislation.find_by(numac: params[:numac], language_id: 1)
    law_fr = Legislation.find_by(numac: params[:numac], language_id: 2)
    rows, wordings = reviewed_comparison(params[:numac], Article.for_language_and_content(1, params[:numac]),
                                         Article.for_language_and_content(2, params[:numac]))
    articles_nl = reviewed_export_articles(rows[1], 1, plain: true, wordings: wordings[1])
    articles_fr = reviewed_export_articles(rows[2], 2, plain: true, wordings: wordings[2])

    unless articles_nl.present? || articles_fr.present?
      redirect_to root_path, alert: t('laws.no_articles_to_export', default: 'Deze wet heeft geen artikelen om te exporteren.')
      return
    end

    SecurityLog.info('law_export', request: request, format: 'odt_compare', numac: params[:numac], nl: articles_nl.size, fr: articles_fr.size)

    is_dutch_site = I18n.locale == :nl
    left_lang = is_dutch_site ? 'NL' : 'FR'
    right_lang = is_dutch_site ? 'FR' : 'NL'
    left_law = is_dutch_site ? law_nl : law_fr
    right_law = is_dutch_site ? law_fr : law_nl
    left_articles = is_dutch_site ? articles_nl : articles_fr
    right_articles = is_dutch_site ? articles_fr : articles_nl

    law_title_left = left_law.present? ? helpers.html_to_plain_text(left_law.title) : params[:numac]
    law_title_right = right_law.present? ? helpers.html_to_plain_text(right_law.title) : params[:numac]

    citation_mode = params[:citation] == 'true'

    odt_content = OdtGenerator.law_compare_document(
      title_left: law_title_left,
      title_right: law_title_right,
      left_lang: left_lang,
      right_lang: right_lang,
      left_articles: left_articles,
      right_articles: right_articles,
      citation_mode: citation_mode,
      locale: I18n.locale
    )

    citation_suffix = citation_mode ? '_citaat' : ''
    filename = "#{params[:numac]}_#{left_lang}_#{right_lang}#{citation_suffix}.odt"

    send_data odt_content,
              filename: filename,
              type: 'application/vnd.oasis.opendocument.text',
              disposition: 'attachment'
  end

  private

  # Justel uses angle brackets around legislative provenance. The two plain
  # exporters strip HTML. Escape only those verified notes before that step.
  # The stored article, raw source pair and dated historical wording stay exact.
  def reviewed_export_articles(articles, language_id, plain:, wordings: nil)
    with_reviewed_wording_notes(articles, wordings, language_id) if wordings
    numac = params[:numac].to_s
    if numac == LogiesAnnex6::NUMAC && LogiesAnnex6.held?(language_id)
      return articles.map do |article|
        next article unless article.article_title == LogiesAnnex6::KEY

        article.dup.tap { |copy| copy.article_text = helpers.reviewed_reader_body(article, [LogiesAnnex6::KEY]) }
      end
    end
    return articles unless ReviewedArticleEdition.reviewed_articles(numac, language_id)

    held = ReviewedArticleEdition.held_titles(numac, language_id)
    editions = ReviewedArticleEdition.where(content_numac: numac, language_id: language_id).pluck(:article_title, :variant_title, :current_text)
    certified = editions.to_h { |title, _variant, text| [title, text] }
    variants = editions.to_h { |title, variant, _text| [variant, title] }
    articles.map do |article|
      title = variants.fetch(article.article_title, article.article_title)
      body = certified[title]
      next article unless body

      replacement = if held.include?(title) || body != article.article_text
                      "#{title} #{I18n.t('reviewed_history.source_changed', locale: language_id.to_i == 1 ? :nl : :fr)}"
                    elsif plain || article.article_type == 'LNK'
                      escaped = ReviewedArticleEdition.escape_decree_notes(body)
                      # The chapter exporters take the first line for their heading.
                      article.article_type == 'LNK' ? escaped.gsub(/[[:space:]]+(?=&lt;)/, ' ') : escaped
                    end
      next article if replacement.nil? || replacement == article.article_text

      article.dup.tap { |copy| copy.article_text = replacement }
    end
  end

  # Open item 59: an exported reviewed wording (its text already in place, see ReviewedWording.apply!) ends with the
  # law page's notice as its own paragraph, in the language of the text like the "source changed" line above, and
  # escaped like the stored text it follows. The rows are this request's own, read for the export.
  def with_reviewed_wording_notes(articles, wordings, language_id)
    locale = language_id.to_i == 1 ? :nl : :fr
    articles.each do |article|
      wording = wordings.entry(article.article_title)
      article.article_text = "#{article.article_text}\n\n#{ERB::Util.html_escape(wording.note(locale))}" if wording
    end
  end

  # Fisconet Word export - generates Word doc from @fisconet_articles
  def export_word_fisconet
    unless @fisconet_articles.present?
      SecurityLog.warn('law_export_empty', request: request, format: 'fisconet_word', numac: params[:numac])
      redirect_to root_path, alert: t('laws.no_articles_to_export', default: 'Deze wet heeft geen artikelen om te exporteren.')
      return
    end

    SecurityLog.info('law_export', request: request, format: 'fisconet_word', numac: params[:numac], articles: @fisconet_articles.size)

    law_title = @law.present? ? helpers.html_to_plain_text(@law.title.to_s) : params[:numac]
    citation_mode = params[:citation] == 'true'
    html_content = build_word_header(law_title)

    current_section = nil
    @fisconet_articles.each do |article|
      if article[:section_path].present? && article[:section_path] != current_section
        current_section = article[:section_path]
        is_top = current_section.match?(/^(HOOFDSTUK|TITEL|DEEL|CHAPITRE|TITRE|PART)/i)
        heading_tag = is_top ? 'h1' : 'h2'
        html_content += "<#{heading_tag}>#{ERB::Util.html_escape(current_section)}</#{heading_tag}>\n"
      end

      text = article[:text].to_s.strip
      html_src = article[:html].to_s.strip
      next if text.length <= 10 && html_src.length <= 10

      art_num = FisconetProvision.printed_number(article)
      body_text = html_src.present? && html_src.length > 10 ? helpers.html_to_plain_text(html_src) : text

      if citation_mode
        body_text = body_text.gsub(/\[\d+\s*\.{3}\s*\d*\]/, '').gsub(/\[\d+\s*…\s*\d*\]/, '')
        body_text = body_text.lines.map(&:strip).join("\n").gsub(/\s+/, ' ').strip
      end

      body_escaped = ERB::Util.html_escape(body_text).gsub("\n", "<br>\n")
      label = FisconetProvision.label(art_num, article[:article_title]) # the page heading: never an internal key
      html_content += "<p><b>#{ERB::Util.html_escape(label)}</b> #{body_escaped}</p>\n"
    end

    html_content += '</body></html>'

    base_name = law_title.parameterize.presence || params[:numac]
    filename = citation_mode ? "#{base_name}-citaat.doc" : "#{base_name}.doc"

    send_data html_content,
              filename: filename,
              type: 'application/msword',
              disposition: 'attachment'
  end

  # Fisconet Typst export - generates Typst doc from @fisconet_articles
  def export_typst_fisconet
    unless @fisconet_articles.present?
      SecurityLog.warn('law_export_empty', request: request, format: 'fisconet_typst', numac: params[:numac])
      redirect_to root_path, alert: t('laws.no_articles_to_export', default: 'Deze wet heeft geen artikelen om te exporteren.')
      return
    end

    SecurityLog.info('law_export', request: request, format: 'fisconet_typst', numac: params[:numac], articles: @fisconet_articles.size)

    law_title = @law.present? ? helpers.html_to_plain_text(@law.title.to_s) : params[:numac]
    citation_mode = params[:citation] == 'true'

    typst_content = TypstGenerator.fisconet_document(
      title: law_title,
      fisconet_articles: @fisconet_articles,
      citation_mode: citation_mode,
      locale: I18n.locale
    )

    base_name = law_title.parameterize.presence || params[:numac]
    filename = citation_mode ? "#{base_name}-citaat.typ" : "#{base_name}.typ"

    send_data typst_content,
              filename: filename,
              type: 'text/plain; charset=utf-8',
              disposition: 'attachment'
  end

  # Fisconet ODT export - generates ODT doc from @fisconet_articles
  def export_odt_fisconet
    unless @fisconet_articles.present?
      SecurityLog.warn('law_export_empty', request: request, format: 'fisconet_odt', numac: params[:numac])
      redirect_to root_path, alert: t('laws.no_articles_to_export', default: 'Deze wet heeft geen artikelen om te exporteren.')
      return
    end

    SecurityLog.info('law_export', request: request, format: 'fisconet_odt', numac: params[:numac], articles: @fisconet_articles.size)

    law_title = @law.present? ? helpers.html_to_plain_text(@law.title.to_s) : params[:numac]
    citation_mode = params[:citation] == 'true'

    odt_content = OdtGenerator.fisconet_document(
      title: law_title,
      fisconet_articles: @fisconet_articles,
      citation_mode: citation_mode,
      locale: I18n.locale
    )

    base_name = law_title.parameterize.presence || params[:numac]
    filename = citation_mode ? "#{base_name}-citaat.odt" : "#{base_name}.odt"

    send_data odt_content,
              filename: filename,
              type: 'application/vnd.oasis.opendocument.text',
              disposition: 'attachment'
  end

  # Render a single article for Word export
  def render_article_for_word(article, citation_mode)
    return '-' unless article.present?

    if article.article_type == 'LNK'
      heading_text = helpers.html_to_plain_text(article.article_text).split(/\n|----------/).first.to_s.strip
      heading_text = heading_text.gsub(/\[\d+\s*/, '').gsub(/\s*\]\d+/, '').gsub(/\[\d+\]/, '')
      heading_text = heading_text.gsub(/&nbsp;/i, ' ').gsub(/\s+/, ' ').strip
      level = helpers.section_heading_level(heading_text)
      heading_tag = level <= 4 ? "h#{level}" : 'h4'
      "<#{heading_tag}>#{ERB::Util.html_escape(heading_text)}</#{heading_tag}>"
    else
      rendered_html = helpers.print_article(article.article_text, article.article_title, article.article_type)
      doc = Nokogiri::HTML.fragment(rendered_html)
      doc.css('br').each { |br| br.replace("\n") }

      if citation_mode
        doc.css('.ref-marker').each(&:remove)
        doc.css('.reference').each do |ref|
          text = ref.text.strip
          ref.remove if text.empty? || text.match?(/\A[.…\s]+\z/)
        end
        doc.css('.modification-marker, .domain-tag, .references-section, .abolished-marker').each(&:remove)
      end

      article_text = doc.text.strip
      article_text = clean_citation_text(article_text) if citation_mode

      "<p>#{ERB::Util.html_escape(article_text)}</p>"
    end
  end

  # Render a full article block for single-law export (includes bold article title, paragraph formatting)
  def render_article_html_for_word(article, citation_mode)
    if article.article_type == 'LNK'
      full_text = helpers.html_to_plain_text(article.article_text).strip
      heading_text = full_text.split(/\n|----------/).first.to_s.strip
      heading_text = heading_text.gsub(/\[\d+\s*/, '').gsub(/\s*\]\d+/, '').gsub(/\[\d+\]/, '')
      heading_text = heading_text.gsub(/&nbsp;/i, ' ').gsub(/\s+/, ' ').strip

      level = helpers.section_heading_level(heading_text)
      heading_tag = level <= 6 ? "h#{level}" : 'h6'
      "<#{heading_tag}>#{ERB::Util.html_escape(heading_text)}</#{heading_tag}>\n"
    else
      rendered_html = helpers.print_article(article.article_text, article.article_title, article.article_type)
      doc = Nokogiri::HTML.fragment(rendered_html)
      doc.css('br').each { |br| br.replace("\n") }

      if citation_mode
        doc.css('.ref-marker').each(&:remove)
        doc.css('.reference').each do |ref|
          text = ref.text.strip
          ref.remove if text.empty? || text.match?(/\A[.…\s]+\z/)
        end
        doc.css('.modification-marker, .domain-tag, .references-section, .abolished-marker').each(&:remove)
      end

      article_text = doc.text.strip
      article_text = clean_citation_text(article_text) if citation_mode

      article_title_match = article_text.match(/\A(Art(?:ikel)?\.?\s*\d+[a-z]*\.?)/i)

      if article_title_match
        article_title_text = article_title_match[1]
        article_body = article_text[article_title_match[0].length..].strip

        article_body_escaped = ERB::Util.html_escape(article_body)
        article_body_formatted = article_body_escaped
                                 .gsub(/\n\n+/, "</p>\n<p style=\"text-indent: 1em;\">")
                                 .gsub("\n", "<br>\n")

        "<p><b>#{ERB::Util.html_escape(article_title_text)}</b> #{article_body_formatted}</p>\n"
      else
        article_text_escaped = ERB::Util.html_escape(article_text)
        article_text_formatted = article_text_escaped
                                 .gsub(/\n\n+/, "</p>\n<p style=\"text-indent: 1em;\">")
                                 .gsub("\n", "<br>\n")

        article_text_formatted.present? ? "<p>#{article_text_formatted}</p>\n" : ''
      end
    end
  end

  # Clean up citation text by removing reference artifacts
  def clean_citation_text(text)
    text = text.gsub(/\[\d+\s*\]\d*/, '').gsub(/\[\d+\]/, '').gsub(/\(\d+\)<[^>]*>/, '')
    text = text.gsub(/\[\d+\s*\.{3}\s*\d*\]/, '').gsub(/\[\d+\s*…\s*\d*\]/, '')
    text = text.gsub(/\[\d+\s/, ' ').gsub(/\]\d+/, '').gsub(/\[\d+\]/, '')
    text = text.gsub(/(?:^|\s)\.{3}(?:\s|$)/, ' ').gsub(/(?:^|\s)…(?:\s|$)/, ' ')
    text.lines.map(&:strip).join(' ').gsub(/\s+/, ' ').strip
  end

  # Build Word HTML header with XML namespace and styles
  def build_word_header(law_title)
    <<~HTML
      <html xmlns:o="urn:schemas-microsoft-com:office:office"
            xmlns:w="urn:schemas-microsoft-com:office:word"
            xmlns="http://www.w3.org/TR/REC-html40">
      <head>
        <meta http-equiv="Content-Type" content="text/html; charset=UTF-8">
        <title>#{ERB::Util.html_escape(law_title)}</title>
        <!--[if gte mso 9]>
        <xml>
          <w:WordDocument>
            <w:View>Print</w:View>
            <w:Zoom>100</w:Zoom>
          </w:WordDocument>
        </xml>
        <![endif]-->
        <style>
          body { font-family: "Times New Roman", serif; font-size: 12pt; }
          .title { font-size: 20pt; font-weight: bold; text-align: center; margin-bottom: 18pt; }
          h1 { font-size: 16pt; font-weight: bold; margin-top: 14pt; }
          h2 { font-size: 14pt; font-weight: bold; margin-top: 12pt; }
          h3 { font-size: 13pt; font-weight: bold; margin-top: 10pt; }
          h4 { font-size: 12pt; font-weight: bold; margin-top: 8pt; }
          h5 { font-size: 11pt; font-weight: bold; margin-top: 6pt; }
          h6 { font-size: 10pt; font-weight: bold; margin-top: 6pt; }
          p { margin: 6pt 0; }
        </style>
      </head>
      <body>
        <p style="text-align: right; font-size: 10pt; color: #666;">Geraadpleegd op: #{Date.today.strftime('%d/%m/%Y')}</p>
        <p class="title" style="mso-style-name:Title">#{ERB::Util.html_escape(law_title)}</p>
    HTML
  end

  # Build Word compare document header
  def build_word_compare_header(law_title_left, left_lang, right_lang, law_title_right)
    <<~HTML
      <html xmlns:o="urn:schemas-microsoft-com:office:office"
            xmlns:w="urn:schemas-microsoft-com:office:word"
            xmlns="http://www.w3.org/TR/REC-html40">
      <head>
        <meta http-equiv="Content-Type" content="text/html; charset=UTF-8">
        <title>#{ERB::Util.html_escape(law_title_left)} - #{left_lang}/#{right_lang}</title>
        <style>
          body { font-family: "Times New Roman", serif; font-size: 10pt; }
          table { width: 100%; border-collapse: collapse; }
          td { vertical-align: top; padding: 4pt; border: 1px solid #ccc; width: 50%; }
          .header { background-color: #f0f0f0; font-weight: bold; text-align: center; font-size: 12pt; }
          .title { font-size: 11pt; font-weight: bold; }
          .section { background-color: #f8f8f8; font-weight: bold; }
          h1, h2, h3, h4 { margin: 4pt 0; }
          h1 { font-size: 14pt; }
          h2 { font-size: 12pt; }
          h3 { font-size: 11pt; }
          p { margin: 4pt 0; }
        </style>
      </head>
      <body>
        <p style="text-align: right; font-size: 9pt; color: #666;">#{case I18n.locale when :fr then 'Consulté le' when :de then 'Abgerufen am' when :en then 'Accessed on' else 'Geraadpleegd op' end}: #{Date.today.strftime('%d/%m/%Y')}</p>
        <table>
          <tr class="header">
            <td>#{left_lang}</td>
            <td>#{right_lang}</td>
          </tr>
          <tr>
            <td class="title">#{ERB::Util.html_escape(law_title_left)}</td>
            <td class="title">#{ERB::Util.html_escape(law_title_right)}</td>
          </tr>
    HTML
  end

  # Build Word TOC field
  def build_word_toc
    <<~TOC
      <h2>Inhoud</h2>
      <!--[if gte mso 9]>
      <p class="MsoToc1">
      <span style="mso-field-code: TOC \\\\o &quot;1-6&quot; \\\\h \\\\z \\\\u">
      <span style="mso-element:field-begin"></span>
      TOC \\o "1-6" \\h \\z \\u
      <span style="mso-element:field-separator"></span>
      </span>
      <span style="mso-element:field-end"></span>
      </p>
      <![endif]-->
      <p><i>Klik met de rechtermuisknop en kies "Veld bijwerken" om de inhoudsopgave te genereren.</i></p>
      <br style="page-break-before: always;">
    TOC
  end
end
