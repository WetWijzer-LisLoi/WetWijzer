# frozen_string_literal: true

# Durable chatbot-request accounting in the accounts database. The legacy class
# name is retained because partner and browser traffic share the same ledger.
# The reservation row and matching credit/quota mutation always commit in one
# transaction, so settlement/refund transitions can be retried after exceptions.
class BillingReservation < AccountRecord
  # Renamed from PartnerBillingReservation on 2026-08-08: this was never partner-specific -
  # it backs WetWijzer\'s own billing. Migration 20260808120000 renamed the
  # table (partner_billing_reservations -> billing_reservations) and its indexes.
  #
  # Owner policy 2026-10-18: a browser question is charged once a paid AI
  # request for it was sent. work_dispatched_at records that durably, BEFORE the
  # request is written (see LegalChatbot::ProviderWorkReceipt). Once it is set,
  # no inverse transition returns the credits: refund!, abort_delivery! and the
  # stale reconcilers settle the work instead, while delivery_state keeps
  # saying truthfully whether an answer was delivered, aborted or never begun.
  # Rows written before the column existed keep NULL and their old semantics.

  class ReservationUnavailable < StandardError; end
  class RefundFailed < StandardError; end
  class ReconciliationIncomplete < StandardError; end

  # LegalChatbotService has a hard 180-second ceiling. Five minutes leaves a
  # generous scheduler/logging grace while still recovering abandoned rows on
  # the user's next partner request.
  STALE_AFTER = 5.minutes
  RECONCILIATION_BATCH_SIZE = 25
  GLOBAL_RECONCILIATION_BATCH_SIZE = 100
  ANALYTICS_RECONCILIATION_BATCH_SIZE = 100
  BROWSER_APP_PREFIX = 'browser_chatbot:'
  BROWSER_APP_LIKE_PATTERN = "#{ActiveRecord::Base.sanitize_sql_like(BROWSER_APP_PREFIX)}%"

  CREDIT_KIND = 'credits'
  DEEP_QUOTA_KIND = 'deep_quota'
  INCLUDED_QUOTA_KIND = 'included_quota'
  KINDS = [CREDIT_KIND, DEEP_QUOTA_KIND, INCLUDED_QUOTA_KIND].freeze

  RESERVED_STATUS = 'reserved'
  SETTLED_STATUS = 'settled'
  REFUNDED_STATUS = 'refunded'
  STATUSES = [RESERVED_STATUS, SETTLED_STATUS, REFUNDED_STATUS].freeze

  DELIVERY_PENDING_STATE = 'pending'
  DELIVERY_COMPLETED_STATE = 'completed'
  DELIVERY_ABORTED_STATE = 'aborted'
  DELIVERY_STATES = [DELIVERY_PENDING_STATE, DELIVERY_COMPLETED_STATE, DELIVERY_ABORTED_STATE].freeze

  belongs_to :user

  before_validation :assign_reservation_token, on: :create

  validates :reservation_token, presence: true, uniqueness: true
  validates :reservation_kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :amount, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :delivery_state, inclusion: { in: DELIVERY_STATES }, allow_nil: true
  validates :delivery_token, :delivery_started_at, presence: true, if: -> { delivery_state.present? }
  validates :quota_month, format: { with: /\A\d{4}-(?:0[1-9]|1[0-2])\z/ }, if: :quota_limited?
  validates :quota_generation, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, if: :deep_quota?
  validates :intelligence_level, presence: true, if: :included_quota?

  scope :unsettled, -> { where(status: RESERVED_STATUS) }
  scope :settled_credits, -> { where(status: SETTLED_STATUS, reservation_kind: CREDIT_KIND) }
  scope :browser_chat, -> { where("app LIKE ? ESCAPE '\\'", BROWSER_APP_LIKE_PATTERN) }
  scope :awaiting_analytics_projection, -> { where(analytics_projected_at: nil) }

  def self.reconcile_stale_for_user!(user, now: Time.current)
    relation = stale_reconciliation_scope(now: now).where(user_id: user.id)
    reservation_ids = relation.limit(RECONCILIATION_BATCH_SIZE).pluck(:id)

    reconciled = reservation_ids.count do |reservation_id|
      reservation = find(reservation_id)
      reservation.reconcile_stale_row!(reason: 'stale_unsettled_reconciliation')
    end

    # Never let a user start more provider work while an older unresolved
    # backlog remains. The bounded batch prevents one request from doing
    # unbounded cleanup; a later retry continues with the next batch.
    if relation.exists?
      raise ReconciliationIncomplete,
            "more than #{RECONCILIATION_BATCH_SIZE} stale partner reservations require reconciliation"
    end

    user.reload if reconciled.positive?
    reconciled
  end

  # Periodic bounded recovery for idle accounts. Each reservation performs its
  # own idempotent CAS/transaction, so one failed row does not roll back rows
  # already repaired. A remaining backlog is reported and left for the next
  # scheduled batch rather than making the job unbounded.
  def self.reconcile_stale!(now: Time.current, limit: GLOBAL_RECONCILIATION_BATCH_SIZE)
    limit = Integer(limit)
    raise ArgumentError, 'reconciliation limit must be positive' unless limit.positive?

    relation = stale_reconciliation_scope(now: now)
    reservation_ids = relation.limit(limit).pluck(:id)
    reconciled = 0
    failed = 0

    reservation_ids.each do |reservation_id|
      reservation = find_by(id: reservation_id)
      next unless reservation&.reserved?

      reconciled += 1 if reservation.reconcile_stale_row!(reason: 'global_stale_reconciliation')
    rescue StandardError => e
      failed += 1
      Rails.logger.error(
        "Stale billing reservation reconciliation failed " \
        "(reservation_id=#{reservation_id}, error=#{e.class})"
      )
    end

    {
      selected: reservation_ids.length,
      reconciled: reconciled,
      failed: failed,
      backlog: relation.exists?
    }
  end

  # One stale row's terminal transition, reported truthfully: an admitted
  # included attempt and a pending delivery settle; dispatched paid browser
  # work is retained as a work-only settlement (owner policy 2026-10-18, no
  # delivery is invented); anything else is refunded. True when the row
  # reached its terminal state now (or already had), so the reconcilers count
  # retained work as reconciled rather than as a refund that did not happen.
  def reconcile_stale_row!(reason:)
    return settle! if included_quota? || delivery_pending?

    if browser_work_tracked? && reserved? && work_dispatched? && !blocked_generation_pending? && !rejected_generation_pending?
      # Sol 2026-11-24 22:49:20Z: an unreadable note is not an absent one. The row is neither charged nor refunded on
      # this pass; it stays for the next one (the per-user reconciliation reports it as not yet reconciled, so that
      # user's next question is refused as billing_reconciliation_unavailable until the note can be read). A noted
      # obligation that could not be written to the row in time is recorded now, and given once. The rejected-generation
      # note is read only when the blocked one does not settle the row.
      case blocked_generation_note_state
      when :unreadable
        return defer_for_unreadable_note!
      when :noted
        return refund!(reason: reason).tap { |refunded| clear_blocked_generation_note! if refunded } if mark_blocked_generation!
      end
      case rejected_generation_note_state
      when :unreadable
        return defer_for_unreadable_note!
      when :noted
        return refund!(reason: reason).tap { |refunded| clear_rejected_generation_note! if refunded } if mark_rejected_generation!
      end
      # Sol 2026-11-28 07:55:01Z: a process lost between the provider's rejection and its first durable record (the
      # note, then the mark) leaves only the dispatch marker. That question is charged here: the remaining window.
      Rails.logger.info("Stale browser reservation retained after provider dispatch (reason=#{reason})")
      return retain_work!
    end

    # Also the row that owes a waived refund (mark_blocked_generation!, mark_rejected_generation!): refund! gives it,
    # once, and a note the waiver left (its own refund had failed) goes with it.
    refund!(reason: reason).tap do |refunded|
      next unless refunded

      clear_blocked_generation_note!
      clear_rejected_generation_note!
    end
  end

  def defer_for_unreadable_note!
    Rails.logger.warn("Stale browser reservation deferred: its refund note could not be read (reservation #{id})")
    false
  end

  # Deterministically rebuild the analytics projection from the accounts
  # ledger. The projected marker lives beside the authoritative settlement, so
  # a crash after either database write is safe to retry without duplication.
  def self.reconcile_settled_browser_analytics!(limit: ANALYTICS_RECONCILIATION_BATCH_SIZE)
    reservation_ids = settled_credits.browser_chat.awaiting_analytics_projection
                                     .order(:settled_at, :id)
                                     .limit(limit)
                                     .pluck(:id)
    project_analytics_reservation_ids!(reservation_ids)
  end

  def self.reconcile_settled_browser_analytics_for_user!(user, limit: RECONCILIATION_BATCH_SIZE)
    relation = settled_credits.browser_chat.awaiting_analytics_projection
                              .where(user_id: user.id)
                              .order(:settled_at, :id)
    reservation_ids = relation.limit(limit).pluck(:id)
    projected = project_analytics_reservation_ids!(reservation_ids)

    if relation.exists?
      raise ReconciliationIncomplete,
            "more than #{limit} settled browser reservations require analytics projection"
    end

    projected
  end

  # Revenue/reporting callers that need the authoritative amount should use the
  # settled ledger rather than trusting the eventually consistent projection.
  def self.settled_credit_total(from: nil, to: nil, browser_only: false, user: nil)
    relation = settled_credits
    relation = relation.browser_chat if browser_only
    relation = relation.where(user_id: user.id) if user
    relation = relation.where(settled_at: from...) if from
    relation = relation.where(settled_at: ...to) if to
    relation.sum(:amount)
  end

  def self.reserve_credits!(user:, amount:, app:, intelligence_level:, model:)
    amount = Integer(amount)
    raise ArgumentError, 'credit reservation amount must be positive' unless amount.positive?

    transaction do
      reservation = create!(
        user: user,
        reservation_kind: CREDIT_KIND,
        amount: amount,
        app: app,
        intelligence_level: intelligence_level,
        model: model
      )

      # Account erasure fences active=false in this same database. Put that
      # fence and the balance predicate in the deduction's single guarded UPDATE
      # so admission cannot race between a separate active? read and mutation.
      updated = User.where(id: user.id, active: true)
                    .where('credits >= ?', amount)
                    .update_all(
                      [
                        'credits = credits - ?, credit_balance_version = credit_balance_version + 1, updated_at = ?',
                        amount,
                        Time.current
                      ]
                    )
      unless updated == 1
        raise ReservationUnavailable, 'insufficient credits'
      end

      user.reload
      user.increment_usage!
      reservation
    end
  rescue ReservationUnavailable
    nil
  end

  def self.reserve_deep_quota!(user:, quota_month:, quota_generation:, app:, model:)
    month_start, next_month_start = quota_window(quota_month)

    transaction do
      reservation = create!(
        user: user,
        reservation_kind: DEEP_QUOTA_KIND,
        app: app,
        model: model,
        quota_month: quota_month,
        quota_generation: quota_generation
      )

      updated = User.where(id: user.id, active: true, deep_analysis_quota_generation: quota_generation)
                    .where(deep_analyses_reset_at: month_start...next_month_start)
                    .where('COALESCE(deep_analyses_used, 0) < COALESCE(monthly_deep_limit, 0)')
                    .update_all(
                      [
                        'deep_analyses_used = COALESCE(deep_analyses_used, 0) + 1, updated_at = ?',
                        Time.current
                      ]
                    )
      raise ReservationUnavailable, 'deep-analysis quota unavailable' unless updated == 1

      user.reload
      reservation
    end
  rescue ReservationUnavailable
    nil
  end

  # Monthly partner inclusion is an admitted-attempt ledger, not a refundable
  # result counter. One guarded INSERT ... SELECT both verifies active=true and
  # enforces the per-user/month/intelligence limit. Every admitted row counts,
  # regardless of app or terminal status, so cache loss, provider failure and a
  # killed worker can never grant the slot again.
  def self.reserve_included_quota!(user:, limit:, quota_month:, app:, intelligence_level:, model:, now: Time.current)
    user_id = Integer(user.id)
    limit = Integer(limit)
    intelligence_level = intelligence_level.to_s
    raise ArgumentError, 'included quota intelligence level is required' if intelligence_level.blank?

    quota_window(quota_month)
    return nil unless limit.positive?

    reservation_token = SecureRandom.uuid
    connection = self.connection
    reservations = connection.quote_table_name(table_name)
    users = connection.quote_table_name(User.table_name)
    values = {
      token: connection.quote(reservation_token),
      kind: connection.quote(INCLUDED_QUOTA_KIND),
      status: connection.quote(RESERVED_STATUS),
      app: connection.quote(app.to_s),
      intelligence: connection.quote(intelligence_level),
      model: connection.quote(model.to_s),
      month: connection.quote(quota_month.to_s),
      now: connection.quote(now),
      user_id: connection.quote(user_id),
      limit: connection.quote(limit)
    }

    inserted = connection.update(<<~SQL.squish, 'Reserve included partner quota')
      INSERT INTO #{reservations}
        (reservation_token, user_id, reservation_kind, status, amount, app,
         intelligence_level, model, quota_month, quota_generation, created_at, updated_at)
      SELECT #{values[:token]}, users.id, #{values[:kind]}, #{values[:status]}, 0,
             #{values[:app]}, #{values[:intelligence]}, #{values[:model]},
             #{values[:month]},
             (
               SELECT COALESCE(MAX(included_slot.quota_generation), 0) + 1
               FROM #{reservations} included_slot
               WHERE included_slot.user_id = users.id
                 AND included_slot.reservation_kind = #{values[:kind]}
                 AND included_slot.quota_month = #{values[:month]}
                 AND included_slot.intelligence_level = #{values[:intelligence]}
             ),
             #{values[:now]}, #{values[:now]}
      FROM #{users} users
      WHERE users.id = #{values[:user_id]} AND users.active = #{connection.quoted_true}
        AND (
          SELECT COUNT(*)
          FROM #{reservations} included
          WHERE included.user_id = users.id
            AND included.reservation_kind = #{values[:kind]}
            AND included.quota_month = #{values[:month]}
            AND included.intelligence_level = #{values[:intelligence]}
        ) < #{values[:limit]}
      LIMIT 1
    SQL

    return nil unless inserted == 1

    find_by!(reservation_token: reservation_token)
  rescue ActiveRecord::RecordNotUnique
    retry
  end

  def self.included_quota_used(user:, quota_month:, intelligence_level:)
    where(
      user_id: user.id,
      reservation_kind: INCLUDED_QUOTA_KIND,
      quota_month: quota_month.to_s,
      intelligence_level: intelligence_level.to_s
    ).count
  end

  # Begin an owner-scoped delivery before any answer/history persistence. A
  # killed worker leaves a durable `pending` row which generic recovery settles
  # rather than refunding a possibly delivered or retrievable answer. Only the
  # holder of the random token may abort after proving non-delivery.
  def begin_delivery!(now: Time.current)
    token = delivery_token.presence || SecureRandom.uuid
    # A row that owes a rejected-generation refund (mark_rejected_generation!) begins no delivery: once that waiver is
    # recorded it wins (Sol 2026-11-28 07:54:30Z). A delivery begun first wins instead, as the mark requires a row
    # without one. Blocked-generation rows keep their settlement unchanged (Sol 10:13:36Z).
    transitioned = self.class.where(
      id: id,
      status: RESERVED_STATUS,
      delivery_state: nil,
      delivery_token: nil
    ).where('refund_reason IS NULL OR refund_reason <> ?', REJECTED_GENERATION_REASON).update_all(
      delivery_state: DELIVERY_PENDING_STATE,
      delivery_token: token,
      delivery_started_at: now,
      updated_at: now
    )
    if transitioned == 1
      self.delivery_state = DELIVERY_PENDING_STATE
      self.delivery_token = token
      self.delivery_started_at = now
      self.updated_at = now
      return token
    end

    persisted_status, persisted_state, persisted_token, persisted_started_at = self.class.where(id: id).pick(
      :status,
      :delivery_state,
      :delivery_token,
      :delivery_started_at
    )
    self.status = persisted_status if persisted_status
    self.delivery_state = persisted_state
    self.delivery_token = persisted_token
    self.delivery_started_at = persisted_started_at
    return token if persisted_token == token &&
                    [RESERVED_STATUS, SETTLED_STATUS].include?(persisted_status) &&
                    [DELIVERY_PENDING_STATE, DELIVERY_COMPLETED_STATE].include?(persisted_state)

    nil
  end

  def complete_delivery!(token:, now: Time.current)
    token = token.to_s
    raise RefundFailed, 'delivery token is required' if token.blank?

    transitioned = self.class.where(
      id: id,
      status: RESERVED_STATUS,
      delivery_state: DELIVERY_PENDING_STATE,
      delivery_token: token
    ).update_all(
      status: SETTLED_STATUS,
      delivery_state: DELIVERY_COMPLETED_STATE,
      settled_at: now,
      updated_at: now
    )
    if transitioned == 1
      self.status = SETTLED_STATUS
      self.delivery_state = DELIVERY_COMPLETED_STATE
      self.delivery_token = token
      self.settled_at = now
      self.updated_at = now
      return true
    end

    persisted_status, persisted_state, persisted_token = self.class.where(id: id).pick(
      :status,
      :delivery_state,
      :delivery_token
    )
    self.status = persisted_status if persisted_status
    self.delivery_state = persisted_state
    self.delivery_token = persisted_token
    persisted_status == SETTLED_STATUS &&
      persisted_state == DELIVERY_COMPLETED_STATE &&
      ActiveSupport::SecurityUtils.secure_compare(persisted_token.to_s, token)
  end

  # Owner policy 2026-10-18. Admits the FIRST paid AI request of this browser
  # question and records it durably, in one accounts transaction that holds
  # this row's lock and then the account's row lock: the lock every history
  # writer, consent or key change (ConversationStorageBoundary) and explicit
  # clear takes. The block sees the locked account and says whether the
  # request may still start paid work (the conversation claim). A clear that
  # committed first is therefore seen here, and a clear that is waiting sees
  # the marker. Lock order is reservation, then account, the order of
  # refund! and abort_delivery! (this row, then the balance), so the two
  # cannot deadlock. Nothing here touches a provider; the lock is released
  # before any request is written. Only browser credit reservations carry
  # the marker; partner, quota and service rows keep their own semantics.
  #
  # Returns :admitted, or :refused when the row is no longer reserved (a
  # refund won the race), the account is gone or inactive, the block refuses,
  # the abandoned callable says the question was cancelled meanwhile, or an
  # asynchronous interruption deferred by the caller (the supervisor's kill,
  # a Timeout) is already pending: then nothing is recorded and no request
  # may be written.
  def admit_work_dispatch!(kind:, abandoned: nil, now: Time.current)
    raise ArgumentError, 'only browser credit reservations record provider work' unless browser_work_tracked?

    kind = kind.to_s.first(40)
    admitted = false
    # requires_new: the Rollback below must undo the marker even when a caller
    # (a transactional test, a wrapping job) already holds a transaction.
    self.class.transaction(requires_new: true) do
      self.class.bound_lock_wait!
      persisted_status, persisted_work_at = self.class.where(id: id).lock.pick(:status, :work_dispatched_at)
      next unless persisted_status == RESERVED_STATUS

      account = User.lock.find_by(id: user_id)
      next unless account&.active?

      # The same gate every history writer, consent or key change and
      # explicit clear holds (a real write lock on SQLite as well).
      ConversationStorageBoundary.hold_write_gate!(account)
      next if block_given? && yield(account) != true

      if persisted_work_at.nil?
        updated = self.class.where(id: id, status: RESERVED_STATUS, work_dispatched_at: nil)
                      .update_all(work_dispatched_at: now, work_dispatch_kind: kind, updated_at: now)
        next unless updated == 1
      end
      # The caller defers interruptions while it records the dispatch. One
      # that arrived meanwhile fires right after this transaction, before the
      # request is written: nothing was sent, so nothing may stay recorded.
      # A cancellation that arrived during the (possibly slow) block is the
      # same case without a kill.
      raise ActiveRecord::Rollback if Thread.pending_interrupt? || abandoned&.call == true

      self.work_dispatched_at = persisted_work_at || now
      self.work_dispatch_kind ||= kind
      self.updated_at = now if persisted_work_at.nil?
      admitted = true
    end
    admitted ? :admitted : :refused
  end

  # The longest an admission waits for its two row locks on PostgreSQL (the
  # accounts lane in production); SET LOCAL ends with the transaction. The
  # streaming supervisor kills a query thread and joins it for one second,
  # so a thread blocked here must come back on its own, soon, and refuse.
  LOCK_WAIT_LIMIT_MS = 5_000

  def self.bound_lock_wait!
    return unless connection.adapter_name.casecmp?('postgresql')

    connection.execute("SET LOCAL lock_timeout = #{LOCK_WAIT_LIMIT_MS}")
  end

  # The durable answer, never the in-memory object: the marker may have been
  # written by the request's query thread.
  def reload_work_dispatch!
    persisted_at, persisted_kind = self.class.where(id: id).pick(:work_dispatched_at, :work_dispatch_kind)
    self.work_dispatched_at = persisted_at
    self.work_dispatch_kind = persisted_kind
    persisted_at.present?
  end

  # Work-only settlement: the question's paid work was dispatched but no
  # answer delivery was begun (an error result, a fenced or cleared request).
  # Settles without minting a delivery token, so delivery_state stays NULL and
  # never claims a delivery that did not happen. A row with a pending delivery
  # must resolve that delivery first (complete_delivery! or abort_delivery!).
  def retain_work!(now: Time.current)
    raise ArgumentError, 'only browser credit reservations retain provider work' unless browser_work_tracked?

    # A row that owes a waived refund (mark_blocked_generation!, mark_rejected_generation!) is never charged here.
    transitioned = self.class.where(id: id, status: RESERVED_STATUS, delivery_state: nil, delivery_token: nil)
                       .where.not(work_dispatched_at: nil)
                       .where('refund_reason IS NULL OR refund_reason NOT IN (?)', WAIVED_GENERATION_REASONS)
                       .update_all(status: SETTLED_STATUS, settled_at: now, updated_at: now)
    if transitioned == 1
      self.status = SETTLED_STATUS
      self.settled_at = now
      self.updated_at = now
      return true
    end

    persisted_status = self.class.where(id: id).pick(:status)
    self.status = persisted_status if persisted_status
    persisted_status == SETTLED_STATUS
  end

  # The caller chooses its delivery boundary (the browser flow settles only
  # after render/write succeeds). Calling settle! again is harmless; a
  # reservation already refunded cannot settle.
  def settle!
    settled_time = Time.current
    # Never a row that owes a rejected-generation refund: refund! gives it (Sol 2026-11-28 07:54:30Z). Blocked-generation
    # rows keep their settlement unchanged (Sol 10:13:36Z).
    eligible = self.class.where(id: id, status: RESERVED_STATUS)
                   .where('refund_reason IS NULL OR refund_reason <> ?', REJECTED_GENERATION_REASON)
    transitioned = eligible.update_all(
      [
        'status = ?, settled_at = ?, delivery_state = CASE WHEN delivery_state = ? THEN ? ELSE delivery_state END, updated_at = ?',
        SETTLED_STATUS,
        settled_time,
        DELIVERY_PENDING_STATE,
        DELIVERY_COMPLETED_STATE,
        settled_time
      ]
    )
    if transitioned == 1
      self.status = SETTLED_STATUS
      self.delivery_state = DELIVERY_COMPLETED_STATE if delivery_state == DELIVERY_PENDING_STATE
      self.settled_at = settled_time
      self.updated_at = settled_time
      return true
    end

    # A zero-row CAS may be an idempotent retry. Only that path needs a read;
    # never let a fallible reload after a successful commit turn delivery into
    # an apparent settlement failure.
    persisted_status = self.class.where(id: id).pick(:status)
    self.status = persisted_status if persisted_status
    persisted_status == SETTLED_STATUS
  end

  # The state transition and inverse balance/quota mutation share one accounts
  # transaction. If the inverse mutation raises before commit, the row remains
  # `reserved`, making a later refund! call safe and necessary. After commit,
  # further calls are no-ops and can never apply a second refund.
  def refund!(reason: nil)
    # Included attempts are intentionally non-refundable once admitted. Treat a
    # generic refund/recovery call as terminal settlement, never slot release.
    return settle! if included_quota?
    refunded_time = nil
    persisted_status = nil
    persisted_delivery_state = nil
    persisted_delivery_token = nil
    persisted_work_at = nil
    retained_delivery = false
    retained_work = false
    retained_settled_at = nil
    outcome = self.class.transaction do
      persisted_status, persisted_delivery_state, persisted_delivery_token, persisted_work_at, persisted_reason, persisted_kind =
        self.class.where(id: id).lock.pick(:status, :delivery_state, :delivery_token, :work_dispatched_at, :refund_reason,
                                           :work_dispatch_kind)
      # The durable obligation of a question our own budget stopped before its generation (mark_blocked_generation!),
      # or whose every generation request the provider rejected (mark_rejected_generation!): every caller of refund!,
      # the stale reconcilers included, returns its credits instead of keeping the work.
      blocked = persisted_reason == BLOCKED_GENERATION_REASON && persisted_kind != GENERATION_WORK_KIND
      rejected = persisted_reason == REJECTED_GENERATION_REASON
      waived = blocked || rejected
      reason = persisted_reason if waived

      case persisted_status
      when REFUNDED_STATUS
        true
      when SETTLED_STATUS
        false
      when RESERVED_STATUS
        if persisted_delivery_state == DELIVERY_PENDING_STATE
          settled_time = Time.current
          transitioned = self.class.where(
            id: id,
            status: RESERVED_STATUS,
            delivery_state: DELIVERY_PENDING_STATE,
            delivery_token: persisted_delivery_token
          ).update_all(
            status: SETTLED_STATUS,
            delivery_state: DELIVERY_COMPLETED_STATE,
            settled_at: settled_time,
            updated_at: settled_time
          )
          raise RefundFailed, 'delivery intent changed during settlement' unless transitioned == 1

          retained_delivery = true
          retained_settled_at = settled_time
          next false
        end

        unless persisted_delivery_state.nil? && persisted_delivery_token.nil?
          raise RefundFailed, "invalid reserved delivery state: #{persisted_delivery_state.inspect}"
        end

        # Paid browser work was already dispatched for this question: no
        # caller (error branch, fence, outer rescue, stale reconciler) may
        # return the credits. Settle the work without inventing a delivery.
        if persisted_work_at.present? && browser_work_tracked? && !waived
          settled_time = Time.current
          transitioned = self.class.where(id: id, status: RESERVED_STATUS, delivery_state: nil, delivery_token: nil)
                             .where.not(work_dispatched_at: nil)
                             .update_all(status: SETTLED_STATUS, settled_at: settled_time, updated_at: settled_time)
          raise RefundFailed, 'reservation state changed during work retention' unless transitioned == 1

          Rails.logger.info("Browser chatbot refund refused after provider dispatch (reason=#{reason.to_s.first(100)})")
          retained_work = true
          retained_settled_at = settled_time
          next false
        end

        refunded_time = Time.current
        transitioned = self.class.where(
          id: id,
          status: RESERVED_STATUS,
          delivery_state: nil,
          delivery_token: nil
        ).update_all(
          status: REFUNDED_STATUS,
          refunded_at: refunded_time,
          refund_reason: reason.to_s.first(100).presence,
          updated_at: refunded_time
        )
        raise RefundFailed, 'reservation state changed during refund' unless transitioned == 1

        credit? ? apply_credit_refund! : apply_deep_quota_release!
        true
      else
        raise RefundFailed, "unknown reservation state: #{persisted_status.inspect}"
      end
    end

    if outcome
      self.status = REFUNDED_STATUS
      self.refunded_at = refunded_time if refunded_time
      self.refund_reason = reason.to_s.first(100).presence if refunded_time
      self.updated_at = refunded_time if refunded_time
    elsif persisted_status == SETTLED_STATUS
      self.status = SETTLED_STATUS
    elsif retained_delivery
      self.status = SETTLED_STATUS
      self.delivery_state = DELIVERY_COMPLETED_STATE
      self.settled_at = retained_settled_at
    elsif retained_work
      self.status = SETTLED_STATUS
      self.work_dispatched_at ||= persisted_work_at
      self.settled_at = retained_settled_at
    end
    outcome
  end

  GENERATION_WORK_KIND = 'generation'
  BLOCKED_GENERATION_REASON = 'budget_blocked_generation'
  # Settlement change of 1.1.122 (owner "do it" 2026-11-28; Sol 07:54:30Z and 07:55:01Z): every request this question
  # wrote to the selected generation model was explicitly rejected by the provider and nothing was delivered.
  REJECTED_GENERATION_REASON = 'provider_rejected_generation'
  # The refund obligations recorded on a reserved row before they are given: retain_work! never charges such a row,
  # and refund! gives the refund once, whoever calls it.
  WAIVED_GENERATION_REASONS = [BLOCKED_GENERATION_REASON, REJECTED_GENERATION_REASON].freeze

  # The first, committed step of the rejected-generation waiver, as mark_blocked_generation! is for the blocked one,
  # without its first-kind condition: the rejected generation was dispatched, so the row records work. True when the
  # row now owes that refund, or already gave it; false for a row with a delivery (a delivery begun first wins), a
  # settled row and a row without recorded work.
  def mark_rejected_generation!(now: Time.current)
    raise ArgumentError, 'only browser credit reservations carry dispatch evidence' unless browser_work_tracked?

    marked = self.class.where(id: id, status: RESERVED_STATUS, delivery_state: nil, delivery_token: nil)
                 .where.not(work_dispatched_at: nil)
                 .where('refund_reason IS NULL OR refund_reason = ?', REJECTED_GENERATION_REASON)
                 .update_all(refund_reason: REJECTED_GENERATION_REASON, updated_at: now)
    persisted_status, persisted_reason = self.class.where(id: id).pick(:status, :refund_reason)
    self.status = persisted_status if persisted_status
    self.refund_reason = persisted_reason
    marked == 1 || persisted_status == REFUNDED_STATUS ||
      (persisted_status == RESERVED_STATUS && persisted_reason == REJECTED_GENERATION_REASON)
  end

  # A reserved row whose rejected-generation refund is recorded but not yet given (the client is told it is pending).
  def rejected_generation_pending?
    reserved? && refund_reason == REJECTED_GENERATION_REASON
  end

  # Sol 2026-11-24 21:28:20Z: the zero charge of a question our own budget stopped before its generation must survive a
  # failed refund write and a restart. This first, committed step records that obligation on the row (refund_reason
  # stays nil on every other reserved row): refund! then returns the credits whoever calls it, the stale reconcilers
  # included, and retain_work! never charges it. True when the row now owes that refund, or already gave it; false for a
  # row whose first recorded work was a generation, a row with a delivery and a settled row.
  def mark_blocked_generation!(now: Time.current)
    raise ArgumentError, 'only browser credit reservations carry dispatch evidence' unless browser_work_tracked?

    marked = self.class.where(id: id, status: RESERVED_STATUS, delivery_state: nil, delivery_token: nil)
                 .where('work_dispatch_kind IS NULL OR work_dispatch_kind <> ?', GENERATION_WORK_KIND)
                 .update_all(refund_reason: BLOCKED_GENERATION_REASON, updated_at: now)
    persisted_status, persisted_reason = self.class.where(id: id).pick(:status, :refund_reason)
    self.status = persisted_status if persisted_status
    self.refund_reason = persisted_reason
    marked == 1 || persisted_status == REFUNDED_STATUS ||
      (persisted_status == RESERVED_STATUS && persisted_reason == BLOCKED_GENERATION_REASON)
  end

  # A reserved row whose blocked-generation refund is recorded but not yet given (the client is told it is pending).
  def blocked_generation_pending?
    reserved? && refund_reason == BLOCKED_GENERATION_REASON
  end

  # Sol 2026-11-24 22:16:54Z: the obligation must outlive the case where not even mark_blocked_generation! can be
  # written. Before any accounts write, the waiver keeps it as a note: one small file per reservation under
  # storage/billing_notes, a directory production keeps across restarts and deploys. The stale reconcilers read it for
  # a row still reserved, record the mark and give the refund once, and the note goes when the refund is given.
  #
  # A plain file and not the Rails cache (Sol 22:49:20Z): the cache's file store answers a failed read as a miss
  # (ActiveSupport 8.1 FileStore#read_serialized_entry rescues every error and returns nil), so an unreadable note could
  # not be told from an absent one. File.stat raises Errno::ENOENT for a missing note and another error for a failed read.
  class_attribute :blocked_generation_note_root, instance_accessor: false, default: nil

  def self.blocked_generation_note_dir
    Pathname(blocked_generation_note_root || Rails.root.join('storage', 'billing_notes'))
  end

  def self.blocked_generation_note_path(id) = blocked_generation_note_dir.join("blocked_generation_refund_owed_#{Integer(id)}")

  # The one lookup of a note: a seam, so a test can make a single lookup fail as a real read error does.
  def self.blocked_generation_note_stat(path) = File.stat(path)

  # True when the note is on disk.
  def note_blocked_generation!(now: Time.current)
    path = self.class.blocked_generation_note_path(id)
    FileUtils.mkdir_p(path.dirname)
    File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o640) do |file|
      file.write("reservation_id=#{id} user_id=#{user_id} noted_at=#{now.utc.iso8601}\n")
      file.fsync
    end
    true
  rescue StandardError => e
    Rails.logger.error("Browser chatbot blocked-generation note not written: reservation #{id} (#{e.class})")
    false
  end

  # :noted, :absent (no note file) or :unreadable (the lookup itself failed): never taken for an absent note.
  def blocked_generation_note_state
    self.class.blocked_generation_note_stat(self.class.blocked_generation_note_path(id))
    :noted
  rescue Errno::ENOENT
    :absent
  rescue StandardError
    :unreadable
  end

  def blocked_generation_noted? = blocked_generation_note_state == :noted

  def clear_blocked_generation_note!
    File.delete(self.class.blocked_generation_note_path(id))
    true
  rescue Errno::ENOENT
    true
  rescue StandardError => e
    Rails.logger.error("Browser chatbot blocked-generation note not cleared: reservation #{id} (#{e.class})")
    false
  end

  # The rejected-generation waiver keeps its obligation the same way, in its own note beside the blocked ones (Sol
  # 2026-11-28 07:54:30Z: a distinguishable note, written before any accounts write; the blocked notes stay as they are).
  def self.rejected_generation_note_path(id) = blocked_generation_note_dir.join("provider_rejected_refund_owed_#{Integer(id)}")

  # True when the note is on disk.
  def note_rejected_generation!(now: Time.current)
    path = self.class.rejected_generation_note_path(id)
    FileUtils.mkdir_p(path.dirname)
    File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o640) do |file|
      file.write("reservation_id=#{id} user_id=#{user_id} noted_at=#{now.utc.iso8601}\n")
      file.fsync
    end
    true
  rescue StandardError => e
    Rails.logger.error("Browser chatbot rejected-generation note not written: reservation #{id} (#{e.class})")
    false
  end

  # :noted, :absent or :unreadable, read through the same lookup seam as the blocked notes.
  def rejected_generation_note_state
    self.class.blocked_generation_note_stat(self.class.rejected_generation_note_path(id))
    :noted
  rescue Errno::ENOENT
    :absent
  rescue StandardError
    :unreadable
  end

  def clear_rejected_generation_note!
    File.delete(self.class.rejected_generation_note_path(id))
    true
  rescue Errno::ENOENT
    true
  rescue StandardError => e
    Rails.logger.error("Browser chatbot rejected-generation note not cleared: reservation #{id} (#{e.class})")
    false
  end

  # Owner decision 2026-11-24 (relayed by Sol at 18:07:56Z): when WetWijzer's
  # own budget cap prevents dispatch to the selected generation model, the
  # final charge is zero, even if the question's embedding was sent. The
  # caller establishes from the question's receipt that no generation request
  # was admitted. Under the row lock, a reserved browser credit row without a
  # delivery is refunded exactly once, whatever embedding, HyDE or translation
  # work it records; a row whose first recorded work was a generation, a row
  # with a delivery and a settled row are left to the ordinary path (false).
  # A refunded row answers true, so a repeated or concurrent call is a no-op.
  def refund_blocked_generation!(reason: BLOCKED_GENERATION_REASON)
    raise ArgumentError, 'only browser credit reservations carry dispatch evidence' unless browser_work_tracked?

    refunded_time = nil
    persisted_status = nil
    outcome = self.class.transaction do
      persisted_status, persisted_delivery_state, persisted_delivery_token, persisted_kind = self.class.where(id: id).lock.pick(
        :status,
        :delivery_state,
        :delivery_token,
        :work_dispatch_kind
      )

      case persisted_status
      when REFUNDED_STATUS
        true
      when SETTLED_STATUS
        false
      when RESERVED_STATUS
        next false unless persisted_delivery_state.nil? && persisted_delivery_token.nil?
        next false if persisted_kind == GENERATION_WORK_KIND

        refunded_time = Time.current
        transitioned = self.class.where(id: id, status: RESERVED_STATUS, delivery_state: nil, delivery_token: nil).update_all(
          status: REFUNDED_STATUS,
          refunded_at: refunded_time,
          refund_reason: reason.to_s.first(100).presence,
          updated_at: refunded_time
        )
        raise RefundFailed, 'reservation state changed during refund' unless transitioned == 1

        apply_credit_refund!
        true
      else
        raise RefundFailed, "unknown reservation state: #{persisted_status.inspect}"
      end
    end

    if outcome
      self.status = REFUNDED_STATUS
      if refunded_time
        self.refunded_at = refunded_time
        self.refund_reason = reason.to_s.first(100).presence
        self.updated_at = refunded_time
      end
    elsif persisted_status
      self.status = persisted_status
    end
    outcome
  end

  # Exact inverse for a proven persistence/render failure. The random owner
  # token prevents stale instances, generic rescues and other requests from
  # clearing a pending delivery that may already be user-visible.
  def abort_delivery!(token:, reason: nil)
    token = token.to_s
    raise RefundFailed, 'delivery token is required' if token.blank?

    refunded_time = nil
    retained_time = nil
    persisted_status = nil
    persisted_state = nil
    outcome = self.class.transaction do
      persisted_status, persisted_state, persisted_token, persisted_work_at = self.class.where(id: id).lock.pick(
        :status,
        :delivery_state,
        :delivery_token,
        :work_dispatched_at
      )

      case persisted_status
      when REFUNDED_STATUS
        persisted_state == DELIVERY_ABORTED_STATE &&
          ActiveSupport::SecurityUtils.secure_compare(persisted_token.to_s, token)
      when SETTLED_STATUS
        # An owner abort that kept dispatched work charged is idempotent too.
        persisted_state == DELIVERY_ABORTED_STATE &&
          ActiveSupport::SecurityUtils.secure_compare(persisted_token.to_s, token)
      when RESERVED_STATUS
        unless persisted_state == DELIVERY_PENDING_STATE &&
               ActiveSupport::SecurityUtils.secure_compare(persisted_token.to_s, token)
          raise RefundFailed, 'delivery intent is not owned by this abort token'
        end

        # Proven non-delivery of the answer, but the question's paid work was
        # already dispatched: the delivery is aborted (truthfully not
        # completed) while the single work charge stands. No credit mutation.
        if persisted_work_at.present? && browser_work_tracked?
          retained_time = Time.current
          transitioned = self.class.where(
            id: id,
            status: RESERVED_STATUS,
            delivery_state: DELIVERY_PENDING_STATE,
            delivery_token: token
          ).where.not(work_dispatched_at: nil).update_all(
            status: SETTLED_STATUS,
            delivery_state: DELIVERY_ABORTED_STATE,
            settled_at: retained_time,
            updated_at: retained_time
          )
          raise RefundFailed, 'delivery state changed during failed-delivery settlement' unless transitioned == 1

          next true
        end

        refunded_time = Time.current
        transitioned = self.class.where(
          id: id,
          status: RESERVED_STATUS,
          delivery_state: DELIVERY_PENDING_STATE,
          delivery_token: token
        ).update_all(
          status: REFUNDED_STATUS,
          delivery_state: DELIVERY_ABORTED_STATE,
          refunded_at: refunded_time,
          refund_reason: reason.to_s.first(100).presence,
          updated_at: refunded_time
        )
        raise RefundFailed, 'delivery state changed during failed-delivery refund' unless transitioned == 1

        credit? ? apply_credit_refund! : apply_deep_quota_release!
        true
      else
        raise RefundFailed, "unknown reservation state: #{persisted_status.inspect}"
      end
    end

    if outcome && (retained_time || persisted_status == SETTLED_STATUS)
      self.status = SETTLED_STATUS
      self.delivery_state = DELIVERY_ABORTED_STATE
      self.delivery_token = token
      self.settled_at = retained_time if retained_time
      self.updated_at = retained_time if retained_time
    elsif outcome
      self.status = REFUNDED_STATUS
      self.delivery_state = DELIVERY_ABORTED_STATE
      self.delivery_token = token
      self.refunded_at = refunded_time if refunded_time
      self.refund_reason = reason.to_s.first(100).presence if refunded_time
      self.updated_at = refunded_time if refunded_time
    elsif persisted_status == SETTLED_STATUS
      self.status = SETTLED_STATUS
      self.delivery_state = persisted_state
    end
    outcome
  end

  def project_analytics!(analytic: nil)
    unless credit? && settled? && app.to_s.start_with?(BROWSER_APP_PREFIX)
      raise ArgumentError, 'only settled browser credit reservations can be projected'
    end
    return true if analytics_projected_at.present?

    projection_lease = AccountRequestLease.acquire_for_active_user_id!(user_id: user_id)
    return false unless projection_lease

    begin
      ChatbotAnalytic.project_settled_billing_reservation!(self, analytic: analytic)

      projected_time = Time.current
      transitioned = self.class.where(
        id: id,
        status: SETTLED_STATUS,
        analytics_projected_at: nil
      ).update_all(analytics_projected_at: projected_time, updated_at: projected_time)
      if transitioned == 1
        self.analytics_projected_at = projected_time
        self.updated_at = projected_time
        return true
      end

      persisted_status, persisted_projection = self.class.where(id: id).pick(:status, :analytics_projected_at)
      self.status = persisted_status if persisted_status
      self.analytics_projected_at = persisted_projection if persisted_projection
      persisted_status == SETTLED_STATUS && persisted_projection.present?
    ensure
      projection_lease.release!
    end
  end

  def credit?
    reservation_kind == CREDIT_KIND
  end

  def deep_quota?
    reservation_kind == DEEP_QUOTA_KIND
  end

  def included_quota?
    reservation_kind == INCLUDED_QUOTA_KIND
  end

  # Only authenticated browser credit questions carry dispatch evidence.
  def browser_work_tracked?
    credit? && app.to_s.start_with?(BROWSER_APP_PREFIX)
  end

  def work_dispatched?
    work_dispatched_at.present?
  end

  def delivery_accepted?
    delivery_pending?
  end

  def delivery_pending?
    reserved? && delivery_state == DELIVERY_PENDING_STATE && delivery_token.present?
  end

  def quota_limited?
    deep_quota? || included_quota?
  end

  def reserved?
    status == RESERVED_STATUS
  end

  def settled?
    status == SETTLED_STATUS
  end

  def refunded?
    status == REFUNDED_STATUS
  end

  private

  def self.stale_reconciliation_scope(now: Time.current)
    cutoff = now - STALE_AFTER
    unsettled.where(
      '(delivery_state IS NULL AND created_at < :cutoff) OR ' \
      '(delivery_state = :pending AND delivery_started_at < :cutoff)',
      cutoff: cutoff,
      pending: DELIVERY_PENDING_STATE
    ).order(Arel.sql('COALESCE(delivery_started_at, created_at) ASC'), :id)
  end

  private_class_method :stale_reconciliation_scope

  def self.project_analytics_reservation_ids!(reservation_ids)
    reservation_ids.count do |reservation_id|
      find(reservation_id).project_analytics!
    end
  end

  private_class_method :project_analytics_reservation_ids!

  def self.quota_window(quota_month)
    month = Date.strptime(quota_month.to_s, '%Y-%m')
    month_start = Time.zone.local(month.year, month.month, 1).beginning_of_day
    [month_start, month_start.next_month]
  rescue Date::Error
    raise ArgumentError, "invalid quota month: #{quota_month.inspect}"
  end

  private_class_method :quota_window

  def assign_reservation_token
    self.reservation_token ||= SecureRandom.uuid
  end

  def apply_credit_refund!
    refund_user = User.find_by(id: user_id)
    raise RefundFailed, 'reservation user no longer exists' unless refund_user

    refund_user.add_credits!(amount)
  end

  def apply_deep_quota_release!
    month_start, next_month_start = self.class.send(:quota_window, quota_month)
    current_state = User.where(id: user_id).pick(:deep_analysis_quota_generation, :deep_analyses_reset_at)
    return unless current_state

    current_generation, current_reset_at = current_state
    return unless current_generation.to_i == quota_generation.to_i
    return unless current_reset_at && current_reset_at >= month_start && current_reset_at < next_month_start

    updated = User.where(id: user_id, deep_analysis_quota_generation: quota_generation)
                  .where(deep_analyses_reset_at: month_start...next_month_start)
                  .where('COALESCE(deep_analyses_used, 0) > 0')
                  .update_all(
                    [
                      'deep_analyses_used = deep_analyses_used - 1, updated_at = ?',
                      Time.current
                    ]
                  )
    raise RefundFailed, 'deep-analysis quota release underflow' unless updated == 1
  end
end
