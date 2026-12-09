# frozen_string_literal: true

require 'digest'
require 'json'

# == Laws Controller
#
# Handles legislation-related requests including listing and showing laws.
# This controller provides the main functionality for browsing and searching
# through the legal documents in the application.
#
# @example Basic usage
#   # In routes.rb:
#   resources :laws, only: [:index, :show]
#
# @see ApplicationController
# @see Legislation
class LawsController < ApplicationController
  RSS_SOURCES = %w[legislation jurisprudence opinions parliamentary].freeze

  include LawsFiltering
  include LawsExportActions
  include LawsCompareActions

  # A search slower than this many seconds is logged (WW-PRIV-02: without its
  # terms).
  class_attribute :slow_search_seconds, default: 15

  helper RssHelper

  # The related-sources panel is the one cached output built from
  # legislation.jurisprudence_refs. The weekly linkage job that rewrites that
  # column invalidates it by this prefix (Linkage::JurisprudenceCacheInvalidation)
  # instead of clearing the whole store, so the prefix is part of that contract.
  # v2 (WW-LINK-03) keys the site language too: the panel's words follow the
  # domain, not the legal text's language_id. The weekly job still removes what
  # is left under the old prefix (RELATED_SOURCES_LEGACY_PREFIXES).
  # v3 adds law-scoped case-law navigation. Old v2 fragments still linked to
  # the generic search and cannot be reused after this change.
  RELATED_SOURCES_CACHE_PREFIX = 'related-sources-v3'
  RELATED_SOURCES_LEGACY_PREFIXES = %w[related-sources-v2 related-sources-v1].freeze

  RELATED_JURISPRUDENCE_PREVIEW_SIZE = 10
  RELATED_JURISPRUDENCE_PAGE_SIZES = [10, 25, 50].freeze
  RELATED_JURISPRUDENCE_DEFAULT_PAGE_SIZE = 25

  # The newest cases of one language for the RSS feed: walks idx_date from the
  # newest decision and stops at the limit. A plain `language_id = ?` makes
  # SQLite choose idx_lang, fetch every case of the language (176,706 Dutch
  # rows, full texts inline) and sort them: a cold feed took 25 to 212 s and
  # nginx answered 504 (open-items.md #36). The unary + keeps idx_lang out and
  # also drops the column's integer affinity, so bind an Integer: the string
  # '1' matches nothing.
  def self.rss_cases_sql(source)
    # The same applies to the opinion key: two prefix-index scans followed by
    # a sort would read every candidate before returning the newest ten.
    opinion = Search::OpinionClassification.sql('+cases.case_number')
    predicate = source == :opinions ? opinion : "NOT (#{opinion})"
    "SELECT id, case_number, court, decision_date FROM cases WHERE +language_id = ? AND #{predicate} " \
      'ORDER BY decision_date DESC, id DESC LIMIT ?'
  end

  # Persistent class-level SQLite connections for related sources.
  # Opening multi-GB databases on every request has ~500ms overhead.
  # These persist across requests within the same Puma worker process.
  class << self
    # The one definition of the related-sources cache key; see the prefix above.
    def related_sources_cache_key(numac, type, language_id, locale, route_numac: numac)
      key = "#{RELATED_SOURCES_CACHE_PREFIX}/#{numac}/#{type}/#{language_id}/#{locale}"
      # A Fisconet page can look up the same Justel relation while its links
      # still need to return to the Fisconet law, not the other cached page.
      route_numac == numac ? key : "#{key}/#{route_numac}"
    end

    # The one definition of the exdec-mapping cache key. lib/tasks/exdec_cache.rake
    # warms and clears through this too; a second copy of the shape is how a key
    # drifts (the rake task carried the old count-keyed shape for a while and
    # warmed nothing the controller could read). render_code_version stands in
    # for the extraction rules: a data cache gets no template digest, and the
    # helper that builds the mapping is in that file set.
    def article_exdec_mapping_cache_key(numac, exdecs, language_id)
      exdec_sig = CacheVersionHelper.text_cache_version(*exdecs.map { |e| "#{e.id}:#{e.exdec_numac}" })
      ['article_exdec_mapping', CacheVersionHelper.render_code_version, numac, language_id,
       exdec_sig, CacheVersionHelper.laws_db_version].join('/')
    end

    # The RSS feed's only reader. b4ec63ab6 (WW-LINK, 2026-10-08) moved the law
    # page's panel to ParliamentaryRelations and deleted this with it; the feed's
    # rescue turned the NoMethodError into a warning and an empty list, so the
    # feed carried no parliamentary items until 1.1.3.
    def parliamentary_db(path)
      @_parliamentary_db = nil unless @_parliamentary_db_path == path
      @_parliamentary_db_path = path
      @_parliamentary_db ||= begin
        db = SQLite3::Database.new(path)
        db.busy_timeout = 5000
        db
      end
    rescue SQLite3::Exception => e
      @_parliamentary_db = nil
      raise e
    end

    def jurisprudence_db(path)
      @_jurisprudence_db = nil unless @_jurisprudence_db_path == path
      @_jurisprudence_db_path = path
      @_jurisprudence_db ||= begin
        db = SQLite3::Database.new(path)
        db.busy_timeout = 5000
        db
      end
    rescue SQLite3::Exception => e
      @_jurisprudence_db = nil
      raise e
    end
  end

  # Callbacks
  # Always canonicalize to a URL that includes language_id (host-based default when missing)
  before_action :ensure_language_param, only: %i[show articles article_exdecs related_sources export_word export_typst export_odt]
  before_action :set_law, only: %i[show articles article_exdecs related_sources export_word export_typst export_odt]
  before_action :set_law_for_compare, only: %i[compare export_word_compare]
  before_action :set_per_page, only: [:index]
  before_action :set_language_id, only: %i[show articles article_exdecs related_sources export_word export_typst export_odt]

  # Classic (no-JS) pages and the plain-text format render no CSRF meta tags or
  # forms, so the lazy session middleware emits no per-visitor cookie. They are
  # safe to cache publicly - browsers revisit instantly and a CDN cache rule
  # can absorb bot floods at the edge. Skipped automatically when a
  # before_action halts (e.g. the geo challenge), since after_action callbacks
  # only run for completed chains.
  after_action :set_classic_cache_headers, only: %i[index show]
  # The activation can change while a request is rendering. SQLite's deferred
  # read transaction keeps the eligibility check and the legal text on one snapshot.
  around_action :with_logies_snapshot,
                only: %i[show articles compare export_word export_word_compare export_odt export_odt_compare export_typst export_typst_compare],
                if: -> { params[:numac] == LogiesAnnex6::NUMAC }
  before_action :set_history_pilot, only: %i[show articles]
  before_action :set_reviewed_article_links, only: %i[show articles]
  after_action :close_history_pilot, only: %i[show articles]
  # A dated link (?as_of=) that no archive view serves gets a notice, never the current wording silently.
  before_action :set_unsupported_as_of, only: :show

  # GET /laws
  # GET /laws.json
  # GET /laws.turbo_stream
  #
  # Displays a paginated list of laws with optional filtering and sorting.
  # Supports both HTML and JSON formats, as well as Turbo Stream responses.
  #
  # @example Basic usage
  #   GET /laws
  #   GET /laws?page=2&per_page=25
  #
  # @example With search parameters
  #   GET /laws?title=constitution&sort=title_asc
  #
  # @example With type filters
  #   GET /laws?constitution=1&law=1
  #
  # @example With language filters
  #   GET /laws?lang_nl=1&lang_fr=0
  #
  # @return [void]
  # @note The view uses the 'laws/index' template for HTML and 'laws/_list' partial for Turbo Stream
  # @raise [ArgumentError] if pagination parameters are invalid
  def index
    # The list has no JSON form, as a page or inside a frame. A client that asks for JSON first is told so here,
    # before any search runs for it: the frame answers hold HTML only, and a JSON request to them raised for a
    # missing template, as the page itself did until 75767d592 (Sol 2026-12-07 07:03:59Z).
    return head :not_acceptable if request.format.json?

    @title = t(:page_title_home)

    # Map ?q= quick search parameter to the proper :title filter param.
    # Without this, ?q= triggers a turbo frame load of ALL laws (unfiltered).
    if params[:q].present? && params[:title].blank?
      params[:title] = params[:q]
      # Apply locale-based language defaults for quick search
      unless params[:lang_nl].present? || params[:lang_fr].present? || params[:lang_de].present?
        case I18n.locale
        when :fr
          params[:lang_nl] = '0'
          params[:lang_fr] = '1'
          params[:lang_de] = '0'
        when :de
          # the German texts and, beside them, the French ones the German
          # site falls back to
          params[:lang_nl] = '0'
          params[:lang_fr] = '1'
          params[:lang_de] = '1'
        else
          params[:lang_nl] = '1'
          params[:lang_fr] = '0'
          params[:lang_de] = '0'
        end
      end
      # Default search scope: title + tags
      params[:search_in_title] = '1' unless params[:search_in_title].present?
      params[:search_in_tags] = '1' unless params[:search_in_tags].present?
    end

    # Classic (inbox 2026-10-08 10:49, B.4): a request that names no language
    # searches the site's default languages, the boxes its form shows
    # checked; it used to search every language under the default boxes.
    apply_classic_language_defaults if classic_host?

    # Validate and search
    @validation_failed = false
    perform_validation if filters_submitted?
    # Classify searches from the permitted filter contract, not arbitrary
    # query-string metadata.
    @search_requested = search_query_present? || filters_submitted?

    search_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    run_search_if_needed
    search_duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - search_start

    # WW-PRIV-02: the event, its timing and a bounded page, never the search
    # terms (legal searches are personal data; filter_parameters cannot reach a
    # hand-built line). Production tags every line with the request id.
    if search_duration > slow_search_seconds
      Rails.logger.warn("[SLOW PAGINATION] #{search_duration.round(2)}s - page=#{params[:page].to_s.to_i.clamp(0, 1_000_000)} " \
                        "per_page=#{@per_page} host=#{request.host}")
    end

    respond_to_request
  end

  # GET /bookmarks
  #
  # Displays the bookmarks page. Bookmarks are stored client-side in localStorage,
  # so this action only renders the view template with no server-side data loading.
  #
  # @return [void]
  def bookmarks
    @title = t('bookmarks.title')
  end

  # GET /laws/:numac
  # GET /laws/:numac.json
  #
  # Displays detailed information about a specific law identified by its Numac ID.
  # Also loads related content, updated laws, executive decisions, and articles.
  #
  # @example
  #   GET /laws/123456789
  #   GET /laws/123456789.json
  #
  # @return [void]
  # @note The view uses the 'laws/show' template
  # @raise [ActiveRecord::RecordNotFound] if the law is not found
  def show
    return redirect_to @closed_history_location if @closed_history_location

    if request.headers['Turbo-Frame'] == 'history-art-n6' && annex_frame_unavailable?
      return render_annex_unavailable('history-art-n6')
    end
    # A step in one covered article's history answers with that article's frame alone (render_history_frame).
    return render_history_frame if history_frame_request?

    @title = @law.present? ? helpers.print_multiline(@law.title, skip_paragraphs: true) : t(:details).capitalize

    # SEO: Set canonical URL explicitly to include language_id.
    # Without this, the layout's fallback (request URL minus query params) would strip
    # language_id, making Google see NL and FR versions as duplicates of the same URL.
    @canonical_url = "https://#{request.host}/laws/#{params[:numac]}?language_id=#{@language_id}"

    # Load related data in a single query where possible
    # Skip for FisconetPlus articles - they use an OpenStruct, not ActiveRecord
    return if @is_fisconet

    load_related_data
    load_language_versions if german_site?
    load_german_edition unless german_site?
  end

  # GET /laws/:numac/articles
  #
  # Renders only the articles section for lazy-loading via Turbo Frames.
  # Returns the existing partial with the same locals used by 'show'.
  # Also builds mapping of articles to executive decisions that reference them.
  #
  # @return [void]
  def articles
    return render_annex_unavailable('law_articles') if annex_frame_unavailable?

    if history_snapshot_requested?
      set_view_preferences
      response.headers['Cache-Control'] = 'no-store'
      return render :history_snapshot, layout: false
    end

    load_articles_data
    set_view_preferences

    # HTTP caching: browser/proxy cache for 1 hour, ETag for 304 Not Modified.
    # The ETag carries the article digest, not the article count: a repair or a
    # consolidation that rewrites text without changing the number of rows must
    # produce a new body, or browsers holding the old one revalidate to 304 and
    # keep it. Same reason the fragment key below is content-keyed.
    # The pilot's Versions controls are local and per request: never cached.
    if @history_pilot || [ReviewedArticleEdition::VCRO, LogiesAnnex6::NUMAC].include?(params[:numac])
      response.headers['Cache-Control'] = 'no-store'
      return render(:articles, layout: false)
    end

    expires_in 1.hour, public: true
    return unless stale?(etag: ['law_articles_v3', CacheVersionHelper.render_code_version, params[:numac], @language_id, @articles_digest,
                                @exdec_count.to_i, CacheVersionHelper.laws_links_version,
                                # a German page's links to the codes' German texts (open items 57 and 62)
                                (CacheVersionHelper.german_rows_version if @language_id.to_i == HasLanguage::GERMAN_LANGUAGE_ID),
                                # the abolished / no-articles branch renders these from the law row
                                CacheVersionHelper.text_cache_version(@law&.justel, @law&.is_abolished, @law&.repeal_info)])

    render :articles, layout: false
  end

  # GET /laws/:numac/related_sources
  #
  # Lazy-loaded endpoint for related parliamentary docs and jurisprudence.
  # Called via AJAX when the user clicks "Load" buttons in the show page.
  # Supports ?type=parliamentary or ?type=jurisprudence for independent loading.
  # These queries open 8.5GB + 1.8GB SQLite databases, so we avoid loading them
  # eagerly on every page view.
  #
  # @return [HTML] Rendered partial
  def related_sources
    # For Fisconet laws, use numac_real to look up Justel-linked sources
    lookup_numac = @is_fisconet && @law.numac_real.present? ? @law.numac_real : params[:numac]

    # Bound params[:type] to the known set BEFORE it enters the cache key;
    # otherwise ?type=<random> is an always-miss key that runs the expensive
    # else-branch every time and grows the file_store cache unbounded (cache-bust DoS).
    type = %w[parliamentary jurisprudence].include?(params[:type]) ? params[:type] : 'all'

    # Cache related sources HTML for 1 hour. The weekly linkage job removes
    # these entries by prefix after it has rewritten jurisprudence_refs.
    # Full pages are deliberately not cached per arbitrary page parameters.
    # They slice one precomputed law payload, never scan the case corpus, and
    # bypassing the preview cache also prevents a cached first ten from being
    # mistaken for the full result. The preview ignores paging parameters.
    if params[:view] == 'page'
      html = render_related_sources(type, lookup_numac, nil, paginated: true)
      return render_related_sources_page(type, html)
    end

    cache_key = self.class.related_sources_cache_key(lookup_numac, type, @language_id, I18n.locale,
                                                     route_numac: @law.numac)

    html = Rails.cache.read(cache_key) || render_related_sources(type, lookup_numac, cache_key)
    render html: html.html_safe, layout: false
  end

  def render_related_sources(type, lookup_numac, cache_key, paginated: false)
    # WW-LINK-01: one relation decides what is presented as preparatory works
    # (ParliamentaryRelations); a store that could not be read is reported as
    # unavailable, never as an empty list.
    parliamentary = ParliamentaryRelations::Resolver.new(lookup_numac).call unless type == 'jurisprudence'
    jurisprudence = load_related_jurisprudence(lookup_numac, paginated: paginated) unless type == 'parliamentary'

    html = render_to_string partial: 'related_sources_content',
                            locals: { law: @law, type: type, lookup_numac: lookup_numac,
                                      parliamentary: parliamentary, jurisprudence: jurisprudence },
                            layout: false

    # The next visitor retries a store that could not be read; an hour of
    # cached "unavailable" would outlive the failure.
    if cache_key && !parliamentary&.unavailable? && jurisprudence&.dig(:status) != :unavailable
      Rails.cache.write(cache_key, html, expires_in: 1.hour)
    end
    html
  end

  def render_related_sources_page(type, panel_html)
    @noindex = true
    @related_sources_heading = type == 'all' ? t('related_sources.heading') : t("related_sources.#{type}.heading")
    @title = "#{@related_sources_heading}: #{@law.title.to_s.truncate(80)}"
    render :related_sources_page, locals: { panel_html: panel_html }
  end

  # GET /laws/:numac/article_exdecs
  #
  # Returns article-exdec mapping as JSON for client-side injection.
  # Used to load exdec references without re-rendering all articles.
  #
  # @return [JSON] Mapping data and rendered HTML for each article's exdecs
  def article_exdecs
    # set_language_id must be called before load_exdecs_for_articles
    # (it uses @language_id internally)
    set_view_preferences
    @show_exdecs = true # Force show exdecs for this endpoint

    # load_exdecs_for_articles already builds @executive_legislations_cache
    @exdecs = load_exdecs_for_articles

    # Build the mapping with caching for performance
    begin
      @article_exdec_mapping = build_cached_article_exdec_mapping(params[:numac], @exdecs, @language_id)

      # For each article that has exdecs, render its exdec section as HTML
      exdec_html = {}
      @article_exdec_mapping.each do |article_id, related_exdecs|
        exdec_html[article_id] = render_to_string(
          partial: 'laws/article_exdec_section',
          locals: {
            article_id: article_id,
            related_exdecs: related_exdecs,
            executive_legislations_cache: @executive_legislations_cache,
            language_id: @language_id
          },
          layout: false,
          formats: [:html]
        )
      end

      render json: {
        success: true,
        count: @article_exdec_mapping.size,
        exdec_html: exdec_html
      }
    rescue StandardError => e
      Rails.logger.error("Failed to build article-exdec mapping for #{SecurityLog.clean(params[:numac])}: #{e.message}")
      Rails.logger.error(e.backtrace.first(10).join("\n"))
      render json: { success: false, error: 'Internal server error' }, status: :internal_server_error
    end
  end

  # export_word, export_word_compare, compare are provided by LawsExportActions and LawsCompareActions concerns

  def load_articles_data
    @content = Content.includes(:legislation).find_by(language_id: @language_id, legislation_numac: params[:numac])
    # Materialize with .to_a to prevent re-querying on each iteration in the view
    # (the view iterates articles 3+ times: references check, doc number prefetch, main render loop)
    @articles = Article.where(language_id: @language_id, content_numac: params[:numac]).in_document_order.to_a
    # Open item 59: an article Justel's consolidation left behind gets its reviewed wording (in memory only) before
    # the digest below, so the cached page changes with it.
    @reviewed_wordings = ReviewedWording.apply!(@articles, params[:numac], @language_id)
    # Content signal for the fragment cache and the ETag, computed once here
    # because the rows are in memory anyway (see CacheVersionHelper).
    @articles_digest = CacheVersionHelper.rows_cache_version(@articles)

    # Never load exdecs by default - always require explicit user action via AJAX
    # This keeps the interface clean and avoids heavy processing on page load
    force_load = params[:show_article_exdecs] == 'true'

    if force_load
      # User explicitly requested exdecs via old-style Turbo Frame reload
      # (Kept for backwards compatibility, but AJAX endpoint is preferred)
      @exdecs = load_exdecs_for_articles
      begin
        Rails.logger.debug { "Force-loading article-exdec mapping for #{SecurityLog.clean(params[:numac])} via Turbo Frame" }
        @article_exdec_mapping = build_cached_article_exdec_mapping(params[:numac], @exdecs, @language_id)

        Rails.logger.debug { "Article-exdec mapping loaded with #{@article_exdec_mapping.size} referenced articles" } if @article_exdec_mapping.present?
      rescue StandardError => e
        # Log error but don't break the page
        Rails.logger.error("Failed to build article-exdec mapping for #{SecurityLog.clean(params[:numac])}: #{e.message}")
        Rails.logger.error(e.backtrace.first(5).join("\n"))
        @article_exdec_mapping = {}
        @article_exdecs_disabled = true
        @article_exdecs_error = true
      end
    else
      # Default: Skip the heavy exdec query + executive_legislations_cache entirely.
      # Only fetch a lightweight count so the UI indicator knows whether to show "Toch laden".
      @exdec_count = Exdec.where(language_id: @language_id, content_numac: params[:numac]).count
      @exdecs = []
      @article_exdec_mapping = {}
      @article_exdecs_disabled = true
      @executive_legislations_cache = {}
      Rails.logger.debug { "Article-exdec mapping disabled by default for #{SecurityLog.clean(params[:numac])} (#{@exdec_count} exdecs, skipped loading)" }
    end
  end

  def load_exdecs_for_articles
    exdecs = Exdec.where(language_id: @language_id, content_numac: params[:numac])
                  .order(:id)
                  .to_a

    # Build cache for executive legislations
    @executive_legislations_cache = build_executive_legislations_cache(exdecs)

    exdecs
  end

  # Build a cache of executive legislations to prevent N+1 queries
  def build_executive_legislations_cache(exdecs)
    exdec_numacs = exdecs.map(&:exdec_numac).compact.uniq
    return {} if exdec_numacs.empty?

    Legislation
      .where(numac: exdec_numacs, language_id: @language_id)
      .index_by(&:numac)
  end

  def set_view_preferences
    @show_colors = params[:show_colors] != 'false'
    @show_exdecs = params[:show_exdecs] != 'false'
  end

  # Build article-exdec mapping with Rails caching for performance
  # Cache expires after 7 days. The key is content-keyed, not count-keyed:
  #   - exdec_sig: the parent's exdec rows (loaded already), so a re-import that
  #     swaps one exdec for another at the same count is seen;
  #   - render_code_version: the extraction rules, which a data cache does not
  #     get a template digest for;
  #   - laws_db_version: the exdec laws' own articles are what the mapping is
  #     built FROM and are not loaded here, so the corpus stamp stands in for
  #     them. It moves at checkpoint after each corpus write, so the mapping is
  #     rebuilt at most once per write burst per law, on the next explicit load.
  def build_cached_article_exdec_mapping(numac, exdecs, language_id)
    cache_key = self.class.article_exdec_mapping_cache_key(numac, exdecs, language_id)

    start_fetch = Time.current
    mapping = Rails.cache.fetch(cache_key, expires_in: 7.days) do
      start_build = Time.current
      result = helpers.build_article_exdec_mapping(numac, exdecs, language_id)
      build_duration = Time.current - start_build

      Rails.logger.info("[EXDEC CACHE MISS] Built mapping for #{numac} in #{build_duration.round(2)}s (#{result.size} articles, #{exdecs.size} exdecs)")
      result
    end

    fetch_duration = Time.current - start_fetch
    if fetch_duration < 0.1
      Rails.logger.info("[EXDEC CACHE HIT] Retrieved mapping for #{numac} in #{(fetch_duration * 1000).round(0)}ms (#{mapping.size} articles)")
    end

    mapping
  end

  # compare is provided by LawsCompareActions concern

  # Ensures the URL includes a language_id. If missing, 301-redirect to the same
  # route with the default language for the current host/locale (nl for WetWijzer,
  # fr for Lisloi, and on GesetzGuide de when the law has a German text, else
  # fr). This provides canonical URLs like /laws/:numac?language_id=1|2|3.
  # Uses 301 (permanent) so Google drops the bare URL from its index.
  # For Turbo Frame requests (like articles endpoint), sets default instead of redirecting.
  def ensure_language_param
    # language_id=3 names the German text. Every spelling the record lookup
    # would read as 3 ("03", "3abc", "3.0") counts: ActiveRecord casts the
    # parameter to an integer, so only an exact '3' check would let such a
    # link reach the German row uncanonicalized.
    if ActiveModel::Type::Integer.new.cast(params[:language_id]) == HasLanguage::GERMAN_LANGUAGE_ID
      canonicalize_german_language_param
      return
    end

    # A repeated or nested parameter (language_id[]=3, language_id[x]=3) is
    # no language id: the cast above gives nil for it, and the record lookup
    # reads an array as an IN list, which matched the German row. It is
    # treated as a missing parameter. set_law also looks the law up among the
    # languages this site serves only, so no other spelling can reach
    # language 3 on the Dutch and French sites either.
    return if params[:language_id].is_a?(String) && params[:language_id].present?

    use_language(current_language_id(numac: params[:numac]))
  end

  # The German site serves the German text of a law that has one (phase B of
  # docs/ops/german-corpus-plan-2026-09-27.md), under the exact spelling '3'.
  # Everything else asking for language 3 goes to the French text, as it did
  # before phase B: every request on the Dutch and French sites (their pages
  # stay as they were), and on the German site a law without a German text,
  # which is shown in French and labelled as French.
  def canonicalize_german_language_param
    german = german_site? && german_text_for?(params[:numac])
    return if german && params[:language_id] == HasLanguage::GERMAN_LANGUAGE_ID.to_s

    use_language(german ? HasLanguage::GERMAN_LANGUAGE_ID : 2)
  end

  # A frame or a lazily loaded part takes the language in place; a page is
  # redirected to its canonical URL.
  def use_language(lang_id)
    if turbo_frame_request? || action_name.in?(%w[articles related_sources])
      params[:language_id] = lang_id
    else
      redirect_to_canonical_with_language(lang_id)
    end
  end

  # See the after_action declaration for the safety argument.
  def set_classic_cache_headers
    return if classic_flash_private_response?
    return unless request.get? && response.successful?
    return unless classic_host? || request.format.text?

    return no_store if action_name == 'show' && [ReviewedArticleEdition::VCRO, LogiesAnnex6::NUMAC].include?(params[:numac])

    expires_in(action_name == 'show' ? 6.hours : 30.minutes, public: true)
  end

  def set_reviewed_article_links
    scope = ReviewedArticleEdition.reviewed_articles(params[:numac], @language_id)
    @reviewed_article_holds = ReviewedArticleEdition.held_titles(params[:numac], @language_id) if scope || params[:numac] == LogiesAnnex6::NUMAC
    @reviewed_article_links = scope&.order(:article_title)&.pluck(:article_title, :variant_title, :variant_id)
                                   &.to_h { |title, variant, id| [title, [variant, id]] }
  end

  def redirect_to_canonical_with_language(lang_id)
    qp = request.query_parameters.merge(language_id: lang_id)
    # Carry the format only when the request named one explicitly
    # (/laws/x.json). request.format.symbol is :html even for a bare request,
    # and passing it made every canonical redirect append '.html' - the
    # opposite of canonical.
    target = url_for(
      only_path: true,
      controller: controller_name,
      action: action_name,
      numac: params[:numac],
      **qp,
      format: params[:format]
    )
    redirect_to(target, allow_other_host: false, status: :moved_permanently)
  end

  # Sets the @law instance variable based on the Numac parameter
  # Handles both Justel laws and FisconetPlus legislation
  # @return [void]
  # @raise [ActiveRecord::RecordNotFound] if the law is not found
  def set_law
    numac = params[:numac]

    if FisconetSearchService.fisconet_numac?(numac)
      set_fisconet_law(numac)
    else
      # language_id is guaranteed by ensure_language_param; the German rows
      # (language 3) are served on the German site only
      @law = served_legislation.find_by!(numac: numac, language_id: params[:language_id])
    end
  rescue ActiveRecord::RecordNotFound
    # Handle case when law is not found - return 404 instead of redirect
    respond_to do |format|
      format.html { render file: Rails.root.join('public', '404.html'), status: :not_found, layout: false }
      format.json { head :not_found }
    end
  end

  # Loads a Fisconet legislation with all its articles and metadata
  def set_fisconet_law(numac)
    legislation_id = FisconetSearchService.legislation_id_from_numac(numac)
    lang_id = ActiveModel::Type::Integer.new.cast(params[:language_id]) # nil for a repeated or nested parameter
    lang_id = 1 unless [1, 2].include?(lang_id)

    info = FisconetSearchService.legislation_info(legislation_id)
    raise ActiveRecord::RecordNotFound unless info

    @is_fisconet = true
    @fisconet_info = info
    raw_articles = FisconetSearchService.all_articles(legislation_id: legislation_id, language_id: lang_id)

    @fisconet_articles = raw_articles.select { |art| FisconetSearchService.listed_on_page?(art) }

    doc_type = info[:document_type].presence # nil when the row stores none: never a default, never a known code's metadata
    code = info[:base_code].presence || doc_type
    # The title is the stored source title in the requested language, else the validated catalogue title of the code
    # in that language (FisconetCodeRegistry), else, for a code the registry does not know, the stored title of the
    # other language marked with its language, else explicitly unavailable (the identifier then names the document for
    # the window title, the copy reference and the exports); the identifier is the attested abbreviation, else the
    # stored code, else the row's own numac; the legal form and the subject stay nil when the registry does not know
    # the code (the owner's report of 2026-10-26, via Sol 12:44:51 UTC; Sol 15:14:44 UTC, corrections 2 and 3).
    requested_title = lang_id == 2 ? info[:title_fr] : info[:title_nl]
    other_title = lang_id == 2 ? info[:title_nl] : info[:title_fr]
    registry_title = FisconetCodeRegistry.title(doc_type, lang_id, base_code: code)
    short_name = lang_id == 2 && doc_type == 'WIB 92' ? 'CIR 92' : doc_type
    identifier = FisconetCodeRegistry.abbreviation(doc_type, lang_id, base_code: code) || short_name.presence || numac
    title_lang = nil
    if requested_title.present?
      title_source = 'stored'
      title = requested_title
    elsif registry_title.present?
      title_source = 'registry'
      title = registry_title
    elsif other_title.present?
      title_lang = lang_id == 2 ? 'nl' : 'fr'
      title_source = "stored-#{title_lang}"
      title = other_title
    else
      title_source = 'none'
      title = identifier
    end

    # The walk corpus carries neither date, so these are usually nil. Parsing
    # the empty string raised "invalid date" and logged it as "Query failed"
    # twice per tax-code page view (74 times a day) for what is simply an
    # absent value.
    pub_date = FisconetSearchService.parse_date_safe(info[:publication_date])
    eff_date = FisconetSearchService.parse_date_safe(info[:effective_date])

    @law = OpenStruct.new(
      numac: numac,
      language_id: lang_id,
      title: title,
      title_source: title_source,
      title_lang: title_lang,
      document_type: short_name,
      code: code,
      identifier: identifier,
      legal_form: FisconetCodeRegistry.legal_form(doc_type, lang_id, base_code: code),
      date: pub_date,
      effective_date: eff_date,
      last_modified: info[:last_modified],
      is_abolished: !info[:is_in_force],
      is_fisconet: true,
      source_url: info[:source_url],
      category: FisconetCodeRegistry.subject(doc_type, lang_id, base_code: code),
      is_in_force: info[:is_in_force],
      is_consolidated: info[:is_consolidated],
      numac_real: info[:numac_real],
      article_count: info[:article_count]
    )
  end

  # Sets the @law instance variable for compare action (doesn't require language_id)
  # Finds the Dutch or French version of the law by numac (never a German row:
  # the compare pages set NL against FR)
  # @return [void]
  def set_law_for_compare
    @law = Legislation.in_site_languages.find_by(numac: params[:numac])
    return if @law

    render file: Rails.root.join('public', '404.html'), status: :not_found, layout: false
  end

  # The German site's version list of a law page, like the case-law page's:
  # every language the NUMAC is served in there, German first. With it, the
  # provenance notice of a German text (docs/ops/german-corpus-plan-2026-09-27.md
  # section 5), which is also the page's meta description. The Dutch and
  # French sites keep their single NL/FR switch.
  def load_language_versions
    order = [HasLanguage::GERMAN_LANGUAGE_ID, 2, 1]
    @language_versions = served_legislation.where(numac: @law.numac).distinct.pluck(:language_id)
                                           .sort_by { |id| order.index(id) || order.size }
    @german_notice = helpers.german_text_notice(@law, @content)
    @meta_description = @german_notice[:label] if @german_notice
    @german_only_page = !@language_versions.intersect?(HasLanguage::SITE_LANGUAGE_IDS)
  end

  # Sets the @language_id instance variable based on the resolved law
  # @return [void]
  HISTORY_KEY = %r{\AArt\.[0-9A-Za-z/_. -]{1,60}\z}
  HISTORY_VERSION = /\A(?:\d{3}|current|\d{4}-\d{2}-\d{2})\z/
  HISTORY_DAY = /\A\d{4}-\d{2}-\d{2}\z/
  HISTORY_FOCUS = %r{\A(Art\.[0-9A-Za-z/_. -]{1,60}):(open|close|older|newer|law|compare|item)\z}

  def with_logies_snapshot(&)
    no_store
    Article.transaction(joinable: false, &)
  end

  # A dated page and its Turbo frame are independent HTTP requests. Never put
  # the ordinary corpus wording below an archive date after activation changed.
  def annex_frame_unavailable?
    return false unless params[:numac] == LogiesAnnex6::NUMAC && !classic_host? && request.format.html?
    return false unless [1, 2].include?(@language_id.to_i)

    day = params[:as_of].to_s
    dated = day.match?(HISTORY_DAY) && valid_history_day?(day)
    selected = history_hash(params[:art_version])[LogiesAnnex6::KEY]
    requested = dated || selected || history_hash(params[:art_compare]).key?(LogiesAnnex6::KEY) ||
                params[:history_focus].to_s.start_with?('Art.N6:')
    return params[:annex_history_frame] == true || requested.present? unless @history_pilot
    return false unless @reviewed_article_holds&.include?(LogiesAnnex6::KEY)
    return false if %w[2017-04-01 2023-01-01].include?(selected) || (dated && day <= LogiesAnnex6::REPLACEMENT_START && selected.blank?)

    dated || selected.present? || request.headers['Turbo-Frame'] == 'history-art-n6'
  end

  def render_annex_unavailable(frame)
    render partial: 'laws/annex_history_unavailable', locals: { frame: frame }
  end

  # as_of picks the archived snapshot; art_version picks the individual wording and art_compare compares it with today's text.
  def set_history_pilot
    @history_versions = {}
    @history_compare = []
    # Check the supported language and corpus activation before opening the archive.
    language = ArticleHistoryPilot.reader_language(params[:numac], @language_id)
    return unless language

    held_language = language if params[:numac] == LogiesAnnex6::NUMAC && LogiesAnnex6.held?(@language_id)
    pilot = ArticleHistoryPilot.new(withhold_annex_current: held_language)
    return pilot.close unless pilot.covers?(params[:numac].to_s, language)

    @history_pilot = pilot
    @history_language = language
    @history_as_of = params[:as_of].to_s if params[:as_of].to_s.match?(HISTORY_DAY) && valid_history_day?(params[:as_of])
    # A variant's key differs by language (Art.42_WAALS_GEWEST / Art.42_REGION_WALLONNE): read either as this page's.
    to_page = ->(key) { HistoryPilotHelper.history_key_for(key, @history_language) }
    @history_versions = history_hash(params[:art_version]).select { |key, value| key.match?(HISTORY_KEY) && value.to_s.match?(HISTORY_VERSION) }
                                                          .transform_keys(&to_page)
    @history_compare = history_hash(params[:art_compare]).keys.grep(HISTORY_KEY).map(&to_page)
    # history_focus=Art.19:older keeps that article's Versions control open with the focus on the step just taken.
    focus = params[:history_focus].to_s.match(HISTORY_FOCUS)
    @history_focus = [to_page.call(focus[1]), focus[2]] if focus
    reset_closed_article if @history_focus&.last == 'close'
  end

  def reset_closed_article
    key = @history_focus.first
    version = @history_versions.delete(key)
    comparison = @history_compare.delete(key)
    return unless (version || comparison) && action_name == 'show' && request.format.html? && !turbo_frame_request?

    # Older saved links kept the closed article's wording and comparison. Preserve the rest of the address.
    query = request.query_parameters.deep_dup
    %w[art_version art_compare].each do |field|
      choices = query[field]
      next unless choices.is_a?(Hash)

      choices.delete_if { |name, _| HistoryPilotHelper.history_key_for(name, @history_language) == key }
      query.delete(field) if choices.empty?
    end
    @closed_history_location = "#{request.path}?#{query.to_query}"
  end

  def close_history_pilot
    @history_pilot&.close
  end

  # Only an archive date renders the archive view; a moved or compared article on the current law keeps the live
  # articles as the base (laws/_articles).
  def history_snapshot_requested?
    @history_pilot.present? && @history_as_of.present?
  end

  # A step in one covered article's history, from that article's frame (laws/_history_frame; the owner, via Sol
  # 2026-11-20 17:10:56Z): the frame id names the article's anchor and history_focus its key. Never on the classic
  # host, whose pages are cached publicly for hours (set_classic_cache_headers): a fragment must not be cached there.
  HISTORY_FRAME = /\Ahistory-([a-z0-9_-]{1,100})\z/

  def history_frame_request?
    @history_pilot.present? && @history_focus.present? && !classic_host? && request.format.html? &&
      request.headers['Turbo-Frame'].to_s.match?(HISTORY_FRAME)
  end

  # That article's frame alone, never the law page or its article list, so the rest of the page, the law-level
  # archive control and the other articles keep their state; the address the frame advances is the law's own.
  def render_history_frame
    response.headers['Cache-Control'] = 'no-store'
    history, live = helpers.history_frame_state(@history_focus.first)
    return head(:not_found) unless history

    render partial: 'laws/history_frame', locals: { history: history, live: live, numac: params[:numac].to_s,
                                                    permalink: request.headers['Turbo-Frame'][HISTORY_FRAME, 1] }
  end

  # Sol 2026-11-20 10:21:43Z: /laws/1967101052?language_id=1&as_of=2014-02-02#art-19 showed the current wording,
  # with a clause from 2017 and no date label. A valid day that no archive view serves (on production every law
  # but Judicial Code Part I in Dutch or French; locally any law the database does not hold) is kept for the
  # notice (laws/_dated_link_notice); the canonical address stays undated.
  def set_unsupported_as_of
    day = params[:as_of].to_s
    return unless day.match?(HISTORY_DAY) && valid_history_day?(day)
    return if history_snapshot_requested?

    @unsupported_as_of = Date.iso8601(day)
  end

  def history_hash(value)
    hash = value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : {}
    hash.first(200).to_h { |key, entry| [key.to_s, entry.to_s] }
  end

  def valid_history_day?(text)
    Date.iso8601(text.to_s)
    true
  rescue Date::Error
    false
  end

  def set_language_id
    # Use the language of the resolved law for all related queries
    @language_id = @law.language_id
  end

  # Loads all data related to the current law
  # @return [void]
  def load_related_data
    # Content record (no need to eager-load :legislation – @law is already set by set_law)
    @content = Content.find_by(language_id: @language_id, legislation_numac: params[:numac])

    # Use scopes for better query organization
    @updated_laws = load_updated_laws
    @exdecs = load_executive_decisions

    # Articles: loaded lazily via Turbo Frame normally, eagerly in classic
    # mode and for the plain-text (curl) format
    if classic_host? || request.format.text?
      @articles = load_articles
      # Open item 59: the reviewed wordings and their notices, as on the law page (#load_articles_data).
      @reviewed_wordings = ReviewedWording.apply!(@articles, params[:numac], @language_id)
    else
      @articles = []
      # Lightweight COUNT for estimated load time in the skeleton UI
      @article_count = Article.where(language_id: @language_id, content_numac: params[:numac]).count
      @estimated_load_seconds = estimate_article_load_time(@article_count)
    end

    # Parliamentary docs and jurisprudence are loaded on-demand via button click
    @related_parliamentary = []
    @related_jurisprudence = []
  end

  # Loads updated laws for the current law
  # @return [ActiveRecord::Relation] Collection of updated laws
  def load_updated_laws
    UpdatedLaw
      .includes(:updating_legislation)
      .where(language_id: @language_id, content_numac: params[:numac])
      .order(:id)
  end

  # Loads executive decisions for the current law
  # @return [Array] Collection of executive decisions
  def load_executive_decisions
    exdecs = Exdec
             .includes(:executive_legislation)
             .where(language_id: @language_id, content_numac: params[:numac])
             .order(:id)
             .to_a

    # Build cache for executive legislations (prevents N+1 queries in _exdecs partial)
    @executive_legislations_cache = build_executive_legislations_cache(exdecs)

    exdecs
  end

  # Loads articles for the current law
  # @return [Array] Collection of articles (materialized for multiple iterations in TOC/view)
  def load_articles
    Article
      .where(language_id: @language_id, content_numac: params[:numac])
      .in_document_order
      .to_a
  end

  # Estimates article turbo-frame load time based on article count.
  # Empirical: 599 articles ≈ 6s on Hetzner ARM64 (≈0.01s/article + 1s base overhead).
  # Returns nil for small laws where loading is near-instant.
  # @param count [Integer] number of articles
  # @return [Integer, nil] estimated seconds, or nil if <2s
  def estimate_article_load_time(count)
    return nil if count < 100

    estimated = (1 + (count * 0.01)).round
    estimated < 2 ? nil : [estimated, 120].min
  end

  # Loads related jurisprudence for the current law (cases that reference this law)
  # Uses pre-computed jurisprudence_refs JSON. Request-time scans of the
  # multi-gigabyte jurisprudence database are intentionally forbidden.
  #
  # WW-LINK-02: the weekly rebuild (Linkage::JurisprudenceRefsRebuild) writes
  # {total, cases} for every law the reverse index cites and NULL for the rest,
  # so an absent value means "not in the current index", not "no case exists".
  # @return [Hash] { status:, items:, total_count: } where status is
  #   :linked       cases from the current reverse index
  #   :empty        an explicit empty payload, the one state that may say zero
  #   :not_indexed  no payload for this law
  #   :unavailable  a payload or lookup that could not be read (no count)
  def load_related_jurisprudence(numac = nil, paginated: false)
    numac = numac.presence || params[:numac].to_s
    not_indexed = { status: :not_indexed, items: [], total_count: nil }
    return not_indexed if numac.blank?

    law = Legislation.find_by(numac: numac)
    return not_indexed unless law
    return unavailable_jurisprudence(numac, 'no jurisprudence_refs column') unless law.has_attribute?(:jurisprudence_refs)

    # Never fall back to `LIKE '%NUMAC%'` on the multi-gigabyte jurisprudence
    # database in a web request. That unindexed native SQLite scan repeatedly
    # occupied a Puma worker past its 120-second watchdog. The linkage job owns
    # population of `jurisprudence_refs`.
    if law.jurisprudence_refs.blank?
      Rails.logger.debug("No precomputed jurisprudence_refs for legislation #{numac}")
      return not_indexed
    end

    parsed = JSON.parse(law.jurisprudence_refs)
    # {total, cases} (current) or a flat array (legacy)
    cases_list, total = parsed.is_a?(Hash) ? parsed.values_at('cases', 'total') : [parsed, nil]
    total ||= cases_list.size if cases_list.is_a?(Array)
    unless cases_list.is_a?(Array) && total.is_a?(Integer) && total >= cases_list.size
      return unavailable_jurisprudence(numac, 'malformed jurisprudence_refs')
    end
    return { status: :empty, items: [], total_count: 0 } if cases_list.empty? && total.zero?

    # A law's compact reverse-index metadata is the only data materialized.
    # Stable date/ECLI ordering makes successive pages deterministic even for
    # an old payload whose stored order differs. No full case text is loaded.
    available = cases_list.filter_map do |r|
      next unless r.is_a?(Hash) && r['ecli'].is_a?(String) && r['ecli'].present?

      { id: nil, case_number: r['ecli'], court: r['court'], decision_date: r['date'], subject_matter: nil }
    end.sort_by { |item| [item[:decision_date].to_s, item[:case_number]] }.reverse
    return unavailable_jurisprudence(numac, 'jurisprudence_refs without cases') if available.empty?

    per_page = paginated ? related_jurisprudence_page_size : RELATED_JURISPRUDENCE_PREVIEW_SIZE
    pages = (available.size.to_f / per_page).ceil
    page = paginated ? [related_jurisprudence_page_number, pages].min : 1
    items = available.slice((page - 1) * per_page, per_page)

    { status: :linked, items: items, total_count: total, available_count: available.size,
      incomplete: available.size < total, paginated: paginated, page: page, per_page: per_page, pages: pages }
  rescue JSON::ParserError, ActiveRecord::ActiveRecordError => e
    unavailable_jurisprudence(numac, e.message)
  end

  def unavailable_jurisprudence(numac, reason)
    Rails.logger.warn("[Laws] related jurisprudence of #{numac} unavailable: #{reason}")
    { status: :unavailable, items: [], total_count: nil }
  end

  def related_jurisprudence_page_size
    raw = params[:per_page]
    return RELATED_JURISPRUDENCE_DEFAULT_PAGE_SIZE unless raw.is_a?(String) && raw.match?(/\A\d{1,2}\z/)

    size = raw.to_i
    RELATED_JURISPRUDENCE_PAGE_SIZES.include?(size) ? size : RELATED_JURISPRUDENCE_DEFAULT_PAGE_SIZE
  end

  def related_jurisprudence_page_number
    raw = params[:page]
    return 1 unless raw.is_a?(String) && raw.match?(/\A\d{1,10}\z/)

    [raw.to_i, 1].max
  end

  # Loads recent jurisprudence for the RSS feed
  # @param lang_id [Integer] 1=NL, 2=FR
  # @param limit [Integer] Max items
  # @return [Array<Hash>] Recent court cases
  def load_rss_jurisprudence(lang_id, limit, source: :jurisprudence)
    db_path = ENV.fetch('JURISPRUDENCE_SOURCE_DB') { Rails.root.join('storage', 'jurisprudence.db').to_s }
    return [] unless File.exist?(db_path)

    db = self.class.jurisprudence_db(db_path)
    db_lang_id = Integer(lang_id)
    # The idx_lang probe first: for a language without cases the idx_date
    # walk would read the whole table.
    return [] unless db.get_first_value('SELECT 1 FROM cases WHERE language_id = ? LIMIT 1', [db_lang_id])

    rows = db.execute(self.class.rss_cases_sql(source), [db_lang_id, limit])
    rows.map do |r|
      {
        id: r[0], case_number: r[1], court: r[2], decision_date: r[3],
        source: source
      }
    end
  rescue StandardError => e
    Rails.logger.warn "RSS jurisprudence load failed: #{e.message}"
    []
  end

  # Loads recent parliamentary documents for the RSS feed
  # @param limit [Integer] Max items
  # @return [Array<Hash>] Recent parliamentary documents
  def load_rss_parliamentary(limit)
    db_path = ENV.fetch('CHAMBER_DB') { Rails.root.join('storage', 'chamber.sqlite3').to_s }
    return [] unless File.exist?(db_path)

    db = self.class.parliamentary_db(db_path)
    lang = I18n.locale == :nl ? 'nl' : 'fr'
    rows = db.execute(
      'SELECT id, title, parliament, dossier_number, document_date, document_type FROM documents WHERE language = ? ORDER BY id DESC LIMIT ?',
      [lang, limit]
    )
    rows.map do |r|
      {
        id: r[0], title: r[1], parliament: r[2], dossier_number: r[3],
        document_date: r[4], document_type: r[5], source: :parliamentary
      }
    end
  rescue StandardError => e
    Rails.logger.warn "RSS parliamentary load failed: #{e.message}"
    []
  end

  def legislation_list_request?
    frame = request.headers['Turbo-Frame']
    return false if !classic_host? && frame == 'search_results'

    frame == 'laws_list' || params[:frame].to_s == '1'
  end

  # Handles the response based on the request format
  # @return [void]
  def respond_to_request
    # Also support a fallback query param `frame=1` in case the Turbo-Frame
    # request header is stripped by proxies or not detected in some environments.
    if !classic_host? && request.headers['Turbo-Frame'] == 'search_results'
      # All selected sources share one URL/history snapshot. Never re-render
      # the hero, form or page layout for a result-page/sort navigation.
      render partial: 'laws/search_results', layout: false
    elsif legislation_list_request?
      # Respond with a template that wraps the list in <turbo-frame id="laws_list">
      render :list, layout: false
    else
      respond_to do |format|
        format.html
        format.text # curl-friendly plain text (index.text.erb)
        # The list has no JSON form. This line rendered a template that never existed (d8787e1a8, 2025-08-09), so a
        # client that takes only JSON, such as the scanners that ask "/?author=1&_fields=slug", got a 500 for the
        # missing template (production, 2026-12-06). It is now told that there is none. A request that names JSON
        # first has left at the top of the action; this line answers one that names it after a form the list does
        # not have either.
        format.json { head :not_acceptable }
        format.rss do
          # HTTP caching: let browsers/feed readers/CDNs cache for 1 hour
          expires_in 1.hour, public: true

          lang_id = current_language_id

          # Cache the rendered RSS XML by its presentation and effective query context.
          # Keep public feed URLs derived from the existing feed params; never add
          # arbitrary request query text to the rendered feed or cache identity.
          @rss_feed_params = search_params.to_h.select { |_, v| v == '1' }
          # The header's menu offers one source at a time. Anything else is the whole feed.
          source = RSS_SOURCES.include?(params[:source]) ? params[:source] : nil
          @rss_feed_params = @rss_feed_params.merge('source' => source) if source
          type_ids = LawSearchService.send(:type_ids_from_params, search_params.to_h.with_indifferent_access)
          cache_key = rss_feed_cache_key(lang_id, type_ids)

          cached_xml = Rails.cache.fetch(cache_key, expires_in: 1.hour) do
            # --- Legislation (20 items) ---
            if source.nil? || source == 'legislation'
              rss_scope = Legislation.includes(:type)
                                     .where(language_id: lang_id)
                                     .where.not(date: ['N/A', '', nil])
              rss_scope = rss_scope.where(law_type_id: type_ids) if type_ids.any?
              @laws = rss_scope.order(date: :desc).limit(20)
            else
              @laws = []
            end

            # Public RSS carries case metadata; summaries lack a verified privacy contract.
            @rss_jurisprudence = load_rss_jurisprudence(lang_id, 10) if source.nil? || source == 'jurisprudence'
            @rss_opinions = load_rss_jurisprudence(lang_id, 10, source: :opinions) if source.nil? || source == 'opinions'

            # --- Parliamentary work (15 items) ---
            @rss_parliamentary = load_rss_parliamentary(15) if source.nil? || source == 'parliamentary'

            render_to_string(layout: false, formats: [:rss])
          end

          render plain: cached_xml, content_type: 'application/rss+xml; charset=utf-8'
        end
        format.turbo_stream { redirect_to laws_path(format: :html), status: :see_other }
      end
    end
  end

  # A typed, deterministic identity for the RSS body and its absolute URLs.
  # Legal-content language and interface locale are independent (for example EN/NL).
  def rss_feed_cache_key(lang_id, type_ids)
    context = [
      I18n.locale.to_s,
      lang_id,
      request.base_url.to_s,
      request.script_name.to_s,
      default_url_options.to_h.map { |key, value| [key.to_s, value.to_s] }.sort,
      @rss_feed_params.to_h.map { |key, value| [key.to_s, value.to_s] }.sort,
      type_ids.map(&:to_s).sort
    ]
    # v8 (1.1.15): a feed of one source; a v7 body would serve all three for up to an hour after the deploy.
    # v9 (1.1.16): a feed of one source names it in its title. v10 (1.1.17): its site link ticks that source alone.
    # v11 (1.1.21): a parliamentary item names its type in the feed's language (ParliamentaryHelper#parliamentary_type_label).
    # v12 separates advisory opinions from case law in items and source links.
    "rss_feed/v12/#{Digest::SHA256.hexdigest(JSON.generate(context))}"
  end
  private :rss_feed_cache_key

  # Sets the number of items per page for pagination.
  # Validates and clamps the value between 1 and 500, with a default of 50.
  #
  # @return [void]
  # @note The maximum number of items per page is limited to 500 for performance reasons
  def set_per_page
    # Support both per_page and limit as aliases (e.g., from API-like callers)
    raw = params[:per_page].presence || params[:limit].presence

    # Classic mode: always 100 results/page (50 pages × 100 = 5,000 laws browsable)
    # Modern mode: user-configurable, default 50
    default = classic_host? ? 100 : 50
    @per_page = raw ? raw.to_i : default
    @per_page = default if @per_page <= 0 # Invalid values use default
    @per_page = @per_page.clamp(1, 500)
  end

  # Defines the permitted parameters for searching and filtering laws.
  #
  # @return [ActionController::Parameters] The permitted parameters
  # @note This method is used by the index action to filter and sort laws
  # Whitelists permitted search parameters
  # @return [ActionController::Parameters]
  # Params include: title, sort, pagination (per_page/limit/page), view flags (frame),
  # presence markers (types_present, languages_present, scope_present), commit button,
  # search scope toggles (search_in_title, search_in_tags, search_in_text, prioritize_tags),
  # type filters (constitution, law, decree, ordinance, decision, misc),
  # language filters (lang_nl, lang_fr),
  # advanced filters (date_from, date_to, numac)
  # Detect common crawlers to skip expensive queries for non-human traffic
  BOT_UA_PATTERN = /bot|crawl|spider|googlebot|bingbot|slurp|duckduck|baidu|yandex|sogou|semrush|ahref|mj12bot|dotbot|petalbot|bytespider|gptbot|facebookexternal|twitterbot|linkedinbot|preview/i
  private_constant :BOT_UA_PATTERN

  def bot_request?
    ua = request.user_agent.to_s
    ua.blank? || ua.match?(BOT_UA_PATTERN)
  end

  def search_params
    params.permit(:title, :sort, :sort_origin, :per_page, :limit, :page, :frame,
                  :types_present, :languages_present, :scope_present, :commit,
                  :search_in_title, :search_in_tags, :search_in_text, :prioritize_tags, :search_mode,
                  :constitution, :law, :decree, :ordinance, :decision, :misc,
                  :lang_nl, :lang_fr, :lang_de, :hide_abolished, :hide_empty, :hide_missing_translation, :hide_german_translation,
                  :date_from, :date_to, :numac,
                  :source_legislation, :source_jurisprudence, :source_opinions, :source_parliamentary, :source_fisconet,
                  :juris_court, :juris_year, :juris_lang, :juris_subject, :juris_search_body, :juris_scope_present, :juris_fields_present, :juris_search_mode,
                  :juris_page, :juris_sort, :juris_date_from, :juris_date_to,
                  :opinions_page, :opinions_sort,
                  :parl_parliament, :parl_year, :parl_legislature, :parl_search_body, :parl_fields_present, :parl_search_mode, :parl_doc_type, :parl_lang,
                  :parl_page, :parl_sort, :parl_date_from, :parl_date_to, juris_fields: [], parl_fields: [])
  end
end
