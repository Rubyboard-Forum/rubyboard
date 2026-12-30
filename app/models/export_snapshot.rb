module ExportSnapshot
  def self.read(&block)
    ApplicationRecord.with_connection do |db|
      # PostgreSQL's default isolation takes a fresh snapshot for each statement.
      isolation = :repeatable_read if db.adapter_name == "PostgreSQL" && !db.transaction_open?
      db.transaction(isolation: isolation, &block)
    end
  end
end
