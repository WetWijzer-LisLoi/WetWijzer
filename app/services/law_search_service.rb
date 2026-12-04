# frozen_string_literal: true

# == LawSearchService
#
# Service object responsible for searching and filtering legislation records
# based on various criteria such as language, document type, and title.
# This service encapsulates all search logic, making it easier to maintain
# and test independently of the controller.
#
# @example Basic usage
#   # From a controller:
#   @laws = LawSearchService.search({
#     lang_nl: '1',
#     title: 'constitution',
#     sort: 'title_asc'
#   })
#
# @see LawsController#index The controller action that uses this service
class LawSearchService
  # Bring in constant mappings for types and sort options
  include LawSearchConstants

  # Justel's production corpus is canonical only in Dutch and French, and the
  # Dutch and French sites search nothing else. The German rows (language_id
  # 3, updater v0.894) are searched on the German site only: search with
  # german_site: true (phase B of docs/ops/german-corpus-plan-2026-09-27.md).
  CANONICAL_LANGUAGE_IDS = HasLanguage::SITE_LANGUAGE_IDS

  # Common stop words to exclude from token-based search (would match too broadly)
  STOP_WORDS = %w[
    van de het een en of voor bij tot aan met uit ter op den der des te
    du de la le les un une et pour dans sur avec au aux ou par des à
  ].freeze

  # Bilingual legal terminology synonyms (NL <-> FR)
  # Allows cross-language search for common legal terms
  LEGAL_SYNONYMS = {
    # Judgment types
    'vonnis' => %w[jugement],
    'jugement' => %w[vonnis],
    'arrest' => %w[arrêt],
    'arrêt' => %w[arrest],
    'beschikking' => %w[ordonnance],
    'ordonnance' => %w[beschikking],

    # Appeal procedures
    'beroep' => %w[appel],
    'appel' => %w[beroep],
    'cassatie' => %w[cassation pourvoi],
    'cassation' => %w[cassatie],
    'verzet' => %w[opposition],
    'opposition' => %w[verzet],

    # Service/notification
    'betekening' => %w[signification],
    'signification' => %w[betekening],
    'kennisgeving' => %w[notification],
    'notification' => %w[kennisgeving],
    'dagvaarding' => %w[citation assignation],
    'citation' => %w[dagvaarding],

    # Parties
    'eiser' => %w[demandeur],
    'demandeur' => %w[eiser],
    'verweerder' => %w[défendeur],
    'défendeur' => %w[verweerder],

    # Courts
    'rechtbank' => %w[tribunal],
    'tribunal' => %w[rechtbank],
    'hof' => %w[cour],
    'cour' => %w[hof],
    'raad' => %w[conseil],
    'conseil' => %w[raad],

    # Legal codes
    'wetboek' => %w[code],
    'code' => %w[wetboek],
    'grondwet' => %w[constitution],
    'constitution' => %w[grondwet],

    # Document types
    'wet' => %w[loi],
    'loi' => %w[wet],
    'decreet' => %w[décret],
    'décret' => %w[decreet],
    'besluit' => %w[arrêté],
    'arrêté' => %w[besluit],
    'verordening' => %w[règlement ordonnance],
    'règlement' => %w[verordening]
  }.freeze

  # Performs a search for legislation based on the provided parameters
  #
  # @param params [Hash, ActionController::Parameters] The search parameters
  # @option params [String] :title Search term to match against legislation titles
  # @option params [String] :sort Sort order (e.g., 'title_asc', 'date_desc')
  # @option params [String] :lang_nl '1' to include Dutch, '0' to exclude, nil for no filter
  # @option params [String] :lang_fr '1' to include French, '0' to exclude, nil for no filter
  # @option params [String] :lang_de '1' to include German: the German rows on
  #   the German site, the French rows elsewhere (old URLs and saved searches)
  # @option params [String] :constitution '1' to include constitutions
  # @option params [String] :law '1' to include laws
  # @option params [String] :decree '1' to include decrees
  # @option params [String] :ordinance '1' to include ordinances
  # @option params [String] :decision '1' to include decisions
  # @param german_site [Boolean] true on the German site, which also serves
  #   the German rows with a known provenance (Legislation.served_on_german_site)
  # @return [ActiveRecord::Relation] The filtered and sorted scope of Legislation records
  # @raise [ArgumentError] if invalid parameters are provided
  #
  # @example Basic search with title filter
  #   results = LawSearchService.search(title: 'constitution', lang_nl: '1')
  #
  # @example With sorting and multiple document types
  #   results = LawSearchService.search(
  #     sort: 'title_asc',
  #     constitution: '1',
  #     law: '1',
  #     lang_nl: '1'
  #   )
  def self.search(params, german_site: false)
    # Convert to hash with indifferent access if it's ActionController::Parameters
    params = params.to_unsafe_h if params.respond_to?(:to_unsafe_h)
    params = params.with_indifferent_access if params.respond_to?(:with_indifferent_access)

    ensure_sqlite_timeout if sqlite_adapter?

    scope = filtered_scope(params, german_site: german_site)
    cited_ids = cited_act_ids(scope, params)
    scope = by_text_or_title(scope, params, cited_ids)
    apply_sort(scope, params, cited_ids)
  end

  # 1.1.144 (Sol 2026-12-02 10:23:38Z, 10:25:44Z): the ids of the acts a type-and-date citation in the title query
  # names (LawSearchCitation: "kb 22 februari 2001", "arrêté royal du 22 février 2001"), within the filtered scope, so
  # the language, type, status and date filters still apply: every act of that own date (indexed) whose title opens,
  # after that date, with the cited type. Empty without a citation, or when the title is not searched.
  # @return [Array<Integer>]
  def self.cited_act_ids(scope, params)
    return [] if params[:title].blank? || !title_scope_enabled?(params)

    citation = LawSearchCitation.parse(params[:title])
    return [] unless citation

    scope.where(date: citation.date).pluck(:id, :title)
         .filter_map { |id, title| id if LawSearchCitation.own_kind?(title, citation.kind) }
  end

  # The requested order of a search's rows, the cited acts placed as apply_sort places them; for the controller's
  # timeout fallback, which keeps the order asked for (Sol 2026-12-02 14:42:42Z).
  def self.sorted(scope, params, cited_ids = [])
    apply_sort(scope, params, cited_ids)
  end

  # The ORDER BY terms of a law search are Arel nodes whose values the adapter quotes, never interpolated SQL (Sol
  # 2026-12-02 16:17:28Z: Brakeman flagged the interpolated ORDER BY strings of 1.1.144's first candidates).
  def self.legislation_table = Legislation.arel_table

  # 0 for the acts a type-and-date citation names (cited_act_ids), 1 for the rest.
  def self.cited_rank(cited_ids)
    Arel::Nodes::Case.new.when(legislation_table[:id].in(cited_ids.map(&:to_i))).then(0).else(1)
  end

  # How many of the tokens the title holds, as a sum of CASE terms; nil without tokens.
  def self.token_score(tokens)
    return if tokens.empty?

    title = Arel::Nodes::NamedFunction.new('LOWER', [legislation_table[:title]])
    parts = tokens.map { |token| Arel::Nodes::Case.new.when(title.matches("%#{token}%")).then(1).else(0) }
    Arel::Nodes::Grouping.new(parts.reduce { |sum, part| Arel::Nodes::Addition.new(sum, part) })
  end

  # 0 when the tags hold any of the tokens as a word, a tag's first word or the start of an abbreviation ("Oud BW",
  # "BW."), else 1. One flat OR over every pattern (Sol 2026-12-02 16:26:43Z): an OR nested once per term adds a parser
  # level per term, a risk on an older SQLite for a long query.
  def self.tag_rank(tokens)
    tags = Arel::Nodes::NamedFunction.new('LOWER', [legislation_table[:tags]])
    found = tokens.flat_map do |token|
      ["%\"#{token} %", "% #{token} %", "% #{token}\"%", "%\"#{token}.%"].map { |pattern| tags.matches(pattern) }
    end
    Arel::Nodes::Case.new.when(Arel::Nodes::Grouping.new(Arel::Nodes::Or.new(found))).then(0).else(1)
  end

  def self.core_rank = Arel::Nodes::Case.new.when(legislation_table[:is_core].eq(1)).then(0).else(1)

  def self.filtered_scope(params, german_site: false)
    scope = base_scope(german_site: german_site)
    scope = by_language(scope, params, german_site: german_site)
    scope = by_type(scope, params, german_site: german_site)
    scope = by_status_flags(scope, params)
    by_date_range(scope, params)
  end

  # The rows a search may return: Dutch and French, and on the German site
  # also the German rows with a known provenance.
  # The language filters a site applies when a search names none, the boxes
  # its form shows checked (laws/_filter_section.html.erb): Dutch on the Dutch
  # and English sites, French on the French, German and English ones, and on
  # the German site also the German texts. Classic searches with them too
  # (inbox 2026-10-08 10:49, B.4), so its results match its boxes.
  # @return [Hash{String => String}] lang_nl, lang_fr and lang_de as '1' or '0'
  def self.default_language_params(locale, german_site: false)
    locale = locale.to_s
    { 'lang_nl' => %w[nl en].include?(locale) ? '1' : '0',
      'lang_fr' => %w[fr de en].include?(locale) ? '1' : '0',
      'lang_de' => german_site ? '1' : '0' }
  end

  # @param german_site [Boolean]
  # @return [ActiveRecord::Relation]
  def self.base_scope(german_site: false)
    german_site ? Legislation.served_on_german_site : Legislation.where(language_id: CANONICAL_LANGUAGE_IDS)
  end

  private

  # Filters the scope by the selected languages
  # @param scope [ActiveRecord::Relation] The current scope to filter
  # @param params [Hash] The search parameters
  # @param german_site [Boolean] whether lang_de selects the German rows
  # @return [ActiveRecord::Relation] Scope filtered by language
  # @note Returns the original scope if no language filters are applied
  # @private
  def self.by_language(scope, params, german_site: false)
    return scope unless language_filtered?(params)

    language_ids = []
    language_ids << '1' if include_dutch?(params)
    language_ids << '2' if include_french?(params) || (include_german?(params) && !german_site)
    language_ids << '3' if include_german?(params) && german_site

    # If no languages are selected, return none to prevent returning all records
    return scope.none if language_ids.empty?

    scope.where(language_id: language_ids)
  end
  private_class_method :by_language

  # Checks if any language filters are applied
  # @param params [Hash] The search parameters
  # @return [Boolean] true if any language filter is present
  def self.language_filtered?(params)
    # Only consider explicit language checkboxes as filters. The hidden
    # languages_present flag is used for validation/UI, not filtering.
    params[:lang_nl].present? || params[:lang_fr].present? || params[:lang_de].present?
  end
  private_class_method :language_filtered?

  # Checks if Dutch documents should be included
  # @param params [Hash] The search parameters
  # @return [Boolean] true if Dutch documents should be included
  def self.include_dutch?(params)
    params[:lang_nl] == '1'
  end
  private_class_method :include_dutch?

  # Checks if French documents should be included
  # @param params [Hash] The search parameters
  # @return [Boolean] true if French documents should be included
  def self.include_french?(params)
    params[:lang_fr] == '1'
  end
  private_class_method :include_french?

  # On the German site a German selection searches the German rows. On every
  # other site it stays the compatibility alias for old URLs and saved
  # searches: those sites serve no German row, so it searches the French text.
  # @param params [Hash] The search parameters
  # @return [Boolean] true if German documents should be included
  def self.include_german?(params)
    params[:lang_de] == '1'
  end
  private_class_method :include_german?

  # Filters the scope by document types based on the selected languages and types
  # @param scope [ActiveRecord::Relation] The current scope to filter
  # @param params [Hash] The search parameters
  # @param german_site [Boolean] whether lang_de selects the German types
  # @return [ActiveRecord::Relation] Scope filtered by document types
  # @note Only applies filters for languages that are enabled in the search
  # @private
  def self.by_type(scope, params, german_site: false)
    type_ids = type_ids_from_params(params, german_site: german_site)

    # If specific types are selected but none match, return no results
    return scope.none if type_ids.empty? && type_filter_applied?(params)

    type_ids.any? ? scope.where(law_type_id: type_ids) : scope
  end
  private_class_method :by_type

  # Filters the scope by content status flags
  # @param scope [ActiveRecord::Relation] The current scope to filter
  # @param params [Hash] The search parameters
  # @return [ActiveRecord::Relation] Scope filtered by status flags
  # @private
  def self.by_status_flags(scope, params)
    scope = scope.where(is_abolished: 0) if params[:hide_abolished] == '1'
    scope = scope.where(is_empty_content: 0) if params[:hide_empty] == '1'
    scope = scope.where(translation_missing: 0) if params[:hide_missing_translation] == '1'

    # Filter out German translations (identified by "Duitse vertaling" or "Traduction allemande" in title)
    if params[:hide_german_translation] == '1'
      scope = scope.where.not('LOWER(title) LIKE ? OR LOWER(title) LIKE ?',
                              '%duitse vertaling%', '%traduction allemande%')
    end

    scope
  end
  private_class_method :by_status_flags

  # Filters the scope by date range
  # @param scope [ActiveRecord::Relation] The current scope to filter
  # @param params [Hash] The search parameters
  # @return [ActiveRecord::Relation] Scope filtered by date range
  # @private
  def self.by_date_range(scope, params)
    if params[:date_from].present?
      date_from = parse_date(params[:date_from])
      scope = scope.where('date >= ?', date_from) if date_from
    end

    if params[:date_to].present?
      date_to = parse_date(params[:date_to])
      scope = scope.where('date <= ?', date_to) if date_to
    end

    scope
  end
  private_class_method :by_date_range

  # Parses a date string in DD/MM/YYYY format to a Date object
  # @param date_string [String] The date string to parse
  # @return [Date, nil] Parsed date or nil if invalid
  # @private
  def self.parse_date(date_string)
    return nil if date_string.blank?

    # Try DD/MM/YYYY format first (from flatpickr)
    if date_string.match?(%r{\A\d{1,2}/\d{1,2}/\d{4}\z})
      day, month, year = date_string.split('/').map(&:to_i)
      begin
        Date.new(year, month, day)
      rescue StandardError => e
        Rails.logger.warn("[LawSearch] Operation failed: #{e.message}")
        nil
      end
    # Also support YYYY-MM-DD format (legacy/direct input)
    elsif date_string.match?(/\A\d{4}-\d{1,2}-\d{1,2}\z/)
      begin
        Date.parse(date_string)
      rescue StandardError => e
        Rails.logger.warn("[LawSearch] Operation failed: #{e.message}")
        nil
      end
    end
  end
  private_class_method :parse_date

  # Filters the scope by NUMAC number
  # @param scope [ActiveRecord::Relation] The current scope to filter
  # @param params [Hash] The search parameters
  # @return [ActiveRecord::Relation] Scope filtered by NUMAC
  # @private
  def self.by_numac(scope, params)
    return scope if params[:numac].blank?

    numac_query = params[:numac].to_s.gsub(/[^0-9]/, '')
    return scope.none if numac_query.blank?

    scope.where('numac LIKE ?', "%#{sanitize_sql_like(numac_query)}%")
  end
  private_class_method :by_numac

  # Extracts type IDs from parameters based on selected languages and types
  # @param params [Hash] The search parameters
  # @param german_site [Boolean] whether lang_de selects the German types
  # @return [Array<String>] Array of type IDs to filter by
  def self.type_ids_from_params(params, german_site: false)
    type_ids = []

    # Add Dutch document types if Dutch is selected
    type_ids += selected_type_ids(:nl, params) if include_dutch?(params)

    # Add French document types if French is selected
    type_ids += selected_type_ids(:fr, params) if include_french?(params)

    # German documents: the German types on the German site; elsewhere old
    # German filters fall back to the French types, as their language does.
    type_ids += selected_type_ids(german_site ? :de : :fr, params) if include_german?(params)

    type_ids.uniq
  end
  private_class_method :type_ids_from_params

  # Gets selected type IDs for a specific language
  # @param language [Symbol] The language symbol (:nl or :fr)
  # @param params [Hash] The search parameters
  # @return [Array<String>] Selected type IDs for the language
  def self.selected_type_ids(language, params)
    TYPE_MAPPING[language].each_with_object([]) do |(type, id), ids|
      ids << id if params[type.to_s].present? && params[type.to_s] != '0'
    end
  end
  private_class_method :selected_type_ids

  # Checks if any type filters are applied
  # @param params [Hash] The search parameters
  # @return [Boolean] true if any type filter is applied
  def self.type_filter_applied?(params)
    TYPE_MAPPING.values.flat_map(&:keys).any? do |type|
      params[type].present? && params[type] != '0'
    end
  end
  private_class_method :type_filter_applied?

  # Filters the scope by title search term
  # @param scope [ActiveRecord::Relation] The current scope to filter
  # @param title [String, nil] The search term to match against titles
  # @return [ActiveRecord::Relation] Scope filtered by title
  # @note Uses LOWER with LIKE for case-insensitive search in SQLite
  # @private
  def self.by_title(scope, title)
    return scope.none if title.blank?

    # Clean and validate the search term
    search_term = normalize_query(title)
    return scope.none unless valid_query?(search_term)

    # Use LOWER with LIKE for case-insensitive search in SQLite
    result = scope.where('LOWER(title) LIKE ?', "%#{sanitize_sql_like(search_term)}%")
    instrument_strategy(:title_like, title_length: search_term.length, sqlite: sqlite_adapter?,
                                     tag_tokens: extract_tokens(search_term).size)
    result
  end
  private_class_method :by_title

  # A NUMAC typed as such: ten digits, whole or with single spaces, dots or dashes between them ("1980121550",
  # "1980 121 550"), optionally after the word NUMAC, and as eJustice's view_numac pastes it, with a language letter
  # n, f or x after the digits ("2014061605n"; docs/archive/wetwijzer-python/v081_revert_to_v077_approach.md,
  # sanitize_numac; Sol 2026-12-02 14:54:23Z).
  NUMAC_QUERY = /\A\s*(?:numac\s*:?\s*)?(?<digits>\d(?:[\s.-]?\d){9})[nfx]?\s*\z/i

  def self.by_text_or_title(scope, params, cited_ids = [])
    title = params[:title]
    return scope if title.blank?

    # Determine search mode (default: flexible for better UX)
    mode = params[:search_mode] == 'exact' ? :exact : :flexible

    explicit_scope = params[:scope_present].present?
    search_text = params[:search_in_text] == '1'
    # Before the form had a scope marker, enabling text dispatched directly to
    # article search. Keep those links working. Submitted forms send only their
    # checked boxes, so an absent Title or Tags is an explicit exclusion.
    search_title = title_scope_enabled?(params)
    params = params.merge(search_in_tags: '0') if explicit_scope && !params.key?(:search_in_tags)

    # A NUMAC is an identifier on the record. Text-only and tags-only form
    # submissions can also look for references to that number in those fields.
    # 1.1.144 (Sol 2026-12-02 14:42:42Z): only a query that IS a NUMAC takes this
    # path; the digits of "KB 22/02/2001 artikel 12" read 2202200112, a NUMAC of
    # nothing, and the decree was never searched.
    numac_query = NUMAC_QUERY.match(title.to_s)
    numac_digits = numac_query && numac_query[:digits].gsub(/\D/, '')
    return scope.where('numac LIKE ?', "%#{sanitize_sql_like(numac_digits)}%") if numac_digits && (!explicit_scope || search_title)

    if search_text
      matches = perform_article_text_search(scope, title, params, mode)
      return matches unless search_title

      # The article strategy already includes tags if requested.
      titles = perform_title_search(scope, title, params.merge(search_in_tags: '0'), mode)
      matches = matches.distinct.or(titles.distinct)
    elsif search_title
      matches = perform_title_search(scope, title, params, mode)
    elsif params[:search_in_tags] == '1'
      return search_tags_only(scope, title, mode)
    else
      return explicit_scope ? scope.none : scope
    end

    # 1.1.144: the acts a type-and-date citation names, beside the token matches (cited_act_ids); a later act that
    # only quotes the date stays among those.
    matches = matches.or(scope.where(id: cited_ids).distinct(matches.distinct_value)) if cited_ids.any?

    common_numacs = LawCommonNames.numacs_for(title)
    return matches if common_numacs.empty?

    # Keep title and tag matches (including amending laws). Put the catalogue
    # instrument first even when its official title lacks the search term.
    matches.or(scope.where(numac: common_numacs).distinct(matches.distinct_value))
           .in_order_of(:numac, common_numacs, filter: false)
  end

  def self.search_tags_only(scope, title, mode)
    terms = mode == :exact ? [normalize_query(title)] : extract_tokens(title)
    return scope.none if terms.empty?

    terms.reduce(scope) { |matches, term| matches.where("LOWER(tags) LIKE ? ESCAPE '\\'", "%#{sanitize_sql_like(term)}%") }
  end
  private_class_method :search_tags_only

  ARTICLE_IN_EDITION = <<~SQL.squish.freeze
    EXISTS (SELECT 1 FROM articles WHERE articles.content_numac = legislation.numac
      AND articles.language_id = legislation.language_id AND articles.article_text
  SQL

  # The index stores character trigrams, so wording, punctuation and infixes are
  # literal. A two-space suffix on the indexed source also exposes short terms
  # at the very end of a report in the ordered trigram vocabulary.
  def self.report_condition(term)
    if term.length < 3
      hits = 'SELECT doc FROM law_report_grams WHERE term BETWEEN ? AND ?'
      # At most two codepoints can follow this prefix in a three-character term.
      binds = [term, "#{term}\u{10ffff}\u{10ffff}"]
    else
      hits = 'SELECT rowid FROM law_reports_fts WHERE law_reports_fts MATCH ?'
      binds = [%("#{term.gsub('"', '""')}")]
    end
    clause = <<~SQL.squish
      (legislation.numac, legislation.language_id) IN (
        SELECT legislation_numac, language_id FROM contents WHERE id IN (#{hits})
      )
    SQL
    [clause, *binds]
  end

  def self.perform_article_text_search(scope, title, params, mode)
    indexed = sqlite_adapter? && ActiveRecord::Base.connection.select_value(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'law_report_grams'"
    )
    if mode == :exact
      articles = perform_article_text_search_exact(scope, title, params)
      return articles unless indexed

      term = normalize_query(title)
      return articles if term.blank?

      return articles.distinct.or(scope.where(*report_condition(term)).distinct)
    end
    return perform_article_text_search_flexible(scope, title, params) unless indexed

    # Keep dotted references, hyphens, apostrophes, accented letters and the
    # closing marker in legal lettering. Don't reduce 3.1 to independent digits.
    term = normalize_query(title)
    tokens = term.scan(/§+(?:[[:blank:]]*\d+(?:[.-]\d+)*)?|[[:alnum:]][[:alnum:]\p{M}.’'-]*[)°º]?/).uniq
    tokens.reject! { |word| STOP_WORDS.include?(word) || word.match?(/\A[[:alpha:]]\z/) }
    return perform_article_text_search_flexible(scope, title, params) if tokens.empty?

    search_tags = !params.key?(:search_in_tags) || params[:search_in_tags] == '1'
    instrument_strategy(:search_in_text_flexible, title_length: term.length, token_count: tokens.size)
    current = current_article_filter
    article_like = "#{ARTICLE_IN_EDITION} LIKE ? AND #{current})"
    article_glob = "#{ARTICLE_IN_EDITION} GLOB ? AND #{current})"
    result = tokens.reduce(scope) do |relation, token|
      pattern = literal_text_pattern(token)
      articles = scope.where(token.ascii_only? ? article_like : article_glob, pattern)
      matches = scope.where(*report_condition(token)).or(articles)
      matches = matches.or(scope.where(token.ascii_only? ? 'legislation.tags LIKE ?' : 'legislation.tags GLOB ?', pattern)) if search_tags
      relation.and(matches)
    end.distinct

    # Existing article/tag searches split some punctuation (l'eau also finds l’eau).
    # Preserve their matches without loosening the wording in report-only results.
    article_tokens = extract_tokens(title)
    return result if article_tokens.empty? || article_tokens == tokens

    result.or(flexible_article_and_tag_matches(scope, article_tokens, search_tags))
  end

  def self.literal_text_pattern(token)
    return "%#{token}%" if token.ascii_only?

    # SQLite LIKE folds ASCII only. GLOB classes also recognize accented
    # uppercase letters. The token alphabet excludes SQL wildcard characters.
    literal = token.each_char.map do |character|
      upper = character.upcase
      upper.length == 1 && upper != character ? "[#{character}#{upper}]" : character
    end.join
    "*#{literal}*"
  end
  private_class_method :perform_article_text_search, :report_condition, :literal_text_pattern

  def self.perform_article_text_search_exact(scope, title, params)
    sqlite = sqlite_adapter?
    term = normalize_query(title)
    return scope.none if term.blank?

    search_tags = !params.key?(:search_in_tags) || params[:search_in_tags] == '1'

    # Strategy: collect matching numac/language_id pairs via direct SQL to avoid
    # the pathological rowid IN (subquery) pattern that causes 504 timeouts.
    # Use n-grams when available, fall back to LIKE.
    matching_pairs = find_article_text_matches(term, scope, sqlite)

    # Also match via tags if enabled
    if search_tags
      tag_sql, binds = build_tags_predicate_and_binds(title)
      tag_matches = scope.where("(tags IS NOT NULL AND (#{tag_sql}))", *binds)
      result = if matching_pairs.any?
                 scope.where(%i[numac language_id] => matching_pairs).or(tag_matches).distinct
               else
                 tag_matches.distinct
               end
    elsif matching_pairs.any?
      result = scope.where(%i[numac language_id] => matching_pairs).distinct
    else
      result = scope.none
    end

    instrument_strategy(:search_in_text_exact, title_length: term.length, sqlite: sqlite,
                                               tag_tokens: extract_tokens(title).size)
    result
  end

  # The hold list stays small. Materialize its active row IDs once for a
  # statement, including a reappeared variant or a replacement canonical ID.
  def self.current_article_filter
    filters = []
    Article.with_connection do |db|
      annex_holds = LogiesAnnex6.held_languages_sql(db)
      if annex_holds
        filters << <<~SQL.squish
          articles.id NOT IN (SELECT a.id FROM (#{annex_holds}) r CROSS JOIN articles a
            WHERE a.content_numac='2017040191' AND a.language_id=r.language_id AND a.article_title='Art.N6')
        SQL
      end
      if db.table_exists?(:reviewed_article_holds)
        filters << <<~SQL.squish
          articles.id NOT IN (
            SELECT a.id FROM reviewed_article_holds h
            JOIN reviewed_article_editions e ON e.content_numac=h.content_numac AND e.language_id=h.language_id AND e.article_title=h.article_title
            CROSS JOIN articles a
            WHERE a.content_numac=h.content_numac AND a.language_id=h.language_id AND a.article_title IN (e.article_title,e.variant_title))
        SQL
      end
    end

    filters.any? ? filters.join(' AND ') : '1=1'
  end
  private_class_method :current_article_filter

  def self.find_article_text_matches(term, _scope, sqlite)
    like_pattern = "%#{sanitize_sql_like(term)}%"
    matches = Article.where('LOWER(articles.article_text) LIKE ?', like_pattern).where(current_article_filter)

    if sqlite
      # Narrow with the FTS index, verify with LIKE. This branch used to join
      # articles_text_ngrams, an auxiliary trigram index that made text search
      # silently return almost nothing for months.
      #
      # Correcting what this comment used to say: the backfill did NOT fail for
      # want of "~30-50 GB the host does not have". It ran, and it is the
      # reason the host has no space - measured 2026-08-15, the table plus its
      # primary-key autoindex and idx_articles_text_ngrams_gram hold ~930M rows
      # across roughly 43 GiB of the 54 GB laws database, for an index with no
      # reader left anywhere in the codebase. The daily refresh no longer tops
      # it up (see daily_rails_steps.sh); dropping it needs a VACUUM and is a
      # deliberate, owner-scheduled operation because the file cannot shrink in
      # place. The FTS5
      # index exists, is complete, and is rebuilt with the corpus; a phrase
      # MATCH finds every article containing the words in order, and the LIKE
      # keeps the exact-substring contract. The MATCH stays in its own
      # subquery: joining an FTS table directly lets the planner re-run the
      # search per row (measured at 26 minutes on one phrase).
      match_query = fts_phrase_query(term)
      matches = matches.where('articles.rowid IN (SELECT rowid FROM articles_fts WHERE articles_fts MATCH ?)', match_query) if match_query
    end
    matches.distinct.limit(500).pluck(:content_numac, :language_id)
  rescue StandardError => e
    Rails.logger.warn("Article text match failed: #{e.class}: #{e.message}")
    []
  end

  # Let the article index tokenize the literal phrase. Removing the superscript
  # in “m²” would search for a different token. Quote embedded FTS delimiters.
  def self.fts_phrase_query(term)
    return unless term.match?(/[\p{L}\p{N}\p{Co}]/)

    %("#{term.gsub('"', '""')}")
  end
  private_class_method :perform_article_text_search_exact, :find_article_text_matches,
                       :fts_phrase_query

  def self.perform_article_text_search_flexible(scope, title, params)
    tokens = extract_tokens(title)
    return scope.none if tokens.empty?

    search_tags = !params.key?(:search_in_tags) || params[:search_in_tags] == '1'
    instrument_strategy(:search_in_text_flexible, title_length: normalize_query(title).length, token_count: tokens.size)
    flexible_article_and_tag_matches(scope, tokens, search_tags)
  end

  def self.flexible_article_and_tag_matches(scope, tokens, search_tags)
    # Build AND condition for each token in article text (and optionally tags)
    # Each token must be present in either article text or tags.
    # LIMIT 1 inside EXISTS prevents scanning all 2.8M articles per outer row.
    articles = Article.where('articles.content_numac = legislation.numac AND articles.language_id = legislation.language_id')
                      .where(current_article_filter).select('1').limit(1)
    tokens.reduce(scope) do |relation, token|
      pattern = "%#{sanitize_sql_like(token)}%"
      matches = scope.where(articles.where('LOWER(articles.article_text) LIKE ?', pattern).arel.exists)
      matches = matches.or(scope.where('LOWER(tags) LIKE ?', pattern)) if search_tags
      relation.and(matches)
    end.distinct
  end
  private_class_method :perform_article_text_search_flexible, :flexible_article_and_tag_matches

  def self.perform_title_search(scope, title, params, mode)
    if mode == :flexible
      perform_title_search_flexible(scope, title, params)
    else
      perform_title_search_exact(scope, title, params)
    end
  end
  private_class_method :perform_title_search

  def self.perform_title_search_exact(scope, title, params)
    sqlite = sqlite_adapter?
    tokens = extract_tokens(title)

    # Short-circuit: for simple queries (1-2 tokens), direct LIKE is faster
    # than the ngram join+group+having path (0.2s vs 4.2s on 480K rows).
    # The ngram approach only benefits multi-token queries where each token
    # can be independently filtered via the ngram index.
    rel = if sqlite && tokens.size > 2
            by_title_ngrams(scope, title)
          else
            by_title(scope, title)
          end
    combined = combine_relations_by_rowid_or_tags(scope, rel, title, params)
    instrument_strategy(:search_in_title_exact, title_length: normalize_query(title).length, sqlite: sqlite,
                                                tag_tokens: tokens.size)
    combined
  end
  private_class_method :perform_title_search_exact

  def self.perform_title_search_flexible(scope, title, params)
    tokens = extract_tokens(title)
    return scope.none if tokens.empty?

    search_tags = !params.key?(:search_in_tags) || params[:search_in_tags] == '1'
    use_synonyms = params[:expand_synonyms] != '0' # Enable by default

    # Build AND condition for each token in title (and optionally tags)
    # Each token (or its synonyms) must be present in either title or tags
    conditions = []
    binds = []

    tokens.each do |token|
      token_variants = use_synonyms ? ([token] + (LEGAL_SYNONYMS[token] || [])).uniq : [token]

      if search_tags
        # OR between token variants, each can match title OR tags
        variant_conditions = token_variants.map { '(LOWER(title) LIKE ? OR LOWER(tags) LIKE ?)' }
        conditions << "(#{variant_conditions.join(' OR ')})"
        token_variants.each do |t|
          binds << "%#{sanitize_sql_like(t)}%"
          binds << "%#{sanitize_sql_like(t)}%"
        end
      else
        variant_conditions = token_variants.map { 'LOWER(title) LIKE ?' }
        conditions << "(#{variant_conditions.join(' OR ')})"
        token_variants.each { |t| binds << "%#{sanitize_sql_like(t)}%" }
      end
    end

    result = scope.where(conditions.join(' AND '), *binds).distinct
    instrument_strategy(:search_in_title_flexible, title_length: normalize_query(title).length, token_count: tokens.size,
                                                   synonyms_enabled: use_synonyms)
    result
  end
  private_class_method :by_text_or_title, :perform_title_search_flexible

  # Combine title matches with tag matches by running TWO separate fast queries
  # and merging results in Ruby.
  #
  # CRITICAL: Never let SQLite evaluate `title LIKE ? OR tags LIKE ?` in a single
  # query – it forces a full 480K-row scan. Instead:
  #   1. Run the title/ngram query → collect rowids (fast, ~0.2s)
  #   2. Run the tag query ONLY if title returned few results (< 50)
  #      Tag LIKE scans 480K rows (~40s) and aren't worth it when title already found enough
  #   3. Merge in Ruby (instant)
  #   4. Fetch by literal rowid IN (...) (fast, indexed)
  TAG_SEARCH_THRESHOLD = 50 # Only run tag scan if title matches < this

  def self.combine_relations_by_rowid_or_tags(scope, rel, title, params)
    search_tags = !params.key?(:search_in_tags) || params[:search_in_tags] == '1'
    conn = ActiveRecord::Base.connection

    # Step 1: collect rowids from the title/LIKE relation (capped at 500)
    title_ids = conn.select_values(rel.select('legislation.rowid').limit(500).to_sql)

    # Step 2: collect rowids from tag matches – but ONLY if title returned few results.
    # Tag LIKE scans all 480K rows (~40s for common terms like 'grondwet').
    # When title already found 50+ matches, tag matches add marginal value.
    tag_ids = []
    if search_tags && title_ids.size < TAG_SEARCH_THRESHOLD
      tag_sql, binds = build_tags_predicate_and_binds(title)
      tag_scope = scope.where("(tags IS NOT NULL AND (#{tag_sql}))", *binds)
      tag_ids = conn.select_values(tag_scope.select('legislation.rowid').limit(500).to_sql)
    end

    # Step 3: merge IDs in Ruby (instant set union)
    all_ids = (title_ids + tag_ids).uniq

    # Step 4: fetch by literal rowid list (indexed, fast)
    result = if all_ids.any?
               scope.where("legislation.rowid IN (#{all_ids.map(&:to_i).join(',')})")
             else
               scope.none
             end

    instrument_strategy(:combine_relations, title_matches: title_ids.size,
                                            tag_matches: tag_ids.size,
                                            total_unique: all_ids.size,
                                            tags_skipped: search_tags && title_ids.size >= TAG_SEARCH_THRESHOLD)
    result
  end
  private_class_method :combine_relations_by_rowid_or_tags

  # Build the SQL predicate and binds to match tokens inside the JSON-array tags column.
  # Returns [sql_fragment, binds]
  # Matches tokens anywhere within tag strings, handling multi-word tags like "Oud BW"
  def self.build_tags_predicate_and_binds(title)
    tokens = extract_tokens(title)
    return ['1=0', []] if tokens.empty?

    # Match each token anywhere within a tag value (between quotes)
    # Patterns:
    #   1. "%\"#{t}%\"%" - token at start of tag
    #   2. "%\" #{t} %" - token in middle (space before)
    #   3. "%\" #{t}\"%" - token at end after space
    #   4. "%\"#{t}.%" - token with dot notation (e.g., "BW.", "C. Civ.")
    ors = tokens.map { '(LOWER(tags) LIKE ? OR LOWER(tags) LIKE ? OR LOWER(tags) LIKE ? OR LOWER(tags) LIKE ? OR LOWER(tags) LIKE ?)' }.join(' OR ')
    binds = tokens.flat_map { |t| ["%\"#{t}\"%", "%\"#{t} %", "% #{t} %", "% #{t}\"%", "%\"#{t}.%"] }
    ["(tags IS NOT NULL AND (#{ors}))", binds]
  end
  private_class_method :build_tags_predicate_and_binds

  # Performs an FTS5-backed search against article text and joins back to legislation.
  # Ensures DISTINCT to avoid duplicates when multiple articles match the same law.
  # @private
  def self.by_article_text(scope, title)
    term = normalize_query(title)
    return scope unless valid_query?(term)

    fts_query = build_fts_query(term)
    return by_article_like(scope, term) if fts_query.blank?
    return by_title(scope, title) unless sqlite_adapter?

    result = execute_article_fts_search(scope, fts_query)
    instrument_strategy(:article_fts, title_length: term.length)
    result
  rescue StandardError => e
    Rails.logger.warn("FTS search failed, falling back to article LIKE: #{e.class}: #{e.message}")
    by_article_like(scope, term)
  end

  def self.execute_article_fts_search(scope, fts_query)
    scope
      .joins(<<~SQL.squish)
        INNER JOIN articles
          ON articles.content_numac = legislation.numac
         AND articles.language_id = legislation.language_id
      SQL
      .joins('INNER JOIN articles_fts ON articles_fts.rowid = articles.rowid')
      .where('articles_fts MATCH ?', fts_query)
      .where(current_article_filter)
      .distinct
  end
  private_class_method :by_article_text, :execute_article_fts_search

  # Simple LIKE-based article text search (used for very short queries or as a fallback)
  def self.by_article_like(scope, term)
    like_pattern = "%#{sanitize_sql_like(term)}%"

    result = scope
             .joins(<<~SQL.squish)
               INNER JOIN articles
                 ON articles.content_numac = legislation.numac
                AND articles.language_id = legislation.language_id
             SQL
             .where('LOWER(articles.article_text) LIKE ?', like_pattern)
             .where(current_article_filter)
             .distinct

    instrument_strategy(:article_like, title_length: term.length)
    result
  end
  private_class_method :by_article_like

  # Performs a 3-gram substring search against legislation titles using the
  # auxiliary legislation_title_ngrams index. Verifies with LIKE to avoid false positives.
  # @private
  def self.by_title_ngrams(scope, title)
    term = normalize_query(title)
    return scope.none if term.blank?

    grams = build_ngrams(term)
    return by_title(scope, title) if grams.empty? || !ngram_table_populated?

    execute_title_ngram_search(scope, term, grams, title)
  rescue StandardError => e
    Rails.logger.warn("Title n-gram failed, falling back to title LIKE: #{e.class}: #{e.message}")
    by_title(scope, title)
  end

  # Cache the ngram table check per-process – running COUNT(*) on every
  # search request adds ~100ms of overhead for no reason.
  def self.ngram_table_populated?
    return true unless sqlite_adapter?

    return @ngram_populated if defined?(@ngram_populated)

    @ngram_populated = begin
      total = ActiveRecord::Base.connection.select_value('SELECT COUNT(*) FROM legislation_title_ngrams').to_i
      total.positive?
    rescue StandardError => e
      Rails.logger.warn("[LawSearch] Operation failed: #{e.message}")
      false
    end
  end

  def self.execute_title_ngram_search(scope, term, grams, _title)
    like_pattern = "%#{sanitize_sql_like(term)}%"
    result = scope
             .joins('INNER JOIN legislation_title_ngrams ON legislation_title_ngrams.rowid = legislation.rowid')
             .where('legislation_title_ngrams.gram IN (?)', grams)
             .group('legislation.rowid')
             .having('COUNT(DISTINCT legislation_title_ngrams.gram) >= ?', grams.size)
             .where('LOWER(title) LIKE ?', like_pattern)
             .distinct

    instrument_strategy(:title_ngrams, title_length: term.length, token_count: grams.size)
    result
  end
  private_class_method :by_title_ngrams, :ngram_table_populated?, :execute_title_ngram_search

  # The by_article_ngrams / execute_article_ngram_search pair that used to
  # live here was removed on 2026-08-09: it was never dispatched from any
  # strategy chain, and the articles_text_ngrams trigram index it joined was
  # never built (the backfill needs ~30-50 GB the host does not have). Article
  # text search runs through find_article_text_matches, which narrows with the
  # complete articles_fts index instead.

  # Performs an FTS5-backed search against legislation titles.
  # Joins the external-content FTS table (legislation_fts) to filter the Legislation scope.
  # Falls back to LIKE on any error or when query invalid.
  # @private
  def self.by_title_fts(scope, title)
    term = normalize_query(title)
    return scope unless valid_query?(term)

    fts_query = build_fts_query(term)
    return scope.none if fts_query.blank?

    # Only attempt on SQLite
    return by_title(scope, title) unless sqlite_adapter?

    result = scope
             .joins('INNER JOIN legislation_fts ON legislation_fts.rowid = legislation.rowid')
             .where('legislation_fts MATCH ?', fts_query)
             .distinct

    instrument_strategy(:title_fts, title_length: term.length)
    result
  rescue StandardError => e
    Rails.logger.warn("Title FTS failed, falling back to title LIKE: #{e.class}: #{e.message}")
    by_title(scope, title)
  end
  private_class_method :by_title_fts

  # Matches query tokens against the JSON-array `tags` column (stored as TEXT).
  # Performs a case-insensitive LIKE search requiring a JSON string boundary (quotes) to limit false positives.
  # Example: query "bw" matches entries where tags contains "BW".
  def self.by_tags(scope, title)
    term = normalize_query(title)
    return scope.none if term.blank?

    tokens = extract_tokens(term)
    return scope.none if tokens.empty?

    # Build OR predicates like: (LOWER(tags) LIKE ? OR LOWER(tags) LIKE ?) OR ...
    ors = tokens.map { '(LOWER(tags) LIKE ? OR LOWER(tags) LIKE ?)' }.join(' OR ')
    binds = tokens.flat_map do |t|
      [
        "%\"#{t}\"%", # exact token within JSON quotes
        "%\"#{t}.%" # dotted continuations inside quotes (e.g., 'c. civ.')
      ]
    end

    result = scope.where.not(tags: nil).where(ors, *binds)
    instrument_strategy(:tags_like, title_length: term.length, token_count: tokens.size)
    result
  end
  private_class_method :by_tags

  # Returns true if we should use FTS (checkbox on and running on SQLite)
  def self.use_fts?(params)
    sqlite_adapter? && params[:search_in_text] == '1'
  end
  private_class_method :use_fts?

  def self.title_scope_enabled?(params)
    return params[:search_in_title] == '1' if params[:scope_present].present?

    params[:search_in_text] != '1' && params[:search_in_title] != '0'
  end

  # Normalize and clamp the query string
  def self.normalize_query(str)
    str.to_s.downcase.strip.gsub(/\s+/, ' ')[0, 100]
  end
  private_class_method :normalize_query

  # Validate query: require minimum length (>= 3) to avoid pathological scans
  def self.valid_query?(str)
    # Allow even very short queries (1–2 chars). Performance is mitigated by
    # preferring n-grams/FTS for >=3 and falling back to LIKE for shorter terms.
    str.present? && str.length >= 1
  end
  private_class_method :valid_query?

  # Build an FTS5 query by tokenizing and AND-ing terms with prefix search
  # Example: "public procurement" => "public* AND procurement*"
  # Allows 2-character tokens for abbreviations like "BW" and single digits for "boek 3"
  def self.build_fts_query(str)
    # Extract tokens that are either 2+ characters or single digits
    tokens = str.scan(/[[:alnum:]]{2,}|\d/)
    return nil if tokens.empty?

    tokens.map { |t| "#{t}*" }.join(' AND ')
  end
  private_class_method :build_fts_query

  # Build unique 3-grams from a normalized string for substring search
  def self.build_ngrams(str, gram_size = 3)
    s = str.to_s
    return [] if s.length < gram_size

    grams = []
    0.upto(s.length - gram_size) { |i| grams << s[i, gram_size] }
    grams.uniq
  end
  private_class_method :build_ngrams

  # Detect if the current adapter is SQLite (required for FTS5).
  # Cached per-process since the adapter never changes at runtime.
  def self.sqlite_adapter?
    return @sqlite_adapter if defined?(@sqlite_adapter)

    @sqlite_adapter = ActiveRecord::Base.connection.adapter_name.to_s.downcase.start_with?('sqlite')
  end
  private_class_method :sqlite_adapter?

  # Set a busy_timeout on the SQLite connection to prevent queries from
  # blocking Puma workers indefinitely when the database is locked.
  def self.ensure_sqlite_timeout
    ActiveRecord::Base.connection.execute('PRAGMA busy_timeout = 15000') # 15s max wait
  rescue StandardError => e
    Rails.logger.warn("[LawSearch] Operation failed: #{e.message}")
    # Silently continue if PRAGMA not supported
  end
  private_class_method :ensure_sqlite_timeout

  # Applies sorting to the scope based on the sort parameter
  # @param scope [ActiveRecord::Relation] The current scope to sort
  # @param sort_param [String, nil] The sort parameter (e.g., 'title_asc')
  # @return [ActiveRecord::Relation] The sorted scope
  # @private
  def self.apply_sort(scope, params, cited_ids = [])
    has_search = params[:title].present?

    # Default to relevance when searching, date_desc otherwise
    default = has_search ? 'relevance' : DEFAULT_SORT
    sort_param = params[:sort].presence || default

    # Handle relevance sorting specially - score by token matches
    return apply_relevance_sort(scope, params, cited_ids) if sort_param == 'relevance'

    order_clause = SORT_OPTIONS[sort_param] || SORT_OPTIONS['date_desc']
    # 1.1.144 (Sol 2026-12-02 10:25:44Z): the Filters select starts at newest first on a page without a title, so a
    # search typed there arrives with sort=date_desc though no order was chosen; the form marks that untouched start
    # with sort_origin=default (laws/_filter_section). The acts a citation names then come first as their own group,
    # each group newest first, the query's other words ordering the acts of the cited day. An order chosen in the
    # select or the results menu stays exactly as chosen.
    if cited_ids.any? && sort_param == DEFAULT_SORT && params[:sort_origin] == 'default'
      grouped = scope.order(cited_rank(cited_ids).asc).order(Arel.sql(order_clause))
      words = token_score(extract_tokens(normalize_query(params[:title])))
      return words ? grouped.order(words.desc) : grouped
    end
    scope.order(Arel.sql(order_clause))
  end

  # Sort by relevance: count matching tokens in title, prioritize tag matches, then by date
  def self.apply_relevance_sort(scope, params, cited_ids = [])
    title = params[:title]

    # If no search query, fall back to date desc
    return scope.order(Arel.sql('date DESC')) if title.blank?

    term = normalize_query(title)
    tokens = extract_tokens(term)

    # If no valid tokens, fall back to date desc
    return scope.order(Arel.sql('date DESC')) if tokens.empty?

    # Core/popular laws appear first, then tag matches (tag_rank 0), then by how many tokens the title holds (desc),
    # then by date (desc). 1.1.144: the acts a type-and-date citation names come before all of them (cited_act_ids); a
    # core law or a later act whose title only quotes the date follows. All terms are Arel nodes (legislation_table).
    terms = []
    terms << cited_rank(cited_ids).asc if cited_ids.any?
    terms.push(core_rank.asc, tag_rank(tokens).asc, token_score(tokens).desc, legislation_table[:date].desc)
    scope.order(*terms)
  end
  private_class_method :apply_sort, :apply_relevance_sort, :legislation_table, :cited_rank, :token_score, :tag_rank,
                       :core_rank

  # Normalizes tokens shared across search helpers, returning unique lowercase
  # entries of at least two characters, excluding common stop words.
  # Allows abbreviations like "BW", "WVV", "C.", and single-digit numbers for searches like "boek 3"
  def self.extract_tokens(str)
    normalized = normalize_query(str)
    return [] if normalized.blank?

    normalized.scan(/[a-z0-9][a-z0-9.-]{0,15}/i)
              .map(&:downcase)
              .uniq
              .select { |t| t.length >= 2 || t.match?(/^\d$/) } # Keep 2+ chars or single digits
              .reject { |t| STOP_WORDS.include?(t) }
  end
  private_class_method :extract_tokens

  # Expands tokens with bilingual legal synonyms
  # Returns original tokens plus any cross-language equivalents
  # @param tokens [Array<String>] Original search tokens
  # @return [Array<String>] Expanded tokens including synonyms
  def self.expand_with_synonyms(tokens)
    return tokens if tokens.blank?

    expanded = tokens.dup
    tokens.each do |token|
      synonyms = LEGAL_SYNONYMS[token]
      expanded.concat(synonyms) if synonyms
    end
    expanded.uniq
  end
  private_class_method :expand_with_synonyms

  def self.instrument_strategy(strategy, details = {})
    ActiveSupport::Notifications.instrument('wetwijzer.law_search.strategy', { strategy: strategy }.merge(details))
  end
  private_class_method :instrument_strategy

  # Sanitizes SQL LIKE patterns to prevent SQL injection
  # @param str [String] The string to sanitize
  # @return [String] The sanitized string, or empty string if input is nil
  # @private
  def self.sanitize_sql_like(str)
    return '' unless str

    ActiveRecord::Base.sanitize_sql_like(str)
  end
  private_class_method :sanitize_sql_like
end
