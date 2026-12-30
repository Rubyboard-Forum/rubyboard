require_relative "edit_record"
require_relative "native_edit_fields"

module BoardMove
  class NativeEditSource
    def initialize(db, engine)
      @db = db
      @fields = NativeEditFields.new(db, engine)
    end

    def export(package, posts:, members:)
      fields = @fields
      unless fields.has?(fields.time)
        package.add("issue", kind: "edit", id: 0, reason: "source modification time column unavailable")
        return
      end

      identity = fields.column_or(fields.editor, fields.smf? ? "''" : "0")
      empty_identity = fields.smf? ? "''" : "0"
      count = fields.column_or(fields.count, "0")
      reason = fields.column_or(fields.reason, "''")
      offset = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT #{fields.post_key},#{fields.created},#{fields.time},#{count},#{identity},#{reason}
          FROM {prefix}#{fields.table}
          WHERE #{fields.time}>0 OR #{count}>0 OR #{reason}<>'' OR #{identity}<>#{empty_identity}
          ORDER BY #{fields.post_key} LIMIT 250 OFFSET #{offset}
        SQL
        rows.each do |post, created, time, total, editor, note|
          next unless posts.include?(post)
          unless time.is_a?(Integer) && time.between?([created, 1].max, EditRecord::TIME_MAX)
            package.add("issue", kind: "edit", id: post, reason: "invalid or missing edit timestamp; omitted")
            next
          end
          total = 1 if total == 0
          unless total.is_a?(Integer) && total.between?(1, EditRecord::COUNT_MAX)
            package.add("issue", kind: "edit", id: post, reason: "invalid edit count; latest time retained")
            total = 1
          end
          row = { post: post, time: time, count: total }
          if !fields.smf? && editor.is_a?(Integer) && editor.positive? && members.include?(editor)
            row[:editor] = editor
          else
            package.add("issue", kind: "edit_editor", id: post, reason: "editor identity not verifiable; omitted")
          end
          if note && note != ""
            decoded = note.is_a?(String) && note.valid_encoding? ? fields.decode(note) : nil
            if EditRecord.valid_reason?(decoded)
              row[:reason] = decoded
            else
              package.add("issue", kind: "edit_reason", id: post, reason: "invalid edit reason; omitted")
            end
          end
          package.add("edit", **row)
        end
        break if rows.size < 250
        offset += rows.size
      end
    end
  end
end
