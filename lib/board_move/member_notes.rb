module BoardMove
  # The two MyBB columns have different audiences. Only the notepad is
  # member writing. A staff note never belongs in the member's download.
  module MemberNotes
    PAD = "member_notepad"
    STAFF = "member_staff_note"
    KINDS = [PAD, STAFF].freeze
    BINDING = "native_member_note"
    MAX_BYTES = 65_535
    MAX_MYBB_CHARS = 60_000
    COLUMNS = { PAD => "notepad", STAFF => "usernotes" }.freeze

    module_function

    def valid_text?(value)
      value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
        value.bytesize.between?(1, MAX_BYTES) && !value.include?("\0")
    end

    def build(engine:, origin:, original_id:, member:, kind:, body:)
      HistoryRecord.validate!({ "engine" => engine, "origin" => origin, "id" => original_id,
        "table" => kind, "kind" => kind, "member" => member, "original" => { "member" => original_id },
        "data" => { "text" => body }, "time" => 0 })
    end

    def validate!(row)
      data = row.fetch("data")
      binding = row["kind"] == BINDING
      kind = row.fetch("table")
      keys = binding ? %w[applied engine owner text] : %w[text]
      engine = binding ? data["engine"] : row["engine"]
      unless KINDS.include?(kind) && (binding || row["kind"] == kind) && row["time"] == 0 &&
          row["original"] == { "member" => row["id"] } && HistoryRecord.id?(row["member"]) &&
          !row.key?("expires") && data.keys.sort == keys && valid_text?(data["text"]) &&
          (engine == "mybb18" || (engine == "rubyboard" && kind == PAD))
        raise Invalid, "Invalid private note"
      end
      return unless binding
      unless ENGINES.include?(row["engine"]) && data["owner"].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data["owner"]) &&
          (data["applied"] == false || (data["applied"] == true && row["engine"] == "mybb18"))
        raise Invalid, "Invalid private note owner"
      end
    end
  end
end
