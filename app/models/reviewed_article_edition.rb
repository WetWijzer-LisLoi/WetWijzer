# frozen_string_literal: true

# The updater publishes these two wordings atomically with the live article.
# Some installations have not activated the reviewed corpus yet.
class ReviewedArticleEdition < ReadonlyRecord
  self.primary_key = %i[content_numac language_id article_title]

  JUSTEL_DECREE_NOTE = %r{<(?:(?:Opgeheven bij|Abrogé par|Ingevoegd bij|Inséré par) )?(?:DVR|DCFL|BVR) \d{4}-\d{2}-\d{2}/[^<>]+>}i

  def self.escape_decree_notes(text)
    text.to_s.gsub(JUSTEL_DECREE_NOTE) { |note| ERB::Util.html_escape(note) }
  end

  VCRO = '2009A35738'
  AMENDING_DECREE = '2024005643'
  ARTICLE_KEY = /\AArt\.\d+\.\d+\.\d+\z/

  class Hold < ReadonlyRecord
    self.table_name = 'reviewed_article_holds'
    self.primary_key = %i[content_numac language_id article_title]
  end

  def self.held_titles(numac, language_id)
    return LogiesAnnex6.held?(language_id) ? Set[LogiesAnnex6::KEY] : Set.new if numac == LogiesAnnex6::NUMAC

    return Set.new unless numac == VCRO && %w[1 2].include?(language_id.to_s)
    return Set.new unless connection_pool.with_connection { |db| db.data_source_exists?(Hold.table_name) }

    Hold.where(content_numac: numac, language_id: language_id).pluck(:article_title).to_set
  end

  def held?
    self.class.held_titles(content_numac, language_id).include?(article_title)
  end

  def self.for_article(numac, language_id, article_title)
    return unless article_title.is_a?(String) && ARTICLE_KEY.match?(article_title)

    reviewed_articles(numac, language_id)&.find_by(article_title: article_title)
  end

  def self.reviewed_articles(numac, language_id)
    return unless numac == VCRO && %w[1 2].include?(language_id.to_s)

    connection_pool.with_connection do |db|
      tables = db.select_values(<<~SQL)
        SELECT name FROM sqlite_schema WHERE type='table' AND name IN
          ('reviewed_article_editions','reviewed_article_toc_edits','reviewed_article_holds','vcro_activation_receipts')
      SQL
      next if tables.empty?

      registry_count = tables.count { |name| name != 'vcro_activation_receipts' }
      unless tables.include?(table_name)
        # No ledger can be queried. A known active or partial installation
        # still selects primary retrieval, and never enables a legacy sidecar.
        next none if registry_count.positive? || !reverted_receipts?(db)

        next
      end

      scope = where(content_numac: numac, language_id: language_id, article_type: 'ART')
      next scope unless registry_count == 3 && tables.include?('vcro_activation_receipts') && reverted_receipts?(db)

      # Shared tables may outlive the inverse. Any surviving VCRO row keeps
      # both languages on the guarded retrieval path.
      remaining = db.select_value(<<~SQL)
        SELECT 1 WHERE EXISTS (SELECT 1 FROM reviewed_article_editions WHERE content_numac='2009A35738' AND language_id IN (1,2))
          OR EXISTS (SELECT 1 FROM reviewed_article_toc_edits WHERE content_numac='2009A35738' AND language_id IN (1,2))
          OR EXISTS (SELECT 1 FROM reviewed_article_holds WHERE content_numac='2009A35738' AND language_id IN (1,2))
      SQL
      scope if remaining
    end
  end

  def self.reverted_receipts?(db)
    db.select_value(<<~SQL).present?
      SELECT 1 WHERE EXISTS (SELECT 1 FROM vcro_activation_receipts)
        AND NOT EXISTS (SELECT 1 FROM vcro_activation_receipts
          WHERE (CASE WHEN json_valid(receipt) THEN json_extract(receipt, '$.state') END) IS NOT 'reverted')
    SQL
  end
  private_class_method :reverted_receipts?

  def text_on(day)
    return unless day.is_a?(Date) && day <= Date.current
    return previous_text if previous_from && (previous_from...effective_on).cover?(day.iso8601)
    return if day.iso8601 < effective_on || held? || !law_in_force_on?(day)

    # A subsequent consolidation needs its own interval before we can use
    # this wording beyond the boundary again. Closed past intervals survive.
    current_text if Article.where(id: previous_id, content_numac: content_numac, language_id: language_id,
                                  article_type: article_type, article_title: article_title,
                                  article_variant: nil).pick(:article_text) == current_text
  end

  private

  def law_in_force_on?(day)
    law = Legislation.where(numac: content_numac, language_id: language_id).pick(:is_abolished, :title)
    return false unless law

    abolished, title = law
    repeal = Legislation.whole_law_repeal_date(title)
    repeal ? day < repeal : abolished != 1
  end
end
