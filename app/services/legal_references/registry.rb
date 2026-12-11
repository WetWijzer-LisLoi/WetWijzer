# frozen_string_literal: true

module LegalReferences
  # 1.1.146 (the owner, 2026-12-02: "law changes, often"; Sol 2026-12-02 19:11:45Z, 21:31:58Z, 21:33:06Z): every place
  # the chatbot relies on a particular law or article, read from the running code's own registries, never from
  # comments, tests or examples. Each use names its source and key, its role and whether it serves current answers; the
  # drift check (LegalReferences::Comparison) watches the law and article each use points at.
  #
  # What the corpus cannot show is coverage, not a use: a topic citation matched by a Fisconet document type, a fact
  # from an official EU excerpt (unmapped); and a tax fact whose article text the answer reads from Fisconet where the
  # Justel corpus lacks it (fisconet_fallback: its law is checked, its Fisconet text is not).
  module Registry
    NUMAC = /\A(?:18|19|20)\d{2}[0-9A-Z]\d{5}\z/

    # role: :cited (an answer cites it), :fact (an answer reads a fact from it), :retrieval (retrieval reaches for it),
    # :exclusion (retrieval keeps it out). current: false for a use the code itself marks as historical.
    Use = Data.define(:source, :key, :role, :numac, :article, :language, :phrases, :current) do
      def id = [source, key, numac, article || '-', language || '-'].join('|')
      def law_level? = article.nil?
    end
    # A figure the corpus cannot hold, kept in the code with the date after which it stops serving answers.
    Expiry = Data.define(:source, :key, :date, :kind)
    Unmapped = Data.define(:source, :key, :reason)

    module_function

    def uses
      @uses ||= (topic_citations + provision_attribution + provision_statement + fact_sources + core_laws +
                 retrieval_targets).uniq(&:id).freeze
    end

    def expiries
      provider = LegalChatbot::LegalFactProvider
      [
        Expiry.new(source: 'LegalFactProvider', key: 'CURRENT_GGMMI', date: provider::CURRENT_GGMMI[:stale_after],
                   kind: :stale_after),
        Expiry.new(source: 'LegalFactProvider', key: 'CAPITAL_GAINS_INDEXED',
                   date: provider::CAPITAL_GAINS_INDEXED[:stale_after], kind: :stale_after),
        Expiry.new(source: 'LegalFactProvider', key: 'RENTAL_INCOME_FIGURES',
                   date: provider::RENTAL_INCOME_FIGURES[:stale_after], kind: :stale_after),
        Expiry.new(source: 'IndexedAmounts', key: 'SCHEDULES', date: LegalChatbot::IndexedAmounts.fresh_until,
                   kind: :fresh_until)
      ]
    end

    def unmapped
      citations = LegalChatbot::TopicCitations::TOPIC_CITATION_RULES.filter_map do |rule|
        next if citation_targets(rule).any?

        match = rule[:match] || {}
        reason = match.empty? ? 'no corpus match' : "matched by #{match.keys.join(', ')}, not a NUMAC"
        Unmapped.new(source: 'TopicCitations', key: rule[:topic].to_s, reason: reason)
      end
      facts = LegalChatbot::LegalFactProvider::FACT_SOURCES.filter_map do |topic, source|
        next if source[:numac].to_s.match?(NUMAC)

        # The regional versions of the Registration Duties Code exist only in Fisconet (the gift tax packs, item 63).
        reason = if source[:official_source_key]
                   'an official EU excerpt (EUR-Lex), outside the corpus'
                 elsif source[:fisconet_document_type]
                   "Fisconet text only (#{source[:fisconet_document_type]}), outside the Justel corpus"
                 else
                   'no NUMAC'
                 end
        Unmapped.new(source: 'LegalFactProvider', key: topic.to_s, reason: reason)
      end
      citations + facts
    end

    # The tax facts whose article text an answer reads from Fisconet where the Justel corpus lacks it.
    def fisconet_fallback
      LegalChatbot::LegalFactProvider::FACT_SOURCES.filter_map do |topic, source|
        next unless source[:fisconet_document_type]

        "#{topic} (#{source[:numac]}, #{source[:fisconet_document_type]})"
      end
    end

    # The article number as the link guard reads it ("Art.3.1", "3.1" and "3-1" are "3-1"; "37/2" is "37-2"). Every
    # variant suffix comes off, a compound one too ("Art.33_VLAAMS_GEWEST TOEKOMSTIG RECHT" is "33"; Sol 21:47:03Z).
    def canonical_article(number)
      stripped = number.to_s.sub(/\A\s*Art(?:ikel|icle)?\.?\s*/i, '')
      suffix = LegalChatbot::TextProcessing::ARTICLE_VARIANT_SUFFIX
      stripped = stripped.sub(suffix, '') while stripped.match?(suffix)
      helper.normalize_article_number(stripped).presence
    end

    def helper
      @helper ||= LegalChatbotService.new(language: 'nl')
    end

    def use(source, key, role, numac, article = nil, language: nil, phrases: [], current: true)
      Use.new(source: source, key: key.to_s, role: role, numac: numac, article: article && canonical_article(article),
              language: language, phrases: phrases, current: current)
    end

    # A citation's one :match, or each target of its :list (mutual_consent_divorce: arts. 1287 and 1288).
    def citation_targets(rule)
      single = rule[:match] ? [[rule[:match], nil]] : []
      listed = Array(rule[:list]).map { |match, _label, key| [match, key] }
      (single + listed).select { |match, _key| match.is_a?(Hash) && match[:numac].to_s.match?(NUMAC) }
    end

    def topic_citations
      LegalChatbot::TopicCitations::TOPIC_CITATION_RULES.flat_map do |rule|
        citation_targets(rule).map do |match, key|
          use('TopicCitations', [rule[:topic], key].compact.join(' '), :cited, match[:numac], match[:article])
        end
      end
    end

    def provision_attribution
      LegalChatbot::ProvisionAttribution::RULES.map do |rule|
        use('ProvisionAttribution', "#{rule.numac} #{rule.article}", :cited, rule.numac, rule.article)
      end
    end

    # The statement repeats the words of the supplied text: those words must stay in the provision, per language.
    def provision_statement
      statement = LegalChatbot::ProvisionStatement
      { 'nl' => 1, 'fr' => 2 }.map do |language, language_id|
        use('ProvisionStatement', "#{statement::NUMAC} #{statement::ARTICLE} #{language}", :cited, statement::NUMAC,
            statement::ARTICLE, language: language_id, phrases: [statement::SUPPLIED.fetch(language)])
      end
    end

    def fact_sources
      LegalChatbot::LegalFactProvider::FACT_SOURCES.flat_map do |topic, source|
        next [] unless source[:numac].to_s.match?(NUMAC)

        patterns = Array(source[:article_patterns])
        next [use('LegalFactProvider', topic, :fact, source[:numac])] if patterns.empty?

        patterns.map { |pattern| use('LegalFactProvider', topic, :fact, source[:numac], pattern) }
      end
    end

    # The core laws by keyword; a law the code labels "Oud ..." stays for what it still governs and is no current-law
    # alarm by itself.
    def core_laws
      mappings = LegalChatbot::CoreLawMappings
      labelled = mappings::CORE_LAW_NUMACS.map do |numac, label|
        use('CoreLawMappings', label, :retrieval, numac, current: !label.to_s.start_with?('Oud '))
      end
      keywords = mappings::KEYWORD_TO_CORE_LAWS.flat_map do |keyword, numacs|
        Array(numacs).map { |numac| use('CoreLawMappings', "keyword #{keyword}", :retrieval, numac) }
      end
      drugs = mappings::DRUG_REGIME_NUMACS.map { |numac| use('CoreLawMappings', 'DRUG_REGIME_NUMACS', :retrieval, numac) }
      labelled + keywords + drugs
    end

    # LegislationSearch's own retrieval tables, walked whole (constants it inherits, as CoreLawMappings', are read where
    # they are defined): a [numac, article] pair or a [pattern, numac, article] pin is an article the retrieval reaches
    # for; a list under an INVALID or EXCLUDED name keeps laws out. A pin under a HISTORICAL or LEGACY pattern serves
    # what the old law governed and is no current-law alarm by itself.
    def retrieval_targets
      search = LegalChatbot::LegislationSearch
      historical = search.constants.grep(/HISTORICAL|LEGACY/).map { |name| search.const_get(name) }
      search.constants(false).flat_map do |name|
        value = search.const_get(name, false)
        next [] if value.is_a?(Module)

        walk(value).map do |numac, article, pattern|
          role = name.to_s.match?(/INVALID|EXCLUDED/) ? :exclusion : :retrieval
          current = !(pattern && historical.any? { |candidate| candidate.equal?(pattern) })
          use('LegislationSearch', name, role, numac, article, current: current)
        end
      end
    end

    # [numac, article or nil, pattern or nil] for every NUMAC reference in a constant's value.
    def walk(value)
      case value
      when String then value.match?(NUMAC) ? [[value, nil, nil]] : []
      when Array then walk_array(value)
      when Set then value.flat_map { |item| walk(item) }
      when Hash then walk_hash(value)
      else []
      end
    end

    def walk_array(value)
      if value.size == 2 && value.all?(String) && value.first.match?(NUMAC) && !value.last.match?(NUMAC)
        [[value.first, value.last, nil]]
      elsif value.size >= 3 && value.first.is_a?(Regexp) && value[1].is_a?(String) && value[1].match?(NUMAC)
        [[value[1], value[2].is_a?(String) ? value[2] : nil, value.first]]
      else
        value.flat_map { |item| walk(item) }
      end
    end

    def walk_hash(value)
      numac = value[:numac] || value['numac']
      if numac.is_a?(String) && numac.match?(NUMAC)
        articles = Array(value[:article] || value['article'] || value[:articles] || value['articles'])
        return [[numac, nil, nil]] if articles.empty?

        return articles.map { |article| [numac, article.to_s, nil] }
      end
      value.values.flat_map { |item| walk(item) } + value.keys.flat_map { |key| key.is_a?(String) ? walk(key) : [] }
    end
  end
end
