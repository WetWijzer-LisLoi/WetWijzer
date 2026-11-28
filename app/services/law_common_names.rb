# frozen_string_literal: true

require 'yaml'

# Exact names used in the catalogue, independent of the official title indexed by Justel.
module LawCommonNames
  CATALOGUE_TITLES = YAML.safe_load_file(File.expand_path('../../config/data/popular_law_titles.yml', __dir__), freeze: true)
                         .transform_values { |translations| translations.symbolize_keys.freeze }.freeze

  def self.normalize(text)
    text.to_s.squish.downcase.unicode_normalize(:nfd).gsub(/\p{Mn}/, '').tr('’', "'")
  end

  NUMACS_BY_NAME = begin
    index = {}
    CATALOGUE_TITLES.each do |numac, translations|
      translations.each_value { |name| (index[normalize(name)] ||= []) << numac }
    end
    index['drugwet'] = ['1921022450']
    index['camera wet'] = index['camera-wet'] = ['2007000528']
    index.transform_values { |numacs| numacs.uniq.freeze }.freeze
  end

  def self.numacs_for(query)
    NUMACS_BY_NAME.fetch(normalize(query), [])
  end
end
