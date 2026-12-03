# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'securerandom'

module LegalReferences
  # 1.1.146 (Sol 2026-12-02 19:11:45Z, 21:20:17Z, 21:31:58Z): the drift check's files, under one directory
  # (LEGAL_REFERENCES_DIR, by default storage/legal_references, which a release keeps). They are the check's read-only
  # interface for its one automated reader, and the admin page reads them too:
  #   latest.json                       the newest run (an observation, a skip, a failure), replaced whole
  #   reports/<import day>-<invocation>.json  one report per observed import, the same name on every retry
  #   state.json                        outstanding and resolved findings with first and last seen, the observed source
  #                                     invocations, the last successful run, the last attempt and the last failure,
  #                                     the approval in force (its file, who, when, why), and a publication still to
  #                                     finish
  #   events/<id>.json                  one per incident (a skipped, superseded or failed run), with its count
  #   baselines/<stamp>-<random>.json   every approved baseline, written only by an explicit approval and never replaced;
  #                                     the one in force is the file state.json names
  # Every file is written beside and renamed over, so a reader never sees half a file. One run at a time holds .lock.
  class Store
    REPORT_SCHEMA = 'wetwijzer.legal-references.report/1'
    BASELINE_SCHEMA = 'wetwijzer.legal-references.baseline/1'
    STATE_SCHEMA = 'wetwijzer.legal-references.state/1'
    # An approval while a run holds the store.
    class BusyError < StandardError; end

    attr_reader :dir

    def self.default
      new(ENV.fetch('LEGAL_REFERENCES_DIR') { Rails.root.join('storage/legal_references').to_s })
    end

    def initialize(dir)
      @dir = Pathname(dir)
    end

    # The approved baseline in force: the file the state names. A named file that is gone raises, so the run fails
    # visibly instead of reporting as if nothing had been approved.
    def baseline
      file = state.dig('baseline', 'file')
      file && JSON.parse(dir.join(file).read(encoding: 'UTF-8'))
    end

    def state
      read('state.json') || { 'schema' => STATE_SCHEMA, 'findings' => {}, 'resolved' => {}, 'processed' => [],
                              'last_successful_run' => nil }
    end

    def latest = read('latest.json')

    def report(name) = read("reports/#{name}.json")

    def report_names = dir.join('reports').glob('*.json').map { |path| path.basename('.json').to_s }.sort

    # Yields while this process alone holds the store; nil without yielding when another run holds it.
    def lock
      FileUtils.mkdir_p(dir)
      File.open(dir.join('.lock'), File::RDWR | File::CREAT) do |file|
        return nil unless file.flock(File::LOCK_EX | File::LOCK_NB)

        yield
      end
    end

    # The approved baseline, from an observation, with who approved it and why. Every approval writes its own file in
    # baselines/, created once and never replaced, however close two approvals come (Sol 21:48:41Z). The state is the
    # one commit point that puts an approval in force (Sol 22:16:31Z): it names the file, who, when and why together, so
    # a failure before it leaves the earlier approval in force everywhere, the comparison and the admin page alike, and
    # the file written for the failed one is never read. It holds the store like a run, so it never lands in one.
    def approve(observation, approved_by:, reason:, now:)
      raise ArgumentError, 'an approval needs who and why' if approved_by.to_s.strip.empty? || reason.to_s.strip.empty?

      approved = lock do
        record = observation.merge('schema' => BASELINE_SCHEMA, 'approved_at' => now.utc.iso8601(3),
                                   'approved_by' => approved_by.to_s, 'reason' => reason.to_s)
        file = "baselines/#{now.utc.strftime('%Y%m%dT%H%M%S.%LZ')}-#{SecureRandom.hex(4)}.json"
        create_new(file, record)
        write_state(state.merge('baseline' => record.slice('approved_at', 'approved_by', 'reason').merge('file' => file)))
        record
      end
      approved || raise(BusyError, 'a check holds the store; approve again once it has finished')
    end

    def write_state(state) = replace('state.json', state.merge('schema' => STATE_SCHEMA))

    def write_report(report, name:) = replace("reports/#{name}.json", report.merge('schema' => REPORT_SCHEMA))

    def write_latest(report) = replace('latest.json', report.merge('schema' => REPORT_SCHEMA))

    # The journal of runs that observed nothing (skipped, superseded, failed), one file per incident, so a reader that
    # was away can still report each one (Sol 21:50:37Z). The same incident again keeps its file, with its count and
    # last seen; incidents older than EVENTS_KEPT_DAYS go.
    EVENTS_KEPT_DAYS = 90

    def record_event(event, now:)
      name = "events/#{event.fetch('id')}.json"
      earlier = read(name)
      stamp = now.utc.iso8601
      record = event.merge('first_seen' => earlier&.dig('first_seen') || stamp, 'last_seen' => stamp,
                           'count' => earlier ? earlier['count'].to_i + 1 : 1)
      replace(name, record)
      prune_events(now)
      record
    end

    def events
      dir.join('events').glob('*.json').map { |path| JSON.parse(path.read(encoding: 'UTF-8')) }
         .sort_by { |event| event['first_seen'].to_s }
    end

    private

    def prune_events(now)
      horizon = now - EVENTS_KEPT_DAYS.days
      dir.join('events').glob('*.json').each do |path|
        last_seen = JSON.parse(path.read(encoding: 'UTF-8'))['last_seen']
        path.delete if last_seen && Time.iso8601(last_seen) < horizon
      end
    end

    def create_new(name, data)
      path = dir.join(name)
      FileUtils.mkdir_p(path.dirname)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, encoding: 'UTF-8') { |file| file.write(JSON.pretty_generate(data)) }
    end

    def read(name)
      path = dir.join(name)
      path.file? ? JSON.parse(path.read(encoding: 'UTF-8')) : nil
    end

    def replace(name, data)
      path = dir.join(name)
      FileUtils.mkdir_p(path.dirname)
      temporary = path.dirname.join(".#{path.basename}.#{SecureRandom.hex(6)}.tmp")
      File.write(temporary, JSON.pretty_generate(data), encoding: 'UTF-8')
      File.rename(temporary, path)
    end
  end
end
