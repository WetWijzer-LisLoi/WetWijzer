# frozen_string_literal: true

require 'securerandom'

module LegalChatbot
  # Thin orchestrator that coordinates the extracted service objects.
  # This module is included in LegalChatbotService to provide a clean
  # `orchestrated_multi_search` method that wires all services together.
  #
  # Architecture:
  #   ask → ask_internal_multi → orchestrated_multi_search
  #         ├── EmbeddingService.generate / generate_hyde
  #         ├── LegislationSearch.search   (FAISS + FTS5 keyword supplement + boosting)
  #         ├── JurisprudenceSearch.search  (FAISS → source DB metadata lookup)
  #         ├── ParliamentarySearch.search  (FAISS → SQLite metadata lookup)
  #         ├── FisconetSearch.search       (FAISS → SQLite metadata lookup)
  #         ├── RegionalSearch.search       (FAISS with inline metadata)
  #         ├── ContextBuilder.build_combined
  #         ├── LlmClient.query
  #         └── SourceFormatter.format_all
  module Orchestrator
    extend ActiveSupport::Concern

    # The fan-out moved to LegalChatbot::SearchFanOut (FBL-061); the alias
    # keeps the constant reachable at its long-standing name.
    PARALLEL_SEARCH_TIMEOUT_SECONDS = SearchFanOut::PARALLEL_SEARCH_TIMEOUT_SECONDS

    # Code-owned retrieval version (RAT-003). BUMP THIS whenever retrieval or
    # ranking behaviour changes - fan-out membership, context policy, reranking,
    # chunk selection, the citation-repair chain - so ratings gathered under
    # different retrieval are not silently averaged together as one
    # configuration. A version label, never a hash of retrieved content.
    # r45 (2026-10-19): the Art. 25 pins for the consent-less and target-first
    # wording and the unilateral-change topic's wider verb group change which
    # sources a question retrieves and which verified fallback it can reach.
    # r46 (2026-10-19 evening): the catalogue QA's missed sources: Art. 25 and
    # 20 for "werkgever eenzijdig contract wijzigen", Art. 11bis, 20 and 25 for
    # an employer's full-time to part-time change, the consumer conformity
    # rules for a bought product that does not work, WER I.8 for the distance
    # contract definition, Judicial Code 591 and 629 for a rental dispute before
    # the justice of the peace (never for a hired movable, and 629 not for an
    # agricultural lease, which its 1° excludes), the three-region indexation for "Indexering
    # huurprijs", a three-region repairs topic, and Civil Code Book 7 kept out
    # of current-law answers until its commencement on 1 September 2027.
    # r47 (2026-10-19 night, 1.0.2): statutory sources reach the model as
    # complete blocks under one allowance (LegalChatbotService
    # STATUTORY_CONTEXT_MAX_CHARS) instead of the depth's per-article cut;
    # Brussels Art. 249 joins the deposit topic and the employment-contract
    # definition pins Arts. 2 and 3. Kept apart from the paid r46 evidence.
    # r48 (2026-10-20): a general or neighbour-noise question gets its labelled
    # governing group (GeneralNoiseScope: Book 3 Art. 3.101/3.102, GAS Art. 2,
    # Art. 591 2° ter and each region's operative rows), specialist noise
    # sources only when their subject is asked, noise counts as a regional
    # subject, and the stale general row of the 1973 Act Art. 10 is never
    # current law for a present-day question.
    # r51 (1.1.132): the flexi-job scope reads LawAnnulment's status; the off-premises chapter of book VI leaves an
    # online purchase; Art. VI.49 joins a distance-withdrawal question.
    # r52 (1.1.133): a question about the judgment or parliamentary document of the page it is asked from reads that
    # document by its reference (ViewedDocument), and a request for its gist reads it alone.
    # r53 (1.1.134): a sentence of the answer saying that the withdrawal right does not depend on how or where the goods
    # were bought goes (WithdrawalChannelScope); retrieval itself is unchanged.
    # r54 (1.1.135): a question about the viewed document alone searches only its source, and the viewed document is
    # read whole up to SourcePassageExcerpt::VIEWED_ROOM, beyond it with its opening and its closing.
    # r55 (1.1.137): a parliamentary document whose stored title the import cut at 200 characters reaches the model and
    # its card with its whole title and its own type, recovered from its cover (ParliamentaryHelper#parliamentary_title_parts).
    # r56 (1.1.138): a question about its own proceedings on a parliamentary document's page reads that document
    # (ViewedDocument#proceedings_asked?), and a question about the votes of the page's document asks for every result
    # it records and no more (ParliamentarySearch#vote_context_note).
    # r57 (1.1.140): a law on the facilities for the elderly reaches the context and the cards only of a question that
    # raises the elderly, such a facility or another facility its title names (SpecialistSubjectScope :elderly_care).
    # r58 (1.1.141): a question about a tenant's rights or duties in general receives one verified private-lease
    # provision per region, Flanders' with the dwelling-quality article of the Codex Wonen
    # (LegislationSearch::REGIONAL_RENTAL_RIGHTS_TARGETS).
    # r59 (1.1.142): rights count as a tenant's only beside a word that can only mean the lease
    # (LegislationSearch::RENTAL_RIGHTS_LEASE_PATTERN: not "location data", a trademark's "propriétaire", "rente"), a
    # studentenkot is student housing, and the regional lane keeps a source solely about social housing from a lease
    # question that raises no social housing (RegionalSearch#ordinary_tenancy_question?).
    # r60 (1.1.143): a regional title naming a social landlord is solely about social housing in both languages, with
    # the former landlords' names, unless it is mixed or about a private-lease subject outside that landlord's homes
    # (RegionalSearch.social_housing_only_title?); a tenant's rights question counts as a lease question for that gate;
    # a question naming a social landlord keeps the social sources; a provision's own opening is read too, so a social
    # annex of an act with a general title leaves an ordinary lease question (RegionalSearch#provision_opening); the
    # page's parliamentary record is read only in its own record language (ParliamentarySearch#viewed_document_for).
    # r61 (1.1.144): an answer's Flemish dwelling-quality claim gets art. 3.1 of the Vlaamse Codex Wonen beside it when
    # the turn retrieved that provision (ProvisionAttribution); retrieval itself is unchanged.
    # r62 (1.1.145): an answer's Flemish statement of the landlord's delivery duty (art. 12 of the Woninghuurdecreet) in
    # an answer that cites art. 3.1 nowhere gets art. 3.1's own requirement after it, in the words of the text supplied
    # that turn (ProvisionStatement); retrieval itself is unchanged.
    # r63: a direct page summary reads the exact displayed record and can return a source excerpt without generation.
    # r64: complete commuting agreements displace unrelated statutory hits for a standalone general question.
    # r65: use the full stock-option provisions for the standalone warrant tax starter.
    # r66: the dismissal welcome question gets the ordinary notice and severance provisions.
    RETRIEVAL_VERSION = 'retrieval_2026_12_12_r66'

    # Content-free configuration key. Different research budgets must not be
    # averaged as one retrieval configuration in generation/rating telemetry.
    # There is deliberately no shared question/answer cache.
    def self.retrieval_version_for(depth)
      normalized = LegalChatbotService.normalize_research_depth(depth)
      normalized ? "#{RETRIEVAL_VERSION}_#{normalized}" : RETRIEVAL_VERSION
    end

    included do
      # The phase this request is currently in, for the progress bar.
      #
      # Orchestration runs in a query thread while the controller writes the
      # SSE stream from the request thread, so the phase is published here and
      # POLLED rather than pushed: no callback has to be threaded through, and
      # a missed read costs a progress update, never the answer. Plain
      # assignment of an immutable value is atomic under MRI, so no lock.
      attr_reader :current_phase, :current_phase_attempt

      def publish_phase(phase, attempt: nil)
        @current_phase = phase
        @current_phase_attempt = attempt
      end

      # RAT-003. Read-only access to the effective generation trace of the LAST
      # provider call, for the analytics write path.
      #
      # Deliberately `@llm_svc&.` and not `llm_svc.`: reading must never
      # CONSTRUCT a client. A request that never reached a provider - cache
      # hit, guard rejection, early error - has no trace, and inventing an
      # empty one would let an untraced answer look traced.
      def generation_trace
        @llm_svc&.generation_trace
      end

      # How many provider generations this answer actually cost. 1 normally,
      # 2 or 3 when the citation guard rejected and regenerated.
      def provider_call_count
        @llm_svc&.provider_call_count
      end

      # The answer's provenance for its metadata record (AnswerMeta): the LAST
      # final-answer generation attempt, the existing citation guard outcome,
      # and what the visible answer is. Read-only like generation_trace: a
      # request that never built a client, or never started a call (cache,
      # early return, admission stop), has no attempt, and none is invented.
      # status: overrides the derived outcome (the controller's timeouts and
      # budget refusals happen outside this result).
      def answer_provenance_for(result, status: nil)
        attempt = answer_attempt_evidence(result)
        guard = result.is_a?(Hash) ? result[:citation_guard_outcome] : nil
        guard = nil unless LegalChatbot::AnswerMeta::GUARDS.include?(guard)
        status ||= answer_outcome_status(result, attempt, guard)
        generated = status == 'generated'
        version = @llm_svc&.generation_trace&.observed_provider_model if generated
        version = nil unless generated && LegalChatbot::AnswerMeta.valid_model_version?(attempt['model'], version)
        german = result.is_a?(Hash) ? result.dig(:german_answer, :status) : nil
        {
          'attempt' => attempt,
          'guard' => guard,
          'outcome' => {
            'status' => status,
            'model' => generated ? attempt['model'] : nil,
            'model_version' => version,
            'category' => LegalChatbot::AnswerMeta.allowed(@profile || 'general', LegalChatbot::AnswerMeta.categories),
            'research_depth' => LegalChatbot::AnswerMeta.allowed(@research_depth, LegalChatbot::AnswerMeta.research_depths),
            'reasoning_effort' => LegalChatbot::AnswerMeta.allowed(@reasoning_effort, LegalChatbot::AnswerMeta::EFFORTS),
            'translation' => LegalChatbot::AnswerMeta.allowed(german, LegalChatbot::AnswerMeta::TRANSLATIONS)
          }
        }
      end

      private

      # What the client's LAST call proves. A call refused before it was
      # written names no model; a reasoning-blocked payload is not valid.
      def answer_attempt_evidence(result)
        client = @llm_svc
        calls = client&.provider_call_count.to_i
        return nil unless calls.positive?

        dispatched = client.provider_dispatch_written?
        received = client.provider_response_received?
        generation = received ? client.last_generation_classification : nil
        if generation == 'valid' && result.is_a?(Hash) && result[:error_code] == ChatbotAnswerSafety::ERROR_CODE
          generation = 'incomplete'
        end
        {
          'model' => dispatched ? client.application_model : nil,
          'dispatched' => dispatched,
          'response' => received ? 'received' : 'none',
          'generation' => generation,
          'calls_started' => calls <= LegalChatbot::AnswerMeta::MAX_CALLS ? calls : nil
        }
      end

      # What the visible answer IS. That is a different axis from what the
      # last call did: a rejected draft followed by a corrective call refused
      # before dispatch still ends in the fallback or refusal the guard chose.
      # Only "generated" also needs the last attempt: dispatched, answered and
      # valid, with the guard's "analysis" (the last attempt is the one whose
      # text survives; a retry that was not accepted restores the first answer
      # only on the fallback path, which is never "analysis").
      def answer_outcome_status(result, attempt, guard)
        return 'error' unless result.is_a?(Hash)
        return 'timeout' if result[:error] == 'timeout'

        code = result[:error_code]
        return 'incomplete' if [LegalChatbot::LlmClient::INCOMPLETE_RESPONSE_ERROR_CODE,
                                ChatbotAnswerSafety::ERROR_CODE].include?(code)

        case guard
        when 'analysis'
          return 'error' if result[:error].present?
          return 'unknown' unless attempt

          valid_last = attempt['dispatched'] == true && attempt['response'] == 'received' && attempt['generation'] == 'valid'
          valid_last ? 'generated' : 'unknown'
        # The same guard outcome covers two visible answers: a substantive
        # answer derived from the verified sources, or only their list
        # (citation_guard_source_list_only).
        when 'verified_sources_fallback'
          result[:citation_guard_source_list_only] ? 'sources_only' : 'verified_recovery'
        when 'refusal' then 'withheld'
        else
          return 'error' if result[:error].present?

          attempt && attempt['dispatched'] == true ? 'unknown' : 'no_model_answer'
        end
      end

      public

      # The browser question's paid-AI dispatch receipt (owner policy
      # 2026-10-18). Passed explicitly to every client this service builds,
      # including ones already built, never through a thread-local.
      def provider_work_receipt=(receipt)
        @provider_work_receipt = receipt
        @embedding_svc&.provider_work_receipt = receipt
        @llm_svc&.provider_work_receipt = receipt
      end

      # Lazy-initialized service instances (thread-safe via instance vars)

      private

      def embedding_svc
        @embedding_svc ||= LegalChatbot::EmbeddingService.new(
          language: @language,
          mistral_api_key_env: @mistral_api_key_env
        ).tap { |service| service.provider_work_receipt = @provider_work_receipt }
      end

      def llm_svc
        @llm_svc ||= LegalChatbot::LlmClient.new(
          model_override: @model_override,
          language: @language,
          concise: @concise,
          international_mode: @international_input_language == true,
          case_context: @case_context,
          reasoning_effort: @reasoning_effort,
          research_depth: @research_depth,
          profile: @profile || 'general',
          embedding_service: embedding_svc,
          mistral_api_key_env: @mistral_api_key_env,
          selected_law_numac: @selected_law_numac
        ).tap do |client|
          client.provider_work_receipt = @provider_work_receipt
          client.provider_work_kind = 'generation'
        end
      end

      def context_builder_svc
        @context_builder_svc ||= LegalChatbot::ContextBuilder.new(language: @language)
      end

      def source_formatter_svc
        @source_formatter_svc ||= LegalChatbot::SourceFormatter.new(language: @language)
      end

      def reference_sheets_svc
        @reference_sheets_svc ||= LegalChatbot::ReferenceSheets.new(
          language: @language,
          embedding_service: embedding_svc
        )
      end

      def eu_search_svc
        @eu_search_svc ||= LegalChatbot::EuSearch.new(language: @language, depth: @research_depth, history: -> { @turn_history || followup_history('') })
      end

      def legislation_search_svc
        @legislation_search_svc ||= LegalChatbot::LegislationSearch.new(
          language: @language,
          embedding_service: embedding_svc,
          context_numacs: @context_numacs,
          followup_numacs: -> { @history_numacs if @contextual_followup },
          profile: @profile || 'general',
          selected_law_numac: @selected_law_numac
        )
      end

      # The German pointer lane (gesetzguide only; GERMAN_LANE_MODE). Reads
      # its mode when built, so one ask sees one mode.
      def german_article_search_svc
        @german_article_search_svc ||= LegalChatbot::GermanArticleSearch.new
      end

      # The controller decides the host (SiteBrand, never a parameter) and the
      # environment decides the mode; both must say yes. False everywhere but
      # on gesetzguide browser requests with the lane switched on.
      def german_lane?
        @german_lane == true && german_article_search_svc.active?
      end

      def jurisprudence_search_svc
        @jurisprudence_search_svc ||= LegalChatbot::JurisprudenceSearch.new(
          language: @language,
          embedding_service: embedding_svc
        )
      end

      def parliamentary_search_svc
        @parliamentary_search_svc ||= LegalChatbot::ParliamentarySearch.new(
          language: @language,
          embedding_service: embedding_svc
        )
      end

      def fisconet_search_svc
        @fisconet_search_svc ||= LegalChatbot::FisconetSearch.new(
          language: @language,
          embedding_service: embedding_svc
        )
      end

      def regional_search_svc
        @regional_search_svc ||= LegalChatbot::RegionalSearch.new(
          language: @language,
          embedding_service: embedding_svc,
          context_numacs: @context_numacs,
          selected_law_numac: @selected_law_numac
        )
      end
    end

    # Orchestrated multi-source search using service objects.
    # Called from ask_internal_multi as the clean path.
    #
    # Returns the same hash format as ask_internal_multi:
    #   { answer:, sources:, suggestions:, language:, response_time: }
    def orchestrated_multi_search(question, sources: [:legislation])
      current_law = @law_context&.dig(:current_page)
      if current_law && ViewedLawSummary.request?(question, context: current_law)
        return viewed_law_summary(current_law)
      end

      @turn_history = history = followup_history(question)
      @viewed_document_candidate = nil
      # Keep the existing legal-form clarification for its specialised guards and fallbacks.
      # General follow-ups add topic context to retrieval only. The model receives the typed
      # question and the conversation as separate messages, including on a corrective retry.
      typed_question = question
      question = expand_formation_deed_followup(question, history)
      retrieval_question = question == typed_question ? expand_followup_question(question, history) : question
      @contextual_followup = retrieval_question != typed_question
      start_time = Time.current
      phase_start = Time.current

      # Family benefits are community-specific. The regional corpus currently
      # has no German-speaking Community source, so fail closed before generic
      # semantic neighbours can substitute another Belgian regime.
      return no_answer_response(retrieval_status: 'unsupported_corpus') if unsupported_regional_corpus_question?(retrieval_question)

      # An article asked for by number that the named law does not contain gets that plain fact, not a withheld answer
      # with unrelated links (ExplicitArticleAnswers).
      missing_article = missing_explicit_article_response(question)
      return missing_article if missing_article

      # Sol 2026-11-30 04:01:06Z: the document of the page the reader asks from (ViewedDocument). A question that points
      # at it gets that document, read by its reference inside its own source, or the reason it cannot be read: no other
      # source is read in its place, and that answer sends nothing to a provider. A question about the document alone,
      # its gist or what it says or decided, is answered from the document's own source alone (Sol 2026-12-01
      # 06:43:18Z); a comparison, another law or decision, or the reader's own situation keeps the other sources.
      viewed = viewed_document_asked(retrieval_question, typed_question)
      # A turn the page's document answers gets no general suggestions (generate_follow_up_suggestions; Sol 2026-12-01
      # 16:38:05Z and 19:49:15Z: legal advice, proceedings and pro deo under a report and a judgment).
      @viewed_document_turn = viewed.present?
      if viewed
        reason = viewed.unavailable_reason(sources, question: typed_question)
        read_started = Process.clock_gettime(Process::CLOCK_MONOTONIC) if @include_quality_evidence
        row = viewed_document_row(viewed) unless reason
        read_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - read_started) * 1000).round if read_started
        reason ||= :missing unless row
        return viewed_document_response(viewed, reason) if reason

        if viewed.direct_summary?(typed_question)
          summary = viewed_document_summary(viewed, row, typed_question, read_ms)
          return summary if summary
        end

        @viewed_document_candidate = { source: viewed.source, row: row }
        sources = [viewed.source] if viewed.document_only?(typed_question)
      end
      # "Contest a decision, how many days?" naming no decision, authority or field: ask what decides the period
      # (which decision, and when and how it was notified) instead of listing unrelated regimes.
      if !viewed && GenericDeadlineClarification.question?(retrieval_question)
        return clarification_response(GenericDeadlineClarification.message(@language))
      end
      if !viewed && !@contextual_followup && @selected_law_numac.blank? && @case_context.blank? && @law_context.blank? &&
         unresolved_followup?(typed_question)
        return clarification_response(LanguageDetection::FOLLOWUP_CLARIFICATION.fetch(@language, LanguageDetection::FOLLOWUP_CLARIFICATION['nl']))
      end

      # Generate embeddings via service
      question_embedding = embedding_svc.generate(retrieval_question)
      t_embed = ((Time.current - phase_start) * 1000).round
      phase_start = Time.current

      # Keep the existing HyDE path for an actually supported medium/high
      # effort; quick, free-reasoning and fixed-mode requests stay on the raw
      # embedding. Deeper research adds local lexical passes, not extra paid
      # generated-query calls beyond this existing medium/high path.
      hyde_embedding = if @reasoning_effort == 'low'
                         question_embedding # Skip HyDE - saves ~3s LLM call + embed
                       else
                         embedding_svc.generate_hyde(retrieval_question) || question_embedding
                       end
      t_hyde = ((Time.current - phase_start) * 1000).round
      phase_start = Time.current

      # Parallel multi-source search via extracted service objects. The
      # degradation record is cleared HERE, not only in the fan-out: one
      # service instance can serve more than one ask, and four suites besides
      # the notice's own replace execute_parallel_searches by name at 14 call
      # sites (chatbot_answer_safety 1, legal_chatbot_incomplete_response 1,
      # legal_chatbot_quote_repair 2, legal_chatbot_quality_guardrails 10), so
      # a replaced fan-out must never inherit the previous ask's degraded
      # sources.
      @last_retrieval_degradation = nil
      all_results = execute_parallel_searches(sources, retrieval_question, question_embedding, hyde_embedding)
      retrieval_searches = @last_retrieval_searches || ChatbotQualityEvidence.empty_retrieval_searches
      degraded_sources = @last_retrieval_degradation || {}
      t_search = ((Time.current - phase_start) * 1000).round
      phase_start = Time.current
      # Logged here rather than next to [Perf], so the record survives the
      # no-results return and a later provider failure.
      log_retrieval_degradation(sources, degraded_sources, retrieval_searches, t_search) if degraded_sources.any?

      leg_articles = all_results[:legislation] || []
      jur_cases = JurisprudenceEligibility.eligible_cases(all_results[:jurisprudence])
      # Decisions the question names that the case-law index does not hold (JurisprudenceSearch#missing_references):
      # the context says so, so no other decision is read as if it were the one asked for.
      missing_cases = sources.include?(:jurisprudence) ? Array(jurisprudence_search_svc.try(:missing_references)) : []
      parl_docs = all_results[:parliamentary] || []
      tax_articles = all_results[:fisconet] || []
      regional_docs = all_results[:regional] || []

      # EU units share the user's selected legislation/jurisprudence job and
      # telemetry keys, but never pass through Belgian NUMAC/title filters.
      # This exact evidence pool is carried into context, guards, source cards
      # and corrective generations; EU-only retrieval is a valid result.
      eu_docs = (leg_articles + jur_cases).select { |row| row[:source] == LegalChatbot::EuCorpus::SOURCE }
      leg_articles = leg_articles.reject { |row| row[:source] == LegalChatbot::EuCorpus::SOURCE }
      jur_cases = jur_cases.reject { |row| row[:source] == LegalChatbot::EuCorpus::SOURCE }
      # Sol 2026-11-22 23:31:33Z: EU rows found by word overlap alone reached the cards of questions that never raise
      # their act's subject: the AI Act and GDPR arts. 8 and 83 under "Zijn algemene voorwaarden altijd bindend?" (the
      # Dutch title of GDPR art. 83 begins "Algemene voorwaarden"), the e-commerce directive under "Elektronisch
      # voorschrift?". The narrow-subject rule judges them as it judges Belgian rows; an act the question names and the
      # rows an EU topic plan or website overview chose (EuSearch marks them eu_targeted) stay.
      # Sol 2026-11-23 05:02:05Z: an article whose own subject is narrower than its act's (e-commerce art. 7, GDPR arts.
      # 8 and 83) stays only when the question raises that subject too (EuArticleSubjectScope).
      eu_docs = eu_docs.select do |row|
        row[:eu_targeted] || (LegalChatbot::SpecialistSubjectScope.source_relevant?(row, retrieval_question, viewing: true) &&
                              LegalChatbot::EuArticleSubjectScope.source_relevant?(row, retrieval_question))
      end

      # Apply quality filters to legislation. Hybrid FAISS/FTS retrieval now
      # happens inside LegislationSearch#search, so this remains safe even
      # when FAISS had no hits and FTS supplied the fallback results.
      leg_articles = apply_legislation_quality_filters(leg_articles, retrieval_question)
      # Regional search uses a different result shape but must obey the same
      # narrowly scoped subject relevance gate. Otherwise unrelated disaster
      # compensation/social-integration rows still reach a consumer repair
      # answer even after the Belgian legislation candidates were filtered.
      regional_docs = regional_docs.select do |document|
        LegalChatbot::LegislationSearch.contextual_source_relevant?(
          { numac: document[:numac], law_title: document[:title], article_title: document.dig(:metadata, 'article_number'),
            source: document[:source] }, retrieval_question, selected_law: @selected_law_numac
        )
      end
      # An article asked for by number and retrieved is the answer's subject (ExplicitArticleAnswers): the context,
      # the guards and the source cards keep it alone, without unrelated statutory hits from any lane.
      if (focused = explicit_article_focus_sources(question, leg_articles))
        leg_articles = focused
        tax_articles = []
        regional_docs = []
      elsif sources.include?(:legislation) && @selected_law_numac.blank? && (aid_sources = ProDeoAnswer.focus(question, leg_articles))
        # The general second-line aid definition belongs to the Judicial Code. Specialised court fee rules
        # (e.g. the Unified Patent Court agreement) supplied neither the definition nor the means test.
        leg_articles = aid_sources
        tax_articles = []
        regional_docs = []
        eu_docs = eu_docs.select { |row| row[:source_kind] == 'jurisprudence' }
      end
      t_filter = ((Time.current - phase_start) * 1000).round
      phase_start = Time.current

      # Bound evidence volume separately from reasoning effort. Azure's high
      # reasoning mode otherwise received ~19K input tokens and exhausted a
      # 16K completion envelope entirely on hidden reasoning. The best-ranked
      # legacy five-statute policy and the new monotonic, bounded depth
      # profiles retain diversity while leaving room for a visible answer.
      context_policy = research_context_policy(question: question, articles: leg_articles)
      max_article_chars = context_policy.fetch(:max_article_chars)
      if context_policy[:bounded]
        leg_articles = retain_final_hybrid_quota(
          leg_articles, limit: context_policy.fetch(:legislation),
                        lexical_quota: context_policy.fetch(:lexical_quota, 2), diversify_injected: true
        )
        jur_cases = jur_cases.take(context_policy.fetch(:jurisprudence))
        parl_docs = parl_docs.take(context_policy.fetch(:parliamentary))
        # Tax codes live ONLY in fisconet (BTW/WIB92 are empty in the main
        # laws DB); one snippet is rarely enough to answer a tax question
        # under the database-only prompt rule, so keep 3 even on the low tier.
        # NOT .take: FisconetSearch emits the regional variants of one article as an
        # indivisible group, and a bare take(3) splits it, which is exactly the partial
        # regional set that grouping exists to prevent. Same failure as the regional_docs
        # note below, reached by a different route.
        tax_articles = LegalChatbot::FisconetSearch.take_preserving_regional_groups(
          tax_articles, context_policy.fetch(:fisconet)
        )
        # Generic regionalised questions are deliberately stratified across
        # Flanders, Wallonia, and Brussels by RegionalSearch. Keeping only the
        # first result here silently undid that safety contract and made the
        # low tier answer from an arbitrary single region.
        regional_docs = regional_docs.take(context_policy.fetch(:regional))
      end
      # A decision the question names stands alone (JurisprudenceSearch#named_cases) and takes the room of the case
      # rows it leaves unused, so the considerations the question names reach the model whole (Sol 2026-11-23
      # 03:45:46Z: B.7 of judgment 41/2009 is 3,914 characters; two case rows at the low tier, 5,000).
      case_chars = named_case_chars(jur_cases, context_policy, max_article_chars)

      # The regional index contains a small overlap with the primary Belgian
      # legislation index. Keeping both copies of the very same provision
      # spends context and produces two source cards without adding evidence.
      # This must run after the final primary quota: a candidate that was
      # evicted from that quota cannot justify removing its regional copy.
      # RegionalSearch has already made its region-coverage selection before
      # this point, so that gate still sees every available region.
      #
      # This is intentionally a strict identity check. A matching NUMAC and
      # normalized article number alone are not enough: Dutch and French
      # versions are independently useful evidence, and an incomplete legacy
      # sidecar must fail open rather than silently lose a regional source.
      regional_docs = without_primary_legislation_duplicates(regional_docs, leg_articles)

      # EU legislation is not part of the Belgian NUMAC corpus. Admit only
      # deterministic, topic-gated source records sealed by LegalFactProvider;
      # these flow through the same context, quote, link, and citation guards
      # as retrieved legislation.
      authoritative_docs = if sources.include?(:legislation)
                             reference_sheets_svc.select_authoritative_sources(retrieval_question)
                           else
                             []
                           end
      # Keep the same scope in the model context, validation, repairs and cards.
      if (provisions = standalone_provisions(retrieval_question, sources)).present?
        # Only a complete set displaces ordinary legislative hits. Keep
        # Fisconet and the other requested lanes.
        authoritative_docs += provisions
        leg_articles = []
      elsif (commuting_numacs = commuting_agreement_scope(retrieval_question, authoritative_docs))
        # The commuting starter also retrieved interpreters' fees and regional grants.
        leg_articles = leg_articles.select { |row| commuting_numacs.include?(retrieved_source_numac(row)) }
        tax_articles = []
        regional_docs = []
        eu_docs = eu_docs.select { |row| row[:source_kind] == 'jurisprudence' }
      end
      authoritative_docs += eu_docs

      # A processor question may only proceed when the sealed, locale-specific
      # EUR-Lex source set is complete. Never let unrelated Belgian retrieval
      # turn a missing official translation into an apparently grounded answer.
      unless required_official_sources_available?(retrieval_question, authoritative_docs)
        return authoritative_source_unavailable_response
      end

      # The general GDPR retention rule is EU law. These Belgian 2018 rows
      # concern specialised regimes (including police and intelligence), not
      # the recruiter's/general controller's universal retention policy.
      # Keep domestic retrieval intact for questions about those regimes.
      # The same holds for an ordinary data breach (Sol 2026-11-18 21:35:34Z):
      # 2018040581 Arts. 61 and 62 are Title 2, which Art. 27 limits to the
      # authorities competent for criminal matters; GDPR Arts. 33 and 34 apply.
      # #1582 (Sol 2026-11-22 17:38:10Z, 1.1.91 live): every topic sealed from the GDPR forbids these rows as its
      # citation (TopicCitations, forbidden_internal_numacs). Asked what a controller is, the model read six of them,
      # based its answer on them, and the reader got the citation guard's refusal; it no longer reads them, unless the
      # reader asks about that act too (Sol 19:11:40Z), which retention and breach questions never allowed.
      if LegalFactProvider.gdpr_retention_question?(question) || LegalFactProvider.gdpr_breach_question?(question) ||
         (LegalFactProvider.official_source_question?(question) && !LegalFactProvider.belgian_privacy_act_asked?(question))
        leg_articles = leg_articles.reject { |article| domestic_gdpr_retention_substitute?(article, question) }
      end
      # #1591 (Sol 2026-11-23 09:24:52Z, live 1.1.94): "Wat is een privacyverklaring?" led with art. 37 of the same act, a
      # rule for the authorities competent for criminal matters, ahead of GDPR arts. 13, 14 and 12. A privacy notice is
      # those GDPR articles: the act stays only in a part whose context the question raises (DataProtectionPartScope), or
      # when the reader asks about the act itself.
      if EuTopicIntent.plan(question)&.fetch(:topic, nil) == :privacy_notice && !LegalFactProvider.belgian_privacy_act_asked?(question)
        leg_articles = leg_articles.reject do |article|
          domestic_gdpr_retention_substitute?(article, question) && !DataProtectionPartScope.raised_part?(article, question)
        end
      end

      if leg_articles.empty? && jur_cases.empty? && parl_docs.empty? && tax_articles.empty? && regional_docs.empty? && authoritative_docs.empty?
        result = no_answer_response
        if @include_quality_evidence
          result[:quality_evidence] = ChatbotQualityEvidence.skipped(
            retrieval_searches: retrieval_searches
          )
        end
        # "I found no provision" after a search that did not complete is the
        # 2026-09-20 answer in its purest form; it must not stand alone. The
        # notice LEADS on this path instead of trailing: no_governing_rule_message
        # (prompts.rb) opens with "in de Belgische geconsolideerde wetgeving die
        # ik heb doorzocht", which asserts a completed search, so the qualifier
        # has to be read before the claim it qualifies. Rewording that message
        # is an owner decision on a file outside this change. Nothing else is
        # at risk here: no_answer_response returns sources: [], so this path
        # stores no NUMACs.
        return apply_retrieval_notice!(result, degraded_sources, lead: true)
      end

      # Statutory sources reach the model complete or not at all (r47). An
      # optional source that does not fit is left out of the context, the
      # guards and the source cards alike. A required governing provision that
      # cannot be shown whole stops the ask here, before any generation, with
      # the existing limited-evidence response: a clipped rule or a warning
      # beside an answer is not evidence.
      # The verified-data block the model client prepends is statutory
      # evidence under the same allowance: measured once, exactly as every
      # generation of this ask emits it (LlmClient#reference_facts_block).
      facts_chars = if llm_svc.respond_to?(:prepare_reference_facts)
                      llm_svc.prepare_reference_facts(question, authoritative_docs).length
                    elsif llm_svc.respond_to?(:reference_facts_block)
                      llm_svc.reference_facts_block(question).to_s.length
                    else
                      0
                    end
      admission = admit_statutory_sources(leg_articles, tax_articles, regional_docs,
                                          authoritative_docs: authoritative_docs, facts_chars: facts_chars)
      stop = statutory_admission_stop(admission, [jur_cases, parl_docs], degraded_sources, retrieval_searches)
      return stop if stop

      leg_articles = admission[:articles]
      tax_articles = admission[:tax_articles]
      regional_docs = admission[:regional_docs]
      authoritative_docs = admission[:authoritative_docs]

      # Build combined context via service
      context = build_combined_context_from_db(
        leg_articles,
        jur_cases,
        parl_docs,
        tax_articles,
        regional_docs,
        max_article_chars: max_article_chars,
        case_chars: case_chars,
        missing_cases: missing_cases,
        authoritative_docs: authoritative_docs,
        question: question
      )
      context = ensure_utf8(context)
      t_context = ((Time.current - phase_start) * 1000).round

      # Release DB connection before LLM call (15-25s)
      ActiveRecord::Base.connection_pool.release_connection

      phase_start = Time.current
      # Query LLM via service
      publish_phase(:generating)
      answer = llm_svc.query(typed_question, context, source_type: :all, conversation_messages: history)
      answer = ensure_utf8(answer)
      ChatbotAnswerSafety.validate_visible_answer!(answer)
      t_llm = ((Time.current - phase_start) * 1000).round

      total_ms = ((Time.current - start_time) * 1000).round

      # Performance instrumentation - grep for [Perf] to diagnose latency
      Rails.logger.info("[Perf] Pipeline: embed=#{t_embed}ms hyde=#{t_hyde}ms search=#{t_search}ms filter=#{t_filter}ms context=#{t_context}ms llm=#{t_llm}ms total=#{total_ms}ms | sources=#{sources.join(',')} effort=#{@reasoning_effort} depth=#{@research_depth || 'legacy'} model=#{@model_override || 'default'} results=L#{leg_articles.size}/J#{jur_cases.size}/P#{parl_docs.size}/T#{tax_articles.size}/R#{regional_docs.size}")

      # Per-answer guard telemetry, reset explicitly: one service instance can
      # serve more than one ask (ask_with_sources, retries).
      @citation_guard_outcome = nil
      @citation_guard_rejection = nil
      @citation_guard_retries = 0
      citation_guard_source_list_only = false
      statutory_sources = leg_articles + tax_articles + regional_docs + authoritative_docs
      guard_sources = {
        statutory_sources: statutory_sources,
        leg_articles: leg_articles, tax_articles: tax_articles,
        jur_cases: jur_cases, parl_docs: parl_docs,
        regional_docs: regional_docs, authoritative_docs: authoritative_docs
      }
      # QUOTE-ATTRIBUTION REPAIR, before the guards run at all. A quote
      # attributed to an article of a retrieved law that retrieval did not
      # return cannot verify, so QuoteGuard replaces it with "geen exact
      # citaat beschikbaar" - visible twice in one owner-reported answer
      # (31 July, "Moet contract schriftelijk zijn?"). Deepening the evidence
      # first costs one indexed lookup and no provider call, and cannot rescue
      # a false quote: the words must still occur verbatim in the fetched text.
      quote_repairs = scope_repair_sources_for_question(repair_quote_sources(answer, leg_articles), retrieval_question)
      quote_repairs = ProDeoAnswer.focus(question, quote_repairs) if aid_sources
      if quote_repairs.any?
        leg_articles += quote_repairs
        # A repair can introduce the primary copy of a provision that was not
        # in the initial bounded pool. Keep the final source cards and any
        # regenerated context to one copy of that exact evidence.
        regional_docs = without_primary_legislation_duplicates(regional_docs, leg_articles)
        # Admission again (r47), failing closed: an addition that no longer
        # fits is left out of the context and the guards alike, and a required
        # source that cannot be shown whole ends the ask before any further
        # provider call.
        admission = admit_statutory_sources(leg_articles, tax_articles, regional_docs,
                                            authoritative_docs: authoritative_docs, facts_chars: facts_chars)
        stop = statutory_admission_stop(admission, [jur_cases, parl_docs], degraded_sources, retrieval_searches)
        return stop if stop

        leg_articles, tax_articles, regional_docs, authoritative_docs =
          admission.values_at(:articles, :tax_articles, :regional_docs, :authoritative_docs)
        statutory_sources = leg_articles + tax_articles + regional_docs + authoritative_docs
        guard_sources = guard_sources.merge(
          statutory_sources: statutory_sources, leg_articles: leg_articles, tax_articles: tax_articles,
          regional_docs: regional_docs, authoritative_docs: authoritative_docs
        )
        context = ensure_utf8(
          build_combined_context_from_db(
            leg_articles, jur_cases, parl_docs, tax_articles, regional_docs,
            max_article_chars: max_article_chars, case_chars: case_chars, missing_cases: missing_cases,
            authoritative_docs: authoritative_docs, question: question
          )
        )
        Rails.logger.info("[QuoteRepair] added #{quote_repairs.length} quote-attributed article(s)")
      end

      publish_phase(:verifying)
      clean_answer = apply_answer_guard_chain(answer, question, guard_sources)

      # Corrective regeneration, up to CITATION_GUARD_MAX_RETRIES attempts.
      # Most CitationGuard blocks are the model citing an article outside (or
      # unlinkable to) the retrieved set; without a retry every such block
      # degrades the answer to a source-list fallback (~29% of asks on
      # 2026-07-28). A retry that names the rejected references converts most.
      #
      # The second attempt is justified by measurement, not optimism: on
      # 2026-07-30 all 53 answers the guard had withheld in the stratified-275
      # spot check were re-asked, and 27 (51%) produced a verified analysis on
      # a plain re-ask of the same release and corpus. Half of these rejections
      # are stochastic, so one extra attempt recovers roughly half of what one
      # attempt leaves behind. Still strictly bounded: the guard remains the
      # authority, never a target to iterate against, and each attempt costs a
      # provider call, so this stays a small constant.
      # CITATION REPAIR, before any re-prompting. Measured on the 2026-07-29
      # sample: of 89 rejected citations, 77 (87%) were articles that exist in
      # a law the same search had already returned, and 24 of the 26 withheld
      # answers had at least one. Re-prompting cannot fix that - the model
      # named a real article the evidence simply lacked. So look the cited
      # articles up in the retrieved laws, add what exists to the evidence,
      # and regenerate against the deepened context.
      #
      # This can only ever deepen evidence within laws the search justified;
      # a citation pointing outside them resolves to nothing and stays
      # rejected. The regenerated answer goes through the identical guard
      # chain, so nothing is trusted that was not verified.
      unless citation_guard_passed?
        repaired = scope_repair_sources_for_question(repair_cited_articles(@last_citation_guard_result, leg_articles), retrieval_question)
        # The tax codes live only in Fisconet; their cited articles are repaired there (CitationRepair).
        repaired_tax = repair_cited_tax_articles(@last_citation_guard_result, tax_articles, text: answer,
                                                                                            leg_articles: leg_articles).select do |article|
          LegalChatbot::FisconetSearch.contextual_source_relevant?(article, retrieval_question)
        end
        if aid_sources
          repaired = ProDeoAnswer.focus(question, repaired)
          repaired_tax = []
        end
        if (repaired.any? || repaired_tax.any?) && enough_request_time?
          leg_articles += repaired
          tax_articles += repaired_tax
          regional_docs = without_primary_legislation_duplicates(regional_docs, leg_articles)
          admission = admit_statutory_sources(leg_articles, tax_articles, regional_docs,
                                              authoritative_docs: authoritative_docs, facts_chars: facts_chars)
          stop = statutory_admission_stop(admission, [jur_cases, parl_docs], degraded_sources, retrieval_searches)
          return stop if stop

          leg_articles, tax_articles, regional_docs, authoritative_docs =
            admission.values_at(:articles, :tax_articles, :regional_docs, :authoritative_docs)
          statutory_sources = leg_articles + tax_articles + regional_docs + authoritative_docs
          guard_sources = guard_sources.merge(
            statutory_sources: statutory_sources, leg_articles: leg_articles, tax_articles: tax_articles,
            regional_docs: regional_docs, authoritative_docs: authoritative_docs
          )
          repaired_context = ensure_utf8(
            build_combined_context_from_db(
              leg_articles, jur_cases, parl_docs, tax_articles, regional_docs,
              max_article_chars: max_article_chars, case_chars: case_chars, missing_cases: missing_cases,
              authoritative_docs: authoritative_docs, question: question
            )
          )
          begin
            publish_phase(:refining, attempt: 1)
            repaired_answer = llm_svc.query(
              typed_question, repaired_context,
              source_type: :all,
              conversation_messages: history
            )
            repaired_answer = ensure_utf8(repaired_answer)
            ChatbotAnswerSafety.validate_visible_answer!(repaired_answer)
            context = repaired_context
            clean_answer = apply_answer_guard_chain(repaired_answer, question, guard_sources)
            Rails.logger.info(
              "[CitationRepair] regenerated with #{repaired.length} added article(s) and " \
              "#{repaired_tax.length} tax article(s); verified=#{citation_guard_passed?}"
            )
          rescue Timeout::Error
            raise
          rescue StandardError => e
            Rails.logger.warn("[CitationRepair] regeneration skipped: #{e.class}")
          end
        end
      end

      unless citation_guard_passed?
        first_clean_answer = clean_answer
        first_citation_result = @last_citation_guard_result
        first_quote_result = @last_quote_guard_result
        attempts = 0
        while attempts < CITATION_GUARD_MAX_RETRIES && !citation_guard_passed? && enough_request_time?
          corrective = citation_guard_corrective_feedback(@last_citation_guard_result)
          break if corrective.blank?

          attempts += 1
          publish_phase(:refining, attempt: attempts)
          begin
            retry_answer = llm_svc.query(
              typed_question, context,
              source_type: :all,
              conversation_messages: history,
              corrective_feedback: corrective
            )
            retry_answer = ensure_utf8(retry_answer)
            ChatbotAnswerSafety.validate_visible_answer!(retry_answer)
            clean_answer = apply_answer_guard_chain(retry_answer, question, guard_sources)
            if citation_guard_passed?
              Rails.logger.info(
                "[CitationGuard] corrective retry #{attempts} produced a verified answer"
              )
            end
          rescue Timeout::Error
            raise
          rescue StandardError => e
            Rails.logger.warn("[CitationGuard] corrective retry #{attempts} failed: #{e.class}")
            break
          end
        end
        @citation_guard_retries = attempts
        unless citation_guard_passed?
          # Report the original generation's verdict, not the last retry's: the
          # fallback path and analytics describe the first attempt.
          clean_answer = first_clean_answer
          @last_citation_guard_result = first_citation_result
          @last_quote_guard_result = first_quote_result
        end
      end

      legal_aid_fallback = if aid_sources && (!citation_guard_passed? || ProDeoAnswer.needs_recovery?(clean_answer))
                             ProDeoAnswer.fallback(question, leg_articles, language: @resolved_answer_language || @language)
                           end
      if !citation_guard_passed? || legal_aid_fallback
        # Preserve WHY the analysis was rejected before the fallback overwrites
        # it. The source-list fallback contains only verified links, so it
        # passes the guard, and re-validating it replaced the rejecting result
        # with a passing one. That made `citations_verified` read true for an
        # answer whose analysis was withheld, and destroyed the only record of
        # the offending references, the exact data needed to decide whether a
        # rejection was retryable (unsupported prose refs) or structural (a
        # required regime that retrieval never returned).
        @citation_guard_rejection = @last_citation_guard_result unless citation_guard_passed?
        # A SALVAGE PASS WAS TRIED AND SHELVED, 2026-08-04. Delivering the
        # rejected analysis with unverifiable references neutralized looks
        # obviously right - it was the largest withheld-POOR cluster (31 of
        # 58, docs/ops/withheld-answers-2026-08-04.md) - but three independent
        # adversarial review rounds each confirmed blockers where the rewrite
        # MISSTATED THE EVIDENCE to the reader: claiming a provision was
        # absent when the guard had only failed to link it (while the source
        # card deep-linked that same article), and shipping live tail numbers
        # from range and paragraph citations that the guard's own scan cannot
        # see. The full history and the shelved implementation are on branch
        # salvage-pass-shelved-20260804. Do not resurrect it without a
        # mechanism that cannot make a claim the guard has not established.
        house_conditions = @citation_guard_rejection&.fetch(:missing_house_practical_conditions, nil)
        house_fallback = if Array(house_conditions).intersect?(HouseHiddenDefectPracticalGrounding::CONDITION_CODES)
                           HouseHiddenDefectPracticalGrounding.fallback(question, statutory_sources, language: @language)
                         end
        commute_conditions = @citation_guard_rejection&.fetch(:missing_office_commute_conditions, nil)
        commute_fallback = if Array(commute_conditions).any?
                             OfficeCommuteGrounding.fallback(question, statutory_sources, language: @language)
                           end
        childcare_fallback = ChildcareExpenseGrounding.fallback(question, statutory_sources, language: @language)
        minor_fallback = SalduzMinorGrounding.fallback(question, statutory_sources, language: @language)
        payment_fallback = PaymentAcceptanceGrounding.fallback(question, statutory_sources, language: @language)
        formation_fallback = FormationDeedGrounding.fallback(question, statutory_sources, language: @language)
        # A broad BV contents question can be answered directly from complete
        # retrieved clauses, not merely their allocation/selection sentences.
        # This is still a recovery from rejected generation, and it must pass
        # exactly the same full guard chain below; keep that outcome honest.
        bv_checklist = FormationBvChecklist.fallback(question, statutory_sources, language: @language)
        classification_fallback = FormationDeedClassification.fallback(question, statutory_sources, language: @language)
        capital_conditions = @citation_guard_rejection&.fetch(:missing_formation_bv_capital_conditions, nil)
        capital_fallback = if Array(capital_conditions).any?
                             FormationBvCapitalGrounding.fallback(question, statutory_sources, language: @language)
                           end
        classification_fallback = [classification_fallback, capital_fallback].compact_blank.join("\n\n").presence
        grounded_fallback = legal_aid_fallback || house_fallback.presence || commute_fallback.presence ||
                            childcare_fallback.presence || minor_fallback.presence || payment_fallback.presence ||
                            bv_checklist.presence || classification_fallback.presence || formation_fallback.presence
        verified_fallback = grounded_fallback || high_confidence_topic_fallback_answer(question, statutory_sources)
        if verified_fallback.blank?
          # Only sources that help with this question (ExplicitArticleAnswers#relevant_fallback_sources).
          verified_fallback = citation_guard_source_list_fallback_answer(relevant_fallback_sources(question, statutory_sources),
                                                                         verdict: @last_citation_guard_result)
          # Its links may verify, but a list of consulted sources does not
          # replace the withheld legal answer. Keep this exact delivery
          # distinct from substantive source-grounded recovery for billing.
          citation_guard_source_list_only = verified_fallback.present?
        end
        if verified_fallback.present?
          verified_fallback = validate_answer_links(
            verified_fallback, leg_articles, tax_articles, jur_cases, parl_docs, regional_docs, authoritative_docs
          )
          clean_answer = if grounded_fallback.present?
                           apply_answer_guard_chain(verified_fallback, question, guard_sources)
                         else
                           validate_unlinked_article_citations(verified_fallback, statutory_sources)
                         end
          @citation_guard_outcome = grounded_fallback.present? && !citation_guard_passed? ? 'refusal' : 'verified_sources_fallback'
        else
          @citation_guard_outcome = 'refusal'
        end

        # One uniform, greppable record per degraded delivery. Nothing else
        # persists the outcome (ChatbotAnalytic has no column for it), so
        # without this the fallback/refusal mix is unmeasurable in
        # production (Opus review, 2026-08-04). Counts and the outcome name
        # only - guard payloads are barred from the logs by contract.
        Rails.logger.info(
          "[CitationGuardOutcome] outcome=#{@citation_guard_outcome} " \
          "retries=#{@citation_guard_retries.to_i} " \
          "rejected_count=#{@citation_guard_rejection&.fetch(:rejected, 0).to_i}"
        )
      end

      # 1.1.142 (Sol 2026-12-02 08:14:04Z): a delivered answer on a lease whose question names no region ends with the
      # one short question where the dwelling is (HousingRegionQuestion), unless it already asks. Not on a refusal or a
      # fallback, not on a follow-up (an earlier turn may have named the region) or a turn about the viewed document.
      if @citation_guard_outcome.nil? && !@contextual_followup && !@viewed_document_turn
        clean_answer = HousingRegionQuestion.append(clean_answer, question: typed_question, language: @language)
      end

      # The source workers apply topic evidence checks before context building.
      # Format that same final evidence pool (including verified citation-repair
      # additions), rather than hiding unrelated cards after generation.
      result = {
        answer: clean_answer,
        # Fisconet and regional results have their own shapes (no numac/law_title),
        # so they must go through their services' own formatters; routing them
        # through format_legislation silently dropped every entry.
        sources: source_formatter_svc.format_all(
          legislation: leg_articles,
          jurisprudence: jur_cases,
          parliamentary: parl_docs
        ) + fisconet_search_svc.format_sources(tax_articles) +
                 regional_search_svc.format_sources(regional_docs) +
                 source_formatter_svc.format_authoritative(authoritative_docs),
        # The visible answer is final here: a suggestion it explains gives way (Sol 2026-11-30 22:05:16Z)
        suggestions: generate_follow_up_suggestions(retrieval_question, answer: clean_answer),
        language: @language,
        # Server-side QuoteGuard has checked every blockquote that remains in
        # `answer`. The benchmark can trust this compact attestation without
        # exposing full statutory source text in the public source cards.
        quotes_verified: @last_quote_guard_result&.fetch(:verified, false) == true,
        quote_guard: @last_quote_guard_result,
        citations_verified: @last_citation_guard_result&.fetch(:passed, false) == true,
        citation_guard: @last_citation_guard_result,
        # Present only when the generated analysis was withheld. `analysis`
        # says generated analysis was delivered; a recovery may contain a
        # substantive source-derived checklist, verified sources, or a refusal.
        # `citation_guard_rejection`
        # carries the original verdict that caused it.
        citation_guard_outcome: @citation_guard_outcome || 'analysis',
        citation_guard_source_list_only: citation_guard_source_list_only,
        citation_guard_rejection: @citation_guard_rejection,
        citation_guard_retries: @citation_guard_retries || 0,
        response_time: (Time.current - start_time).round(2)
      }
      # Before the guard-failure marker below, which copies :answer into
      # :error: a refusal must keep showing exactly the text it was ended with.
      apply_retrieval_notice!(result, degraded_sources)
      # Failed final verification or a source-list-only recovery means no
      # verified legal answer was delivered. Mark either as an error so the
      # controller delivers no answer and settles the reservation from its
      # dispatch evidence (a paid request that was sent keeps the single
      # charge, otherwise the credits return; owner policy 2026-10-18);
      # substantive verified recovery stays a delivered answer and the
      # displayed text stays unchanged.
      mark_citation_guard_failure!(result)
      if @include_quality_evidence
        # NO degradation field here, and that is a measurement gap, not an
        # oversight. For the 2026-09-20 shape this row reads perfectly healthy:
        # retrieval_status 'results', generation_status 'generated',
        # source_counts[:legislation] = 3 and retrieval_searches[:legislation]
        # 'completed' (the worker really did complete; only its semantic leg
        # failed), and ChatbotQualityEvidence.validation_errors passes it.
        # ChatbotAnalytic has no column for it either (api/chatbot_analytics.rb
        # writes a fixed list) and scripts/capture_chatbot_quality_run.rb keeps
        # only answer/sources/quality_evidence/quality_provenance, so a degraded
        # ask is measurable ONLY by grepping [RetrievalDegraded]. The key set
        # below is validated exactly, so adding :retrieval_degraded means
        # changing ChatbotQualityEvidence and its validator together: do it at
        # the next evidence schema bump rather than alongside the notice.
        evidence_context = llm_svc.last_evidence_context.to_s
        result[:quality_evidence] = ChatbotQualityEvidence.generated(
          context: evidence_context,
          provider_model: llm_svc.last_provider_model,
          source_counts: {
            legislation: leg_articles.length + authoritative_docs.count { |doc| doc[:source_kind] != 'jurisprudence' },
            jurisprudence: jur_cases.length + authoritative_docs.count { |doc| doc[:source_kind] == 'jurisprudence' },
            parliamentary: parl_docs.length,
            fisconet: tax_articles.length,
            regional: regional_docs.length
          },
          retrieval_searches: retrieval_searches
        )
      end
      result
    rescue LegalChatbot::LlmClient::IncompleteProviderResponse
      # A provider can return HTTP 200 while supplying no visible text or while
      # exhausting its output budget mid-answer. Treat that as a terminal
      # error: the controller delivers no answer and settles the reservation
      # from its dispatch evidence (the request was sent, so the single charge
      # stands; owner policy 2026-10-18), never from this copy, which promises
      # nothing about credits. A polite fallback must never be mistaken for a
      # legal answer.
      Rails.logger.error(
        "[AnswerSafety] Blocked incomplete provider response " \
        "(model=#{@model_override || 'default'}, language=#{@language})"
      )
      incomplete_message = LegalChatbot::LlmClient.incomplete_response_message(@language)
      {
        answer: incomplete_message,
        sources: [],
        suggestions: [],
        language: @language,
        quotes_verified: false,
        citations_verified: false,
        response_time: (Time.current - start_time).round(2),
        error: incomplete_message,
        error_code: LegalChatbot::LlmClient::INCOMPLETE_RESPONSE_ERROR_CODE
      }
    rescue ChatbotAnswerSafety::UnsafeProviderReasoningPayload
      # Never attempt to salvage a stringified typed response: visible text and
      # private reasoning can be interleaved. Returning an error makes the
      # controller discard the answer and settle the reservation from its
      # dispatch evidence (never from this copy), while the localized
      # replacement is safe for every response and history path.
      Rails.logger.error(
        "[AnswerSafety] Blocked provider reasoning payload " \
        "(model=#{@model_override || 'default'}, language=#{@language})"
      )
      blocked_message = ChatbotAnswerSafety.blocked_message(@language)
      {
        answer: blocked_message,
        sources: [],
        suggestions: [],
        language: @language,
        quotes_verified: false,
        citations_verified: false,
        response_time: (Time.current - start_time).round(2),
        error: blocked_message,
        error_code: ChatbotAnswerSafety::ERROR_CODE
      }
    rescue LegalChatbot::ModelsConfig::BudgetLimitExceeded
      # The controller is the single settlement boundary for an answer: it
      # maps an authoritative post-advisory rejection to 429/SSE and refunds
      # the already-reserved user credits exactly once. Converting this into a
      # generic result would hide the cap behind HTTP 200 and bypass that path.
      raise
    rescue Timeout::Error
      raise
    rescue StandardError => e
      # Provider and retrieval exceptions can contain echoed request material.
      # Keep operational class/backtrace data, never their free-form message.
      error_msg = "Orchestrator error: #{e.class}\n#{e.backtrace&.first(10)&.join("\n")}"
      Rails.logger.error(error_msg)
      $stderr.puts("[ORCHESTRATOR ERROR] #{error_msg}")
      { error: 'An error occurred' }
    end

    # LinkGuard: validate every internal link the model wrote. The prompt
    # instructs the model to only copy LINK values from the context, but cheap
    # tiers sometimes slugify a law title into /laws/btw-wetboek, a route
    # that does not exist (law pages are keyed by NUMAC or FISCONET_<id>).
    # Policy per citation link:
    #   - target belongs to a source retrieved this turn → keep
    #   - lowercase/miscased fisconet id                 → normalize to FISCONET_
    #   - slug matching a retrieved tax code's title     → rewrite to its page
    #   - anything else                                  → degrade to plain text
    # Runs BEFORE auto_linkify so degraded references can be re-linked from
    # retrieved sources with canonical URLs.
    # Deterministic quote guard. Prompt instructions reduce fabrication but do
    # not make a lower-cost model trustworthy: every Markdown blockquote must
    # occur verbatim in one of the source texts supplied to that same answer.
    # A list marker before the ">" ("- > ...", "1. > ...") still opens a
    # quotation: German answers v6 found four statutory quotations set as list
    # items that the guard and the translation's protection did not see.
    MARKDOWN_BLOCKQUOTE_PATTERN = /(?:^[ ]{0,3}(?:(?:[-*+]|\d{1,2}[.)])[ ]+)?>[^\n]*(?:\n|\z))+/.freeze
    MARKDOWN_LINK_PATTERN = /!?\[[^\]\n]+\]\([^)\n]+\)/.freeze
    ARTICLE_SPACE_SOURCE = '[[:space:]\u00A0\u2007\u202F]'.freeze
    ARTICLE_PREFIX_SOURCE = '(?i:(?:Art(?:t|s)?\.?|Artikel(?:en|s)?|Article(?:s)?))'.freeze
    # The LINKIFIER may not share the prefix above, because the two have
    # OPPOSITE SAFETY POLARITIES: over-matching in the gate causes a rejection
    # (fail-closed), over-matching in the linkifier MINTS a citation
    # (fail-open). The gate's plural alternatives let a Dutch/French noun's own
    # ending be consumed so the pattern lands on a following number - "uw arts.
    # 3 werkdagen" and "de artikelen 14 dagen na levering" (the canonical
    # withdrawal-right sentence, where artikelen means goods) both became
    # fabricated citations (Opus review, 2026-08-04). Measured: this set
    # matches every real citation form including "Artt." and NBSP variants
    # while minting nothing from that prose.
    # The dot belongs ONLY to the abbreviation. "Art." / "Artt." are
    # abbreviations whose dot is part of the token; "artikel" / "article" are
    # ordinary words whose following dot ends a SENTENCE, so allowing it there
    # turns "Dat staat in dat artikel. 3 werkdagen later" into a fabricated
    # citation. That shape mints in the pre-series baseline too (measured), so
    # this placement fixes a live defect rather than merely avoiding a new one.
    LINKIFY_ARTICLE_PREFIX_SOURCE = '(?:Artikel|Article|Artt?\.?)'.freeze
    ARTICLE_NUMBER_TOKEN_SOURCE =
      '(?:[0-9]+[[:alpha:]]*|[IVXLCDM]+\.[0-9]+[[:alpha:]]*)(?:(?:[[:space:]\u00A0\u2007\u202F]*[\/:\-][[:space:]\u00A0\u2007\u202F]*[0-9]+[[:alpha:]]*)|(?:[[:space:]\u00A0\u2007\u202F]*\.[[:space:]\u00A0\u2007\u202F]*(?![0-9]+[[:space:]\u00A0\u2007\u202F]*°)[0-9]+[[:alpha:]]*))*'.freeze
    ARTICLE_NUMBER_TOKEN_PATTERN = Regexp.new(ARTICLE_NUMBER_TOKEN_SOURCE).freeze
    SINGLE_ARTICLE_CITATION_PATTERN = Regexp.new(
      "\\b#{ARTICLE_PREFIX_SOURCE}#{ARTICLE_SPACE_SOURCE}*(?:(?i:(?:nrs?|nos?)\\.)|n[°º])?#{ARTICLE_SPACE_SOURCE}*(?<number>#{ARTICLE_NUMBER_TOKEN_SOURCE})"
    ).freeze
    ARTICLE_LIST_SEPARATOR_SOURCE =
      "(?:#{ARTICLE_SPACE_SOURCE}*(?:,|;|[&+])#{ARTICLE_SPACE_SOURCE}*(?:(?i:en|et|and|und|of|ou)#{ARTICLE_SPACE_SOURCE}+)?|#{ARTICLE_SPACE_SOURCE}+(?i:en|et|and|und|of|ou)#{ARTICLE_SPACE_SOURCE}+)".freeze
    # Explicit ° marks a statutory enumeration, not a deeper dotted article.
    # Keep those items in the scanned sequence so a real article following
    # them cannot be hidden; the gate distinguishes their numeric tokens.
    ARTICLE_CITATION_ITEM_SOURCE =
      "#{ARTICLE_NUMBER_TOKEN_SOURCE}(?:#{ARTICLE_SPACE_SOURCE}*(?:\\.#{ARTICLE_SPACE_SOURCE}*[0-9]+#{ARTICLE_SPACE_SOURCE}*)?°)?".freeze
    ARTICLE_CITATION_SEQUENCE_PATTERN = Regexp.new(
      "\\b#{ARTICLE_PREFIX_SOURCE}#{ARTICLE_SPACE_SOURCE}*(?:(?i:(?:nrs?|nos?)\\.)|n[°º])?#{ARTICLE_SPACE_SOURCE}*(?<numbers>#{ARTICLE_CITATION_ITEM_SOURCE}(?:#{ARTICLE_LIST_SEPARATOR_SOURCE}(?:#{ARTICLE_PREFIX_SOURCE}#{ARTICLE_SPACE_SOURCE}*)?#{ARTICLE_CITATION_ITEM_SOURCE})*)"
    ).freeze
    PLAIN_QUOTE_ARTICLE_ATTRIBUTION_PATTERN =
      /(?:\s+[—–]\s+|\s+-\s+)\[?Art(?:ikel|icle)?\.?\s*([[:alnum:]]+(?:\s*[\/.:-]\s*[[:alnum:]]+)*)(?=[\s§,;\]]|\.?(?:\s|\z))/i.freeze
    PLAIN_QUOTE_ARTICLE_ATTRIBUTION_SUFFIX_PATTERN =
      /(?:\s+[—–]\s+|\s+-\s+)\[?Art(?:ikel|icle)?\.?\s*[[:alnum:]]+(?:\s*[\/.:-]\s*[[:alnum:]]+)*(?=[\s§,;\]]|\.?(?:\s|\z)).*\z/i.freeze

    DRUG_CITATION_ARTICLE_PRIORITY = {
      '1921022450' => %w[2bis 2ter],
      '2017031231' => %w[6 61]
    }.freeze

    def standalone_evidence_question?
      !@contextual_followup && !@viewed_document_turn && @selected_law_numac.blank? && @case_context.blank? && @law_context.blank?
    end

    def standalone_provisions(question, sources)
      return unless sources.include?(:legislation) && standalone_evidence_question?
      return reference_sheets_svc.standalone_warrant_sources if LegalFactProvider.general_warrant_tax_question?(question)

      reference_sheets_svc.standalone_dismissal_sources if StarterQuestionCatalog::DISMISSAL_WELCOME.value?(question.to_s.squish)
    end

    def commuting_agreement_scope(question, documents)
      return unless standalone_evidence_question? && LegalFactProvider.general_commuting_question?(question)

      topics = LegalFactProvider::COMMUTING_AGREEMENTS.keys
      return unless (topics - LegalFactProvider.complete_article_topics(documents)).empty?

      topics.map { |key| LegalFactProvider::FACT_SOURCES.fetch(key).fetch(:numac) }
    end

    # Remove only a regional card whose provision is already in the primary
    # legislation evidence. RegionalSearch has already made the coverage
    # decision by the time this runs; the retained primary provision remains
    # available to context, quote and citation guards. Do not coalesce regional
    # results with one another: their jurisdiction labels can be material even
    # when a legacy feed happens to reuse an identifier.
    def without_primary_legislation_duplicates(regional_docs, leg_articles)
      primary_identities = Array(leg_articles).filter_map do |article|
        primary_legislation_evidence_identity(article)
      end.to_set
      return regional_docs if primary_identities.empty?

      Array(regional_docs).reject do |document|
        identity = regional_evidence_identity(document)
        identity.present? && primary_identities.include?(identity)
      end
    end

    def primary_legislation_evidence_identity(article)
      evidence_identity_for(
        numac: retrieved_source_numac(article),
        article_number: retrieved_source_article_number(article),
        language_id: source_field(article, :language_id, 'language_id')
      )
    end

    def regional_evidence_identity(document)
      metadata = source_field(document, :metadata, 'metadata')
      language_id = source_field(document, :language_id, 'language_id') ||
                    source_field(metadata, :language_id, 'language_id') ||
                    language_id_from_regional_url(source_field(document, :url, 'url'))
      evidence_identity_for(
        numac: retrieved_source_numac(document),
        article_number: retrieved_source_article_number(document),
        language_id: language_id
      )
    end

    # A language marker in the canonical regional URL is usable identity, but
    # only in its unambiguous query-parameter form. Anything malformed remains
    # a source card (fail open) rather than risking the loss of evidence.
    def language_id_from_regional_url(url)
      values = url.to_s.scan(/[?&]language_id=([^&#]*)(?=[&#]|\z)/).flatten
      values.sole if values.one? && values.first.match?(/\A[1-9]\d*\z/)
    end

    def evidence_identity_for(numac:, article_number:, language_id:)
      numac = numac.to_s.strip.presence
      article_number = normalize_article_number(article_number).presence
      language_id = language_id.to_s.strip
      return nil if numac.blank? || article_number.blank? || !language_id.match?(/\A[1-9]\d*\z/)

      [numac, article_number, language_id]
    end

    # The room of the decisions a question names when they stand alone (JurisprudenceSearch#named_cases): the case
    # rows they leave unused add theirs. nil when a row is not named or the policy sets no number of case rows.
    # The page's document (page_context, @viewed_document) when this question points at it or continues a conversation
    # about it, else nil.
    def viewed_document_asked(question, typed_question = question)
      return nil unless @viewed_document

      @viewed_document if @viewed_document.asked_in?(question) || @viewed_document.continued_in?(typed_question, @turn_history)
    end

    # The viewed document read as its page shows it, or nil when its source does not hold it (or cannot be read).
    def viewed_document_row(viewed)
      if viewed.source == :jurisprudence
        row = jurisprudence_search_svc.viewed_case_for(viewed)
        row unless row && JurisprudenceEligibility.excluded_row?(row)
      else
        parliamentary_search_svc.viewed_document_for(viewed)
      end
    rescue SQLite3::Exception => e
      Rails.logger.warn("[ViewedDocument] #{viewed.kind} not readable: #{e.class}")
      nil
    end

    # Why the viewed document cannot be read for this question, as the whole answer: delivered without a provider call,
    # so free, like a clarification.
    def viewed_document_response(viewed, reason)
      status = reason == :missing ? 'no_results' : 'clarification_needed'
      result = { answer: ViewedDocument.message(viewed.kind, reason, @language), sources: [], language: @language,
                 retrieval_status: status }
      result[:quality_evidence] = ChatbotQualityEvidence.skipped(retrieval_status: status) if @include_quality_evidence
      result
    end

    def viewed_document_summary(viewed, row, question, elapsed_ms)
      if viewed.source == :jurisprudence
        return unreadable_summary_response unless ViewedJudgmentSummary.readable?(row)

        summary = ViewedJudgmentSummary.call(viewed, row, question: question, language: @language)
        return unless summary

        source = source_formatter_svc.format_jurisprudence([row]).first.merge(url: summary.fetch(:path))
        evidence = summary.fetch(:context)
      else
        return unreadable_summary_response if row[:content].blank? || row[:content].squish == row[:title].to_s.squish

        summary = ViewedAmendmentSummary.call(viewed, row, question: question, language: @language)
        return unless summary

        source = source_formatter_svc.format_parliamentary([row.merge(url: summary.fetch(:path))]).first
        evidence = row.fetch(:content)
      end
      document_excerpt_response(summary.fetch(:answer), source, evidence, viewed.source, elapsed_ms)
    end

    def document_excerpt_response(answer, source, evidence, source_kind, elapsed_ms, language: @language)
      result = { answer: answer, sources: [source], language: language, answer_provenance: AnswerMeta.provenance(status: 'no_model_answer') }
      if @include_quality_evidence
        result[:quality_evidence] = ChatbotQualityEvidence.document_excerpt(evidence, source: source_kind, elapsed_ms: elapsed_ms)
      end
      result
    end

    def viewed_law_summary(current_law)
      language = @law_context[:excerpt_language] || @language
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC) if @include_quality_evidence
      summary = ViewedLawSummary.fetch(context: current_law, language: language)
      return pending_law_summary_response(current_law, language: language) || unreadable_summary_response(language: language) unless summary

      read_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round if started
      document_excerpt_response(summary.fetch(:answer), summary.fetch(:source), summary.fetch(:context), :legislation, read_ms, language: language)
    end

    # A viewed act of which no part applies yet has no text in force to summarise (FutureLaw.pending_laws leaves its
    # rows out). Say so, with the day it starts to apply, in place of "too little readable text"; nil for any other act.
    def pending_law_summary_response(current_law, language: @language)
      day = LegalChatbot::FutureLaw.pending_laws([current_law.try(:reference)]).values.first
      return unless day

      date = day.strftime('%d-%m-%Y')
      messages = {
        'nl' => "Deze tekst is nog niet van kracht: hij treedt in werking vanaf #{date}. Ik vat alleen teksten samen die van kracht zijn; " \
                'de volledige tekst staat op deze pagina.',
        'fr' => "Ce texte n'est pas encore en vigueur : il entre en vigueur à partir du #{date}. Je ne résume que les textes en vigueur ; " \
                'le texte complet figure sur cette page.',
        'de' => "Dieser Text ist noch nicht in Kraft: Er tritt ab dem #{date} in Kraft. Ich fasse nur Texte zusammen, die in Kraft sind; " \
                'der vollständige Text steht auf dieser Seite.',
        'en' => "This text is not yet in force: it enters into force from #{date}. I only summarise texts that are in force; " \
                'the full text is on this page.'
      }
      result = { answer: messages.fetch(language, messages['nl']), sources: [], language: language, retrieval_status: 'no_results' }
      result[:quality_evidence] = ChatbotQualityEvidence.skipped(retrieval_status: 'no_results') if @include_quality_evidence
      result
    end

    def unreadable_summary_response(language: @language)
      messages = {
        'nl' => 'Ik heb te weinig leesbare tekst van deze taalversie om het document samen te vatten.',
        'fr' => 'Je ne dispose pas de suffisamment de texte lisible dans cette version linguistique pour résumer le document.',
        'de' => 'Für eine Zusammenfassung liegt mir zu wenig lesbarer Text dieser Sprachfassung vor.',
        'en' => 'I don’t have enough readable text in this language version to summarize the document.'
      }
      result = { answer: messages.fetch(language, messages['nl']), sources: [], language: language, retrieval_status: 'no_results' }
      result[:quality_evidence] = ChatbotQualityEvidence.skipped(retrieval_status: 'no_results') if @include_quality_evidence
      result
    end

    def historical_law_summary_response
      language = @law_context[:excerpt_language] || @language
      message = case language
                when 'fr' then 'Cette page affiche un texte historique. Je peux vous renseigner sur un article à une date précise. Pour un aperçu du texte actuel, ouvrez la version en vigueur.'
                when 'de' then 'Diese Seite zeigt eine historische Fassung. Sie können nach einem Artikel an einem bestimmten Datum fragen. Eine Übersicht des aktuellen Textes erhalten Sie in der geltenden Fassung.'
                when 'en' then 'You are viewing historical text. You can ask about a specific article on a given date. For an overview of the current text, open the current version.'
                else 'U bekijkt een historische tekst. U kunt vragen naar een bepaald artikel op een bepaalde datum. Open de huidige versie voor een overzicht van de actuele tekst.'
                end
      result = { answer: message, sources: [], language: language, retrieval_status: 'clarification_needed' }
      result[:quality_evidence] = ChatbotQualityEvidence.skipped(retrieval_status: 'clarification_needed') if @include_quality_evidence
      result
    end

    def named_case_chars(cases, policy, max_article_chars)
      return nil unless policy[:bounded] && cases.any? && cases.all? { |row| row[:explicit_reference] }

      slots = policy.fetch(:jurisprudence, 0).to_i
      slots > cases.size ? max_article_chars * slots / cases.size : nil
    end

    def research_context_policy(question:, articles:)
      policy = reasoning_context_policy(question: question)
      return policy unless @research_depth

      # Pins are mandatory legal evidence, not optional breadth. The quality
      # filter already bounds each mandatory pack; the quick stop must not
      # remove a governing exception just to meet its ordinary five-row cap.
      policy.merge(legislation: [policy.fetch(:legislation), articles.count { |article| article[:pinned] }].max)
    end

    def domestic_gdpr_retention_substitute?(article, question)
      return false unless retrieved_source_numac(article) == '2018040581'

      # A mixed website/retention question still needs the real Belgian cookie
      # rule. This exact slash-number exception does not admit the domestic
      # police/intelligence chapters as generic EU retention obligations.
      raw_title = source_field(article, :article_title, 'article_title').to_s
      cookie_title = raw_title.sub(/\A\s*Art(?:ikel|icle)?\.?\s*/i, '').delete(' ').strip
      !(CommercialWebsiteIntent.topic?(question) && cookie_title == '10/2')
    end

    def reasoning_context_policy(question: nil)
      if @research_depth
        policy = LegalChatbotService::RESEARCH_DEPTHS.fetch(@research_depth).merge(bounded: true)
        commercial_size = CommercialWebsiteIntent.article_targets(question).length
        policy = policy.merge(legislation: [policy.fetch(:legislation), commercial_size].max) if commercial_size.positive?
        marketplace_size = MarketplaceCivilClaimIntent.article_targets(question).length
        policy = policy.merge(legislation: [policy.fetch(:legislation), marketplace_size].max) if marketplace_size.positive?
        noise_size = GeneralNoiseScope.pack_size(question, selected_law: @selected_law_numac)
        policy = policy.merge(legislation: [policy.fetch(:legislation), noise_size].max) if noise_size.positive?
        speed_size = RoadSpeedSources.pack_size(question)
        policy = policy.merge(legislation: [policy.fetch(:legislation), speed_size].max) if speed_size.positive?
        pack_size = LegislationSearch.formation_deed_pack_size(question.to_s)
        return pack_size ? policy.merge(legislation: [policy.fetch(:legislation), pack_size].max) : policy
      end

      provider = LegalChatbotService::AVAILABLE_MODELS.dig(@model_override, :provider)
      high_azure_reasoning = @reasoning_effort == 'high' && provider == :openai

      policy = if @reasoning_effort == 'low'
                 {
                   bounded: true,
                   max_article_chars: 2500,
                   legislation: 5,
                   jurisprudence: 2,
                   parliamentary: 2,
                   fisconet: 3,
                   regional: 3
                 }
               elsif high_azure_reasoning
                 {
                   bounded: true,
                   max_article_chars: 3000,
                   legislation: 5,
                   jurisprudence: 2,
                   parliamentary: 2,
                   fisconet: 3,
                   regional: 3
                 }
               else
                 { bounded: false, max_article_chars: 4000 }
               end

      # A named company formation pack is a bounded unit: dropping its
      # cross-references here made the model cite provisions it never saw.
      # Keep at most eight statutes; ordinary/generic questions retain their
      # existing budget, and no model or reasoning setting is changed.
      pack_size = LegislationSearch.formation_deed_pack_size(question.to_s)
      if policy[:bounded] && pack_size
        policy = policy.merge(legislation: [policy.fetch(:legislation), pack_size].max)
      end
      commercial_size = CommercialWebsiteIntent.article_targets(question).length
      if policy[:bounded] && commercial_size.positive?
        policy = policy.merge(legislation: [policy.fetch(:legislation), commercial_size].max)
      end
      marketplace_size = MarketplaceCivilClaimIntent.article_targets(question).length
      if policy[:bounded] && marketplace_size.positive?
        policy = policy.merge(legislation: [policy.fetch(:legislation), marketplace_size].max)
      end
      noise_size = GeneralNoiseScope.pack_size(question, selected_law: @selected_law_numac)
      if policy[:bounded] && noise_size.positive?
        policy = policy.merge(legislation: [policy.fetch(:legislation), noise_size].max)
      end
      speed_size = RoadSpeedSources.pack_size(question)
      if policy[:bounded] && speed_size.positive?
        policy = policy.merge(legislation: [policy.fetch(:legislation), speed_size].max)
      end
      policy
    end

    # Bind a quote to the source named in its attribution. Previously a quote
    # copied from retrieved Art. B survived when it was labelled and linked as
    # retrieved Art. A, because QuoteGuard searched every source while
    # LinkGuard independently accepted both article links. An explicit
    # attribution now narrows verification to that exact retrieved source.
    #
    # nil => no source attribution was present (fall back to all sources)
    # []  => an attribution was present but did not identify a retrieved source
    # The full post-generation guard chain, applied identically to the first
    # generation and to the corrective retry. Order matters: LinkGuard FIRST
    # strips/repairs fabricated links (e.g. slugified /laws/btw-wetboek), THEN
    # auto_linkify re-links degraded references from retrieved sources, the
    # deterministic citation appenders run on linkified text, and CitationGuard
    # judges the final payload. Auto-linkification is a response mutation too,
    # so LinkGuard runs again before the citation verdict.
    # Each provision this turn retrieved as [numac, article number, href, supplied text], read as the link guard reads
    # them (ProvisionAttribution, ProvisionStatement).
    def attribution_sources(sources)
      sources.filter_map do |source|
        numac = retrieved_source_numac(source)
        number = retrieved_source_article_number(source)
        next unless numac.present? && number.present?

        text = source_field(source, :article_text, 'article_text', :text, 'text', :content, 'content').to_s
        [numac, number, chatbot_article_href(numac, number), text]
      end
    end

    def apply_answer_guard_chain(answer, question, guard_sources)
      statutory_sources = guard_sources.fetch(:statutory_sources)
      link_guard_args = [
        guard_sources.fetch(:leg_articles), guard_sources.fetch(:tax_articles),
        guard_sources.fetch(:jur_cases), guard_sources.fetch(:parl_docs),
        guard_sources.fetch(:regional_docs), guard_sources.fetch(:authoritative_docs)
      ]
      # A sentence saying that the withdrawal right does not depend on how or where the goods were bought goes, the rest
      # stays (Sol 2026-12-01 01:57:13Z; WithdrawalChannelScope).
      clean_answer = WithdrawalChannelScope.strip(sanitize_answer(answer))
      clean_answer = validate_answer_quotes(
        clean_answer,
        statutory_sources + guard_sources.fetch(:jur_cases) + guard_sources.fetch(:parl_docs)
      )
      clean_answer = validate_answer_links(clean_answer, *link_guard_args)
      clean_answer = auto_linkify_articles(clean_answer, statutory_sources)
      # Drug-offence answers depend on two complementary regimes; processor
      # questions require both GDPR Art. 4(8) and Art. 28; a few
      # diagnosis-backed high-risk topics get a canonical citation appended.
      # Each appender only uses sources retrieved this turn, and CitationGuard
      # fails closed when a required regime was not retrieved at all.
      clean_answer = ensure_required_drug_regime_citations(clean_answer, question, statutory_sources)
      clean_answer = ensure_required_gdpr_processor_citations(clean_answer, question, statutory_sources)
      clean_answer = ensure_high_confidence_topic_citations(clean_answer, question, statutory_sources)
      # 1.1.144: a Flemish dwelling-quality claim gets art. 3.1 of the Vlaamse Codex Wonen beside it when this turn
      # retrieved that provision (ProvisionAttribution); the link guard below judges the added link like any other.
      provisions = attribution_sources(statutory_sources)
      clean_answer = ProvisionAttribution.attribute(clean_answer, sources: provisions, language: @language)
      # 1.1.145: a Flemish statement of the landlord's delivery duty (art. 12 of the Woninghuurdecreet) in an answer that
      # cites art. 3.1 nowhere gets art. 3.1's own requirement beside it, in the supplied text's words
      # (ProvisionStatement).
      clean_answer = ProvisionStatement.state(clean_answer, sources: provisions, language: @language)
      clean_answer = validate_answer_links(clean_answer, *link_guard_args)
      cited_answer = validate_unlinked_article_citations(clean_answer, statutory_sources)
      grounded_answer = validate_childcare_expense_answer(cited_answer, question, statutory_sources)
      grounded_answer = validate_salduz_minor_answer(grounded_answer, question, statutory_sources)
      grounded_answer = validate_payment_acceptance_answer(grounded_answer, question, statutory_sources)
      grounded_answer = validate_formation_deed_answer(grounded_answer, question, statutory_sources)
      grounded_answer = validate_formation_deed_classification(grounded_answer, question, statutory_sources)
      grounded_answer = validate_formation_bv_capital_answer(grounded_answer, question, statutory_sources)
      grounded_answer = validate_formation_bv_checklist_answer(grounded_answer, question, statutory_sources)
      all_sources = statutory_sources + guard_sources.fetch(:jur_cases) + guard_sources.fetch(:parl_docs)
      # A citation rejection replaces displayed prose; retain the candidate
      # for this narrow substantive check so its actionable flags survive.
      grounded_answer = validate_house_hidden_defect_practical_answer(grounded_answer, question, all_sources, candidate: clean_answer)
      grounded_answer = validate_marketplace_civil_claim_answer(grounded_answer, question, all_sources, candidate: clean_answer)
      grounded_answer = validate_platform_redress_answer(grounded_answer, question, all_sources, candidate: clean_answer)
      grounded_answer = validate_flight_disruption_answer(grounded_answer, question, all_sources, candidate: clean_answer)
      grounded_answer = validate_consumer_withdrawal_answer(grounded_answer, question, all_sources, candidate: clean_answer)
      grounded_answer = validate_rental_notice_answer(grounded_answer, question, all_sources, candidate: clean_answer)
      # r47 semantic checks (root 2026-10-19 23:36:18): only the retained
      # Belgian legislation rows are governing evidence, never the search
      # union, and never another record that copies their NUMAC.
      retained_legislation = guard_sources.fetch(:leg_articles, [])
      grounded_answer = validate_serious_cause_dismissal_answer(grounded_answer, question, retained_legislation, candidate: clean_answer)
      grounded_answer = validate_rental_indexation_answer(grounded_answer, question, retained_legislation, candidate: clean_answer)
      grounded_answer = validate_withdrawal_function_status_answer(grounded_answer, question, retained_legislation, candidate: clean_answer)
      grounded_answer = validate_commercial_website_scope_answer(grounded_answer, question, retained_legislation, candidate: clean_answer)
      # #337: an unemployment answer gets the applicable indexed amounts instead of the decree's base amounts.
      grounded_answer = apply_indexed_amounts(grounded_answer, question, retained_legislation)
      grounded_answer = apply_dated_drug_law_note(grounded_answer, question)
      validate_office_commute_answer(grounded_answer, question, statutory_sources)
    end

    # Bounded corrective regenerations after a CitationGuard rejection. Two,
    # because measurement (2026-07-30) put the per-attempt recovery rate near
    # 50%: attempt one converts most rejections, attempt two roughly half of
    # the remainder, and each costs a provider call.
    CITATION_GUARD_MAX_RETRIES = 2

    # Each requested sealed topic must be complete. A mixed retention /
    # processor question cannot use one available pack to conceal another
    # pack that is unavailable in the answer language.
    # #1582: by unit, so the controller's art. 4, point 7, cannot stand in for the processor's point 8 at the same URL
    def required_official_sources_available?(question, documents)
      available = Array(documents).to_set { |source| [source[:url], source[:article_number].to_s, source[:point]] }
      LegalFactProvider.required_official_topic_keys(question).all? do |topic|
        required = LegalFactProvider.required_official_units_for(topic, language: @language)
        required.any? && required.all? { |unit| available.include?(unit) }
      end
    end

    # The repair calculators live in LegalChatbot::CitationRepair (FBL-061);
    # this alias keeps the measured-budget constant reachable at its
    # long-standing name, which tests and docs reference. A later span cut
    # once swallowed this alias into AnswerGuards - it belongs HERE.
    CITATION_REPAIR_LIMIT = CitationRepair::CITATION_REPAIR_LIMIT

    # ------------------------------------------------------------------
    # RETRIEVAL NOTICE
    # ------------------------------------------------------------------
    #
    # 2026-09-20, 05:37 UTC: the first question in about 14 hours, 80 s after
    # a deploy, met three cold mmap'd FAISS indexes. [Perf] read
    # search=30002ms total=32685ms results=L3/J0/P0/T0/R0: jurisprudence and
    # parliamentary ran into the shared 30 s deadline, the legislation
    # semantic leg gave up after its 10 s read and keywords filled in. The
    # model said, correctly, that its three "kleding" articles did not cover
    # the question, and nothing told the user that the search behind that
    # answer had been incomplete. It recurs (faiss-large answered too late on
    # 12 of the 21 days before it), so the answer now says so itself.
    #
    # Inserted into the finished text, deterministically. Asking the model to
    # mention it would need a PROMPT_VERSION bump, is unreliable on the small
    # default tier and invites "my sources are incomplete, so from general
    # knowledge", which breaks the database-only rule. Plain text also reaches
    # every surface (widget, full page, legacy HTML page, exports, service
    # clients) without a Vite build.
    #
    # Hard signals only (SearchFanOut fills @last_retrieval_degradation): a
    # low similarity, few hits or an empty result never counts, so a healthy
    # search cannot fire it. Fisconet also reports internal database and
    # optional semantic failures through its per-search degradation state.
    #
    # It names no cause: the fan-out establishes only THAT a source was not
    # searched through, never why. The first draft said "door een tijdelijke
    # vertraging", which is wrong for 'error' (also a refused connection to a
    # dead unit and a missing chamber.sqlite3, see parliamentary_search.rb and
    # regional_search.rb) and for 'saturated' (the worker cap was full).
    #
    # It invites the user to ask again in a moment only for the two reasons a
    # short wait cures, RETRIEVAL_RETRY_REASONS below: a source that ran into
    # the shared deadline and a semantic leg that gave up, which is what a
    # cold index warming up looks like (owner decision, 2026-09-26). Not for
    # 'error', which waiting does not cure, nor for 'saturated', where a
    # prompted re-ask would pile onto the pool that was already starved. The
    # re-ask is charged in full; it is no longer retrieval-poisoned, because
    # api/conversation_persistence.rb stores no context NUMACs for a degraded
    # ask (see apply_retrieval_notice! below).
    #
    # The degraded answer is charged like any other once a paid AI request
    # was sent for it (owner policy 2026-10-18, which retired the free
    # incomplete-search default of 2026-09-27, to-do 6.7). Billing stays in
    # the controller, which alone knows whether anything was reserved and
    # sent; this module only owns the notice copy.
    RETRIEVAL_RETRY_REASONS = %w[timeout semantic_unavailable].freeze

    RETRIEVAL_NOTICE_SOURCE_LABELS = {
      'nl' => {
        legislation: 'de wetgeving', jurisprudence: 'de rechtspraak',
        parliamentary: 'de parlementaire voorbereidingen',
        fisconet: 'de fiscale wetgeving', regional: 'de regionale wetgeving'
      },
      'fr' => {
        legislation: 'la législation', jurisprudence: 'la jurisprudence',
        parliamentary: 'les travaux préparatoires',
        fisconet: 'la législation fiscale', regional: 'la législation régionale'
      },
      'en' => {
        legislation: 'legislation', jurisprudence: 'case law',
        parliamentary: 'preparatory works',
        fisconet: 'tax legislation', regional: 'regional legislation'
      },
      'de' => {
        legislation: 'die Gesetzgebung', jurisprudence: 'die Rechtsprechung',
        parliamentary: 'die parlamentarischen Vorarbeiten',
        fisconet: 'die Steuergesetzgebung', regional: 'die regionale Gesetzgebung'
      }
    }.freeze

    # The lines a model appends after its analysis: the follow-up hint (light
    # bulb), the privacy tip (warning sign) and the disclaimer, plus the blank
    # and rule lines between them. They are MODEL-written (build_system_prompt
    # asks for "Dit is geen officieel juridisch advies." and the three
    # translations), so the wording is not guaranteed and the disclaimer is
    # recognised by shape rather than by one fixed sentence.
    #
    # The shape is a DEMONSTRATIVE SUBJECT plus the negation: the disclaimer
    # denies that THIS ANSWER is legal advice. Matching the negation alone was
    # too permissive - the same family as the two ART_NUM_RE bugs, a pattern
    # careless about what surrounds the token. "U hebt geen recht op kosteloos
    # juridisch advies." and "You are not entitled to free legal advice." both
    # matched, and the trailing-run walk-back below then placed the notice
    # above a real closing sentence. The failure in the other direction costs
    # nothing: an unrecognised disclaimer only means the notice is appended
    # below it instead of above it.
    RETRIEVAL_NOTICE_FOOTER_LINE = Regexp.union(
      /\A[\s>*_-]*\z/,
      /\A[\s>*_]*(?:\u{1F4A1}|\u{26A0})/,
      /\A[\s>*_]*(?:dit|deze|dat)\b[^\n]{0,30}\bgeen\b[^\n]{0,40}\bjuridisch advies\b/i,
      /\A[\s>*_]*(?:ceci|cela|cette|le présent|la présente)\b[^\n]{0,30}\bpas\b[^\n]{0,40}\b(?:avis|conseil) juridique\b/i,
      /\A[\s>*_]*(?:this|that|the above|it)\b[^\n]{0,30}\bnot\b[^\n]{0,40}\blegal advice\b/i,
      /\A[\s>*_]*(?:dies|das|diese[rs]?)\b[^\n]{0,30}\bkein(?:e|en)?\b[^\n]{0,40}\b(?:Rechtsberatung|Rechtsrat|Rechtsauskunft)\b/i
    ).freeze

    # The bolded opener of each localized notice, used to REMOVE one. The
    # notice lives in result[:answer], which api/conversation_persistence.rb
    # persists verbatim and which comes back to the model as one of the last
    # six messages, so the model can echo it into a LATER answer. That copy is
    # plain prose with no citation, so every guard passes it: a warning firing
    # on healthy behaviour, with no [RetrievalDegraded] line to contradict it.
    RETRIEVAL_NOTICE_LEADS = [
      'Let op: de zoekopdracht was onvolledig.',
      'Attention : la recherche était incomplète.',
      'Please note: the search was incomplete.',
      'Hinweis: Die Suche war unvollständig.'
    ].freeze

    RETRIEVAL_NOTICE_PARAGRAPH = /\A[\s>*_]*#{Regexp.union(RETRIEVAL_NOTICE_LEADS)}/

    # One greppable record per degraded ask. Source names, reasons and
    # numbers only: the question is personal data, and an exception message
    # can echo it.
    def log_retrieval_degradation(sources, degraded, retrieval_searches, search_ms)
      durations = retrieval_searches.filter_map do |source, record|
        next if %w[not_requested not_applicable].include?(record[:status])

        "#{source}:#{record[:duration_ms]}"
      end
      Rails.logger.warn(
        "[RetrievalDegraded] sources=#{sources.join(',')} " \
        "degraded=#{degraded.map { |source, reason| "#{source}:#{reason}" }.join(',')} " \
        "durations_ms=#{durations.join(',')} search=#{search_ms}ms"
      )
    end

    # Source NAMES go to the client (the result hash is serialized as is);
    # the reasons stay in the log. No :error key: the answer is delivered,
    # and :error would turn it into an error bubble without source cards.
    #
    # result[:retrieval_degraded] is also what keeps the invited re-ask clean:
    # api/conversation_persistence.rb (#context_numacs_for) stores no context
    # NUMACs for a result that carries it. Only a healthy result can
    # contribute to the historical ranking hint on a later follow-up.
    # A required statutory source that cannot be shown whole (r47): the
    # existing limited-evidence response with the incomplete-search notice and
    # honest degraded metadata, returned before any further provider call.
    # Counts only in the log, never the question or the text.
    # The end of every admission (r47): a required source that cannot be
    # shown whole, or (root 2026-10-19 21:26:18) an admission that left no
    # usable evidence at all, ends the ask before generation. The no-results
    # check runs before admission, so an emptiness the allowance caused is
    # reported as an incomplete search, never as a completed search that
    # found no rule. Usable: an admitted statutory list, the admitted
    # authoritative pool, an admitted verified-data block, or other_evidence
    # (the case-law and parliamentary lists). Returns the response, or nil to
    # go on.
    def statutory_admission_stop(admission, other_evidence, degraded_sources, retrieval_searches)
      usable = admission.values_at(:articles, :tax_articles, :regional_docs, :authoritative_docs).any?(&:present?) ||
               admission[:facts_admitted] == true || Array(other_evidence).any?(&:present?)
      return nil if admission[:omitted_required].empty? && usable

      statutory_insufficient_response(admission, degraded_sources, retrieval_searches)
    end

    def statutory_insufficient_response(admission, degraded_sources, retrieval_searches)
      Rails.logger.warn("[StatutoryContext] required_omitted=#{admission[:omitted_required].size} " \
                        "pruned=#{admission[:pruned]}: no answer generated")
      result = no_answer_response
      if @include_quality_evidence
        result[:quality_evidence] = ChatbotQualityEvidence.skipped(retrieval_searches: retrieval_searches)
      end
      apply_retrieval_notice!(result, (degraded_sources || {}).merge('legislation' => 'statutory_context_allowance'),
                              lead: true)
    end

    def apply_retrieval_notice!(result, degraded, lead: false)
      # Strip first and unconditionally, so exactly one notice survives and it
      # is this ask's: an echoed copy from the replayed history would otherwise
      # ride along on a healthy answer, or name the previous ask's sources.
      result[:answer] = without_retrieval_notice(result[:answer])
      return result if degraded.blank?

      retry_later = degraded.values.any? { |reason| RETRIEVAL_RETRY_REASONS.include?(reason.to_s) }
      eu_pending = degraded.values.any? { |reason| reason.to_s == 'eu_live_acquisition_pending' }
      result[:answer] = with_retrieval_notice(result[:answer], degraded.keys, lead: lead, retry_later: retry_later,
                                                                              eu_pending: eu_pending)
      result[:retrieval_degraded] = degraded.keys.map(&:to_s)
      result
    end

    # Removes an echoed notice paragraph. Returns the SAME string when there is
    # nothing to remove, so a healthy answer stays byte-identical, and keeps
    # the text untouched when the notice is all there is, rather than
    # delivering an empty answer.
    def without_retrieval_notice(answer)
      return answer unless answer.is_a?(String)

      paragraphs = answer.split(/\n{2,}/)
      kept = paragraphs.grep_v(RETRIEVAL_NOTICE_PARAGRAPH)
      return answer if kept.length == paragraphs.length || kept.empty?

      kept.join("\n\n").strip
    end

    # Above the generic tips, so it reads as part of the answer and not as one
    # more boilerplate line under them. Only the TRAILING run of footer lines
    # is examined, so nothing in the body can match; with no footers (every
    # code-built message) this is a plain append. `lead:` puts it on top
    # instead, for a message that already claims to have searched everything.
    def with_retrieval_notice(answer, sources, lead: false, retry_later: false, eu_pending: false)
      notice = retrieval_notice_text(sources, retry_later: retry_later)
      notice += " #{EU_ACQUISITION_PENDING_NOTES.fetch(@language.to_s, EU_ACQUISITION_PENDING_NOTES.fetch('nl'))}" if eu_pending
      text = answer.to_s
      return text if text.include?(notice)
      return [notice, text].reject(&:blank?).join("\n\n") if lead

      lines = text.split("\n", -1)
      body_length = lines.length
      body_length -= 1 while body_length.positive? && lines[body_length - 1].match?(RETRIEVAL_NOTICE_FOOTER_LINE)

      [
        lines.take(body_length).join("\n").rstrip,
        notice,
        lines.drop(body_length).join("\n").strip
      ].reject(&:blank?).join("\n\n")
    end

    # The closing sentence for RETRIEVAL_RETRY_REASONS, in the notice's own
    # paragraph so that stripping an echoed notice also strips it.
    RETRIEVAL_RETRY_INVITATIONS = {
      'nl' => 'U kunt uw vraag over een ogenblik opnieuw stellen.',
      'fr' => 'Vous pouvez reposer votre question dans un instant.',
      'en' => 'You can ask your question again in a moment.',
      'de' => 'Sie können Ihre Frage in einem Moment erneut stellen.'
    }.freeze

    EU_ACQUISITION_PENDING_NOTES = {
      'nl' => 'Aanvullende EU-bronnen worden op de achtergrond opgehaald en gecontroleerd. Dit antwoord gebruikt alleen de al geverifieerde bronnen; u kunt uw vraag later opnieuw stellen.',
      'fr' => 'Des sources européennes supplémentaires sont récupérées et vérifiées en arrière-plan. Cette réponse utilise uniquement les sources déjà vérifiées ; vous pouvez reposer votre question plus tard.',
      'de' => 'Zusätzliche EU-Quellen werden im Hintergrund abgerufen und überprüft. Diese Antwort verwendet nur bereits überprüfte Quellen; Sie können Ihre Frage später erneut stellen.',
      'en' => 'Additional EU sources are being fetched and checked in the background. This answer uses only sources already verified; you can ask your question again later.'
    }.freeze

    # Added by the controller once it had released the credit reservation of
    # a degraded answer (to-do 6.7). No longer reachable from the ask path:
    # owner policy 2026-10-18 charges a degraded answer whose paid request was
    # sent. Kept for the retired deep-analysis code and for replayed history,
    # which still strips it with the notice paragraph it rides in, so the
    # model can never echo "this answer was free" into a charged one.
    # No model or provider name, no cause.
    RETRIEVAL_FREE_ANSWER_NOTES = {
      'nl' => 'Dit antwoord kostte u geen credit, omdat de zoekopdracht onvolledig was.',
      'fr' => "Cette réponse ne vous a coûté aucun crédit, car la recherche était incomplète.",
      'en' => 'This answer cost you no credit because the search was incomplete.',
      'de' => 'Diese Antwort hat Sie keinen Credit gekostet, weil die Suche unvollständig war.'
    }.freeze

    # Appends the free-answer note to the notice paragraph of `answer`, in
    # `language` (falling back to Dutch like the notice itself). An answer
    # without a notice paragraph is returned untouched: the note only ever
    # rides inside the paragraph that history replay strips, never on its
    # own. A class method because the controller holds the result, not the
    # service, when it decides about the charge.
    def self.with_free_answer_note(answer, language)
      return answer unless answer.is_a?(String)

      note = RETRIEVAL_FREE_ANSWER_NOTES.fetch(language.to_s) { RETRIEVAL_FREE_ANSWER_NOTES.fetch('nl') }
      return answer if answer.include?(note)

      paragraphs = answer.split(/\n{2,}/, -1)
      index = paragraphs.index { |paragraph| paragraph.match?(RETRIEVAL_NOTICE_PARAGRAPH) }
      return answer unless index

      paragraphs[index] = "#{paragraphs[index].rstrip} #{note}"
      paragraphs.join("\n\n")
    end

    # No emoji, article number or link: it is added after the guard chain and
    # must not look like a citation. No cause either: the fan-out establishes
    # only THAT a source was not searched through (see the block comment
    # above), never why. `retry_later:` adds the invitation to ask again.
    def retrieval_notice_text(sources, retry_later: false)
      language = RETRIEVAL_NOTICE_SOURCE_LABELS.key?(@language) ? @language : 'nl'
      labels = RETRIEVAL_NOTICE_SOURCE_LABELS.fetch(language).values_at(*sources.map(&:to_sym)).compact
      # Explicit connectors rather than to_sentence(locale:), which depends on
      # i18n data this app does not ship for every language.
      connector = { 'fr' => ' et ', 'en' => ' and ', 'de' => ' und ' }.fetch(language, ' en ')
      named = [labels[0...-1].join(', ').presence, labels.last].compact.join(connector)

      notice = case language
               when 'fr'
                 "**Attention : la recherche était incomplète.** Une partie de la recherche ne s'est pas terminée : " \
                 "je n'ai pas pu consulter entièrement #{named}, de sorte que cette réponse peut omettre des " \
                 'sources pertinentes.'
               when 'de'
                 '**Hinweis: Die Suche war unvollständig.** Ein Teil der Suche wurde nicht abgeschlossen: ich konnte ' \
                 "#{named} nicht vollständig durchsuchen, diese Antwort kann daher relevante Quellen übersehen."
               when 'en'
                 '**Please note: the search was incomplete.** Part of the search did not finish: I could not fully ' \
                 "search #{named}, so this answer may miss relevant sources."
               else
                 '**Let op: de zoekopdracht was onvolledig.** Een deel van de zoekopdracht is niet afgerond: ik kon ' \
                 "#{named} niet volledig doorzoeken, dus dit antwoord kan relevante bronnen missen."
               end
      retry_later ? "#{notice} #{RETRIEVAL_RETRY_INVITATIONS.fetch(language)}" : notice
    end
  end
end
