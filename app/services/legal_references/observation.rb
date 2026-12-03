# frozen_string_literal: true

require 'digest'

module LegalReferences
  # 1.1.146 (Sol 2026-12-02 19:11:45Z, 21:31:58Z): what the corpus holds on a day for every law and article the
  # registry's uses point at, read-only. A law per language: present, abolished, archived, its repeal information. An
  # article per language as an answer reads it on that day (LegalChatbot::FutureLaw, the same reading the facts use):
  #   ''               the text in force (a commenced future version in its plain row's place, a pending block cut off)
  #   'pending'        a future block still pending inside the plain article
  #   'future <title>' each stored future-effective row as it stands, its commencement note included
  #   '<region>'       each regional variant in force, under its own region
  # Each revision's body and amendment notes are fingerprinted separately. Only whitespace is normalised: punctuation,
  # numbers and negation are part of the text.
  module Observation
    LANGUAGES = [1, 2].freeze
    # The amendment notes follow the article body after a line of dashes, as Justel publishes them.
    NOTES_SEPARATOR = /^[ \t]*-{10,}[ \t]*$/
    REGION = /gewest|r[eé]gion/i
    Row = Struct.new(:article_title, :article_text, :article_variant, :content_numac, keyword_init: true)

    module_function

    # @return [Hash] 'as_of', 'laws' => { "numac|language" => {...} },
    #   'articles' => { "numac|language|article" => { 'present', 'revisions' => {...} } }
    def collect(uses, as_of: Date.current)
      numacs = uses.map(&:numac).uniq
      { 'as_of' => as_of.iso8601, 'laws' => laws(numacs), 'articles' => articles(uses.reject(&:law_level?), as_of) }
    end

    def laws(numacs)
      found = Legislation.where(numac: numacs, language_id: LANGUAGES)
                         .pluck(:numac, :language_id, :is_abolished, :is_archived, :repeal_info, :title)
      observed = numacs.product(LANGUAGES).to_h { |numac, language| ["#{numac}|#{language}", { 'present' => false }] }
      found.each do |numac, language, abolished, archived, repeal_info, title|
        observed["#{numac}|#{language}"] = {
          'present' => true, 'abolished' => flag(abolished), 'archived' => flag(archived),
          'repeal_digest' => digest(repeal_info), 'repeal_info' => repeal_info.to_s, 'title' => title.to_s[0, 300]
        }
      end
      observed
    end

    def articles(article_uses, as_of)
      wanted = article_uses.map { |use| [use.numac, use.article] }.uniq
      observed = wanted.product(LANGUAGES).to_h do |(numac, article), language|
        ["#{numac}|#{language}|#{article}", { 'present' => false, 'revisions' => {} }]
      end
      wanted.group_by(&:first).each do |numac, pairs|
        keys = pairs.to_set(&:last)
        rows = candidates(numac, keys).sort_by(&:first).filter_map do |_id, language, title, text, variant|
          key = Registry.canonical_article(title)
          next unless keys.include?(key)

          [language, key, Row.new(article_title: title, article_text: text, article_variant: variant, content_numac: numac)]
        end
        rows.group_by { |language, key, _row| [language, key] }.each do |(language, key), group|
          entry = observed["#{numac}|#{language}|#{key}"]
          entry['present'] = true
          entry['revisions'] = revisions(group.map(&:last), as_of)
        end
      end
      observed
    end

    # The rows whose title can carry one of the keys: the title starts with the key's first part ("3-1" -> "Art.3",
    # "vi-47" -> "Art.VI"), with or without a space after "Art.", in either language; the key is then matched exactly.
    def candidates(numac, keys)
      prefixes = keys.map { |key| key.split('-').first }.uniq
      conditions = prefixes.flat_map { ['article_title LIKE ?', 'article_title LIKE ?'] }.join(' OR ')
      values = prefixes.flat_map { |prefix| ["Art.#{prefix}%", "Art. #{prefix}%"] }
      Article.where(content_numac: numac, language_id: LANGUAGES).where(conditions, *values)
             .pluck(:id, :language_id, :article_title, :article_text, :article_variant)
    end

    # Per region ('' for the general article), the rows as FutureLaw reads them, so a regional future row replaces its
    # own regional row; rows sharing one label are kept apart ("#2", "#3" in the order the corpus stored them).
    def revisions(rows, as_of)
      future_law = LegalChatbot::FutureLaw
      result = {}
      rows.group_by { |row| region(row.article_title) }.each do |region, group|
        future_law.in_force_versions(group, as_of: as_of).each do |version|
          text, commenced, pending = future_law.in_force_text(version.article_text, as_of: as_of)
          commenced ||= version.try(:commenced_on) # a commenced future row in its plain row's place
          label = unique(result, region)
          result[label] = revision(version.article_title, text).merge('commenced_on' => commenced&.iso8601)
          result[unique(result, ['pending', region].reject(&:empty?).join(' '))] = revision(version.article_title, pending) if pending
        end
        group.each do |row|
          next unless future_law.variant_future?(row.article_variant) || future_law.title_future?(row.article_title)

          result[unique(result, "future #{row.article_title}")] = revision(row.article_title, row.article_text)
        end
      end
      result
    end

    def unique(result, label)
      return label unless result.key?(label)

      (2..).each do |number|
        candidate = [label, "##{number}"].reject(&:empty?).join(' ')
        return candidate unless result.key?(candidate)
      end
    end

    # The variant's own words after the article number, every one of a compound suffix in reading order
    # ("vlaams gewest toekomstig recht"); '' for none.
    def variant(title) = suffixes(title).join(' ')

    # The region words alone ("vlaams gewest"), the future marker left out; '' for the general article.
    def region(title) = suffixes(title).grep(REGION).join(' ')

    def suffixes(title)
      pattern = LegalChatbot::TextProcessing::ARTICLE_VARIANT_SUFFIX
      rest = title.to_s
      found = []
      while (match = rest.match(pattern))
        found.unshift(match[0].downcase.gsub(/[\s_.-]+/, ' ').strip)
        rest = rest[0...match.begin(0)]
      end
      found
    end

    def revision(title, text)
      body, notes = text.to_s.split(NOTES_SEPARATOR, 2)
      { 'title' => title.to_s, 'body_digest' => digest(body), 'notes_digest' => digest(notes), 'body' => normalise(body),
        'notes' => normalise(notes) }
    end

    def normalise(text) = text.to_s.gsub(/\s+/, ' ').strip

    def digest(text) = Digest::SHA256.hexdigest(normalise(text))[0, 16]

    def flag(value) = [true, 1, '1', 't', 'true'].include?(value)
  end
end
