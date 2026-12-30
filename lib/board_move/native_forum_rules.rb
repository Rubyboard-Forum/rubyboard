require "cgi"
require "digest"
require "json"
require "set"
require_relative "forum_rule_record"
require_relative "native_rule_presentation"

module BoardMove
  # The native rule fields are independent from the separate, reviewed
  # presentation. An edited or cleared native rule supersedes the archive.
  class NativeForumRules
    attr_reader :approval_input

    BATCH = 24
    State = Data.define(:id, :name, :scope, :identity, :original, :held)
    private_constant :BATCH, :State

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported forum rules profile" unless ENGINES.include?(engine)
      @db, @engine, @issue = db, engine, issue
      @table, @key, @identity, @fields = if smf?
        ["boards", "id_board", %w[name id_parent id_cat redirect], []]
      elsif mybb?
        ["forums", "fid", %w[name pid type linkto], ForumRuleRecord::MY_FIELDS]
      else
        ["forums", "forum_id", %w[forum_name parent_id forum_type forum_link], ForumRuleRecord::PHP_FIELDS]
      end
    end

    def export(package, forums:, history:)
      preserve = BoardMove.preserve_forum_rules?
      checked = Set.new
      if history.forum_rules?
        recover(package, history, forums, checked)
      end
      return unless preserve && !smf?

      last = 0
      loop do
        batch = states("#{@key}>#{last} ORDER BY #{@key} LIMIT #{BATCH}")
        break if batch.empty?
        batch.each_value do |state|
          raise Invalid, "Invalid native forum rules cursor" unless state.id > last
          last = state.id
          export_current(package, state, forums) unless checked.include?(state.id)
        end
        break if batch.length < BATCH
      end
    end

    def apply(package, forums:, history:)
      restore = BoardMove.restore_forum_rules?
      renderer = NativeRulePresentation.new(@engine)
      decisions = Digest::SHA256.new
      seen = Set.new
      @approval_input = nil
      rules = package.enum_for(:each).lazy.select { |row| row["type"] == "forum_rule" }
      rules.each_slice(BATCH) do |rows|
        raise Invalid, "Prepare protected history before restoring forum rules" unless history.prepared?
        @db.require_transactional!([@table]) if seen.empty?
        targets = rows.map do |row|
          ForumRuleRecord.validate!(row)
          next if row["forum"].zero?
          id = forums[row["forum"]]
          unless ForumRuleRecord.id?(id) && seen.add?(id)
            raise Invalid, "Unknown or repeated destination for forum rules"
          end
          id
        end
        before = lookup(targets.compact, lock: true)
        changed = {}
        rows.zip(targets).each do |row, id|
          next unless id
          state = before[id]
          unless state&.held && state.scope == "discussion" && !populated?(state.original)
            raise Invalid, "Forum rules require a new, empty, held discussion forum"
          end
          proposed = row["presentation"]
          written = restore && proposed ? renderer.fields(proposed) : nil
          if written
            @db.update(@table, @key, id, written)
            changed[id] = state.with(original: written)
          elsif proposed
            reason = restore ? "Rule presentation cannot be represented here. Retained in protected history" :
              "Rule presentation retained privately. Review RESTORE_FORUM_RULES before installing"
            report(row["forum"], reason)
          end
          # Never include auto-generated forum IDs or random hold passwords
          # in the approval, as both change after a rolled-back rehearsal.
          decisions.update(JSON.generate([row["forum"], state.name, state.original.sort, written&.sort]))
        end
        unless changed.empty? || changed == lookup(changed.keys, lock: true)
          raise Invalid, "Destination changed while saving forum rules"
        end
        rows.zip(targets).each do |row, id|
          if id
            state = changed[id] || before.fetch(id)
            history.save_forum_rule(row: row.merge("forum" => id), signature: signature(state))
          else
            history.save_forum_rule(row: row, signature: detached(row))
          end
        end
        @approval_input = [restore, decisions.hexdigest]
      end
    end

    private

    def smf? = @engine.start_with?("smf")
    def mybb? = @engine == "mybb18"
    def report(id, reason) = @issue.call("forum_rule", id, reason)
    def digest(values) = Digest::SHA256.hexdigest(JSON.generate(values))

    def signature(state)
      digest([@engine, state.id, state.identity, state.original.sort])
    end

    def detached(row)
      digest([@engine, "detached", *row.values_at("engine", "origin_id", "scope", "label"), row["original"].sort])
    end

    # Retain counts, not full rule texts, between authenticated passes.
    def recover(package, history, forums, checked)
      counts = Hash.new(0)
      history.each_forum_rule do |row, _|
        ForumRuleRecord.validate!(row)
        counts[row["forum"]] += 1 if row["forum"].positive?
      end
      history.each_forum_rule.each_slice(BATCH) do |entries|
        current = lookup(entries.map { |row, _| row["forum"] }.reject(&:zero?).uniq)
        entries.each do |row, saved|
          id = row.fetch("forum")
          if id.zero?
            raise Invalid, "Inconsistent detached forum rules" unless saved == detached(row)
            package.add("forum_rule", **row.except("type"))
            next
          end
          next unless checked.add?(id)
          state = current[id]
          if state && state.scope == "discussion" && forums.include?(id) && counts[id] == 1 && signature(state) == saved
            package.add("forum_rule", **row.except("type"))
          else
            report(id, "Forum rules changed, disappeared or became ambiguous. Older rules withheld")
            export_current(package, state, forums) if state
          end
        end
      end
    end

    def export_current(package, state, forums)
      return if smf? || !populated?(state.original)
      id = state.id
      linked = state.scope == "discussion"
      if linked && !forums.include?(id)
        return report(id, "Rules belong to an excluded discussion forum")
      end
      row = { "type" => "forum_rule", "scope" => state.scope, "forum" => linked ? id : 0,
        "engine" => @engine, "origin_id" => id, "label" => state.name, "original" => state.original, "presentation" => nil }
      ForumRuleRecord.validate!(row)
      package.add("forum_rule", **row.except("type"))
    end

    def populated?(fields)
      if smf?
        false
      elsif mybb?
        fields["rules"] != "" || fields["rulestitle"] != "" || fields["rulestype"] != @default_options
      else
        fields["forum_rules_options"] != @default_options ||
          fields.except("forum_rules_options").values.any? { |value| value != "" }
      end
    end

    def lookup(ids, lock: false)
      return {} if ids.empty?
      raise Invalid, "Invalid forum reference" unless ids.all? { |id| ForumRuleRecord.id?(id) }
      states("#{@key} IN (#{ids.join(',')})", lock: lock)
    end

    # Confirm the target still matches NativeTree's hold without ever
    # retrieving a forum password. Opening the forum later does not change
    # its identity. Moving, renaming or turning it into a redirect does.
    def hold_test
      if smf?
        "member_groups=''"
      elsif mybb?
        "active=0 AND `open`=0 AND allowhtml=0 AND allowmycode=0 AND password REGEXP '^[0-9a-f]{32}$'"
      else
        "forum_status=1 AND forum_password REGEXP '^[0-9a-f]{32}$'"
      end
    end

    def states(condition, lock: false)
      verify_schema!(lock)
      held = lock ? "(#{hold_test})" : "0"
      columns = [@key, held, *@identity, *@fields]
      rows = @db.query("SELECT #{columns.join(',')} FROM {prefix}#{@table} WHERE #{condition}#{' FOR UPDATE' if lock}").rows
      rows.each_with_object({}) do |(id, hold, *data), result|
        raise Invalid, "Invalid or duplicate native forum ID" unless ForumRuleRecord.id?(id) && !result.key?(id)
        identity = data.shift(@identity.size)
        fields = @fields.zip(data).to_h
        raise Invalid, "Invalid native forum rules" unless smf? || ForumRuleRecord.original?(@engine, fields)
        result[id] = State.new(id, identity.first, scope(identity), identity, fields, hold == 1)
      end
    end

    def verify_schema!(lock)
      @columns ||= @db.query(<<~SQL).rows.to_h
        SELECT column_name, CASE WHEN column_name IN ('forum_rules_options', 'rulestype')
          THEN column_default END FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{@table}'
      SQL
      required = [@key, *@identity, *@fields]
      if lock
        required.concat(if smf?
          %w[member_groups]
        elsif mybb?
          %w[active open allowhtml allowmycode password]
        else
          %w[forum_status forum_password]
        end)
      end
      unless (required - @columns.keys).empty?
        raise Invalid, "Incomplete native forum rules schema"
      end
      return if smf? || @default_options
      default = @columns.fetch(mybb? ? "rulestype" : "forum_rules_options").to_s
      raise Invalid, "Unknown default forum rule options" unless default.match?(/\A(?:-?\d+|'-?\d+')\z/)
      @default_options = Integer(default.delete("'"), 10)
    end

    def scope(identity)
      _, _, kind, link = identity
      return link == "" ? "discussion" : "redirect" if smf?
      return "category" if kind == (mybb? ? "c" : 0)
      return "redirect" if !mybb? && kind == 2
      return "unknown" unless kind == (mybb? ? "f" : 1)
      return "discussion" if link == ""
      mybb? ? "redirect" : "unknown"
    end
  end
end
