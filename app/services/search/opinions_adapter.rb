# frozen_string_literal: true

module Search
  class OpinionsAdapter < JurisprudenceAdapter
    def source_name
      :opinions
    end

    def source_label(locale = :nl)
      I18n.t('search_sources.opinions', locale: locale)
    end
  end
end
