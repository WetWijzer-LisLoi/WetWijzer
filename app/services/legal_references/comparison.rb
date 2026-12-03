# frozen_string_literal: true

module LegalReferences
  # 1.1.146 (Sol 2026-12-02 19:11:45Z, 21:30:58Z): the approved baseline against a day's observation, per use. The
  # baseline is never rewritten here; a finding names what changed, for which uses, with the old and the new evidence.
  #
  # Severity follows the uses: a change that touches a use serving current answers is actionable (the law or the article
  # gone, a relied-on phrase gone, the law newly abolished) or for review (the text, the notes, the repeal information or
  # another revision changed); a use the code marks historical, or an exclusion, raises only its disappearance. A law is
  # judged once per language over every use that points at it, and findings with one identity are merged with the
  # strongest severity and all their uses, so the order of the uses never decides and a historical pointer never hides
  # a current failure. A use with no approved baseline yet is coverage, not a finding.
  module Comparison
    # identity: what the finding is, apart from evidence shown for display only (an expiry's countdown).
    Finding = Data.define(:kind, :severity, :numac, :article, :language, :uses, :old, :new, :identity) do
      def id = Digest::SHA256.hexdigest(Array(identity).join("\u0000"))[0, 20]

      def to_h
        { 'id' => id, 'kind' => kind.to_s, 'severity' => severity.to_s, 'numac' => numac, 'article' => article,
          'language' => language, 'uses' => uses, 'old' => old, 'new' => new }
      end
    end
    EXPIRY_NOTICE_DAYS = 60
    SEVERITY_ORDER = %i[info review actionable].freeze

    module_function

    # @return [Hash] 'findings' => [Finding], 'coverage' => {...}
    def call(uses:, baseline:, observation:, expiries:, today:)
      findings = []
      unbaselined = []
      uses.group_by(&:numac).each do |numac, numac_uses|
        Observation::LANGUAGES.each do |language|
          scoped = numac_uses.select { |use| use.language.nil? || use.language == language }
          next if scoped.empty?

          old_law = baseline.dig('laws', "#{numac}|#{language}")
          next unbaselined.concat(scoped) unless old_law

          new_law = observation.dig('laws', "#{numac}|#{language}") || { 'present' => false }
          findings.concat(law_findings(numac, language, scoped, old_law, new_law))
          next unless new_law['present']

          findings.concat(articles_of(numac, language, scoped, baseline, observation, unbaselined))
        end
      end
      findings.concat(expiry_findings(expiries, today))
      { 'findings' => merge(findings),
        'coverage' => coverage(uses, unbaselined.uniq(&:id), expiries).merge('baseline_gaps' => baseline_gaps(uses, baseline)) }
    end

    def articles_of(numac, language, scoped, baseline, observation, unbaselined)
      scoped.reject(&:law_level?).group_by(&:article).flat_map do |article, group|
        key = "#{numac}|#{language}|#{article}"
        old_article = baseline.dig('articles', key)
        unless old_article
          unbaselined.concat(group)
          next []
        end

        new_article = observation.dig('articles', key) || { 'present' => false, 'revisions' => {} }
        article_findings(numac, article, language, group, old_article, new_article)
      end
    end

    def law_findings(numac, language, uses, old_law, new_law)
      return [] unless old_law['present']
      return [finding(:law_missing, :gone, numac, nil, language, uses, old_law['title'], nil)] unless new_law['present']

      list = []
      list << finding(:law_abolished, :status, numac, nil, language, uses, false, true) if new_law['abolished'] && !old_law['abolished']
      list << finding(:law_archived, :status, numac, nil, language, uses, false, true) if new_law['archived'] && !old_law['archived']
      if new_law['repeal_digest'] != old_law['repeal_digest']
        list << finding(:repeal_info_changed, :text, numac, nil, language, uses, old_law['repeal_info'], new_law['repeal_info'])
      end
      list
    end

    # The text in force on the day ('' revision): gone, changed in its body or in its notes; an article that was not in
    # force at the baseline and still is not raises nothing, one that came into force is a revision change.
    def article_findings(numac, article, language, uses, old_article, new_article)
      old_current = old_article.dig('revisions', '')
      new_current = new_article.dig('revisions', '')
      # Gone whatever it held: a regional-only article without a general text included (Sol 21:56:38Z).
      if old_article['present'] && !new_article['present']
        title = (old_current || old_article['revisions'].to_h.values.first)&.dig('title')
        return [finding(:article_missing, :gone, numac, article, language, uses, title, nil)]
      end
      if old_article['present'] && old_current && !new_current
        return [finding(:article_missing, :gone, numac, article, language, uses, old_current['title'], nil)]
      end
      return [] unless new_article['present']

      list = []
      if old_current && new_current['body_digest'] != old_current['body_digest']
        list << finding(:article_text_changed, :text, numac, article, language, uses, old_current['body'], new_current['body'])
      end
      if old_current && new_current['notes_digest'] != old_current['notes_digest']
        list << finding(:amendment_notes_changed, :text, numac, article, language, uses, old_current['notes'],
                        new_current['notes'])
      end
      list.concat(revision_findings(numac, article, language, uses, old_article, new_article))
      list.concat(phrase_findings(numac, article, language, uses, new_current)) if new_current
      list
    end

    # Any other revision (pending, future, regional, or the text in force where the baseline had none) that appeared,
    # changed or went. Revisions sharing a label ("waals gewest", "waals gewest #2") are matched by their content first,
    # so a row removed among unchanged siblings is one finding, not a shifted label (Sol 21:56:38Z); what is left is
    # paired in order as a change, and the rest is a revision added or removed.
    def revision_findings(numac, article, language, uses, old_article, new_article)
      old_revisions = (old_article['revisions'] || {}).except('')
      new_revisions = (new_article['revisions'] || {}).reject { |name, _| name == '' && old_article.dig('revisions', '') }
      labels = (old_revisions.keys + new_revisions.keys).map { |name| base_label(name) }.uniq.sort
      labels.flat_map do |label|
        olds = revisions_under(old_revisions, label)
        news = revisions_under(new_revisions, label)
        unmatched_old = olds.reject { |old| (index = news.index { |new| same_text?(old, new) }) && news.delete_at(index) }
        pair(unmatched_old, news).map do |old, new|
          finding(:revision_changed, :text, numac, article, language, uses, { 'revision' => label, 'text' => text_of(old) },
                  { 'revision' => label, 'text' => text_of(new) })
        end
      end
    end

    def base_label(name) = name.sub(/\s*#\d+\z/, '')

    def revisions_under(revisions, label) = revisions.select { |name, _| base_label(name) == label }.values

    def same_text?(old, new) = old['body_digest'] == new['body_digest'] && old['notes_digest'] == new['notes_digest']

    def text_of(revision) = revision && (revision['body'].to_s + revision['notes'].to_s)

    # Changed revisions paired in order; an old one left over was removed, a new one left over was added.
    def pair(olds, news)
      (0...[olds.size, news.size].max).map { |index| [olds[index], news[index]] }
    end

    # The words a use repeats must still be in the text in force in its language.
    def phrase_findings(numac, article, language, uses, current)
      uses.flat_map do |use|
        use.phrases.filter_map do |phrase|
          next if current['body'].to_s.match?(phrase)

          finding(:phrase_missing, :gone, numac, article, language, [use], phrase.source, nil)
        end
      end
    end

    # An expiry is one finding per figure and phase: the countdown is shown, not part of what the finding is.
    def expiry_findings(expiries, today)
      expiries.filter_map do |expiry|
        days = (expiry.date - today).to_i
        next if days > EXPIRY_NOTICE_DAYS

        phase = days.negative? ? :expired : :expires_soon
        Finding.new(kind: phase, severity: days.negative? ? :actionable : :review, numac: nil, article: nil, language: nil,
                    uses: ["#{expiry.source} #{expiry.key} (#{expiry.kind})"], old: expiry.date.iso8601,
                    new: "#{days} days", identity: [phase, expiry.source, expiry.key, expiry.kind, expiry.date.iso8601])
      end
    end

    # :gone is actionable for any use; :status (abolished, archived) and :text are actionable or for review only for
    # current uses, and information for historical uses and exclusions.
    def finding(kind, nature, numac, article, language, uses, old, new)
      current = uses.select { |use| use.current && use.role != :exclusion }
      severity = case nature
                 when :gone then :actionable
                 when :status then current.any? ? :actionable : :info
                 else current.any? ? :review : :info
                 end
      Finding.new(kind: kind, severity: severity, numac: numac, article: article, language: language,
                  uses: uses.map { |use| describe(use) }.uniq.sort, old: old, new: new,
                  identity: [kind, numac, article, language, old.to_s, new.to_s])
    end

    # One finding per identity: the strongest severity, every use.
    def merge(findings)
      findings.group_by(&:id).map do |_id, same|
        strongest = same.max_by { |finding| SEVERITY_ORDER.index(finding.severity) }
        strongest.with(uses: same.flat_map(&:uses).uniq.sort)
      end
    end

    def describe(use)
      [use.source, use.key, use.role, use.current ? nil : 'historical'].compact.join(' ')
    end

    # What the approved baseline already lacked for the uses that serve current answers: a law absent or abolished, an
    # article absent from the corpus in a language it applies to (a tax article served from Fisconet is one), or present
    # only in regional or future versions, without a general text in force. These are pre-existing, stated once with the
    # baseline; only a change from the baseline is a finding.
    def baseline_gaps(uses, baseline)
      gaps = Hash.new { |hash, key| hash[key] = Set.new }
      uses.each do |use|
        next unless use.current && use.role != :exclusion

        (use.language ? [use.language] : Observation::LANGUAGES).each do |language|
          law = baseline.dig('laws', "#{use.numac}|#{language}")
          next unless law

          gaps['law_absent'] << "#{use.numac}|#{language}" unless law['present']
          gaps['law_abolished'] << "#{use.numac}|#{language}" if law['abolished']
          next if use.law_level? || !law['present']

          key = "#{use.numac}|#{language}|#{use.article}"
          article = baseline.dig('articles', key)
          next if article.nil? || article.dig('revisions', '')

          gaps[article['present'] ? 'article_without_general_text' : 'article_absent'] << key
        end
      end
      gaps.transform_values { |set| set.to_a.sort }
    end

    def coverage(uses, unbaselined, expiries)
      { 'uses' => uses.size, 'laws' => uses.map(&:numac).uniq.size,
        'article_uses' => uses.count { |use| !use.law_level? },
        'by_role' => uses.group_by(&:role).transform_keys(&:to_s).transform_values(&:size),
        'historical' => uses.count { |use| !use.current }, 'unbaselined' => unbaselined.size,
        'unmapped' => Registry.unmapped.map { |item| "#{item.source} #{item.key}: #{item.reason}" },
        'fisconet_fallback' => Registry.fisconet_fallback,
        'expiries' => expiries.map { |expiry| "#{expiry.source} #{expiry.key} #{expiry.kind} #{expiry.date.iso8601}" },
        'expiry_limit' => 'An expiry warns before its date; an authority changing a figure earlier is not detected.' }
    end
  end
end
