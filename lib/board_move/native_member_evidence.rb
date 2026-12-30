require "digest"
require "json"
require_relative "member_evidence"
require_relative "native_account_fields"

module BoardMove
  # A contact and any earlier handle belong only to the same untouched,
  # disabled account. Current native values always win after an edit.
  class NativeMemberEvidence
    SMF_ALIAS = /\Arb[0-9a-f]{6}_[1-9]\d{0,18}\z/.freeze

    def initialize(db, engine, history, issue:)
      @db, @engine, @history, @issue = db, engine, history, issue
      @accounts = NativeAccountFields.new(db, engine, issue: issue)
      @pending = {}
      @omitted = 0
    end

    def stage(row, member, placeholder, aliased:)
      return if row["status"] == "guest"
      original = row["earlier_name"] || row["original_name"] || (row.fetch("name") if aliased)
      data = { "email" => MemberEvidence.contact(row["email"]), "earlier_name" => original }.compact
      if (fields = row["account_fields"])
        @accounts.apply(member, fields, source_id: row.fetch("id"))
        data["account_fields"] = JSON.generate(fields)
      end
      return if data.empty?
      unless @history.prepared?
        @omitted += 1
        return
      end
      @pending[member] = [placeholder, data]
      flush if @pending.size >= 64
    end

    def flush
      if @omitted.positive?
        @issue.call(MemberEvidence::KIND, 0, "Original details for #{@omitted} accounts need prepared history for return")
        @omitted = 0
      end
      return if @pending.empty?
      states = baselines(@pending.keys)
      written = @accounts.read(@pending.filter_map { |id, (_, data)| id if data.key?("account_fields") })
      @pending.each do |id, (expected, data)|
        address, baseline = states[id]
        unless baseline && address == expected
          raise Invalid, "Could not verify the new disabled account"
        end
        if data.key?("account_fields")
          data["fields_written"] = JSON.generate(written.fetch(id, {}))
        end
        @history.save_member_evidence(id, data.merge("baseline" => baseline))
      end
      @pending.clear
    end

    def page(ids)
      @saved = @history.member_evidence(ids)
      @current = @accounts.read(ids)
      @states = @saved.empty? ? {} : baselines(@saved.keys)
      @smf_names = smf? ? native_smf_names(ids.reject { |id| @history.member_evidence_claimed?(id) }) : {}
    end

    def disabled_account_proofs(ids) = baselines(ids).transform_values(&:last)

    def disabled_account_proof(id) = baselines([id]).dig(id, 1)

    def unverified?(id) = @accounts.unverified?(id)

    def fields(member, email)
      current = { email: MemberEvidence.contact(email) }
      if !placeholder?(email) && @current.key?(member)
        current[:account_fields] = @current[member]
      end
      if (saved = @saved.delete(member))
        address, baseline = @states[member]
        if baseline == saved.fetch("baseline") && email == address
          details = { email: saved["email"], earlier_name: saved["earlier_name"] }.compact
          if saved.key?("account_fields")
            restored = @accounts.recover(member, saved, @current[member])
            details[:account_fields] = restored if restored
          end
          return details
        end
        @issue.call(MemberEvidence::KIND, member, "Changed native account. Original details withheld")
        return current
      end
      if smf? && !@history.member_evidence_claimed?(member)
        login = distinct_smf_login(member, email)
        current[:earlier_name] = login if login
      end
      current
    end

    private

    def smf? = %w[smf20 smf21].include?(@engine)

    def smf_columns
      @smf_columns ||= @db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}members'
      SQL
    end

    # NativeSource already obtains the public real_name. The stock login is
    # queried separately in its existing account page, with no change to the
    # public member, post author, login credentials or native member row.
    def native_smf_names(ids)
      return {} if ids.empty?
      unless (%w[id_member member_name real_name is_activated] - smf_columns).empty?
        unless @smf_name_schema_reported
          @issue.call(MemberEvidence::KIND, 0, "Stock SMF login fields unavailable; distinct login evidence omitted")
          @smf_name_schema_reported = true
        end
        return {}
      end
      rows = @db.query(<<~SQL).rows
        SELECT id_member,CASE WHEN CHAR_LENGTH(member_name)<=80 AND OCTET_LENGTH(member_name)<=320 THEN member_name END,
          CASE WHEN CHAR_LENGTH(real_name)<=255 AND OCTET_LENGTH(real_name)<=1020 THEN real_name END,is_activated
        FROM {prefix}members WHERE id_member IN (#{ids.map { |id| Integer(id) }.join(',')})
      SQL
      rows.group_by(&:first).to_h { |id, matches| [id, matches.one? ? matches.first.drop(1) : nil] }
    end

    def distinct_smf_login(member, email)
      return unless @smf_names.key?(member)
      login, display, state = @smf_names[member]
      # An unclaimed native destination uses state 10 and a reserved,
      # non-deliverable address. Neither a changed display name nor removing
      # one of those markers is permission to infer its generated alias.
      return if state == 10 || placeholder?(email)
      unless state.is_a?(Integer) && state.between?(0, 255) && stock_name?(login, 80) && stock_name?(display, 255)
        @issue.call(MemberEvidence::KIND, member, "Invalid or ambiguous SMF login evidence omitted")
        return
      end
      return if login == display
      if SMF_ALIAS.match?(login)
        @issue.call(MemberEvidence::KIND, member, "SMF login matches a generated alias; original identity withheld")
        return
      end
      login
    end

    def stock_name?(value, maximum)
      utf8_text?(value) && MemberEvidence.text?(value) && value.length <= maximum && !value.match?(/[[:cntrl:]\u2028\u2029]/)
    end

    def utf8_text?(value)
      value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?)
    end

    def placeholder?(email)
      email.is_a?(String) && email.ascii_only? && MemberEvidence::PLACEHOLDER.match?(email)
    end

    def valid_identity_field?(value)
      value.is_a?(Integer) ||
        (utf8_text?(value) && !value.include?("\0") && value.bytesize <= 65_535)
    end

    def baselines(ids)
      if smf? && (%w[id_member email_address is_activated member_name date_registered real_name id_group additional_groups] - smf_columns).any?
        return {}
      end
      sql, disabled = case @engine
      when "mybb18"
        ["SELECT uid,email,usergroup,username,regdate,additionalgroups,displaygroup FROM {prefix}users WHERE uid", 7]
      when "smf20", "smf21"
        ["SELECT id_member,email_address,is_activated,member_name,date_registered,real_name,id_group,additional_groups FROM {prefix}members WHERE id_member", 10]
      else
        ["SELECT user_id,user_email,user_type,username,user_regdate,group_id FROM {prefix}users WHERE user_id", 1]
      end
      results = {}
      list = ids.map { |id| Integer(id) }.join(",")
      @db.query("#{sql} IN (#{list})").rows.each do |id, email, state, *details|
        next unless state == disabled && placeholder?(email)
        raise Invalid, "Ambiguous account owner" if results.key?(id)
        # Keep the existing authenticated digest format for valid stock rows.
        # A malformed or unrepresentable identity cannot verify old evidence.
        next if smf? && !details.all? { |value| valid_identity_field?(value) }
        results[id] = [email, Digest::SHA256.hexdigest(JSON.generate([@engine, id, email, state, *details]))]
      end
      results
    end
  end
end
