require "digest"
require_relative "mail_threads"

module BoardMove
  module NativeMailThreads
    KIND = "mail_thread".freeze
    TABLE = "mail_threads".freeze

    # Identify a verified history entry, never a bare database ID. Sequence
    # numbers can change when a different expiring record is pruned.
    def self.token(origin, kind, table, id)
      Digest::SHA256.hexdigest(JSON.generate([origin, kind, table, id]))
    end

    def self.reference(row)
      token(*row.values_at("origin", "kind", "table", "id"))
    end

    def self.validate!(row)
      data = row.fetch("data")
      unless row["kind"] == KIND && ENGINES.include?(row["engine"]) && row["table"] == TABLE &&
          row["original"].empty? && row.slice(*HistoryRecord::LINKS).empty? && row.key?("expires") &&
          data.keys.sort == %w[child root] && data["child"] != data["root"] &&
          data.values.all? { |s| s.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(s) }
        raise Invalid, "Invalid protected conversation link"
      end
    end

    class Writer
      def initialize(db, engine, links, history, issue:)
        @db, @engine, @links, @history, @issue = db, engine, links, history, issue
        @wanted = links.keys.to_set.merge(links.values)
        @pairs, @proofs = {}, {}
        @native = Set.new
        @decisions = Digest::SHA256.new
      end

      def child?(row) = @links.key?(row.values_at("type", "id"))
      def approval_input = @decisions.hexdigest

      # Only use a native thread where both people still have both copies.
      # Do this before capturing the native identity, which includes SMF's head.
      def delivered(row, mail, id, adapter)
        key = row.values_at("type", "id")
        return if @engine == "mybb18" || !@wanted.include?(key)
        copies = mail.fetch("recipients")
        return unless mail["sent"] && !mail.key?("groups") && copies.one? &&
          copies.first["kept"] && !copies.first["blind"] && mail["sender"] != copies.first["member"]
        pair = [mail["sender"], copies.first["member"]].sort
        unless (parent = @links[key])
          @pairs[key] = [pair, id]
          return
        end
        owners, head = @pairs[parent]
        return unless pair == owners && MailItem.id?(head) && MailItem.id?(id)
        if @engine.start_with?("smf")
          @db.update("personal_messages", "id_pm", id, id_pm_head: head)
        elsif adapter.thread_column?
          @db.update("privmsgs", "msg_id", id, root_level: head)
        else
          return
        end
        @native.add(key)
      end

      def archived(row, kind, expires)
        table = kind == "group_mail" ? kind : row.fetch("type")
        record(row, NativeMailThreads.token(@history.mail_origin, kind, table, row["id"]), expires)
      end

      def record(row, proof, expires)
        key = row.values_at("type", "id")
        @proofs[key] = [proof, expires] if @wanted.include?(key)
      end

      def finish
        @links.each do |child, root|
          decision = if @native.include?(child)
            "native"
          elsif @proofs[child] && @proofs[root]
            left, right = @proofs.fetch(child), @proofs.fetch(root)
            @history.save_mail_thread(left.first, right.first, expires: [left.last, right.last].min)
            @issue.call(KIND, child.last, "Private conversation link retained in expiring protected history")
            "protected"
          else
            @issue.call(KIND, child.last, "Conversation link omitted. Check retained letters and prepare protected history")
            "omitted"
          end
          @decisions.update(JSON.generate([child, root, decision]))
        end
      end
    end

    class Reader
      def initialize(engine)
        @engine = engine
        @native, @references, @dates, @heads, @protected = {}, {}, {}, {}, []
        @wanted = Set.new
      end

      def register(row)
        raise Invalid, "Mismatched conversation profile" unless row["engine"] == @engine
        return if HistoryRecord.expired?(row)
        pair = row.fetch("data").fetch_values("child", "root")
        @protected << pair
        @wanted.merge(pair)
      end

      def observe(row, type, head, proofs)
        key = [type, row.fetch("id")]
        @dates[key] = row.fetch("time")
        if @engine != "mybb18"
          @native[key.last] = key
          @heads[key] = head unless head == 0 || head == key.last
        end
        proofs.each { |proof| attach(key, proof) }
      end

      def archived(entry, id, type)
        key = [type, id]
        @dates[key] = entry.fetch("time")
        attach(key, NativeMailThreads.reference(entry))
      end

      def export(package, issue:)
        candidates = Hash.new { |hash, child| hash[child] = Set.new }
        @heads.each { |child, id| candidates[child].add(@native[id]) }
        @protected.each do |left, right|
          child, root = @references.values_at(left, right)
          if child && root
            candidates[child].add(root)
          else
            issue.call(KIND, 0, "Protected conversation link has no unique verified pair of letters")
          end
        end
        candidates.each do |child, roots|
          root = roots.first
          if roots.one? && root && !candidates.key?(root) && @dates.fetch(root) <= @dates.fetch(child)
            MailThreads.write(package, child, root)
          else
            issue.call(KIND, child.last, "Missing, conflicting, chained or later conversation root omitted")
          end
        end
      end

      private

      def attach(key, proof)
        return unless @wanted.include?(proof)
        @references[proof] = @references.fetch(proof, key) == key ? key : nil
      end
    end
  end
end
