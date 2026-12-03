# frozen_string_literal: true

module Search
  # Instant article lookup by abbreviation pattern.
  # Parses queries like "art 1382 BW", "artikel 5 WVV", "art. 38 WPW"
  # and returns direct article matches from the database.
  #
  # Usage:
  #   Search::ArticleLookupService.new(locale: :nl).lookup("art 1382 BW")
  #   # => [{ title: "Art. 1382", subtitle: "Oud BW Boek III - Verbintenissen/Contracten", url: "/laws/1804032154#..." }]
  class ArticleLookupService
    include LegalChatbot::TextProcessing

    MAX_RESULTS = 8

    # Regex to match article-reference patterns:
    #   "art 1382 BW", "artikel 5 WVV", "Art. 461bis SW", "art 1 §2 GW"
    # Captures: (1) article number+suffix, (2) law abbreviation
    ARTICLE_PATTERN = /\A\s*art(?:ikel|icle|\.?\s*)[\s.]*(\d+\S*)\s+([a-z0-9\-.]+)\s*\z/i

    # ─── Law Abbreviation → NUMAC mapping ───
    # Keys are downcased. Values are arrays of NUMACs to search across.
    # Covers both NL and FR abbreviations for the same law.
    LAW_ABBREVIATIONS = {
      # ── Burgerlijk Wetboek (Oud + Nieuw) ──
      'bw' => %w[1804032150 1804032151 1804032152 1804032153 1804032154 1804032155 1804032156
                 2022A32057 2022A30600 2020A20347 2022B30600 2022A32058 2024A01600 2019A12168 2025A05089],
      'cc' => %w[1804032150 1804032151 1804032152 1804032153 1804032154 1804032155 1804032156],
      'obw' => %w[1804032150 1804032151 1804032152 1804032153 1804032154 1804032155 1804032156],
      'nbw' => %w[2022A32057 2022A30600 2020A20347 2022B30600 2022A32058 2024A01600 2019A12168 2025A05089],

      # ── Vennootschapsrecht ──
      'wvv' => %w[2019A40586],
      'csa' => %w[2019A40586],

      # ── Strafrecht ──
      'sw' => %w[1867060850],
      'cp' => %w[1867060850],
      'swb' => %w[1867060850],
      'sv' => %w[1808111701],
      'csv' => %w[1808111701],
      'cic' => %w[1808111701],
      'vtsv' => %w[1878041750],
      'vt.sv' => %w[1878041750],
      'ssw' => %w[2010A09589],

      # ── Grondwet ──
      'gw' => %w[1994021048],
      'const' => %w[1994021048],

      # ── Gerechtelijk Wetboek ──
      'ger.w' => %w[1967101052 1967101053 1967101054 1967101055 1967101056 1967101057 1967101063 1967101064],
      'ger.w.' => %w[1967101052 1967101053 1967101054 1967101055 1967101056 1967101057 1967101063 1967101064],
      'gerw' => %w[1967101052 1967101053 1967101054 1967101055 1967101056 1967101057 1967101063 1967101064],
      'cj' => %w[1967101052 1967101053 1967101054 1967101055 1967101056 1967101057 1967101063 1967101064],

      # ── Economisch Recht ──
      'wer' => %w[2013A11134],
      'cde' => %w[2013A11134],

      # ── Fiscaal ──
      'wib' => %w[1992041050],
      'wib92' => %w[1992041050],
      'cir' => %w[1992041050],
      'cir92' => %w[1992041050],
      'btw' => %w[1969070305],
      'wbtw' => %w[1969070305],
      'ctva' => %w[1969070305],
      'vcf' => %w[2013036154],

      # ── Arbeidsrecht ──
      'aow' => %w[1978070303],
      'aow78' => %w[1978070303],
      'aw' => %w[1971031602],
      'aw71' => %w[1971031602],

      # ── Woninghuur ──
      'vwd' => %w[2018015087],
      'hhw' => %w[1951043003],

      # ── Codexen ──
      'vcro' => %w[2009A35738],
      'vcw' => %w[2020A43545],
      'bhc' => %w[2013A31614],

      # ── Vreemdelingenrecht ──
      'vw' => %w[1980121550],

      # ── Nationaliteit ──
      'wbn' => %w[1984900065],
      'cnb' => %w[1984900065],

      # ── IPR ──
      'wipr' => %w[2004009511],
      'cdip' => %w[2004009511],

      # ── Wegverkeer ──
      'wpw' => %w[1968031601],
      'wvw' => %w[1968031601],
      'wegc' => %w[1975120109],

      # ── Sociaal ──
      'welz' => %w[1996012650],
      'lbw' => %w[1965041207],

      # ── Specifieke wetten ──
      'drugw' => %w[1921022450],
      'eov' => %w[1973100550],
      'cbe' => %w[1973100550],

      # ── Patiëntenrechten / Gezondheidszorg ──
      'wpr' => %w[2002022737],
      'euth' => %w[2002009590],

      # ── Privacyrecht ──
      'avg' => %w[2018040581],
      'gdpr' => %w[2018040581],
      'rgpd' => %w[2018040581],

      # ── Nieuw BW per boek (precise) ──
      'bw1' => %w[2022A32057],
      'bw2' => %w[2022A30600],
      'bw3' => %w[2020A20347],
      'bw4' => %w[2022B30600],
      'bw5' => %w[2022A32058],
      'bw6' => %w[2024A01600],
      'bw7' => %w[2026A05775],
      'bw8' => %w[2019A12168],
      'bw9' => %w[2025A05089]
    }.freeze

    # Friendly labels for abbreviations (used in result subtitles)
    ABBREVIATION_LABELS = {
      'bw' => 'Burgerlijk Wetboek', 'cc' => 'Code Civil', 'obw' => 'Oud Burgerlijk Wetboek',
      'nbw' => 'Nieuw Burgerlijk Wetboek',
      'wvv' => 'WVV', 'csa' => 'CSA',
      'sw' => 'Strafwetboek', 'cp' => 'Code Pénal', 'sv' => 'Wetboek van Strafvordering',
      'gw' => 'Grondwet', 'const' => 'Constitution',
      'gerw' => 'Gerechtelijk Wetboek', 'ger.w' => 'Gerechtelijk Wetboek', 'ger.w.' => 'Gerechtelijk Wetboek',
      'cj' => 'Code Judiciaire',
      'wer' => 'Wetboek Economisch Recht', 'cde' => 'Code de Droit Économique',
      'wib' => 'WIB92', 'wib92' => 'WIB92', 'cir' => 'CIR92', 'cir92' => 'CIR92',
      'btw' => 'BTW-Wetboek', 'wbtw' => 'BTW-Wetboek', 'ctva' => 'Code TVA',
      'vcf' => 'Vlaamse Codex Fiscaliteit',
      'aow' => 'Arbeidsovereenkomstenwet', 'aw' => 'Arbeidswet',
      'vcro' => 'VCRO', 'wipr' => 'Wetboek IPR',
      'wpw' => 'Wegverkeerswet (WPW)', 'wvw' => 'Wegverkeerswet (WPW)', 'vw' => 'Vreemdelingenwet',
      'avg' => 'AVG/GDPR', 'gdpr' => 'AVG/GDPR'
    }.freeze

    # The new Civil Code's books. The search field advertises "BW boek 3" (EN "Civil Code book 3", DE "BGB Buch
    # 3"); the suggestions said there was nothing (Sol, on live 1.1.19, 14:56:37Z), as no title holds "BW".
    CIVIL_CODE_BOOKS = {
      1 => '2022A32057', 2 => '2022A30600', 3 => '2020A20347', 4 => '2022B30600', 5 => '2022A32058',
      6 => '2024A01600', 7 => '2026A05775', 8 => '2019A12168', 9 => '2025A05089'
    }.freeze
    CIVIL_CODE_BOOK_PATTERN = /\A\s*(?:n?bw|burgerlijk\s+wetboek|c\.\s*civ\.?|code\s+civil|civil\s+code|bgb|zgb|zivilgesetzbuch)\s*,?\s*(?:boek|livre|book|buch)\s*([1-9])\s*\z/i

    # The NUMAC of the Civil Code book a query names ("BW boek 3", "Code civil livre 3"), else nil.
    def self.civil_code_book_numac(query)
      match = query.to_s.match(CIVIL_CODE_BOOK_PATTERN)
      match && CIVIL_CODE_BOOKS[match[1].to_i]
    end

    def initialize(locale: :nl)
      @language_id = %w[fr de].include?(locale.to_s) ? 2 : 1
    end

    # @param query [String] user input, e.g. "art 1382 BW"
    # @return [Array<Hash>] article results with :title, :subtitle, :url, :source
    def lookup(query)
      return [] if query.blank?

      match = query.strip.match(ARTICLE_PATTERN)
      return [] unless match

      article_num = match[1] # e.g. "1382", "5bis", "1 §2"
      abbreviation = match[2].downcase.strip

      numacs = LAW_ABBREVIATIONS[abbreviation]
      return [] unless numacs&.any?

      find_articles(article_num, numacs, abbreviation)
    end

    # The book a query names, as a legislation suggestion in the reader's language where we hold it.
    def book_lookup(query)
      numac = self.class.civil_code_book_numac(query)
      return [] unless numac

      law = Legislation.find_by(numac: numac, language_id: @language_id) || Legislation.in_site_languages.find_by(numac: numac)
      return [] unless law

      [{ id: law.numac, title: law.title.to_s.truncate(100), subtitle: law.date.to_s,
         url: Rails.application.routes.url_helpers.show_law_path(law.numac.to_s, language_id: law.language_id),
         source: :legislation, score: 1.0 }]
    rescue ActiveRecord::ActiveRecordError
      []
    end

    # Check if a query looks like an article reference (for UI hints)
    def self.article_query?(query)
      query.present? && query.strip.match?(ARTICLE_PATTERN)
    end

    private

    def find_articles(article_num, numacs, abbreviation)
      # Build LIKE patterns: "Art. 1382" or "Art. 1382%" for bis/ter variants
      # The article_title field typically stores "Art. 1", "Art. 1382", "Art. 1382bis"
      like_patterns = [
        "Art. #{article_num}",
        "Art.#{article_num}",
        "Art #{article_num}",
        "Artikel #{article_num}",
        "Article #{article_num}"
      ]

      # Query across all NUMACs for this abbreviation
      articles = Article.where(content_numac: numacs, language_id: @language_id)
      if numacs == [ReviewedArticleEdition::VCRO]
        held = ReviewedArticleEdition.held_titles(ReviewedArticleEdition::VCRO, @language_id)
        return [] if held.include?("Art.#{article_num}")

        if held.any?
          editions = ReviewedArticleEdition.reviewed_articles(ReviewedArticleEdition::VCRO, @language_id)
          hidden = editions.where(article_title: held.to_a).pluck(:article_title, :variant_title).flatten
          articles = articles.where.not(article_title: hidden)
        end
      end

      # Try exact match first, then prefix match
      results = articles.where(article_title: like_patterns).limit(MAX_RESULTS)

      if results.empty?
        # Fallback: prefix match (catches "Art. 1382bis", "Art. 1382/1")
        prefix_conditions = like_patterns.map { |_p| 'article_title LIKE ?' }.join(' OR ')
        prefix_values = like_patterns.map { |p| "#{p}%" }
        results = articles.where(prefix_conditions, *prefix_values).limit(MAX_RESULTS)
      end

      results.map do |article|
        law = Legislation.find_by(numac: article.content_numac, language_id: @language_id)
        law_label = ABBREVIATION_LABELS[abbreviation] || law&.title&.truncate(60) || abbreviation.upcase

        {
          title: article.display_title,
          subtitle: law_label,
          url: article_url(article),
          source: :article
        }
      end
    rescue StandardError => e
      Rails.logger.error("ArticleLookupService#find_articles error: #{e.message}")
      []
    end

    def article_url(article)
      anchor = extract_article_anchor(article.article_title) || "#art-#{article.id}"
      "/laws/#{article.content_numac}?language_id=#{@language_id}#{anchor}"
    end
  end
end
