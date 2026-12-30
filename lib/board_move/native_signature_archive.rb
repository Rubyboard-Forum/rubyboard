require "digest"
require "json"
require_relative "native_member_fingerprints"
require_relative "signature_record"

module BoardMove
  # The private original never enters a native signature field. A fallback
  # accompanies only the exact profile which received the blank or shortened
  # version. The native account and its current text remain authoritative.
  class NativeSignatureArchive
    def initialize(db, engine, history, issue:)
      @db, @engine, @history, @issue = db, engine, history, issue
      @owners = NativeMemberFingerprints.new(db, engine)
      @pending = {}
    end

    def stage(row, member, stored, omitted)
      return if row["status"] == "guest"
      original = row["archived_signature"] || (row["signature"] if omitted)
      return unless SignatureRecord.usable?(original)
      unless @history.prepared?
        @issue.call("signature", row["id"], "Private original needs prepared history for return") if row["archived_signature"]
        return
      end
      @pending[member] = [row["id"], stored, original]
      flush if @pending.size >= 64
    end

    def flush
      return if @pending.empty?
      profiles = baselines(@pending.keys)
      @pending.each do |member, (source, expected, original)|
        raw, digest = profiles[member]
        unless digest && raw == expected
          raise Invalid, "Native signature changed before the protected copy could be verified"
        end
        @history.save_signature(member, digest, original)
        @issue.call("signature", source, "Original retained privately in encrypted history")
      end
      @pending.clear
    end

    def page(ids)
      @hidden = hidden_mybb(ids) if mybb?
      requested = ids.select { |id| @history.signature?(id) }
      @profiles = requested.empty? ? {} : baselines(requested)
    end

    def fields(member, visible)
      private_text = nil
      if (saved = @history.signature(member))
        state = @profiles[member]
        if state && saved.fetch("baseline") == state.last && SignatureRecord.original?(saved["original"], visible)
          private_text = saved.fetch("original")
        else
          @issue.call("signature", member, "Changed native profile or signature. Earlier original withheld")
        end
      end
      if disabled? || @hidden&.include?(member)
        if !visible.empty?
          private_text ||= visible if SignatureRecord.usable?(visible)
          @issue.call("signature", member, "Signature display disabled at source. Public text omitted")
          visible = ""
        end
      end
      { signature: visible, archived_signature: private_text }.compact
    end

    private

    def mybb? = @engine == "mybb18"

    def baselines(ids)
      owners = @owners.fetch(ids)
      sql = case @engine
      when "mybb18"
        "SELECT uid,signature,usergroup FROM {prefix}users WHERE uid"
      when "smf20", "smf21"
        "SELECT id_member,signature,is_activated,real_name FROM {prefix}members WHERE id_member"
      else
        "SELECT user_id,user_sig,user_type,user_sig_bbcode_uid,user_sig_bbcode_bitfield FROM {prefix}users WHERE user_id"
      end
      list = ids.map { |id| Integer(id) }.join(",")
      result = {}
      @db.query("#{sql} IN (#{list})").rows.each do |id, raw, *state|
        raise Invalid, "Ambiguous signature owner" if result.key?(id)
        next unless owners.key?(id)
        result[id] = [raw, Digest::SHA256.hexdigest(JSON.generate([owners[id], raw, *state]))]
      end
      result
    end

    # MyBB's post renderer checks the author's primary group, even when
    # another membership permits a profile signature. RubyBoard uses one
    # public field for both surfaces, so apply the stricter post rule.
    def hidden_mybb(ids)
      return ids unless mybb_visibility_columns?
      cutoff = @cutoff ||= Time.now.to_i
      list = ids.map { |id| Integer(id) }.join(",")
      visible = @db.query(<<~SQL).rows.flatten
        SELECT u.uid FROM {prefix}users u
        JOIN {prefix}usergroups g ON g.gid=u.usergroup
        WHERE u.uid IN (#{list}) AND g.canusesig=1
          AND (g.canusesigxposts=0 OR (g.canusesigxposts>0 AND u.postnum>g.canusesigxposts))
          AND (u.suspendsignature=0 OR (u.suspendsignature=1 AND u.suspendsigtime>0 AND u.suspendsigtime<#{cutoff}))
      SQL
      ids.to_set - visible
    end

    def mybb_visibility_columns?
      return @mybb_visibility_columns if defined?(@mybb_visibility_columns)
      @mybb_visibility_columns = @db.query(<<~SQL).rows.dig(0, 0) == 8
        SELECT COUNT(*) FROM information_schema.columns WHERE table_schema=DATABASE() AND (
          (table_name='{prefix}users' AND column_name IN ('uid','postnum','usergroup','suspendsignature','suspendsigtime')) OR
          (table_name='{prefix}usergroups' AND column_name IN ('gid','canusesig','canusesigxposts')))
      SQL
    end

    def disabled?
      return @disabled if defined?(@disabled)
      table, key, column, name = case @engine
      when "mybb18" then %w[settings name value hidesignatures]
      when "smf20", "smf21" then %w[settings variable value signature_settings]
      else %w[config config_name config_value allow_sig]
      end
      values = if @db.table_names.include?(table)
        @db.query("SELECT #{column} FROM {prefix}#{table} WHERE #{key}='#{name}'").rows.flatten
      else
        []
      end
      @disabled = case @engine
      when "mybb18"
        # Viewer-specific blacklists cannot be represented by a global signature.
        values.any? { |value| !["", "0"].include?(value.to_s) }
      when "smf20", "smf21"
        values.size != 1 || !values.first.to_s.start_with?("1")
      else
        values.size != 1 || values.first.to_s != "1"
      end
    end
  end
end
