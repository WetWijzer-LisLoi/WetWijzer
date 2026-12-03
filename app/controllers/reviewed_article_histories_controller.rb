# frozen_string_literal: true

class ReviewedArticleHistoriesController < ApplicationController
  def show
    no_store
    @edition = ReviewedArticleEdition.for_article(params[:numac], params[:language_id], params[:article])
    return head :not_found unless @edition

    @day = params.key?(:as_of) ? parse_day(params[:as_of]) : Date.current
    return head :bad_request unless @day

    @wording = @edition.text_on(@day)
    @title = t('reviewed_history.title', article: @edition.article_title.delete_prefix('Art.'))
    render layout: false if turbo_frame_request?
  end

  private

  def parse_day(value)
    Date.iso8601(value) if value.is_a?(String) && /\A\d{4}-\d{2}-\d{2}\z/.match?(value)
  rescue Date::Error
    nil
  end
end
