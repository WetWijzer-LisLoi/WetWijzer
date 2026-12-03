# frozen_string_literal: true

module LegalReferences
  # 1.1.146 (Sol 2026-12-02 19:11:45Z: "an admin summary (new/outstanding/resolved, last successful run)"): the admin
  # page's reading of the drift check's own files. Read-only. Freshness follows the reader's rule (Sol 22:07:06Z): the
  # last successful run's import completion, not a later unsuccessful attempt; older than STALE_AFTER_HOURS is stale.
  #
  # Each file is read on its own, so one unreadable file is named and the rest still shows (Sol 22:16:31Z). The last
  # successful run's report is its dated report, or the committed report still waiting in the state to be published;
  # a report that cannot be found or read is stated as unavailable, never shown as zero findings.
  class Summary
    STALE_AFTER_HOURS = 26
    EVENTS_SHOWN = 20

    # latest: the newest attempt, successful or not; report: the report of the last successful run; unreadable: the
    # files that could not be read, each with its error; report_unavailable: the name of a report the state names but
    # that is missing or unreadable.
    attr_reader :store, :now, :unreadable, :latest, :report, :report_unavailable

    def initialize(store: Store.default, now: Time.current)
      @store = store
      @now = now
      @unreadable = []
      load
    end

    def state = @state || {}

    def state_readable? = !@state.nil?

    def last_success = state['last_successful_run']

    def baseline = state['baseline']

    def findings = Array(report&.dig('findings'))

    def run_resolved = Array(report&.dig('resolved'))

    def coverage = report&.dig('coverage') || {}

    def gap = report&.dig('gap')

    def events = @events || []

    def anything? = latest.present? || last_success.present? || baseline.present? || unreadable.any?

    # new, outstanding and reopened in the last successful run; resolved in it and over the RESOLVED_KEPT_DAYS kept.
    def tracking
      counts = findings.map { |finding| finding['status'] }.tally
      { 'new' => counts.fetch('new', 0), 'outstanding' => counts.fetch('outstanding', 0),
        'reopened' => counts.fetch('reopened', 0), 'resolved in the last run' => run_resolved.size,
        "resolved in #{Run::RESOLVED_KEPT_DAYS} days" => state['resolved'].to_h.size }
    end

    def severities
      counts = findings.map { |finding| finding['severity'] }.tally
      %w[actionable review info].to_h { |severity| [severity, counts.fetch(severity, 0)] }
    end

    def import_completed_at = time(last_success&.dig('source_completed_at'))

    def stale?
      completed = import_completed_at
      completed.nil? || completed < now - STALE_AFTER_HOURS.hours
    end

    def pending_publication? = state['pending_publication'].present?

    private

    def load
      @latest = read_part('latest.json') { store.latest }
      @state = read_part('state.json') { store.state }
      @report = last_report
      @events = read_part('events/') { store.events.sort_by { |event| event['last_seen'].to_s }.last(EVENTS_SHOWN).reverse }
    end

    def last_report
      name = state.dig('last_successful_run', 'report')
      return nil unless name

      pending = state['pending_publication']
      return pending['report'] if pending.is_a?(Hash) && pending['name'] == name && pending['report'].is_a?(Hash)

      found = read_part("reports/#{name}.json") { store.report(name) }
      @report_unavailable = name if found.nil?
      found
    end

    def read_part(label)
      yield
    rescue JSON::ParserError, SystemCallError => e
      @unreadable << "#{label}: #{e.class}: #{e.message}"[0, 300]
      nil
    end

    def time(value)
      value.present? ? Time.iso8601(value) : nil
    rescue ArgumentError
      nil
    end
  end
end
