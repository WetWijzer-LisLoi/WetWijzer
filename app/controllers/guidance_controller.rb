# frozen_string_literal: true

# Official guidance (open item 67): administrative instructions and similar texts that explain how an authority
# applies the law. Pages and keyword search over GuidanceCorpus; every page says plainly that this is guidance, not
# law, and links the authority's own text. A requested edition is never silently replaced by another one: a reader
# who asks for a quarter gets that quarter or a page that says it is not available (Astra, 12 December 07:33Z).
class GuidanceController < ApplicationController
  def index
    @language = guidance_language
    @query = params[:q].to_s.strip.first(200)
    @archived = params[:archived] == '1'
    @page = params[:page].to_i.clamp(1, GuidanceCorpus::MAX_PAGE)
    GuidanceCorpus.open do |corpus|
      @sources = corpus.sources(@language)
      @source = @sources.map { |s| s['source'] }.find { |s| s == params[:source].to_s }
      @editions = @source ? corpus.edition_keys(@source, @language) : []
      @edition = @editions.find { |e| e == params[:edition].to_s }
      @unavailable_edition = params[:edition].to_s.first(20) if params[:edition].present? && @edition.nil?
      next if @unavailable_edition

      if @query.present?
        @results, @total = corpus.search(query: @query, language: @language, source: @source, edition: @edition,
                                         archived: @archived, page: @page)
      elsif @source
        @browse_edition = @edition || @editions.first
        @browse = corpus.browse(source: @source, language: @language, edition: @browse_edition)
      end
    end
  rescue GuidanceCorpus::Unavailable => e
    Rails.logger.warn("Guidance unavailable: #{e.message}")
    @unavailable = true
    @sources = []
  end

  def show
    @language = guidance_language
    @requested_edition = params[:edition].presence
    return not_found if @requested_edition && !GuidanceCorpus::EDITION.match?(@requested_edition)

    GuidanceCorpus.open do |corpus|
      key = { source: params[:source], work_key: params[:key] }
      @document = corpus.find(**key, language: @language, edition: @requested_edition)
      unless @document
        @other_languages = corpus.languages_of(**key, edition: @requested_edition) - [@language]
        @editions_in_language = corpus.editions_in(**key, language: @language)
      end
    end
    return not_found if @document.nil? && @other_languages.blank? && @editions_in_language.blank?

    @meta_description = @document && "#{@document['title']} - #{@document['edition_label']}"
  rescue GuidanceCorpus::Unavailable => e
    Rails.logger.warn("Guidance unavailable: #{e.message}")
    not_found
  end

  private

  # The reader's language: an explicit ?lang= the corpus has, else the site's content language.
  def guidance_language
    requested = params[:lang].to_s
    return requested if GuidanceCorpus::LANGUAGES.include?(requested)

    GuidanceCorpus::LANGUAGES.include?(content_lang) ? content_lang : 'nl'
  end
end
