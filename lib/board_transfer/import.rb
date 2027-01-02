module BoardTransfer
  class Import
    attr_reader :reader, :authors, :renamed, :holds

    def initialize(path, source:)
      raise Invalid, "Use a short lower-case source name" unless /\A[a-z0-9][a-z0-9_-]{0,39}\z/.match?(source)
      @source = source
      @reader = Reader.new(path)
      @authors = {}
      @renamed = 0
    end

    # Execute exactly the same writes in a trial. Only the digest of
    # a reviewed package authorises commit, even if the file was swapped.
    def run(apply: nil, max_records: nil)
      ApplicationRecord.uncached do
        ApplicationRecord.transaction(requires_new: true) do
          raise Invalid, "Source has already been imported" if ImportReference.exists?(source: @source) || LegacyAlias.exists?(source: @source)
          @category = Category.create!(name: "Imported · #{@source}")
          prepare_import
          reader.each do |row|
            if max_records && reader.counts.values.sum > max_records
              raise Invalid, "Use the command line for more than #{max_records} records"
            end
            import_row(row)
            yield row if block_given?
          end
          finish_topic
          finish_import
          verify_holds!
          raise Invalid, "The file changed after the preview. Preview it again." if apply && approval != apply
          raise ActiveRecord::Rollback unless apply
        end
      end
      reader.counts
    rescue ActiveRecord::RecordNotUnique
      raise Invalid, "Duplicate identifier or conflicting member name"
    rescue ActiveRecord::RecordInvalid => error
      raise Invalid, "#{error.record.class}: #{error.record.errors.full_messages.to_sentence}"
    end

    def approval = reader.digest

    private

    def import_row(row)
      case row["type"]
      when "forum"
        finish_topic
        @forum = @category.forums.build(name: row["name"], access_mode: "staff")
        save_discussion!(@forum)
        remember("forum", row["id"], @forum.id)
      when "topic"
        finish_topic
        @topic = @forum.topics.new(title: row["title"], view_count: row.fetch("views", 0), pinned: row["pinned"], locked: row["locked"])
        @old_topic = row["id"]
      when "post"
        add_post(row)
      end
    end

    def prepare_import; end
    def finish_import; end

    # Inspect the rows we actually wrote, including earlier batches on resume.
    # A released forum or activated account must stop the final commit.
    def verify_holds!
      refs = ImportReference.where(source: @source)
      forum_ids = refs.where(kind: "forum").select(:local_id)
      group_ids = refs.where(kind: "group").select(:local_id)
      author_ids = refs.where(kind: "author").select(:local_id)
      forums = Forum.where(id: forum_ids, access_mode: "staff").count
      disabled = Member.restricted.where(id: author_ids, role: "member", suspended_until: nil,
        password_digest: nil, verified_at: nil, email: nil, email_less_status: nil).count
      grants = ForumGrant.where(forum_id: forum_ids).or(ForumGrant.where(group_id: group_ids))
      unless forums == reader.counts.fetch("forum") && disabled == authors.size &&
          !refs.exists?(kind: "claimed_author") && !grants.exists?
        raise Invalid, "Imported access changed. Keep this copy offline and check the forums and accounts."
      end

      @holds = { owner_only_forums: forums, disabled_authors: disabled }
    end

    def remember(kind, old_id, id, name = nil)
      ImportReference.insert!({ source: @source, kind: kind, original_id: old_id, local_id: id, original_name: name })
    end

    def author(row, original_name: row["name"])
      # Guests have no reliable shared identity. Keep each guest post distinct.
      key = row["author"].zero? ? -row["id"] : row["author"]
      @authors[key] ||= begin
        candidate = row["name"].strip
        if !candidate.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{1,23}\z/) || Member.find_by_login(candidate)
          @renamed += 1
          base = "archive_#{@authors.size + 1}"
          candidate = base
          n = 0
          candidate = "#{base}_#{n += 1}" while Member.find_by_login(candidate)
        end
        identity = Member.create!(name: candidate, suspended_at: Time.current)
        remember("author", key, identity.id, original_name)
        identity.id
      end
    end

    def save_discussion!(record) = record.save!
    def post_limit = 10_000
    def post_markup(row) = "plain"
    def post_flags(row) = {}

    def add_post(row)
      raise Invalid, "Post #{row['id']} exceeds #{post_limit} characters" if row["body"].size > post_limit
      time = Time.at(row["time"]).utc
      if @topic.new_record?
        @topic.created_at = @topic.updated_at = time
        save_discussion!(@topic)
        remember("topic", @old_topic, @topic.id)
      end
      # Bulk insertion intentionally avoids notifications, rate limits and
      # the normal topic.touch callback, including on locked conversations.
      attrs = { member_id: author(row), topic_id: @topic.id, markup: post_markup(row),
        body: row["body"], created_at: time, updated_at: time }
      attrs.merge!(post_flags(row))
      attrs[:subject] = row.fetch("subject") if row.key?("subject")
      id = Post.insert!(attrs, returning: [:id]).rows.first.first
      remember("post", row["id"], id)
      @topic.updated_at = [@topic.updated_at, time].max
    end

    def finish_topic
      @topic.update_column(:updated_at, @topic.updated_at) if @topic&.persisted?
      @topic = nil
    end
  end
end
