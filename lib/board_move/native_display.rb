require "digest"
require "json"
require "set"
require_relative "display_record"
require_relative "native_member_fingerprints"

module BoardMove
  # The native board may support only part of a reader's settings. Record
  # what it actually stored so that a later member edit wins on return.
  class NativeDisplay
    BATCH = 250

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @members = Set.new
      @digest = Digest::SHA256.new
    end

    def approval_input = @digest.hexdigest

    def export(package, members:, saved:)
      members.each_slice(BATCH) do |page|
        original = saved.slice(*page)
        owners = fingerprints(original.keys)
        read_page(page.to_set, @issue).each do |id, current|
          fields = if (entry = original[id])
            restore(id, current, entry, owners.fetch(id))
          else
            current
          end
          next if fields.size <= 1
          package.add("display", member: id, settings: fields)
        end
      end
    end

    def apply(package, accounts:, history:)
      @alert_adapter = AlertSettings.adapter(@engine).new(@db, @engine, tag: package.approval[0, 12])
      batch = {}
      package.each do |row|
        next unless row["type"] == "display"
        fields = DisplayRecord.validate!(row)
        id = row.fetch("member")
        unless @members.add?(id) && accounts.ids.key?(id) && !accounts.guest?("author" => id)
          raise Invalid, "Duplicate, unknown or guest display account"
        end
        member = accounts.ids.fetch(id)
        issue = ->(kind, _, reason) { @issue.call(kind, id, reason) }
        adapter.write(member: member, fields: fields, issue: issue)
        if (alerts = fields["alerts"])
          # Raw rule names and bit values belong to the original profile.
          settings = alerts["engine"] == @engine ? alerts : alerts.merge("rules" => {})
        else
          settings = { "engine" => "rubyboard", "rules" => {} }
        end
        @alert_adapter.write(member: member, fields: settings, issue: issue)
        batch[member] = [id, fields]
        if batch.size == BATCH
          reconcile(batch, history)
          batch = {}
        end
      end
      reconcile(batch, history) if batch.any?
      # Older packages often have no display record. A missing setting
      # cannot be taken as permission for a stock email default.
      accounts.ids.each do |id, member|
        next if @members.include?(id) || accounts.guest?("author" => id)
        warning = ->(kind, _, reason) { @issue.call(kind, id, reason) }
        @alert_adapter.write(member: member, fields: { "engine" => "rubyboard", "rules" => {} }, issue: warning)
      end
    end

    private

    def adapter
      @adapter ||= case @engine
      when "mybb18"
        require_relative "mybb_display_settings"
        MybbDisplaySettings.new(@db, @engine)
      when "smf20", "smf21"
        require_relative "smf_display_settings"
        SmfDisplaySettings.new(@db, @engine)
      else
        require_relative "phpbb_display_settings"
        PhpbbDisplaySettings.new(@db, @engine)
      end
    end

    def read_page(members, issue)
      values = {}
      adapter.read(members: members, issue: issue) do |member, settings|
        raise Invalid, "Unexpected display account" unless members.include?(member) && !values.key?(member)
        fields = settings.merge("engine" => @engine)
        values[member] = fields.reject do |key, value|
          next false if DisplayRecord.valid_field?(key, value)
          issue.call("display", member, "Unsupported native display value. Review the source")
          true
        end
      end
      members.each { |id| values[id] ||= { "engine" => @engine } }
      @alert_adapter ||= AlertSettings.adapter(@engine).new(@db, @engine)
      @alert_adapter.read(members: members, issue: issue) do |id, alerts|
        unless members.include?(id) && !values.fetch(id).key?("alerts") &&
            AlertSettings.valid?(alerts) && alerts["engine"] == @engine
          raise Invalid, "Invalid native alert settings"
        end
        values.fetch(id)["alerts"] = alerts
      end
      values
    end

    def reconcile(batch, history)
      issue = ->(kind, member, reason) { @issue.call(kind, batch[member]&.first, reason) }
      actual = read_page(batch.keys.to_set, issue)
      owners = fingerprints(batch.keys) if history.prepared?
      batch.each do |member, (id, fields)|
        current = actual.fetch(member)
        # Rehearsal and application can assign different native IDs.
        @digest.update(JSON.generate([id, current.sort]))
        next if fields == current
        if history.prepared?
          history.save_display(member, owner: owners.fetch(member), original: JSON.generate(fields), written: JSON.generate(current))
        else
          @issue.call("display", id, "Some display settings differ. Prepare history and supply its key for an exact return")
        end
      end
    end

    def fingerprints(ids)
      NativeMemberFingerprints.new(@db, @engine).fetch(ids)
    end

    def restore(id, current, saved, owner)
      if owner != saved.fetch("owner")
        @issue.call("display", id, "Native account changed. Retained its current display settings only")
        return current
      end
      original = DisplayRecord.validate_fields!(JSON.parse(saved.fetch("original")))
      written = JSON.parse(saved.fetch("written"))
      return original if written == current

      # A language change must not discard a preserved regional clock.
      # Never reactivate an obsolete locale or time zone on a later move.
      @issue.call("display", id, "Native display settings changed. The new choices take precedence")
      merged = original.except("alerts")
      alerts = AlertSettings.restore(original["alerts"], written["alerts"], current["alerts"])
      merged["alerts"] = alerts if alerts
      [DisplayRecord::CLOCK, DisplayRecord::LANGUAGE, DisplayRecord::FORMAT].each do |keys|
        origin, *values = keys
        next if current.slice(*values) == written.slice(*values)
        updated = current.slice(*values)
        merged = merged.except(*keys).merge(updated)
        merged[origin] = @engine if updated.any? && @engine != merged["engine"]
      end
      merged
    end
  end
end
