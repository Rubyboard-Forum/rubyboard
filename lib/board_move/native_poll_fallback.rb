require_relative "../historical_poll_format"
require_relative "native_member_fingerprints"

module BoardMove
  # Only for a previously visible poll that cannot fit a native column.
  # The host gets no live poll. A return read may recover the snapshot if
  # the opening post and forum still match and the topic is still vacant.
  class NativePollFallback
    HEADER = "poll_fallback"
    CHOICE = "poll_fallback_choice"
    BALLOT = "poll_fallback_ballot"
    KINDS = [HEADER, CHOICE, BALLOT].freeze

    def self.validate!(row)
      data = row.fetch("data")
      unless ENGINES.include?(row["engine"]) && row["table"] == row["kind"] && !row.key?("expires") &&
          row["original"] == { "topic" => row["topic"] } && HistoryRecord.id?(row["topic"])
        raise Invalid, "Invalid native poll reference"
      end
      valid = case row["kind"]
      when HEADER
        data.keys.sort == %w[ballots choices guest_voters max_choices question signature] &&
          row["topic"] == row["id"] && fingerprint?(data["signature"]) &&
          HistoricalPollFormat.text?(data["question"]) && data["question"].length <= HistoricalPollFormat::MAX_QUESTION &&
          HistoryRecord.timestamp?(data["ballots"]) && HistoryRecord.id?(data["choices"]) &&
          data["choices"].between?(2, HistoricalPollFormat::MAX_CHOICES) &&
          (data["guest_voters"].nil? || HistoryRecord.timestamp?(data["guest_voters"])) &&
          (data["max_choices"].nil? || (HistoryRecord.id?(data["max_choices"]) && data["max_choices"] <= data["choices"]))
      when CHOICE
        data.keys.sort == %w[count label] && HistoricalPollFormat.text?(data["label"]) &&
          data["label"].bytesize <= HistoricalPollFormat::MAX_LABEL_BYTES && HistoryRecord.timestamp?(data["count"])
      when BALLOT
        data.keys.sort == %w[choice member owner] && HistoryRecord.id?(data["member"]) &&
          HistoryRecord.id?(data["choice"]) && data["choice"] <= HistoricalPollFormat::MAX_CHOICES && fingerprint?(data["owner"])
      end
      raise Invalid, "Invalid protected poll snapshot" unless valid
      row
    end

    def self.fingerprint?(value)
      value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
    end

    def initialize(db, engine)
      @engine = engine
      @members = NativeMemberFingerprints.new(db, engine)
      @index = Hash.new { |hash, topic| hash[topic] = [] }
    end

    def save(store, topic, poll, ballots, signature)
      origin = SecureRandom.hex(16)
      save_part = lambda do |kind, id, fields|
        record = { "kind" => kind, "table" => kind, "topic" => topic, "id" => id,
          "time" => poll.fetch("time"), "data" => fields }
        store.append(HistoryRecord.build(record, engine: @engine, origin: origin))
      end
      save_part.call(HEADER, topic, "question" => poll["question"], "signature" => signature,
        "max_choices" => poll["max_choices"], "guest_voters" => poll["guest_voters"],
        "choices" => poll.fetch("options").size, "ballots" => ballots.size)
      poll.fetch("options").each_with_index do |label, index|
        save_part.call(CHOICE, index + 1, "label" => label, "count" => poll["counts"].fetch(index))
      end
      owners = @members.fetch(ballots.map(&:first).uniq)
      ballots.each_with_index do |(member, choice), index|
        owner = owners[member] || raise(Invalid, "Unverified poll voter")
        save_part.call(BALLOT, index + 1, "member" => member, "owner" => owner, "choice" => choice)
      end
    end

    def index(row, sequence)
      raise Invalid, "Mismatched protected poll profile" unless row["engine"] == @engine
      return unless row["kind"] == HEADER
      data = row.fetch("data")
      @index[row["topic"]] << [sequence, 1 + data["choices"] + data["ballots"], data["signature"]]
    end

    def recover(reader, package, metadata, members:, topics:, issue:)
      @index.each do |topic, entries|
        first, length, signature = entries.first
        unless entries.one? && topics.include?(topic) && metadata.fingerprint(topic, empty: true) == signature
          issue.call("poll", topic, "Protected poll retained offline because the discussion changed, is missing or already has a poll")
          next
        end
        snapshot = Snapshot.new(topic)
        reader.fallback_poll(first, length) { |row| snapshot.accept(row) }
        snapshot.export(package, @members, members, issue)
      end
    end

    # Decode one poll at a time. Individual choices and votes are separate
    # entries so even a large poll fits the history record limit.
    class Snapshot
      def initialize(topic)
        @topic = topic
        @options, @counts, @votes = [], [], []
      end

      def accept(row)
        raise Invalid, "Wrong protected poll topic" unless row["topic"] == @topic
        if !@header
          raise Invalid, "Missing protected poll header" unless row["kind"] == HEADER
          @origin, @time, @header = row.values_at("origin", "time", "data")
          return
        end
        raise Invalid, "Mixed protected polls" unless row["origin"] == @origin && row["time"] == @time
        data = row.fetch("data")
        if @options.size < @header["choices"]
          raise Invalid, "Unexpected protected poll option" unless row["kind"] == CHOICE && row["id"] == @options.size + 1
          @options << data["label"]
          @counts << data["count"]
        else
          raise Invalid, "Unexpected protected ballot" unless row["kind"] == BALLOT && row["id"] == @votes.size + 1
          @votes << data
        end
      end

      def export(package, identities, members, issue)
        unless @header && @votes.size == @header["ballots"] && @options.size == @header["choices"] &&
            HistoricalPollFormat.valid?(@header["question"], @options, @counts) &&
            HistoricalPollFormat.valid_guest_voters?(@header["guest_voters"], @counts)
          raise Invalid, "Incomplete protected poll"
        end
        ballots = HistoricalPollFormat::Ballots.new(@counts)
        owners = identities.fetch(@votes.map { |data| data["member"] }.uniq)
        @votes.each do |vote|
          member = vote["member"]
          next unless members.include?(member) && vote["owner"] == owners[member]
          ballots.add(member, vote["choice"])
        end
        raise Invalid, "Invalid protected ballots" unless ballots.consistent? && ballots.notices.empty?
        if ballots.selections.size < @votes.size
          issue.call("poll_ballot", @topic, "Changed or unavailable voters omitted from recovered poll. Option totals kept")
        end
        extra = @header.slice("guest_voters", "max_choices").compact.transform_keys(&:to_sym)
        package.add("poll", topic: @topic, question: @header["question"], time: @time, options: @options, counts: @counts, **extra)
        ballots.selections.each { |member, choice| package.add("poll_ballot", topic: @topic, member: member, choice: choice) }
      end
    end
  end
end
