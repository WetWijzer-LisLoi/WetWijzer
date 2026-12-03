# frozen_string_literal: true

require 'digest'
require 'open3'

module LegalReferences
  # 1.1.146 (Sol 2026-12-02 19:11:45Z, 21:20:17Z, 21:31:58Z): one run of the drift check, bound to the daily import it
  # observes.
  #
  # It observes only a source invocation of ww-db-daily.service that succeeded and that the post-import step
  # (daily_rails_steps.sh) recorded as complete in its state file. One run holds the store at a time; another caller is
  # busy and writes nothing. An invocation already observed is a no-op, so the 06:30 retry of the post-import step,
  # which exits early for a completed invocation, never makes a second observation or an old import look fresh. If the
  # import changes while the corpus is read, nothing is committed and the next trigger observes the new import. A
  # missing or partial import is a skipped run, never every pointer gone; a failure is recorded and leaves the
  # invocation for the next trigger.
  #
  # The commit point is the state file: it takes the observed invocation, the findings and the report still to publish
  # together; the dated report and latest.json follow, and a run that stopped between the two finishes the publication
  # on the next trigger. A reader therefore never sees a report of an uncommitted run, nor two reports of one import.
  #
  # Statuses: busy and noop (nothing written, a noop only finishing an outstanding publication), skipped, superseded,
  # failed (latest.json, the state and the incident in the journal), unbaselined (no approved baseline yet: coverage and
  # expiries only), clean, findings (the state, then the dated report and latest.json).
  module Run
    SOURCE_UNIT = 'ww-db-daily.service'
    POST_IMPORT_STATE = "rails_post_#{SOURCE_UNIT}.state".freeze
    PROCESSED_KEPT = 60
    RESOLVED_KEPT_DAYS = 90
    # Two daily imports further apart than this left one unobserved between them.
    GAP_HOURS = 30

    module_function

    # @param snapshot [#call] -> { result:, invocation:, post_import:, completed_at: } of the source unit; read before
    #   and again after the observation
    def call(store:, snapshot:, now: Time.current, uses: Registry.uses, expiries: Registry.expiries,
             collect: Observation.method(:collect))
      store.lock { attempt(store, snapshot, now, uses, expiries, collect) } || { 'status' => 'busy' }
    end

    def attempt(store, snapshot, now, uses, expiries, collect)
      state = store.state
      # A committed run's publication is finished before any import is looked at, so the next import cannot take its
      # place (Sol 21:48:41Z).
      if state['pending_publication']
        publish_pending(store, state)
        state = store.state
      end
      source = snapshot.call
      invocation = source[:invocation].to_s.strip
      if invocation.present? && state['processed'].include?(invocation)
        publish_pending(store, state)
        return { 'status' => 'noop', 'source_invocation' => invocation }
      end

      run = header(source, now)
      reason = skip_reason(source, invocation)
      return record(store, state, run.merge('status' => 'skipped', 'reason' => reason), now) if reason

      observation = collect.call(uses)
      after = snapshot.call
      unless after[:invocation].to_s.strip == invocation && after[:post_import].to_s.strip == invocation &&
             after[:result] == 'success'
        return record(store, state, run.merge('status' => 'superseded',
                                              'reason' => 'the import changed while the corpus was read'), now)
      end

      commit(store, state, report(store, state, run, uses, expiries, observation, now), invocation, now)
    rescue StandardError => e
      fail_record(store, run || { 'started_at' => now.utc.iso8601 }, e, now)
      raise
    end

    def header(source, now)
      { 'started_at' => now.utc.iso8601, 'source_unit' => SOURCE_UNIT, 'source_result' => source[:result].to_s,
        'source_invocation' => source[:invocation].to_s.strip.presence,
        'source_completed_at' => source[:completed_at]&.utc&.iso8601,
        'post_import_invocation' => source[:post_import].to_s.strip.presence, 'code_revision' => revision }
    end

    def skip_reason(source, invocation)
      return 'the source unit reported no invocation' if invocation.blank?
      return "the source unit's last run ended #{source[:result].presence || 'without a result'}" unless source[:result] == 'success'
      return 'the post-import step has not completed this invocation' unless source[:post_import].to_s.strip == invocation

      nil
    end

    def report(store, state, run, uses, expiries, observation, now)
      baseline = store.baseline
      result = Comparison.call(uses: uses, baseline: baseline || { 'laws' => {}, 'articles' => {} },
                               observation: observation, expiries: expiries, today: now.to_date)
      findings, resolved = track(state, result['findings'], now)
      status = if baseline.nil? then 'unbaselined'
               elsif findings.any? { |finding| %w[actionable review].include?(finding['severity']) } then 'findings'
               else 'clean'
               end
      { 'status' => status,
        'run' => run.merge('status' => status, 'observed_at' => now.utc.iso8601, 'as_of' => observation['as_of'],
                           'finished_at' => Time.current.utc.iso8601, 'baseline_approved_at' => baseline&.dig('approved_at')),
        'gap' => gap(state, run), 'coverage' => result['coverage'], 'findings' => findings, 'resolved' => resolved }
    end

    # An import between the last observed one and this one that was never observed: stated, not taken for this one.
    def gap(state, run)
      previous = state.dig('last_successful_run', 'source_completed_at')
      current = run['source_completed_at']
      return nil unless previous && current
      return nil if Time.iso8601(current) - Time.iso8601(previous) <= GAP_HOURS.hours

      { 'previous_import_completed_at' => previous, 'this_import_completed_at' => current,
        'note' => 'an import between these two was not observed; this report observes only the later one' }
    end

    def commit(store, state, report, invocation, now)
      name = "#{(report.dig('run', 'source_completed_at') || now.utc.iso8601)[0, 10]}-#{invocation}"
      state['processed'] = (state['processed'] + [invocation]).last(PROCESSED_KEPT)
      state['last_successful_run'] = { 'at' => now.utc.iso8601, 'source_invocation' => invocation,
                                       'source_completed_at' => report.dig('run', 'source_completed_at'),
                                       'status' => report['status'], 'report' => name }
      state['pending_publication'] = { 'name' => name, 'report' => report }
      store.write_state(state)
      publish_pending(store, state)
      report
    end

    # The dated report and latest.json of a committed run, then the state without the pending publication.
    def publish_pending(store, state)
      pending = state['pending_publication']
      return unless pending

      store.write_report(pending['report'], name: pending['name'])
      store.write_latest(pending['report'])
      store.write_state(state.except('pending_publication'))
    end

    # A run that observed nothing: latest.json, the state's last attempt and its incident in the journal; no dated
    # report.
    def record(store, state, run, now)
      run['finished_at'] = Time.current.utc.iso8601
      report = { 'status' => run['status'], 'run' => run }
      store.write_latest(report)
      store.write_state(state.merge('last_attempt' => run))
      store.record_event(event(run, run['reason']), now: now)
      report
    end

    def fail_record(store, run, error, now)
      message = "#{error.class}: #{error.message}"[0, 500]
      failed = run.merge('status' => 'failed', 'error' => message, 'finished_at' => Time.current.utc.iso8601)
      store.write_latest({ 'status' => 'failed', 'run' => failed })
      store.record_event(event(failed, message.lines.first.to_s.strip), now: now)
      store.write_state(store.state.merge('last_failure' => failed))
    rescue StandardError
      nil
    end

    # One incident: its status, its source invocation and its reason or error. The same incident again is the same id.
    def event(run, cause)
      id = Digest::SHA256.hexdigest([run['status'], run['source_invocation'], cause].join("\u0000"))[0, 20]
      { 'id' => id, 'status' => run['status'], 'source_invocation' => run['source_invocation'],
        'source_completed_at' => run['source_completed_at'], 'cause' => cause, 'run' => run }
    end

    # The findings of this run against the outstanding and resolved ones: new, outstanding or reopened, with first and
    # last seen; an outstanding finding not seen again is resolved.
    def track(state, current, now)
      stamp = now.utc.iso8601
      outstanding = state['findings']
      resolved = state['resolved']
      kept = {}
      listed = current.map do |finding|
        entry = finding.to_h
        id = entry['id']
        status = if outstanding.key?(id) then 'outstanding'
                 elsif resolved.key?(id) then 'reopened'
                 else 'new'
                 end
        first_seen = (outstanding[id] || resolved[id])&.dig('first_seen') || stamp
        entry = entry.merge('first_seen' => first_seen, 'last_seen' => stamp)
        kept[id] = entry
        entry.merge('status' => status)
      end
      newly_resolved = outstanding.except(*kept.keys).values.map { |entry| entry.merge('resolved_at' => stamp) }
      horizon = now - RESOLVED_KEPT_DAYS.days
      state['findings'] = kept
      state['resolved'] = resolved.except(*kept.keys).merge(newly_resolved.to_h { |entry| [entry['id'], entry] })
                                  .select { |_, entry| Time.iso8601(entry['resolved_at']) > horizon }
      [listed, newly_resolved]
    end

    # The source unit's Result, InvocationID and completion time, and the invocation the post-import step recorded as
    # complete.
    def systemd_snapshot(app_root: Rails.root)
      output, = Open3.capture2('systemctl', 'show', SOURCE_UNIT, '--property=Result', '--property=InvocationID',
                               '--property=ExecMainExitTimestamp')
      values = output.lines.to_h { |line| line.strip.split('=', 2) }
      post_import = Pathname(app_root).join('storage', POST_IMPORT_STATE)
      completed = values['ExecMainExitTimestamp'].to_s.strip
      { result: values['Result'], invocation: values['InvocationID'],
        post_import: post_import.file? ? post_import.read.strip : nil,
        completed_at: completed.empty? ? nil : Time.parse(completed) }
    rescue SystemCallError, ArgumentError
      { result: nil, invocation: nil, post_import: nil, completed_at: nil }
    end

    def revision
      file = Rails.root.join('REVISION')
      file.file? ? file.read.strip[0, 40] : nil
    end
  end
end
