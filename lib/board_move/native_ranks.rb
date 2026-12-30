require_relative "rank_record"
require_relative "phpbb_ranks"
require_relative "mybb_ranks"
require_relative "smf_ranks"
require_relative "native_rank_history"

module BoardMove
  # Only owners can opt in to a new global rank ladder on a PHP forum.
  # The reader never treats a staff group or a group badge as a title.
  class NativeRanks
    attr_reader :approval_input

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @adapter = case engine
      when "mybb18" then MybbRanks
      when "smf20", "smf21" then SmfRanks
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33" then PhpbbRanks
      else raise Invalid, "Unsupported rank profile"
      end
    end

    def export(package, members:, history:)
      return unless option?("PRESERVE_RANKS")
      catalog = snapshot(members)
      recovery(history).restore(catalog, members)
      catalog.write(package)
    end

    def apply(package, accounts:, history:)
      install = option?("RESTORE_RANKS")
      return if package.counts["rank"].zero? && package.counts["rank_holder"].zero?
      unless install
        @issue.call("rank", 0, "Ranks remain in the private transfer. Review RESTORE_RANKS before installing")
        return
      end
      source = read_package(package)
      writer = @adapter.new(@db, @engine, issue: @issue, tag: package.approval[0, 12])
      existing = snapshot(Set.new)
      assigned = {}
      installed = {}
      source.definitions.each do |id, fields|
        installed[id] = writer.install(fields)
      end
      source.holders.each do |member, rank|
        raise Invalid, "Guest cannot hold an imported title" if accounts.guest?("author" => member)
        # Review warnings must identify the source member even when InnoDB
        # allocates a different account ID after the trial rollback.
        native = accounts.ids.fetch(member)
        if installed[rank] && writer.assign(member: native, rank: installed[rank], source_member: member)
          assigned[member] = rank
        else
          @issue.call("rank", member, "Native title unavailable. Check the original assignment")
        end
      end

      targets = source.holders.keys.map { |member| accounts.ids.fetch(member) }.to_set
      after = snapshot(targets)
      # AUTO_INCREMENT may advance even during a rolled-back rehearsal.
      # Compare the resulting definitions and account relationships by value.
      summary = installed.transform_values { |value| !!value }
      @approval_input = Digest::SHA256.hexdigest(JSON.generate([existing.definitions.sort, summary, assigned]))
      recovery(history).save(source, after, accounts.ids, installed, assigned)
    end

    private

    def recovery(history) = NativeRankHistory.new(@db, @engine, history, @issue)

    def option?(name)
      value = ENV.fetch(name, "no")
      raise Invalid, "Use #{name}=yes or no" unless %w[yes no].include?(value)
      value == "yes"
    end

    def snapshot(members)
      adapter = @adapter.new(@db, @engine, issue: @issue)
      catalog = RankRecord::Catalog.new
      adapter.catalog(members: members) do |fields|
        begin
          RankRecord.validate!(fields)
        rescue Invalid
          @issue.call("rank", fields["id"], "Unsupported rank label or image reference omitted")
          next
        end
        catalog.add(fields)
      end
      adapter.assignments(members: members) do |member, rank|
        if members.include?(member) && catalog.definitions.key?(rank)
          catalog.assign(member, rank)
        else
          @issue.call("rank", member, "Title relates to an unavailable rank or member")
        end
      end
      catalog
    end

    def read_package(package)
      catalog = RankRecord::Catalog.new
      package.each do |row|
        case row["type"]
        when "rank" then catalog.add(row)
        when "rank_holder" then catalog.assign(*RankRecord.assignment!(row))
        end
      end
      catalog
    end
  end
end
