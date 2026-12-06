# frozen_string_literal: true

require 'delegate'
require 'monitor'

module Search
  # A source database handle whose statements share one time budget.
  #
  # Timeout.timeout cannot stop a running sqlite3 statement: the call holds the GVL until it returns, so the error is
  # raised only when the work is done. Measured live on 2026-12-06: a parliamentary search "timed out" after 17.9 s
  # of its 8 s, and the rows it had found were thrown away; the whole request took 76.9 s. SQLite can interrupt
  # itself. Before each statement the driver's statement_timeout is set to what is left of the budget, so a statement
  # that runs past it raises SQLite3::InterruptException, and so does one started after the budget is used up.
  #
  # A search service keeps one handle per process, which Puma's threads share, and the driver keeps one deadline per
  # handle. LOCK makes "set the limit, run the statement, clear the limit" one step, so that a search in another
  # thread can neither extend this one's limit nor cut it short.
  class TimeBudget < SimpleDelegator
    LOCK = Monitor.new
    STATEMENT_METHODS = %i[execute execute_batch get_first_row get_first_value query].freeze

    def initialize(database, seconds)
      super(database)
      @deadline = now + seconds
    end

    STATEMENT_METHODS.each do |name|
      define_method(name) do |*arguments, &block|
        LOCK.synchronize do
          database = __getobj__
          database.statement_timeout = milliseconds_left
          begin
            database.public_send(name, *arguments, &block)
          ensure
            database.statement_timeout = 0
          end
        end
      end
    end

    # The statements of a lazy ActiveRecord search (its count, its page), each under SQLite's own limit. A statement
    # that runs past it is reported as the Timeout::Error the caller already handles.
    def self.for_records(model, seconds)
      database = model.lease_connection.raw_connection
      limited = database.respond_to?(:statement_timeout=)
      database.statement_timeout = (seconds * 1000).ceil if limited
      yield
    rescue ActiveRecord::StatementInvalid => e
      raise unless e.cause.is_a?(SQLite3::InterruptException)

      raise Timeout::Error, 'a search statement ran past its time limit'
    ensure
      database.statement_timeout = 0 if limited
    end

    private

    def milliseconds_left
      left = ((@deadline - now) * 1000).ceil
      raise SQLite3::InterruptException, 'the search time budget is used up' unless left.positive?

      left
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
