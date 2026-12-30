require "json"
require_relative "protected_mail_file"
require_relative "native_mail_identity"

module BoardMove
  # Only files without a native download use this archive. Separate the
  # writer's source mail IDs from the reader's newly assigned package IDs.
  class NativeMailFileArchive
    def initialize(db, engine, issue:, preserve: ENV.fetch("PRESERVE_MAIL_FILES", "no"))
      raise Invalid, "Use PRESERVE_MAIL_FILES=yes or no" unless %w[yes no].include?(preserve)
      @enabled = preserve == "yes"
      @identity = NativeMailIdentity.new(db, engine) if enabled?
      @issue = issue
    end

    def enabled? = @enabled

    class Writer < NativeMailFileArchive
      def native(mail, ids:, expires:)
        return unless enabled?
        binding = @identity.capture(mail, ids: ids)
        remember(mail, expires, "native" => binding) if binding
      end

      def group(mail, origin:, expires:)
        return unless enabled?
        remember(mail, expires, "group" => origin)
      end

      def undeliverable(mail, origin:, expires:)
        return unless enabled?
        remember(mail, expires, "undeliverable" => origin)
      end

      def save(history, row, bytes)
        return unless enabled?
        id = row.fetch("id")
        target = @targets&.fetch(row.fetch("mail"), nil)
        unless target && target.fetch(:expires) > Time.now.to_i
          @issue.call("mail_file", id, "Cannot verify a retained private message for protected file return")
          return
        end
        history.save_mail_file(row, bytes: bytes, **target)
        @issue.call("protected_file", id, "Kept in encrypted history for private return and fresh review")
      end

      private

      def remember(mail, expires, data)
        binding = JSON.generate(data)
        return if binding.bytesize > ProtectedMailFile::MAX_BINDING
        raise Invalid, "Invalid private file deadline" unless expires > mail.fetch("time") &&
          expires <= Time.now.to_i + 180 * 86_400 && mail.fetch("imported_until", expires) == expires
        @targets ||= {}
        @targets[mail.fetch("id")] = { binding: binding, sender: mail.fetch("sender"), expires: expires }
      end
    end

    class Reader < NativeMailFileArchive
      Parent = Struct.new(:sender, :expires, :binding, :package_id)
      UNAVAILABLE = "Private file omitted because the message, its owner or its readers could not be verified"

      def initialize(...)
        super
        @parents = {}
        @by_copy = {}
        @by_group = {}
        @by_undeliverable = {}
      end

      # Index only compact bindings during the initial authenticated pass.
      # Do not keep filenames, comments or attachment contents in the index.
      def register(header)
        unless enabled?
          @issue.call("mail_file", header.fetch("id"), "File remains in protected history. Review PRESERVE_MAIL_FILES before returning")
          return
        end
        key = parent_key(header)
        data = JSON.parse(header.dig("data", "binding"), max_nesting: 8, allow_duplicate_key: false)
        parent = Parent.new(header.fetch("member"), header.fetch("expires"), data)
        if @parents.key?(key)
          raise Invalid, "Conflicting private file references" unless @parents.fetch(key) == parent
          return
        end
        @parents[key] = parent
        raise Invalid, "Malformed private file reference" unless data.is_a?(Hash) && data.one?
        if data.key?("native")
          identity = data.fetch("native")
          NativeMailIdentity.validate!(identity)
          raise Invalid, "Wrong private file sender" unless parent.sender == identity.fetch("sender")
          raise Invalid, "Wrong private file engine" unless identity["engine"] == header["engine"]
          identity.fetch("ids").each { |id| (@by_copy[id] ||= []) << parent }
        elsif data["group"].is_a?(String) && /\A[0-9a-f]{32}\z/.match?(data["group"])
          index(@by_group, [data["group"], key.last], parent)
        elsif data["undeliverable"].is_a?(String) && /\A[0-9a-f]{32}\z/.match?(data["undeliverable"])
          index(@by_undeliverable, [data["undeliverable"], key.last], parent)
        else
          raise Invalid, "Unknown private file reference"
        end
      rescue JSON::ParserError
        raise Invalid, "Unreadable private file reference"
      end

      # A direct message with a protected attachment must travel as a
      # mail_item, even if it would otherwise become a conversation.
      def match(mail, ids:)
        candidates = @by_copy[ids.first]
        return unless candidates

        # A later import can reuse a deleted message ID. Only a complete
        # identity match can select a letter. If two archives describe the
        # same letter, withhold both files and keep the earlier deadline.
        matches = candidates.select do |parent|
          parent.sender == mail["sender"] && @identity.matches?(parent.binding.fetch("native"), mail, ids: ids)
        end
        return if matches.empty?
        if matches.one?
          assign(matches.first, mail.fetch("id"))
        else
          matches.each { |parent| parent.package_id = false }
        end
        # Even an expired parent needs its deadline. Otherwise a retained
        # import can give the same letter another 180 days.
        matches.map(&:expires).min
      end

      # The group reader has already checked every historical participant.
      # Never substitute a live group, a display name or a coincident PM ID.
      def match_group(row, id)
        parent = @by_group[row.values_at("origin", "id")]
        return unless parent && parent.sender == row["member"] && parent.expires == row["expires"]
        assign(parent, id)
      end

      def match_undeliverable(row, id)
        return unless row["kind"] == "undeliverable_mail" && row["table"] == "mail_item"
        parent = @by_undeliverable[row.values_at("origin", "id")]
        return unless parent && parent.sender == row["member"] && parent.expires == row["expires"]
        assign(parent, id)
      end

      def export(package, records, after:)
        return unless enabled? && @parents.any?
        ProtectedMailFile.each_file(records) do |header, bytes|
          parent = @parents.fetch(parent_key(header))
          if parent.expires <= Time.now.to_i
            @issue.call("mail_file", header["id"], "Private file expired. Run prune-history on the stopped copy")
            next
          end
          unless parent.package_id
            @issue.call("mail_file", header["id"], UNAVAILABLE)
            next
          end
          after += 1
          raise Invalid, "No available private file ID" unless MailItem.id?(after)
          data = header.fetch("data")
          package.image("mail_file", bytes, id: after, mail: parent.package_id, name: data.fetch("name"),
            time: data["time"], comment: data["comment"], released: false, downloads: FileDownloads.read(data))
        end
      end

      private

      def index(lookup, key, parent)
        raise Invalid, "Conflicting private mail identities" if lookup.key?(key)
        lookup[key] = parent
      end

      def parent_key(header) = [header.fetch("origin"), header.dig("data", "mail")]

      def assign(parent, id)
        # Multiple plausible letters are not a safe parent. Withhold all
        # related files if the native reader split an ambiguous envelope.
        parent.package_id = parent.package_id.nil? ? id : false
      end
    end
  end
end
