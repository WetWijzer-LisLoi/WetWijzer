# frozen_string_literal: true

module LegalChatbot
  # One browser question's paid-AI dispatch evidence (owner policy
  # 2026-10-18: "charge once the provider request was sent"). The controller
  # creates one receipt per ask and hands it explicitly to every client that
  # can send a paid request (answer generation, HyDE, question embedding and
  # both German translations). Each send site calls #before_provider_dispatch!
  # after its own local preflight and connection opening and immediately
  # before writing the request.
  #
  # The first dispatch is admitted by BillingReservation#admit_work_dispatch!
  # under the account's row lock, which also decides the request's real
  # eligibility (account still active, conversation claim still owned) and
  # records the work durably BEFORE the request is written. Any uncertainty
  # there fails closed: no request is sent, and no later attempt of this
  # question may send either. Every dispatch re-checks cancellation. The
  # durable marker precedes the socket write, so a crash between the two
  # charges a question whose packets may never have left the server; that is
  # the owner's chosen conservative side, and it is not proof that the
  # provider accepted or invoiced the request.
  class ProviderWorkReceipt
    # Raised instead of sending: nothing was written to the provider.
    class PreDispatchRefused < StandardError
      attr_reader :reason

      def initialize(reason)
        @reason = reason.to_s
        super("provider request not sent: #{@reason}")
      end
    end

    KINDS = %w[question_embedding hyde generation question_translation answer_translation].freeze
    GENERATION_KIND = 'generation'
    # What a written request to the selected generation model came to (LlmClient#send_provider_request): :rejected,
    # an explicit refusal by the provider (LegalChatbot::ProviderRejection); :succeeded, HTTP 200; :ambiguous, any
    # other status. A send whose response was never read stays :pending.
    GENERATION_OUTCOMES = %i[rejected succeeded ambiguous].freeze

    attr_reader :reservation, :dispatch_count, :first_kind, :kinds, :generation_outcomes

    # reservation: the browser BillingReservation (nil for unbilled service
    # requests, which are tracked in memory only).
    # eligibility: callable taking the locked account and returning true while
    # the request may still start paid work; asked once, inside the admission.
    def initialize(reservation:, eligibility: nil)
      @reservation = reservation
      @eligibility = eligibility
      @mutex = Mutex.new
      @dispatched = false
      @dispatch_count = 0
      @first_kind = nil
      @kinds = [].freeze
      @generation_outcomes = [].freeze
      @cancelled = false
      @refusal = nil
    end

    def before_provider_dispatch!(kind)
      kind = kind.to_s
      raise ArgumentError, "unknown provider work kind: #{kind}" unless KINDS.include?(kind)

      # Deferred, not ignored: a kill or Timeout that arrives while the marker
      # is being recorded is seen by the admission (Thread.pending_interrupt?),
      # which then records nothing, and it fires as soon as this block ends,
      # before any request is written.
      Thread.handle_interrupt(Object => :never) do
        @mutex.synchronize do
          raise PreDispatchRefused, @refusal if @refusal

          refuse!('cancelled') if cancelled?

          unless @dispatched
            refuse!('work_marker_unavailable') unless admit(kind)
            @first_kind = kind
            @dispatched = true
          end
          @dispatch_count += 1
          # Replaced whole, never changed in place, so readers need no lock.
          @kinds = (@kinds | [kind]).freeze
          # Every written generation request is one send, Azure's retried 429s included (Sol 07:54:30Z).
          @generation_outcomes = (@generation_outcomes + [:pending]).freeze if kind == GENERATION_KIND
        end
      end
      true
    end

    # The read response of the latest generation send (sends to the generation model are sequential, in the
    # question's query thread). False when no send is pending: nothing is invented for a response without a send.
    def generation_send_answered!(outcome)
      raise ArgumentError, "unknown generation outcome: #{outcome.inspect}" unless GENERATION_OUTCOMES.include?(outcome)

      @mutex.synchronize do
        index = @generation_outcomes.rindex(:pending)
        next false unless index

        outcomes = @generation_outcomes.dup
        outcomes[index] = outcome
        @generation_outcomes = outcomes.freeze
        true
      end
    end

    # Settlement change of 1.1.122 (owner "do it" 2026-11-28; Sol 07:54:30Z): true only when at least one request was
    # written to the selected generation model and every one was explicitly rejected. A pending send (its response
    # never read: a timeout, a reset, a kill), an ambiguous status or a success makes it false. HyDE, the embedding and
    # both German translations share this receipt and never count. Read it once the question's query thread has ended.
    def generation_rejected_throughout?
      outcomes = @generation_outcomes
      outcomes.any? && outcomes.all?(:rejected)
    end

    # Called by the controller's supervisor or outer rescue, from another
    # thread: never blocks, so the supervisor's bounded termination stays
    # bounded. A later dispatch attempt in a still-running thread is refused;
    # work already sent stands.
    def cancel!
      @cancelled = true
    end

    def cancelled?
      @cancelled || Thread.current[:chatbot_cancelled] == true
    end

    # Non-blocking as well: the request thread reads it while the query
    # thread may be inside an admission.
    def dispatched?
      @dispatched
    end

    # Owner decision 2026-11-24 (Sol 18:07:56Z): a question that WetWijzer's
    # own budget cap stops before any request to the selected generation model
    # is written costs nothing, even after its embedding. This tells whether
    # such a request was admitted for this question (recorded before its
    # write, like every dispatch). Non-blocking, as #dispatched? is.
    def generation_dispatched?
      @kinds.include?('generation')
    end

    private

    def refuse!(reason)
      @refusal = reason
      raise PreDispatchRefused, reason
    end

    # True when this question's first paid request may be written. Without a
    # reservation (service traffic) only cancellation is checked. Any failure
    # of the admission (storage, lock wait limit, the eligibility check) is a
    # refusal, never an untracked request. Cancellation is read again after
    # the eligibility check, which may have waited, and once more by the
    # admission at its commit boundary: a cancel! that lands anywhere before
    # the marker commits records nothing.
    # The accounts and chatbot connections the admission needs are leased
    # first, with a bounded and cancellable wait, and released right after
    # it: a provider call takes up to minutes, and a query thread must not
    # hold a lane connection for it, nor wait a pool's full checkout timeout
    # inside a deferred-interrupt region.
    def admit(kind)
      return !cancelled? unless @reservation

      outcome = ConversationStorageBoundary.with_bounded_lane_connections(cancelled: -> { cancelled? }) do
        @reservation.admit_work_dispatch!(kind: kind, abandoned: -> { cancelled? }) do |account|
          next false if cancelled?
          next false unless @eligibility.nil? || @eligibility.call(account) == true

          !cancelled?
        end
      end
      outcome == :admitted
    rescue StandardError => e
      Rails.logger.error("[ProviderWork] dispatch admission failed: #{e.class}")
      false
    end
  end
end
