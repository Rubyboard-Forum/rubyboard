require "set"
require_relative "contact_record"
require_relative "native_member_fingerprints"
require_relative "native_contacts"

module BoardMove
  # The native list is authoritative. A sealed copy can hold a date which
  # the destination cannot store, or a contact it cannot represent privately.
  class NativeContactTransfer
    def initialize(db, engine, issue:)
      @adapter = NativeContacts.new(db, engine)
      @fingerprints = NativeMemberFingerprints.new(db, engine)
      @issue = issue
      @requested = Hash.new { |hash, owner| hash[owner] = {} }
      @digest = Digest::SHA256.new
    end

    def approval_input = @digest.hexdigest

    def add(row)
      owner, peer, added = ContactRecord.validate!(row)
      raise Invalid, "Duplicate private contact" if @requested[owner].key?(peer)
      @requested[owner][peer] = added
    end

    def apply(accounts, history)
      return if @requested.empty?
      ids = accounts.ids
      by_native = ids.invert
      report = ->(kind, id, reason) { @issue.call(kind, by_native[id] || 0, reason) }
      @requested.each do |owner, contacts|
        member = account!(accounts, owner)
        peers = contacts.keys.map { |peer| account!(accounts, peer) }
        @adapter.write(member: member, peers: peers, issue: report)
      end
      current = read_lists(by_native.keys.to_set, report)
      if history.prepared?
        bindings = @fingerprints.fetch(by_native.keys)
        ignored = @adapter.ignored_pairs(owners: @requested.keys.map { |id| ids.fetch(id) }.to_set)
      end
      @requested.each do |owner, contacts|
        member = ids.fetch(owner)
        actual = current[member]
        local_ids = actual.map { |peer| by_native.fetch(peer) }.sort
        @digest.update(JSON.generate([owner, local_ids]))
        snapshot = digest(actual)
        missing = 0
        contacts.each do |peer, added|
          native = ids.fetch(peer)
          installed = actual.include?(native)
          next if installed && !added
          if bindings
            preference = ignored[member]&.include?(native)
            @digest.update(JSON.generate([owner, peer, preference]))
            @issue.call("contact", owner, "Unverified ignore list. Review the archived contacts before a return") if preference.nil?
            history.save_contact(member, native, owner: bindings.fetch(member), target: bindings.fetch(native),
              added: added || 0, installed: installed, snapshot: snapshot, ignored: preference)
          else
            missing += 1
          end
        end
        if missing.positive?
          @issue.call("contact", owner, "#{missing} contacts or dates require protected history for a complete return")
        end
      end
    end

    def export(package, members:, saved:)
      current = read_lists(members, @issue)
      bindings = @fingerprints.fetch(saved.keys.flatten.uniq)
      ignored = saved.empty? ? {} : @adapter.ignored_pairs(owners: saved.keys.map(&:first).to_set)
      dates = {}
      snapshots = {}
      saved.each do |(member, peer), data|
        list = current[member]
        snapshots[member] ||= digest(list)
        # An empty buddy list can stay empty even though its owner
        # deliberately put the archived contact on the ignore list.
        preference = ignored[member]&.include?(peer)
        same_accounts = bindings[member] == data["owner"] && bindings[peer] == data["target"]
        same_list = data["installed"] ? list.include?(peer) : snapshots[member] == data["snapshot"]
        unless same_accounts && same_list && !preference.nil? && preference == data["ignored"]
          @issue.call("contact", member, "Native account or contact list changed. Retained the current native choice")
          next
        end
        dates[[member, peer]] = data["added"].nonzero?
      end
      dates.each_key { |member, peer| current[member].add(peer) }
      current.each do |member, peers|
        peers.each { |peer| package.add("contact", member: member, peer: peer, added: dates[[member, peer]]) }
      end
    end

    private

    def account!(accounts, id)
      if accounts.guest?("author" => id) || !accounts.ids.key?(id)
        raise Invalid, "Unknown or guest private contact"
      end
      accounts.ids.fetch(id)
    end

    def read_lists(members, issue)
      lists = Hash.new { |hash, owner| hash[owner] = Set.new }
      @adapter.read(members: members, issue: issue) do |owner, peer|
        unless members.include?(owner) && members.include?(peer) && owner != peer && lists[owner].add?(peer)
          raise Invalid, "Invalid native private contact"
        end
      end
      lists
    end

    def digest(peers) = Digest::SHA256.hexdigest(JSON.generate(peers.sort))
  end
end
