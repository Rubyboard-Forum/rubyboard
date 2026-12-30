module BoardMove
  # The private move is the only path that can request a new reading window.
  # RubyBoard messages must always honour their existing expiry, including
  # across repeated exports. Native mail must retain the individual copy.
  class MessageHistory
    def initialize(mode)
      raise Invalid, "Choose MESSAGE_HISTORY=recent or retained" unless %w[recent retained].include?(mode)
      @mode = mode
      @decisions = Digest::SHA256.new
    end

    attr_reader :mode

    # Take a single UTC reference time for every batch of this invocation.
    # A new invocation must produce the same retention decisions as the trial.
    def review(engine, row)
      return unless %w[message mail_item mail_draft].include?(row["type"])
      @decisions.update(JSON.generate([row["type"], row["id"], exclusion(engine, row)]))
    end

    def approval_input = [mode, @decisions.hexdigest]

    def exclusion(engine, row)
      sent = time(row["time"])
      return "future sent date" if sent > reference_time
      return "past retention" if (window(engine, row) || sent + PrivateMessage::RETENTION) <= reference_time
      nil
    end

    def window(engine, row)
      if engine == "rubyboard"
        return unless row["imported_until"]
        cutoff = time(row["imported_until"])
        raise Invalid, "Invalid imported expiry" if cutoff > reference_time + PrivateMessage::RETENTION
        cutoff
      elsif %w[message mail_item].include?(row["type"]) && row.key?("imported_until")
        # A protected subject can return on a direct message without any
        # attachments. Keep its cutoff even after the subject itself expires.
        sent = time(row["time"])
        cutoff = time(row["imported_until"])
        raise Invalid, "Invalid imported expiry" if cutoff <= sent || cutoff > reference_time + PrivateMessage::RETENTION
        mode == "retained" ? cutoff : [cutoff, sent + PrivateMessage::RETENTION].min
      elsif row["type"] == "mail_draft" && row["imported_until"]
        # Never revive an old draft past the source board's own cutoff.
        start = mode == "retained" ? reference_time : time(row["time"])
        [time(row["imported_until"]), start + PrivateMessage::RETENTION].min
      elsif mode == "retained"
        @imported_until ||= reference_time + PrivateMessage::RETENTION
      end
    end

    def read_status(row, sent)
      read = row.fetch("read")
      raise Invalid, "Invalid message state" unless [true, false].include?(read)
      if row["read_at"]
        stamp = time(row["read_at"])
        raise Invalid, "Invalid message read time" unless read && stamp >= sent
        { read_at: stamp }
      elsif read
        # The native databases often store only a read flag. Keep the
        # unread query intact, without presenting the marker as a real date.
        { read_at: sent, read_time_unknown: true }
      else
        {}
      end
    end

    private

    def reference_time = @reference_time ||= Time.current.utc

    def time(seconds)
      raise Invalid, "Bad message timestamp" unless seconds.is_a?(Integer) && seconds.between?(0, 4_294_967_295)
      Time.at(seconds).utc
    end
  end
end
