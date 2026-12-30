module BoardMove
  # A folder definition is independent of the delivery rows. In particular,
  # pm_count can be stale and is never evidence of ownership or of a copy.
  module PhpbbMailFolders
    def each_folder(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      return unless folder_schema?

      members.each_slice(200) do |batch|
        ids = batch.select { |id| native_id?(id) }
        next if ids.empty?
        cursor = [0, 0]
        owner = nil
        counts = Hash.new(0)
        loop do
          rows = @db.query(<<~SQL).rows
            SELECT f.user_id,f.folder_id,f.folder_name,u.user_id
            FROM {prefix}privmsgs_folder f
            LEFT JOIN {prefix}users u ON u.user_id=f.user_id #{human_owner_condition}
            WHERE f.user_id IN (#{ids.join(',')}) AND (f.user_id,f.folder_id)>(#{cursor.join(',')})
            ORDER BY f.user_id,f.folder_id LIMIT 250
          SQL
          rows.each do |member, id, raw, known_owner|
            if owner != member
              emit_folder_names(owner, counts, issue) { |name| yield owner, name }
              owner, counts = member, Hash.new(0)
            end
            name = group_id?(id) && known_owner == member ? decoded_folder_name(raw) : nil
            counts[name] += 1
          end
          break if rows.size < 250
          cursor = rows.last.first(2)
        end
        emit_folder_names(owner, counts, issue) { |name| yield owner, name }
      end
    end

    def install_folder(member:, name:, issue:)
      unless native_id?(member) && valid_label?(name) && folder_schema? && writable_folders?
        return folder_failure(issue, member, "phpBB private folder name, owner or storage unavailable")
      end
      owner = @db.query("SELECT user_id FROM {prefix}users u WHERE user_id=#{member} #{human_owner_condition} FOR UPDATE")
      unless owner.in_transaction? && owner.rows.one?
        return folder_failure(issue, member, "phpBB mailbox owner or transaction unavailable")
      end
      existing = @db.query("SELECT folder_id,folder_name FROM {prefix}privmsgs_folder WHERE user_id=#{member} FOR UPDATE").rows
      matches = existing.select { |_, raw| decoded_folder_name(raw) == name }
      return true if matches.one? && group_id?(matches.first.first)
      if matches.any? || existing.any? { |id, raw| !group_id?(id) || !decoded_folder_name(raw) }
        return folder_failure(issue, member, "phpBB existing folder definition is ambiguous or unsafe")
      end
      encoded = CGI.escapeHTML(name)
      if name.length > 30 || existing.size >= max_mail_folders || !representable_text?(encoded, "privmsgs_folder", "folder_name")
        return folder_failure(issue, member, "phpBB native folder name or mailbox limit exceeded")
      end
      return true if create_mail_folder(member, encoded)
      folder_failure(issue, member, "no safe phpBB folder ID available")
    end

    private

    def folder_failure(issue, member, reason)
      issue.call("mail_folder", member, reason)
      false
    end

    def folder_schema?
      return @folder_schema if defined?(@folder_schema)
      @folder_schema = columns("users").include?("user_id") &&
        (%w[user_id folder_id folder_name] - columns("privmsgs_folder")).empty? &&
        @db.query(<<~SQL).rows == [["folder_id"]]
          SELECT COLUMN_NAME FROM information_schema.statistics WHERE table_schema=DATABASE()
          AND table_name='{prefix}privmsgs_folder' AND index_name='PRIMARY'
        SQL
    end

    def human_owner_condition
      columns("users").include?("user_type") ? "AND u.user_type IN (0,1,3)" : ""
    end

    def decoded_folder_name(raw)
      return unless raw.is_a?(String) && raw.valid_encoding? && !raw.match?(/[<>"]/)
      return if raw.match?(/&(?!amp;|lt;|gt;|quot;|apos;|#\d{1,7};|#[xX][0-9a-fA-F]{1,6};)/)
      raw.scan(/&#(?:(\d+)|[xX]([0-9a-fA-F]+));/) do |decimal, hex|
        return if (decimal ? decimal.to_i : hex.hex) > 0x10ffff
      end
      value = CGI.unescapeHTML(raw)
      value if valid_label?(value)
    end

    def emit_folder_names(owner, counts, issue)
      counts.each do |name, count|
        if name && count == 1
          yield name
        else
          issue.call("mail_folder", owner, "phpBB folder has an unknown owner, invalid ID, duplicate or unsafe label")
        end
      end
    end

    def max_mail_folders
      return @max_mail_folders if defined?(@max_mail_folders)
      return @max_mail_folders = 4 unless (%w[config_name config_value] - columns("config")).empty?
      config = @db.query("SELECT config_value FROM {prefix}config WHERE config_name='pm_max_boxes' LIMIT 2").rows.flatten
      @max_mail_folders = if config.empty?
        4
      elsif config.one? && /\A\d{1,8}\z/.match?(config.first.to_s)
        config.first.to_i
      else
        0
      end
    end

    # The stopped destination may contain references left by deleted boxes.
    # Start above all of them, including pending rules and overflow settings,
    # so creating a folder can never reconnect orphaned private mail.
    def create_mail_folder(member, encoded)
      return unless columns("privmsgs_to").include?("folder_id")
      @last_mail_folder_id ||= begin
        refs = { "privmsgs_folder" => "folder_id", "privmsgs_to" => "folder_id",
          "privmsgs_rules" => "rule_folder_id", "users" => "user_full_folder" }
        maxima = refs.filter_map do |table, field|
          next unless columns(table).include?(field)
          @db.query("SELECT MAX(#{field}) FROM {prefix}#{table}").rows.dig(0, 0)
        end
        next_id = @db.query(<<~SQL).rows.dig(0, 0)
          SELECT AUTO_INCREMENT FROM information_schema.tables
          WHERE table_schema=DATABASE() AND table_name='{prefix}privmsgs_folder'
        SQL
        return unless group_id?(next_id)
        [next_id - 1, *maxima].max
      end
      return if @last_mail_folder_id >= 16_777_215 # MEDIUMINT UNSIGNED
      @last_mail_folder_id += 1
      @db.insert("privmsgs_folder", folder_id: @last_mail_folder_id, user_id: member, folder_name: encoded, pm_count: 0)
      @last_mail_folder_id
    end
  end
end
