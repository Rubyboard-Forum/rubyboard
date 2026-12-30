require "digest"
require "json"
require_relative "package"
require_relative "legacy_markup"
require_relative "photo_layout"
require_relative "mail_item"
require_relative "mail_draft"
require_relative "post_draft"
require_relative "display_record"
require_relative "profile_record"
require_relative "source_file"

module BoardMove
  # Compare two private extractions after local IDs have been reassigned.
  # Keep a tally, not a set: losing the second copy of an identical post
  # matters. No names, message text, file paths or hashes leave this process.
  class ContentComparison
    def self.compare(before_path, after_path)
      before = Snapshot.new(before_path)
      after = Snapshot.new(after_path, previous_profiles: before.live_profiles)
      kinds = (before.entries.keys | after.entries.keys).sort
      results = kinds.to_h do |kind|
        originals = before.entries.fetch(kind, {})
        copies = after.entries.fetch(kind, {})
        matched = originals.sum { |key, n| [n, copies.fetch(key, 0)].min }
        [kind, { matched: matched, missing: originals.values.sum - matched, added: copies.values.sum - matched }]
      end
      equal = results.values.all? { |r| r[:missing].zero? && r[:added].zero? }
      { exact_content: equal, before: before.summary, after: after.summary, comparisons: results,
        profile_version_changes: after.version_changes }
    end

    class Snapshot
      attr_reader :entries, :live_profiles, :version_changes

      def initialize(path, previous_profiles: {})
        @previous_profiles = previous_profiles
        @live_profiles = {}
        @version_changes = Hash.new(0)
        @package = Package.new(path)
        @entries = {}
        @members, @forums, @topics, @posts = {}, {}, {}, {}
        @letters, @messages, @drafts, @images, @groups = {}, {}, {}, {}, {}
        @placement = {}
        @sections, @branches = {}, {}
        @layout = PhotoLayout.new
        index_private_records
        discussions
        related_records
      rescue KeyError, TypeError, ArgumentError
        raise Invalid, "Invalid content or missing reference in private transfer"
      end

      def summary
        { engine: @package.engine, record_counts: @package.counts }
      end

      private

      def digest(*values)
        Digest::SHA256.hexdigest(JSON.generate(values))
      end

      def count(kind, *values)
        key = digest(*values)
        counts = (@entries[kind] ||= Hash.new(0))
        counts[key] += 1
        key
      end

      def remember(index, row, value)
        id = row.fetch("id")
        raise Invalid, "Missing or duplicate content ID" unless MailItem.id?(id) && !index.key?(id)
        index[id] = value
      end

      def index_private_records
        @package.each do |row|
          case row.fetch("type")
          when "member"
            # A guest may have no account on PHP and a placeholder in Rails.
            identity = count("member", row.fetch("name"), row.fetch("time")) unless row["status"] == "guest"
            remember(@members, row, identity)
            if identity
              email = MemberEvidence.contact(row["email"])
              count("member_email", identity, email) if email
              count("original_name", identity, row["original_name"]) if row["original_name"]
              count("earlier_name", identity, row["earlier_name"]) if row["earlier_name"]
              count("account_fields", identity, AccountFields.comparison(row["account_fields"])) if row["account_fields"]
            end
            signature = row["archived_signature"] || row["signature"]
            if identity && signature.is_a?(String) && !signature.empty?
              count("signature", identity, signature)
              count("signature_display", identity, row["signature"])
            end
          when "section"
            remember(@sections, row, row.slice("name", "position"))
          when "branch"
            remember(@branches, row, row.slice("parent", "section", "position", "description"))
          when "access_group"
            remember(@groups, row, row.fetch("name"))
          when "inline_photo"
            @layout.add(row)
          when "image"
            remember(@images, row, [row.fetch("post"), row["alt"]])
          end
        end
      end

      def discussions
        paths = forum_paths
        forum = topic = opening = nil
        reader = BoardTransfer::Reader.new(@package.discussions)
        reader.each do |row|
          case row.fetch("type")
          when "forum"
            forum = count("forum", row.fetch("name"), paths[row.fetch("id")])
            remember(@forums, row, forum)
          when "topic"
            opening = row
          when "post"
            author = row.fetch("author")
            owner = author.zero? ? nil : @members.fetch(author)
            attributes = @package.post_formats.attributes(row)
            post = digest(owner, row.fetch("name"), row.fetch("time"), row["subject"], body(row.fetch("id"), attributes))
            if opening
              # Independent threads can have the same title, even in one
              # forum. Bind every reply to its opening post as well.
              topic = digest(forum, opening.fetch("title"), post)
              remember(@topics, opening, topic)
              count("topic", topic, opening.fetch("locked"), opening.fetch("pinned"))
              count("topic_views", topic, opening.fetch("views", 0))
              opening = nil
            end
            key = count("post", topic, post)
            remember(@posts, row, key)
            count("post_format", key, attributes.fetch("markup"))
            if (source = @package.post_formats.rendering[row.fetch("id")])
              count(PostRendering::KIND, key, source.fetch("engine"), source.fetch("fields").sort)
            end
          end
        end
        @layout.verify_complete!
        raise Invalid, "Discussion file changed" unless reader.digest == @package.discussion_digest
      end

      # An export can list a child before its parent. Resolve paths from a
      # verified pass over the names, without retaining any posts in memory.
      def forum_paths
        # phpBB's left_id counts descendants, SMF numbers boards, and
        # MyBB permits gaps. Compare the order seen by readers.
        sections = {}
        sibling_order(@sections).each do |id, rank|
          sections[id] = count("section", @sections.fetch(id).fetch("name"), rank)
        end
        return {} if @branches.empty?
        positions = {}
        @branches.group_by { |_, row| row.fetch_values("section", "parent") }.each_value do |siblings|
          positions.merge!(sibling_order(siblings))
        end
        names, paths = {}, {}
        reader = BoardTransfer::Reader.new(@package.discussions)
        reader.each { |row| remember(names, row, row.fetch("name")) if row["type"] == "forum" }
        raise Invalid, "Discussion file changed" unless reader.digest == @package.discussion_digest
        raise Invalid, "Incomplete forum tree" unless names.keys.sort == @branches.keys.sort
        @branches.each_key do |start|
          pending = Set.new
          id = start
          until id.zero? || paths.key?(id)
            raise Invalid, "Circular forum tree" unless pending.add?(id)
            id = @branches.fetch(id).fetch("parent")
          end
          pending.to_a.reverse_each do |child|
            branch = @branches.fetch(child)
            parent, section = branch.fetch_values("parent", "section")
            if parent != 0 && @branches.fetch(parent).fetch("section") != section
              raise Invalid, "Forum parent belongs to another category"
            end
            ancestor = parent.zero? ? (section.zero? ? nil : sections.fetch(section)) : paths.fetch(parent)
            path = digest(ancestor, names.fetch(child), positions.fetch(child))
            count("branch", path, branch.fetch("description"))
            paths[child] = path
          end
        end
        paths
      end

      def sibling_order(rows)
        rows.sort_by { |id, row| [row.fetch("position"), id] }.map(&:first).each_with_index.to_h
      end

      def body(id, attributes)
        text = attributes.fetch("body")
        return text unless @layout.include?(id)

        # Only replace verified standalone markers. A literal tag in a code
        # sample, or an arbitrary line resembling a tag, is still text.
        markers = @layout.take(id, text, engine: @package.engine, markup: attributes.fetch("markup"),
          verified_markup: @package.post_formats.mode(id))
        lines = text.lines
        markers.each do |line, image|
          post, alt = @images.fetch(image)
          raise Invalid, "Inline image belongs to another post" unless post == id
          @placement[image] = line
          lines[line - 1] = ["photo", alt]
        end
        lines
      end

      # Restoring a compatible custom field creates a live definition on
      # the destination version. Only a unique live source with the same
      # family, owner, definition, label and value can explain that change.
      # Protected copies always retain their exact engine identifier.
      def profile_value(row, live:)
        fields = ProfileRecord.validate!(row, source_engine: live ? @package.engine : "rubyboard")
        owner = member(fields)
        raise Invalid, "Guest profile content cannot be compared" unless owner
        engine = fields.fetch("engine")
        content = digest(owner, NativeProfileRecovery.family(engine), *fields.values_at("field", "label", "value", "fingerprint"))
        if live
          earlier = @previous_profiles[content]
          @live_profiles[content] = @live_profiles.key?(content) ? nil : engine
          if earlier && earlier != engine && @package.engine == engine
            @version_changes["#{earlier}_to_#{engine}"] += 1
            engine = earlier
          end
        end
        key = count("profile_value", engine, content)
        count("profile_personal", key) if live && fields["personal"]
      end

      def related_records
        pending_files = []
        draft_replies = []
        ranks = {}
        artwork = { "smiley" => {}, "icon" => {} }
        @package.each do |row|
          kind = row.fetch("type")
          if row.key?("source_file") && !SourceFile::TYPES.include?(kind)
            raise Invalid, "Unexpected source file metadata"
          end
          case kind
          when "calendar_record", "activity_record", "reason_record", "notice_record", "smiley_record"
            count(kind, *row.values_at("engine", "catalog", "kind", "id"), row.fetch("fields").sort)
          when "help_record"
            # The catalog and original IDs survive each move. The same
            # section number on a second board is a different parent.
            count(kind, *row.values_at("engine", "catalog", "kind", "id", "language_pack"), row.fetch("fields").sort)
          when "forum_rule"
            owner = row.fetch("forum").zero? ? nil : @forums.fetch(row.fetch("forum"))
            original = row.fetch("original").sort
            count(kind, owner, *row.values_at("engine", "origin_id", "label", "scope"),
              original, row["presentation"]&.sort, row["prepared"]&.sort)
          when "rank"
            fields = RankRecord.validate!(row)
            remember(ranks, fields, count(kind, fields.except("id").sort))
          when "rank_holder"
            id, rank = RankRecord.assignment!(row)
            count(kind, @members.fetch(id), ranks.fetch(rank))
          when "artwork"
            data = ArtworkRecord.validate!(row)
            @package.bytes(row)
            scope = data["forum"].zero? ? nil : @forums.fetch(data["forum"])
            key = count(kind, scope, data.except("forum", "id").sort, row["file"])
            remember(artwork.fetch(data["kind"]), data, key)
          when "artwork_variant"
            @package.bytes(row)
            id, set = ArtworkRecord.variant!(row)
            count(kind, artwork.fetch("smiley").fetch(id), set, row["file"])
          when "artwork_link"
            owner, target, icon = ArtworkRecord.link!(row)
            parent = (owner == "topic" ? @topics : @posts).fetch(target)
            count(kind, owner, parent, artwork.fetch("icon").fetch(icon))
          when "poll"
            count(kind, @topics.fetch(row.fetch("topic")), *row.values_at("question", "options", "counts", "max_choices", "guest_voters", "time"))
          when "poll_ballot"
            count(kind, @topics.fetch(row.fetch("topic")), member(row), row.fetch("choice"))
          when "follow"
            count(kind, @topics.fetch(row.fetch("topic")), member(row), row.fetch("kind"))
          when "profile", "profile_archive"
            profile_value(row, live: kind == "profile")
          when "display"
            notices = DisplayRecord.validate!(row)["alerts"]
            if notices
              count("alert_settings", member(row), notices.except("rules").sort, notices.fetch("rules").sort)
            end
          when "preference"
            count("forum_watch", member(row), @forums.fetch(row.fetch("forum"))) if row["kind"] == "watch"
          when "inbox_record"
            peer = @members.fetch(row["peer"]) if row["peer"]
            count(kind, member(row), peer, *row.fetch_values("engine", "catalog", "kind", "origin_id"), row.fetch("fields").sort)
          when "contact"
            count(kind, member(row), @members.fetch(row.fetch("peer")))
          when PostLikes::KIND
            count(kind, @posts.fetch(row.fetch("post")), member(row), row.fetch("time"))
          when PostControls::KIND
            key = @posts.fetch(row.fetch("post"))
            count(kind, key, *row.fetch_values(*PostControls::FLAGS))
            count("post_reply", key, @posts.fetch(row["reply_to"])) if row["reply_to"].positive?
          when "quote_ref"
            count(kind, @posts.fetch(row.fetch("post")), @posts.fetch(row.fetch("target")), row.fetch("line"), row.fetch("column"))
          when "message", "mail_item"
            letter(row)
          when "mail_folder"
            count(kind, member(row), row.fetch("name"))
          when "mail_draft"
            MailDraft.validate!(row)
            to, bcc = %w[to bcc].map { |field| row.fetch(field).map { |id| @members.fetch(id) }.sort }
            draft = count(kind, member(row), *row.values_at("time", "subject", "body"), to, bcc)
            if row["reply"]
              # Drafts can precede their letters. Both mail tables can have
              # the same numeric ID, and IDs change between installations.
              draft_replies << [draft, row.fetch("reply_type"), row["reply"]]
            end
          when "draft"
            PostDraft.validate!(row)
            topic = row["topic"].zero? ? nil : @topics.fetch(row["topic"])
            key = count(kind, member(row), @forums.fetch(row["forum"]), topic, *row.values_at("time", "markup", "subject", "body", "question", "options", "days"))
            count("draft_presentation", key, row["smf_presentation"].sort) if row.key?("smf_presentation")
            remember(@drafts, row, key)
          when *Package::MEDIA
            @package.bytes(row)
            # Files can precede their parents. Keep only a compact reference
            # while the rest of the package (including its seal) is checked.
            upload_time = row.fetch("time") if kind == "draft_file"
            source = row.key?("source_file") ? digest(SourceFile.read(row).sort) : nil
            pending_files << [kind, row.slice("post", "draft", "member", "mail", "id", "downloads"),
              digest(row["name"], row["alt"], row.fetch("file"), upload_time), source]
          end
        end
        @package.mail_threads.each do |child, root|
          count("mail_thread", letter_key(*child), letter_key(*root))
        end
        draft_replies.each do |draft, kind, id|
          count("mail_draft_reply", draft, letter_key(kind, id))
        end
        pending_files.each { |kind, links, bytes, source| media(kind, links, bytes, source) }
      end

      def member(row)
        @members.fetch(row.fetch("member"))
      end

      def letter_key(kind, id)
        (kind == "mail_item" ? @letters : @messages).fetch(id)
      end

      def letter(row)
        mail = MailItem.validate!(MailItem.expand(row))
        copies = mail.fetch("recipients").map do |copy|
          digest(member(copy), copy.fetch("blind"), copy.fetch("kept"), copy.fetch("read"), !!copy["via_group"])
        end
        headers = mail.fetch("groups", []).map do |group|
          name = group["name"] || @groups.fetch(group.fetch("id"))
          digest(name, group.fetch("blind"))
        end
        key = count("letter", @members.fetch(mail.fetch("sender")), *mail.values_at("time", "subject", "body", "sent"),
          copies.sort, headers.sort)
        headers.each { |header| count("group_header", key, header) }
        if (details = mail["details"])
          count("mail_details", key, details.fetch("engine"), details.fetch("fields").sort)
        end
        # Folder definitions alone can't tell us which copy is in each one.
        # Keep sender and recipient separate, even on mail to oneself.
        count("mail_state", key, "sent", @members.fetch(mail["sender"]), mail["sent_state"].sort) if mail["sent_state"]
        if mail["sent_labels"]
          count("mail_filing", key, "sent", @members.fetch(mail["sender"]), mail["sent_labels"].sort)
        end
        mail.fetch("recipients").each do |copy|
          count("mail_state", key, "received", member(copy), copy["state"].sort) if copy["state"]
          if copy["read_at"]
            count("mail_read_time", key, member(copy), copy.fetch("read_at"))
          end
          actions = copy.slice("replied", "forwarded", "forwarded_message")
          count("mail_delivery", key, member(copy), actions.sort) if actions.any?
          next unless copy["labels"]
          count("mail_filing", key, "received", member(copy), copy.fetch("inbox", true), copy["labels"].sort)
        end
        remember(row["type"] == "mail_item" ? @letters : @messages, row, key)
      end

      def media(kind, row, fingerprint, source)
        parent = case kind
        when "draft_file" then @drafts.fetch(row.fetch("draft"))
        when "mail_file" then @letters.fetch(row.fetch("mail"))
        when "avatar" then member(row)
        else @posts.fetch(row.fetch("post"))
        end
        line = @placement[row.fetch("id")] if kind == "image"
        key = count(kind, parent, line, fingerprint)
        count("file_downloads", kind, key, FileDownloads.read(row)) if FileDownloads::TYPES.include?(kind)
        count("source_files", kind, key, source) if source
      end
    end
    private_constant :Snapshot
  end
end
