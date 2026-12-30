require "digest"
require "json"
require_relative "../board_transfer/source"

module BoardMove
  # Use the same decoded bytes for the initial read, post-attachment
  # rewrites and the checks against separately protected positions.
  class NativePostBodies < BoardTransfer::Source
    def each(ids)
      table, key, columns = if @engine.start_with?("smf")
        %w[messages id_msg body]
      elsif @engine == "mybb18"
        %w[posts pid message]
      else
        ["posts", "post_id", "post_text,bbcode_uid"]
      end
      ids.each_slice(50) do |page|
        list = page.map { |id| Integer(id) }.join(",")
        sql = "SELECT #{key},#{columns} FROM {prefix}#{table} WHERE #{key} IN (#{list}) ORDER BY #{key}"
        @db.query(sql).rows.each { |id, body, uid| yield id, plain_text(body, uid) }
      end
    end

    # The decoded discussion alone does not distinguish an entity-escaped
    # literal opening bracket from active native BBCode. Bind the original
    # stored bytes and the native body's explicit rendering flags separately.
    def format_snapshots(ids)
      table, key, body_field, flags, text_fields = if @engine.start_with?("smf")
        ["messages", "id_msg", "body", %w[smileys_enabled], []]
      elsif @engine == "mybb18"
        ["posts", "pid", "message", %w[smilieoff], []]
      else
        ["posts", "post_id", "post_text", %w[enable_bbcode enable_smilies enable_magic_url], %w[bbcode_uid bbcode_bitfield]]
      end
      schema = @format_columns ||= @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.map(&:first)
      required = [key, body_field] + (text_fields.empty? ? [] : ["bbcode_uid"])
      return {} unless (required - schema).empty?
      flags &= schema
      text_fields &= schema
      columns = [body_field] + text_fields + flags
      result = {}
      ids.each_slice(50) do |page|
        list = page.map { |id| Integer(id) }.join(",")
        rows = @db.query("SELECT #{key},#{columns.join(',')} FROM {prefix}#{table} WHERE #{key} IN (#{list}) ORDER BY #{key}").rows.group_by(&:first)
        rows.each do |id, records|
          next unless records.one?
          raw, *values = records.first.drop(1)
          next unless raw.is_a?(String) && raw.valid_encoding? && !raw.include?("\0")
          fields = (text_fields + flags).zip(values).to_h
          next unless text_fields.all? { |name| fields[name].is_a?(String) && fields[name].valid_encoding? && !fields[name].include?("\0") } &&
            flags.all? { |name| [0, 1].include?(fields[name]) }
          uid = fields.fetch("bbcode_uid", "")
          next unless uid.ascii_only?
          text = plain_text(raw, uid)
          next unless text.valid_encoding? && !text.include?("\0")
          stored_flags = fields.transform_values { |value| value.is_a?(String) ? Digest::SHA256.hexdigest(value) : value }
          result[id] = { "raw_sha256" => Digest::SHA256.hexdigest(JSON.generate([@engine, Digest::SHA256.hexdigest(raw), stored_flags.sort])),
            "body_sha256" => Digest::SHA256.hexdigest(text) }
        end
      end
      result
    end

    def digests(ids)
      checksums = {}
      each(ids) { |id, text| checksums[id] = Digest::SHA256.hexdigest(text) }
      checksums
    end
  end
end
