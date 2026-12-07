# frozen_string_literal: true

module ParliamentaryRelations
  # The NUMACs that have a document in the Vlaams store, kept in memory for a store that has no index on numac.
  #
  # Resolver#vlaams asks the store for the documents of one law on every view of a law's panel, and nearly every law
  # has none there. With idx_docs_numac that question is a seek, and this class steps aside. Without the index it
  # reads the text of every document, because numac stands after content in a row. On production on 2026-12-06 that
  # was 137 ms a request, the index was to arrive only at the next run of the store's writer, and a crawl asked for
  # 2,755 such panels in ten minutes: up to 40 percent of all the time the application worked, with every other
  # request waiting behind it.
  #
  # Here the store's NUMACs are read once, at the cost of one such question, and kept for KEPT_SECONDS in each
  # process. A law that is not among them has no Flemish part, and no statement is run for it. A law that is among
  # them is counted and listed as before. A document that gets its NUMAC while a list is kept shows on its law's
  # panel once the next list is read. A list that cannot be read answers nothing: the store is asked as before.
  class VlaamsNumacs
    KEPT_SECONDS = 600
    LIST_SQL = 'SELECT DISTINCT numac FROM documents WHERE numac IS NOT NULL'
    INDEX_SQL = "SELECT 1 FROM sqlite_master WHERE type = 'index' AND tbl_name = 'documents' AND name = 'idx_docs_numac'"
    LOCK = Mutex.new
    @lists = {}

    class << self
      # true when the store behind db, at path, has no index on numac and its list holds no such NUMAC: the law has
      # no document there. false in every other case, and the store is then asked itself.
      def none_for?(db, path, numac)
        return false if db.get_first_value(INDEX_SQL)

        !list(db, path).include?(numac)
      rescue SQLite3::Exception => e
        Rails.logger.warn("[ParliamentaryRelations] the NUMACs of the Vlaams store could not be listed (#{e.class})")
        false
      end

      # Forgets every list.
      def reset!
        LOCK.synchronize { @lists.clear }
      end

      private

      # One read per process and KEPT_SECONDS: the lock keeps a second thread from reading the same list beside it.
      def list(db, path)
        LOCK.synchronize do
          numacs, read_at = @lists[path]
          return numacs if numacs && clock - read_at < kept_seconds

          numacs = db.execute(LIST_SQL).flatten.to_set.freeze
          @lists[path] = [numacs, clock]
          numacs
        end
      end

      # The test environment keeps no list: its stores are made, changed and replaced within one process.
      def kept_seconds = Rails.env.test? ? 0 : KEPT_SECONDS

      def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
