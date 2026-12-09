# frozen_string_literal: true

# == LawsCompareActions Concern
#
# Extracted from LawsController (Product Evolution Target #2).
# Contains the bilingual comparison action.
#
# @see LawsController
module LawsCompareActions
  extend ActiveSupport::Concern

  # GET /laws/:numac/compare
  #
  # Displays a side-by-side comparison of both language versions (NL and FR).
  # Useful for bilingual users or translators who need to see both versions simultaneously.
  #
  # @return [void]
  def compare
    @title = "#{t(:compare, default: 'Vergelijken')} - #{@law&.numac}"
    @comparison_holds = [1, 2].to_h { |language| [language, ReviewedArticleEdition.held_titles(params[:numac], language)] }
    no_store if params[:numac] == ReviewedArticleEdition::VCRO

    # Load legislation for both languages
    @law_nl = Legislation.find_by(numac: params[:numac], language_id: 1)
    @law_fr = Legislation.find_by(numac: params[:numac], language_id: 2)
    load_german_edition
    @german_comparison_laws = [@law_nl, @law_fr].compact.select { |law| readable_articles?(law) } if @german_articles_available
    if params[:pair].present?
      return head :not_found unless german_site? && @german_articles_available

      base = @german_comparison_laws.find { |law| params[:pair] == (law.language_id == 1 ? 'nl-de' : 'fr-de') }
      return head :not_found unless base

      @title = "#{t('law_german_edition.comparison', pair: params[:pair].upcase.tr('-', '/'))} - #{@law.numac}"
      @canonical_url = "https://#{SiteBrand.canonical_domain_for('gesetzguide')}#{compare_law_path(@law, pair: params[:pair])}"
      @comparison_editions = [base, @german_edition]
      @comparison_articles = @comparison_editions.to_h do |law|
        [law.language_id, Article.where(content_numac: law.numac, language_id: law.language_id).in_document_order]
      end
      german_content = Content.find_by(legislation_numac: @german_edition.numac, language_id: @german_edition.language_id)
      @german_notice = helpers.german_text_notice(@german_edition, german_content)
      return render :compare_german
    end

    # Load content for both languages
    @content_nl = Content.includes(:legislation).find_by(legislation_numac: params[:numac], language_id: 1)
    @content_fr = Content.includes(:legislation).find_by(legislation_numac: params[:numac], language_id: 2)

    # Load articles for both languages, with the reviewed wordings of open item 59
    rows, @comparison_wordings = reviewed_comparison(params[:numac],
                                                     Article.where(content_numac: params[:numac], language_id: 1).in_document_order,
                                                     Article.where(content_numac: params[:numac], language_id: 2).in_document_order)
    @articles_nl, @articles_fr = rows.values_at(1, 2)
  end

  private

  # Open item 59: the reviewed wordings, as on the law page. The two columns pair rows by position, so the rows the
  # wordings fold in leave only when both languages fold the same positions; otherwise every row stays and only the
  # reviewed texts change. Returns the rows and the overlays (nil where none applies) by language. The bilingual
  # exports (LawsExportActions) read the same.
  def reviewed_comparison(numac, rows_nl, rows_fr)
    rows = { 1 => rows_nl.to_a, 2 => rows_fr.to_a }
    unfolded = rows.transform_values(&:dup)
    overlays = rows.to_h { |language, list| [language, ReviewedWording.apply!(list, numac, language)] }
    folded_at = overlays.to_h do |language, overlay|
      [language, (overlay&.folded || {}).values.map { |_owner, row| unfolded[language].index(row) }.sort]
    end
    [folded_at[1] == folded_at[2] ? rows : unfolded, overlays]
  end

  def load_german_edition
    @german_edition = Legislation.german_with_provenance.find_by(numac: @law.numac)
    @german_articles_available = @german_edition && readable_articles?(@german_edition)
  end

  def readable_articles?(law)
    Article.where(content_numac: law.numac, language_id: law.language_id, article_type: 'ART')
           .where("trim(article_text, char(9,10,13,32,160)) <> ''").exists?
  end
end
