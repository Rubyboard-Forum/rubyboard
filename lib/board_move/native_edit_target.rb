require "set"
require_relative "edit_record"
require_relative "native_edit_fields"

module BoardMove
  class NativeEditTarget
    History = Struct.new(:earliest, :latest, :count, :records, :editors, keyword_init: true)

    def initialize(db, engine)
      @db = db
      @fields = NativeEditFields.new(db, engine)
      @histories = {}
    end

    def add(row)
      EditRecord.validate!(row)
      history = @histories[row.fetch("post")] ||= History.new(earliest: row["time"], latest: row,
        count: 0, records: 0, editors: Set.new)
      history.earliest = [history.earliest, row["time"]].min
      history.latest = row if row["time"] >= history.latest["time"]
      history.count += row["count"]
      history.records += 1
      history.editors << row["editor"] if row.key?("editor")
    end

    def apply!(posts:, accounts:, issues:)
      @histories.each do |source_post, history|
        id = posts.fetch(source_post) { raise Invalid, "Edit references an excluded post" }
        history.editors.each do |editor|
          unless accounts.ids.key?(editor) && !accounts.guest?("author" => editor)
            raise Invalid, "Edit references an unverified editor"
          end
        end
        created = @db.query("SELECT #{@fields.created} FROM {prefix}#{@fields.table} WHERE #{@fields.post_key}=#{Integer(id)}").rows.dig(0, 0)
        raise Invalid, "Edit predates publication" unless created && history.earliest >= created

        apply_history(id, source_post, history, accounts, issues)
      end
    end

    private

    def apply_history(id, source_post, history, accounts, issues)
      fields = @fields
      latest = history.latest
      editor = accounts.ids[latest["editor"]]
      report = ->(kind, reason) { issues << { "kind" => kind, "id" => source_post, "reason" => reason } }

      unless fields.has?(fields.time)
        report.call("edit", "destination lacks edit metadata; retained in private package")
        return
      end
      # phpBB's viewtopic renders a zero editor ID as the post author. An
      # unknown modifier must never be turned into that attribution.
      if fields.phpbb? && (!editor || !fields.has?(fields.editor))
        report.call("edit", "phpBB attributes unknown editors to the author; metadata left in private package")
        return
      end

      attributes = { fields.time => latest["time"] }
      if editor && fields.has?(fields.editor)
        if fields.smf?
          name = @db.query("SELECT real_name FROM {prefix}members WHERE id_member=#{Integer(editor)}").rows.dig(0, 0)
          raise Invalid, "Missing mapped SMF editor" unless name.is_a?(String) && !name.empty?
          attributes[fields.editor] = CGI.escapeHTML(name)
          report.call("edit_editor", "SMF stores a display name instead of a member ID")
        else
          attributes[fields.editor] = editor
        end
      else
        report.call("edit_editor", "destination cannot show a verified editor; edit time retained")
      end

      if fields.has?(fields.count)
        if history.count <= 65_535
          attributes[fields.count] = history.count
        else
          attributes[fields.count] = 1
          report.call("edit_count", "total exceeds phpBB counter; latest edit represented")
        end
      elsif history.count > 1
        report.call("edit_count", "destination has no total edit count; latest edit represented")
      end

      if latest["reason"] && !latest["reason"].empty?
        reason = fields.encode_reason(latest["reason"])
        if reason
          attributes[fields.reason] = reason
        else
          report.call("edit_reason", "reason cannot be represented on this destination; omitted")
        end
      end
      if history.records > 1
        report.call("edit", "destination retains latest edit metadata only; earlier records left in private package")
      end
      @db.update(fields.table, fields.post_key, id, attributes)
    end
  end
end
