require "set"
require_relative "mail_folder_record"
require_relative "native_member_fingerprints"

module BoardMove
  # Native definitions win. Protect only names the destination could not
  # store. A later account change or folder edit must not revive an old name.
  class NativeMailFolders
    CHANGED = "Private folder omitted after a change to the account or its folder list"
    NO_HISTORY = "Prepare protected history to retain unsupported private folders"

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @fingerprints = NativeMemberFingerprints.new(db, engine)
      @pending = {}
      @review = Digest::SHA256.new
    end

    def any? = @pending.any?
    def approval_input = @review.hexdigest

    def add(row)
      name = MailFolderRecord.validate!(row)
      names = (@pending[row.fetch("member")] ||= Set.new)
      raise Invalid, "Repeated private folder declaration" unless names.add?(name)
    end

    # Deliveries may already have created a subset of the folders.
    # Run after the last letter and before committing the history store.
    def apply(history, accounts:)
      @pending.each_slice(250) do |page|
        owners = page.to_h do |source, _|
          raise Invalid, "Guest private folder owner" if accounts.guest?("author" => source)
          member = accounts.ids.fetch(source) { raise Invalid, "Missing private folder owner" }
          [member, source]
        end
        report = ->(kind, id, reason) { @issue.call(kind, owners.fetch(id), reason) }
        missing = install(owners, report)
        lists, invalid = definitions(owners.keys.to_set, report)
        owners.each do |member, source|
          @pending.fetch(source).each do |name|
            next if missing.include?([member, name])
            raise Invalid, "Native folder readback failed" unless lists[member]&.include?(name)
          end
        end
        next if missing.empty?
        unless history.prepared?
          missing.each { |member, _| report.call("mail_folder", member, NO_HISTORY) }
          next
        end
        signatures = @fingerprints.fetch(missing.map(&:first).to_set)
        missing.each do |member, name|
          if invalid.include?(member)
            report.call("mail_folder", member, "Cannot verify the original private folder list")
            next
          end
          baseline = fingerprint(lists[member])
          @review.update(JSON.generate([owners.fetch(member), baseline]))
          original = JSON.generate("type" => "mail_folder", "member" => member, "name" => name)
          history.save_folder(member, owner: signatures.fetch(member), original: original, baseline: baseline)
        end
      end
    end

    def export(package, members:, saved:)
      pending = saved.map { |row| row.fetch("member") }.to_set & members
      lists, invalid = {}, Set.new
      members.each_slice(250) do |page|
        batch, warnings = definitions(page.to_set, @issue)
        invalid.merge(warnings)
        batch.each do |member, names|
          names.each { |name| package.add("mail_folder", member: member, name: name) }
          lists[member] = names if pending.include?(member)
        end
      end
      return if saved.empty?

      signatures = @fingerprints.fetch(pending)
      seen = Set.new
      saved.each do |entry|
        member, data = entry.values_at("member", "data")
        row = JSON.parse(data.fetch("original"), max_nesting: 4, allow_duplicate_key: false)
        name = MailFolderRecord.validate!(row)
        unless entry["kind"] == "mail_folder" && entry["engine"] == @engine &&
            member == row["member"] && seen.add?([member, name])
          raise Invalid, "Conflicting protected private folder"
        end
        if invalid.include?(member) || signatures[member] != data.fetch("owner") ||
            fingerprint(lists[member]) != data.fetch("baseline")
          @issue.call("mail_folder", member, CHANGED)
          next
        end
        package.add("mail_folder", member: member, name: name) unless lists[member]&.include?(name)
      end
    end

    private

    def install(owners, report)
      missing = Set.new
      owners.each do |member, source|
        @pending.fetch(source).each do |name|
          installed = adapter.install_folder(member: member, name: name, issue: report)
          @review.update(JSON.generate([source, name, installed]))
          missing << [member, name] unless installed
        end
      end
      missing
    end

    def fingerprint(names)
      Digest::SHA256.hexdigest(JSON.generate(names.to_a.sort))
    end

    def definitions(members, report)
      lists, invalid = {}, Set.new
      report_invalid = lambda do |kind, id, reason|
        next unless members.include?(id)
        invalid << id
        report.call(kind, id, reason)
      end
      adapter.each_folder(members: members, issue: report_invalid) do |member, name|
        raise Invalid, "Unknown private folder owner" unless members.include?(member)
        MailItem.validate_labels!([name])
        names = (lists[member] ||= Set.new)
        raise Invalid, "Ambiguous private folder name" unless names.add?(name)
      end
      [lists, invalid]
    end

    def adapter
      @adapter ||= case @engine
      when "smf20", "smf21"
        require_relative "smf_mail_labels"
        SmfMailLabels.new(@db, @engine)
      when "mybb18"
        require_relative "mybb_mail_folders"
        MybbMailFolders.new(@db)
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33"
        require_relative "phpbb_mail"
        PhpbbMail.new(@db, @engine)
      else
        raise Invalid, "Unsupported private folder profile"
      end
    end
  end
end
