class TableLock
  # Autovacuum can briefly hold a table we need. A failed NOWAIT aborts
  # the current transaction, so each attempt gets its own savepoint.
  def self.with_retry(&lock)
    # Keep the total backoff to half a second, even if an editor is busy.
    delays = [0.01, 0.04, 0.10, 0.15, 0.20]
    begin
      ApplicationRecord.transaction(requires_new: true, &lock)
    rescue ActiveRecord::LockWaitTimeout
      raise if delays.empty?

      sleep delays.shift
      retry
    end
  end
end
