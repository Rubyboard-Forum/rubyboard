class MediaBudget
  def self.limit = Integer(ENV.fetch("RUBYBOARD_MEDIA_MIB", "0"), 10).megabytes

  def self.used = BoardUsage.new.media

  # Keep the allowance check and media change in the same write transaction.
  def self.check!(increase)
    return if increase <= 0 || limit.zero?

    ApplicationRecord.with_connection do |db|
      if db.adapter_name == "PostgreSQL"
        db.execute("SELECT pg_advisory_xact_lock(hashtext('rubyboard.media_budget'))")
      end
      if ApplicationRecord.uncached { used } + increase > limit
        raise BoardImage::Invalid, "The board has reached its media allowance. Choose a smaller file or contact the owner."
      end
    end
  end
end
