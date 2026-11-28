# frozen_string_literal: true

module Search
  class JurisprudenceAdapter < BaseAdapter
    def search(query, filters: {}, limit: 10)
      conditions = [classification_filter, "cases.case_number <> ''"]
      params = []
      build_filters(filters, conditions, params)

      if query.present?
        # FTS phrase match in a bounded rowid subquery, replacing what used to
        # be a full_text LIKE '%…%' scan over the 6.5GB table on a PUBLIC API
        # path (measured 3.1s per nonsense query). The cases_fts index covers
        # case_number, court and full_text, is complete, and is kept true by
        # the sync triggers added 2026-08-10. Quotes neutralize FTS operator
        # syntax in user input.
        phrase = %("#{query.delete('"')}")
        # Inner ORDER BY rank LIMIT bounds the work on very common terms:
        # unbounded, MATCH 'arrest' streams the whole match set into the
        # date sort (measured 2.7s live); the 300 best-ranked rows cost
        # 143ms and the date ordering below still gets applied to them.
        # Select eligible rows before the rank cutoff; the other group can
        # otherwise fill all 300 slots even when this group has good matches.
        conditions = ['id IN (SELECT cases_fts.rowid FROM cases_fts JOIN cases ON cases.id = cases_fts.rowid ' \
                      "WHERE cases_fts MATCH ? AND #{conditions.join(' AND ')} ORDER BY cases_fts.rank LIMIT 300)"]
        params.unshift(phrase)
      end

      sql = "SELECT id, case_number, court, decision_date, language_id FROM cases WHERE #{conditions.join(' AND ')} ORDER BY decision_date DESC LIMIT ?"
      params << limit

      db.execute(sql, params).filter_map do |row|
        next if row[1].to_s.strip.empty?

        lang_id = row[4].to_s == '2' ? 2 : 1
        {
          id: row[0],
          title: truncate(row[1], 60),
          subtitle: [decision_label(row[1]), row[2], row[3]].compact_blank.join(' - '),
          # WW-SEC-15: the imported case number is encoded as a path segment.
          url: Rails.application.routes.url_helpers.jurisprudence_path(ecli: row[1].to_s, language_id: lang_id),
          source: source_name,
          score: 1.0
        }
      end
    end

    def get_context(id)
      row = db.execute(
        "SELECT id, case_number, court, decision_date, full_text FROM cases WHERE id = ? AND #{classification_filter}",
        [id]
      ).first
      return nil unless row

      {
        id: row[0],
        title: "#{row[2]} - #{row[1]}",
        content: row[4],
        metadata: {
          case_number: row[1],
          court: row[2],
          decision_date: row[3]
        }
      }
    rescue StandardError => e
      Rails.logger.error("JurisprudenceAdapter#get_context error: #{e.message}")
      nil
    end

    def source_name
      :jurisprudence
    end

    def source_label(locale = :nl)
      locale == :nl ? 'Rechtspraak' : 'Jurisprudence'
    end

    private

    def classification_filter
      opinion = OpinionClassification.sql('cases.case_number')
      source_name == :opinions ? "(#{opinion})" : "NOT (#{opinion})"
    end

    def decision_label(case_number)
      return unless OpinionClassification.privacy_decision?(case_number)

      I18n.t('search_sources.decision', locale: options.fetch(:locale, I18n.locale))
    end

    def db
      @db ||= open_corpus_db(db_path)
    end

    def db_path
      ENV.fetch('JURISPRUDENCE_SOURCE_DB') do
        Rails.root.join('storage', 'jurisprudence.db').to_s
      end
    end

    def build_filters(filters, conditions, params)
      if filters[:court].present?
        conditions << 'cases.court LIKE ?'
        params << "%#{filters[:court]}%"
      end

      if filters[:year].present?
        conditions << 'cases.decision_date LIKE ?'
        params << "#{filters[:year]}-%"
      end

      if filters[:date_from].present?
        conditions << 'cases.decision_date >= ?'
        params << filters[:date_from]
      end

      if filters[:date_to].present?
        conditions << 'cases.decision_date <= ?'
        params << filters[:date_to]
      end

      return unless filters[:lang].present?

      # DB uses integer language_id: 1=NL, 2=FR. Also check ECLI suffix as fallback.
      conditions << if filters[:lang].to_s.upcase == 'FR' || filters[:lang] == '2'
                      "(cases.language_id = 2 OR cases.case_number LIKE '%-FR')"
                    else
                      "(cases.language_id = 1 OR cases.case_number LIKE '%-NL')"
                    end
    end
  end
end
