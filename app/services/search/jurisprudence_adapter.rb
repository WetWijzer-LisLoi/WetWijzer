# frozen_string_literal: true

module Search
  class JurisprudenceAdapter < BaseAdapter
    RESULT_COLUMNS = 'id, case_number, court, decision_date, language_id'
    RANK_LIMIT = 300

    def search(query, filters: {}, limit: 10)
      conditions = [classification_filter('c.case_number'), "c.case_number <> ''"]
      params = []
      build_filters(filters, conditions, params)
      lang_id = language_id(filters[:lang])
      primary = conditions.dup
      primary << primary_language_filter(lang_id) if lang_id

      if query.present?
        phrase = %("#{query.delete('"')}")
        # Rank eligible results in each FTS index before merging. An unrelated
        # court, year, language or document group must not fill the candidate cap.
        primary_hits = 'SELECT c.id AS id FROM cases_fts JOIN cases c ON c.id = cases_fts.rowid ' \
                       "WHERE cases_fts MATCH ? AND #{primary.join(' AND ')} ORDER BY cases_fts.rank LIMIT #{RANK_LIMIT}"
        primary_params = [phrase, *params]
        editions = CaseDocumentMatches.build(
          db,
          expression: phrase, fields: CaseDocumentMatches::DOCUMENT_FIELDS,
          primary_sql: primary_hits, primary_binds: primary_params, language_ids: Array(lang_id),
          alternate_filter: conditions.join(' AND '), alternate_binds: params, rank_limit: RANK_LIMIT
        )
        if editions
          sql = "#{editions.cte} SELECT #{RESULT_COLUMNS} FROM matching_cases"
          params = editions.binds
        else
          sql = "SELECT #{RESULT_COLUMNS} FROM cases WHERE id IN (#{primary_hits})"
          params = primary_params
        end
      else
        sql = "SELECT #{RESULT_COLUMNS} FROM cases c WHERE #{primary.join(' AND ')}"
      end

      db.execute("#{sql} ORDER BY decision_date DESC, id ASC LIMIT ?", [*params, limit]).filter_map do |row|
        next if row[1].to_s.strip.empty?

        result_language = [2, 3].include?(row[4].to_i) ? row[4].to_i : 1
        {
          id: row[0],
          title: truncate(row[1], 60),
          subtitle: [decision_label(row[1]), row[2], row[3]].compact_blank.join(' - '),
          # WW-SEC-15: the imported case number is encoded as a path segment.
          url: Rails.application.routes.url_helpers.jurisprudence_path(ecli: row[1].to_s, language_id: result_language),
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

    def classification_filter(column = 'cases.case_number')
      opinion = OpinionClassification.sql(column)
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
        conditions << 'c.court LIKE ?'
        params << "%#{filters[:court]}%"
      end

      if filters[:year].present?
        conditions << 'c.decision_date LIKE ?'
        params << "#{filters[:year]}-%"
      end

      if filters[:date_from].present?
        conditions << 'c.decision_date >= ?'
        params << filters[:date_from]
      end

      return unless filters[:date_to].present?

      conditions << 'c.decision_date <= ?'
      params << filters[:date_to]
    end

    def language_id(value)
      case value.to_s.downcase
      when '', 'all' then nil
      when 'fr', '2' then 2
      when 'de', '3' then 3
      else 1
      end
    end

    def primary_language_filter(id)
      # Some older case records only identify the language in the ECLI suffix.
      suffix = { 1 => 'NL', 2 => 'FR', 3 => 'DE' }.fetch(id)
      "(c.language_id = #{id} OR c.case_number LIKE '%-#{suffix}')"
    end
  end
end
