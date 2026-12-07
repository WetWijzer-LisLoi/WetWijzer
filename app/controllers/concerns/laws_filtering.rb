# frozen_string_literal: true

module LawsFiltering
  extend ActiveSupport::Concern

  included do
    helper_method :juris_search_fields, :opinions_source_enabled?
  end

  private

  CLASSIC_FILTER_KEYS = %w[constitution law decree ordinance decision misc lang_nl lang_fr lang_de].freeze
  LANGUAGE_FILTER_KEYS = %w[lang_nl lang_fr lang_de].freeze
  # How long a search may take, in seconds: each legislation statement, and all statements of one other source
  # together. SQLite enforces both (Search::TimeBudget); Timeout.timeout alone cannot stop a running statement.
  LEGISLATION_STATEMENT_SECONDS = 10
  SOURCE_SEARCH_SECONDS = 8
  # Timeout.timeout stays around a source search as a backstop for whatever is not a statement.
  SOURCE_BACKSTOP_SECONDS = 12

  # Returns true only if the form was explicitly submitted by the user.
  # The hidden languages_present flag should NOT count as submission.
  # On Classic a direct URL that names type or language filters is a
  # submitted search too (inbox 2026-10-08 10:49, B.4); sort, page and other
  # metadata alone are not.
  def filters_submitted?
    params[:commit].present? || (params[:title].present? && params[:scope_present].present?) || (classic_host? && classic_filters_in_request?)
  end

  # The request's own query, before apply_classic_language_defaults.
  def classic_filters_in_request?
    CLASSIC_FILTER_KEYS.any? { |key| request.query_parameters.key?(key) }
  end

  def apply_classic_language_defaults
    return if LANGUAGE_FILTER_KEYS.any? { |key| params.key?(key) }

    LawSearchService.default_language_params(I18n.locale, german_site: german_site?).each do |key, value|
      params[key] = value
    end
  end

  # Performs server-side validation and sets instance variables used by the view
  def perform_validation
    return if params[:source_legislation] == '0'

    params_hash = search_params.to_h

    missing = []
    missing << :types unless selected_in_group?(params_hash, :types_present, %i[constitution law decree ordinance decision misc])
    missing << :languages unless selected_in_group?(params_hash, :languages_present, LANGUAGE_FILTER_KEYS)
    missing << :scope unless selected_in_group?(params_hash, :scope_present, %i[search_in_title search_in_tags search_in_text])

    return if missing.empty?

    @validation_failed = true
    @missing_keys = missing
    @missing_labels = missing.map { |k| I18n.t("filters.validation.missing.#{k}") }
    flash.now[:alert] = I18n.t('filters.validation.incomplete')
  end

  # Runs the search only when needed and safe to do so
  def run_search_if_needed
    # A field missing from the legislation form does not prevent a keyword search in the other sources.
    return if @validation_failed && (classic_host? || params[:title].blank?)

    @search_incomplete = false

    should_query =
      classic_host? || # Classic always queries (no Turbo, no commit param)
      turbo_frame_request? ||
      request.format.turbo_stream? ||
      request.format.json? ||
      request.format.rss? ||
      search_query_present? ||
      (params[:commit].present? && !@validation_failed) # User clicked Search and validation passed

    return unless should_query

    # Submitting the modern form with an empty query browses the selected sources.
    # On a passive page load, only a keyword or source-specific filter starts a lookup.
    # The nested legislation frame and the RSS feed have their own result paths.
    search_other_sources = !legislation_list_request? && !request.format.rss?
    browse_selected = request.format.html? && !classic_host? && params[:commit].present?
    search_cases = search_other_sources && (browse_selected || jurisprudence_query_present?)
    search_legislation = params[:source_legislation] != '0' && !@validation_failed
    search_jurisprudence = search_cases && params[:source_jurisprudence] != '0'
    search_opinions = search_cases && !classic_host? && opinions_source_enabled?
    search_parliamentary =
      search_other_sources && params[:source_parliamentary] != '0' && (browse_selected || parliamentary_query_present?)

    @jurisprudence_results = []
    @jurisprudence_total_count = 0
    @opinions_results = []
    @opinions_total_count = 0
    @parliamentary_results = []
    @parliamentary_total_count = 0
    # Which sources were searched, and which did not finish, so the page can say "none found" or "not finished".
    @jurisprudence_searched = search_jurisprudence
    @opinions_searched = search_opinions
    @parliamentary_searched = search_parliamentary

    # Get legislation results (FiscoNet tax legislation is always included with Wetgeving)
    if search_legislation
      # Classic: force title-only exact substring match (no tags, no article text)
      effective_params = search_params.except(:per_page)
      if classic_host?
        effective_params = effective_params.merge(
          search_in_title: '1',
          search_in_tags: '0',
          search_in_text: '0',
          search_mode: 'exact'
        )
      end

      # Guard against runaway queries (ngram joins on broad terms can exceed 15s). The relation is lazy: its
      # statements run when the list is merged, counted and read. They run here, each under SQLite's own limit, so
      # that a statement over the limit takes the fallback below as well. Until 2026-12-06 they ran after this guard,
      # with no limit: a text search held its worker for 40 s (measured live).
      begin
        legislation_scope = Timeout.timeout(LEGISLATION_STATEMENT_SECONDS) do
          LawSearchService.search(effective_params, german_site: german_site?)
        end
        Search::TimeBudget.for_records(Legislation, LEGISLATION_STATEMENT_SECONDS) do
          paginate_legislation(with_tax_legislation(legislation_scope))
        end
      rescue Timeout::Error
        @search_incomplete = true
        # WW-PRIV-02: the event only, never the search terms.
        Rails.logger.warn('[SEARCH TIMEOUT] LawSearchService.search timed out')
        # Fallback: simple LIKE search, fast but less feature-rich
        term = effective_params[:title].to_s.strip.downcase
        canonical_scope = LawSearchService.filtered_scope(effective_params, german_site: german_site?)
        # 1.1.144 (Sol 2026-12-02 10:25:44Z, 14:42:42Z): the literal LIKE never finds "kb 22 februari 2001" in a title
        # that reads "22 FEBRUARI 2001. - Koninklijk besluit ...", so the acts a type-and-date citation names (an
        # indexed date lookup) are kept beside it, in the order the search asked for (LawSearchService.sorted).
        cited_ids = LawSearchService.cited_act_ids(canonical_scope, effective_params)
        legislation_scope = if term.blank?
                              canonical_scope
                            elsif LawSearchService.title_scope_enabled?(effective_params)
                              literal = canonical_scope.where(
                                "LOWER(title) LIKE ? ESCAPE '\\' OR numac IN (?) OR id IN (?)",
                                "%#{ActiveRecord::Base.sanitize_sql_like(term)}%", LawCommonNames.numacs_for(term),
                                cited_ids
                              )
                              LawSearchService.sorted(literal, effective_params, cited_ids)
                            else
                              canonical_scope.none
                            end
        paginate_legislation_fallback(legislation_scope)
      end
    end

    if search_jurisprudence
      @jurisprudence_results, @jurisprudence_total_count, @juris_pagy, @jurisprudence_error =
        source_results_page(classic_host? ? :all : :jurisprudence, 'juris_page', 'juris_sort')
    end
    if search_opinions
      @opinions_results, @opinions_total_count, @opinions_pagy, @opinions_error =
        source_results_page(:opinions, 'opinions_page', 'opinions_sort')
    end

    # Get parliamentary results if selected
    if search_parliamentary
      @parliamentary_results, @parliamentary_total_count, @parl_pagy, @parliamentary_error =
        source_results_page(:parliamentary, 'parl_page', 'parl_sort')
    end

    unless search_legislation
      @pagy = nil
      @laws = []
    end
    @legislation_inline = prepare_inline_legislation_list
  end

  # FiscoNet tax legislation first, with the same language/scope switches, then the regular legislation. Classic
  # keeps its existing Justel-only result contract. The merged list is an array (.to_a: FiscoNet rows are OpenStructs,
  # the others records); without a tax match the relation stays a relation, for SQL LIMIT/OFFSET pagination.
  def with_tax_legislation(legislation_scope)
    return legislation_scope unless FisconetSearchService.available? && !classic_host?

    fisconet_results = FisconetSearchService.search(search_params.to_h)
    fisconet_results.any? ? fisconet_results + legislation_scope.to_a : legislation_scope
  end

  # The count and the rows of the requested page. The rows are read here, where the caller's statement limit still
  # holds, and not later in the view. Only that limit leaves this method: any other failure to read the rows is left
  # to prepare_inline_legislation_list and the lazy frame, as before.
  def paginate_legislation(results)
    @pagy, @laws = pagy(results, limit: @per_page)
    @laws.load if @laws.respond_to?(:load)
  rescue ActiveRecord::StatementInvalid => e
    raise if @laws.nil? || e.cause.is_a?(SQLite3::InterruptException)
  end

  # The fallback's own count and page, under the same limit as the search it replaces. Its literal title search reads
  # every law of the language, and it ran with no limit of its own, so on a cold cache it could hold its worker longer
  # than the search that had just been stopped (Sol 2026-12-07 07:03:59Z). When the fallback is stopped as well, the
  # page lists no legislation and says that its search did not finish (@legislation_error), where an empty list
  # would read as "none found"; it asks for no frame either, which would only run the same search again.
  def paginate_legislation_fallback(legislation_scope)
    Search::TimeBudget.for_records(Legislation, LEGISLATION_STATEMENT_SECONDS) do
      paginate_legislation(with_tax_legislation(legislation_scope))
    end
  rescue Timeout::Error
    # WW-PRIV-02: the event only, never the search terms.
    Rails.logger.warn('[SEARCH TIMEOUT] the legislation title fallback timed out')
    @legislation_error = :timeout
    @pagy = nil
    @laws = []
  end

  # Sol 2026-11-28 13:23:39Z: a full-page search already holds its first legislation page here, yet the page asked for
  # it again in a second request (the lazy laws_list frame), and on live 1.1.120 and 1.1.121 that request failed on a
  # signed-in first search without ever reaching the application. The page now renders the prepared list itself. Its
  # rows are read here, so that a failure leaves the lazy frame, with its own error state and retry, instead of
  # breaking the page; Classic, the Turbo frame requests and every other format keep their own paths.
  def prepare_inline_legislation_list
    return false unless @pagy && request.format.html? && !classic_host? && !turbo_frame_request? && !legislation_list_request?

    # Loaded where it stands: a relation stays a relation (with its records, so the page reads them once), and the
    # mixed FiscoNet list is an array already.
    @laws.load if @laws.respond_to?(:load)
    true
  rescue StandardError => e
    Rails.logger.warn("[SEARCH] legislation list left to its frame: #{e.class}")
    @laws = nil
    false
  end

  # Delegate to dedicated search services (extracted for testability and consistency
  # with LawSearchService and FisconetSearchService patterns)
  def source_results_page(source, page_key, sort_key)
    page = [params[page_key].to_i, 1].max
    sort = params[sort_key].presence || 'date_desc'
    result = Timeout.timeout(SOURCE_BACKSTOP_SECONDS) do
      if source == :parliamentary
        search_parliamentary_source(page: page, per_page: @per_page, sort: sort)
      else
        search_jurisprudence_source(source: source, page: page, per_page: @per_page, sort: sort)
      end
    end
    Rails.logger.warn("[SEARCH TIMEOUT] #{source} search timed out") if result.error == :timeout
    @search_incomplete = true if result.error
    pager = Pagy::Offset.new(count: result.total_count, page: page, limit: @per_page, page_key: page_key, request: request) if result.total_count&.positive?
    [result.results, result.total_count, pager, result.error]
  rescue Timeout::Error
    @search_incomplete = true
    Rails.logger.warn("[SEARCH TIMEOUT] #{source} search timed out")
    [[], nil, nil, :timeout]
  end

  def search_jurisprudence_source(source:, page:, per_page:, sort:)
    locale = case params[:juris_lang].to_s.downcase
             when 'all' then :all
             when 'fr', '2' then :fr
             when 'nl', '1' then :nl
             when 'de', '3' then :de
             else default_case_law_locale
             end
    JurisprudenceSearchService.search(
      source: source,
      query: params[:title].to_s.strip,
      court: params[:juris_court],
      year: params[:juris_year],
      subject: params[:juris_subject],
      locale: locale,
      fields: juris_search_fields,
      search_mode: params[:juris_search_mode],
      date_from: params[:juris_date_from],
      date_to: params[:juris_date_to],
      page: page,
      per_page: per_page,
      sort: sort,
      time_limit: SOURCE_SEARCH_SECONDS
    )
  end

  # The case-law languages when the reader chose none, as on the dedicated /jurisprudence page (Sol 2026-11-29
  # 04:50:45Z): the French site French, the German site German and French, the English site its content language
  # (content_lang: the parameter, then its cookie, else Dutch), the Dutch site Dutch. An explicit juris_lang stays what
  # it says, de (German only) among them.
  def default_case_law_locale
    case I18n.locale
    when :fr then :fr
    when :de then :de_fr
    when :en then content_lang.to_sym
    else :nl
    end
  end

  def search_parliamentary_source(page: 1, per_page: 20, sort: 'date_desc')
    ParliamentarySearchService.search(
      query: params[:title].to_s.strip,
      parliament: params[:parl_parliament],
      year: params[:parl_year],
      legislature: params[:parl_legislature],
      doc_type: params[:parl_doc_type],
      lang: params[:parl_lang],
      fields: ParliamentarySearchService.selected_fields(params),
      exact: params[:parl_search_mode] == 'exact',
      date_from: params[:parl_date_from],
      date_to: params[:parl_date_to],
      page: page,
      per_page: per_page,
      sort: sort,
      time_limit: SOURCE_SEARCH_SECONDS
    )
  end

  # Returns true when any user-provided search/filter parameter is present.
  # Used to skip expensive queries on the initial full-page render and let the
  # Turbo Frame fetch results instead (with immediate loading feedback).
  def search_query_present?
    permitted = search_params.to_h.symbolize_keys
    # Choosing a text field or match mode does not itself supply search terms.
    filtering = permitted.except(:per_page, :limit, :page, :sort, :commit, :frame,
                                 :languages_present, :types_present, :scope_present, :juris_scope_present,
                                 :juris_fields_present, :juris_fields, :juris_search_mode,
                                 :parl_fields_present, :parl_fields, :parl_search_mode)
    filtering.values.any?(&:present?)
  end

  def jurisprudence_query_present?
    [
      params[:title],
      params[:juris_court],
      params[:juris_year],
      params[:juris_lang],
      params[:juris_subject],
      params[:juris_date_from],
      params[:juris_date_to]
    ].any?(&:present?)
  end

  def parliamentary_query_present?
    [
      params[:title],
      params[:parl_parliament],
      params[:parl_year],
      params[:parl_legislature],
      params[:parl_doc_type],
      params[:parl_lang],
      params[:parl_date_from],
      params[:parl_date_to]
    ].any?(&:present?)
  end

  # --- Boolean helpers -------------------------------------------------------

  # Bookmarks made before opinions had a separate checkbox inherit their case-law choice.
  def opinions_source_enabled?
    params.fetch(:source_opinions, params[:source_jurisprudence]) != '0'
  end

  def juris_search_fields
    JurisprudenceSearchService.selected_fields(params)
  end

  def selected_in_group?(params_hash, marker, fields)
    return true if params_hash[marker].blank? && fields.none? { |key| params_hash.key?(key) }

    fields.any? { |key| params_hash[key] == '1' }
  end
end
