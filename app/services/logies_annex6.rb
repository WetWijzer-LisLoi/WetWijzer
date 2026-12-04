# frozen_string_literal: true

# The bundled archive and the writable laws corpus ship independently. The operator
# publishes both verified bodies and their receipt in a single transaction.
class LogiesAnnex6
  NUMAC = '2017040191'
  KEY = 'Art.N6'
  REPLACEMENT_START = '2023-01-01'
  DIGESTS = {
    [1, 1_484_706] => '47955a421c70de23b528376cc1c14dac026c1c18f20ed4c1938e0128af1bb959',
    [2, 1_484_951] => 'a9066f1ef12fb21a92603f3abbc63b68d6071cdf55fdbba01cb82b77cc1143c3'
  }.freeze

  def self.held?(language_id)
    return false unless [1, 2].include?(language_id.to_i)

    Article.with_connection do |db|
      holds = held_languages_sql(db)
      holds && db.select_value("SELECT 1 FROM (#{holds}) WHERE language_id=#{language_id.to_i} LIMIT 1").present?
    end
  end

  def self.held_languages_sql(db)
    return unless db.table_exists?(:logies_annex6_reviews)

    pending = 'SELECT language_id FROM logies_annex6_reviews WHERE reviewed_at IS NULL'
    return pending unless db.table_exists?(:logies_annex6_corrections)
    return pending unless %w[is_abolished repeal_info].all? { |key| db.schema_cache.columns_hash('legislation').key?(key) }

    # An earlier monthly writer might have recorded the parent's proven repeal
    # before it knew how to journal a still-text-bearing Annex.
    <<~SQL.squish
      #{pending} UNION SELECT l.language_id FROM legislation l
      JOIN logies_annex6_corrections c ON c.language_id=l.language_id AND c.active=1
      WHERE l.numac='2017040191' AND l.is_abolished=1 AND CASE WHEN json_valid(l.repeal_info)
        THEN json_type(l.repeal_info,'$.abolished_by')='text' AND trim(json_extract(l.repeal_info,'$.abolished_by'))<>'' ELSE 0 END
    SQL
  end

  def self.published?
    Article.with_connection do |db|
      return false unless db.table_exists?(:logies_annex6_corrections)

      rows = db.select_rows(<<~SQL)
        SELECT a.language_id, a.id, a.article_text
        FROM logies_annex6_corrections c JOIN articles a ON a.id=c.article_id
        WHERE c.active=1 AND a.content_numac='2017040191' AND a.language_id=c.language_id
          AND a.article_title='Art.N6' AND a.article_type='ART' AND a.article_variant IS NULL
          AND a.article_text=c.published_text
      SQL
      rows.to_h { |language, id, body| [[language, id], Digest::SHA256.hexdigest(body)] } == DIGESTS
    end
  end
end
