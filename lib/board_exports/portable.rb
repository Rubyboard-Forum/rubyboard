module BoardExports
  # The owner may move the published contents of private forums as well as
  # public ones. Field allowlists keep new columns private until reviewed.
  class Portable < Writer
    private

    def write_contents
      members = Member.attributed
      topics = Topic.where(id: Post.select(:topic_id))
      table(Category.all, %i[id name position icon])
      table(Forum.all, %i[id category_id parent_id name description position access_mode slow_mode_seconds])
      table(ForumGrant.all, %i[id forum_id audience group_id can_view can_read can_create_topic can_reply can_edit can_moderate])
      table(Group.all, %i[id name color badge])
      table(Membership.where(member_id: members.select(:id)), %i[id member_id group_id])
      table(Rank.all, %i[id name minimum_posts])
      table(members, %i[id name avatar signature rank_id role created_at])
      table(topics, %i[id forum_id title view_count pinned board_pin locked created_at updated_at])
      table(Post.all, %i[id topic_id member_id subject body markup revision_number created_at updated_at last_edited_at])
      edits = PostEditArchive.new(Post.all)
      table(edits.revisions, PostEditArchive::REVISION_FIELDS) do |revision|
        { editor_name: edits.editor_name(revision.editor) }
      end
      table(edits.historical_edits, PostEditArchive::HISTORICAL_FIELDS) do |edit|
        { editor_name: edits.editor_name(edit.editor) }
      end
      table(TopicRedirect.where(topic_id: topics.select(:id)), %i[old_id topic_id])
      table(PostRedirect.where(topic_id: topics.select(:id)), %i[post_id topic_id])
      table(Poll.where(topic_id: topics.select(:id)).select(:historical_counts), %i[id topic_id member_id question options days closed_at created_at]) do |poll|
        { counts: poll.results }
      end
      table(PostImage.where(post_id: Post.select(:id)), %i[id post_id member_id alt_text created_at]) do |image|
        { file: jpeg("image-#{image.id}.jpg", PostImage.where(id: image.id).pick(:jpeg)) }
      end
      table(PostAttachment.released.where(post_id: Post.select(:id)), %i[id post_id name byte_size sha256]) do |attachment|
        file = write("attachment-#{attachment.id}.bin") { |out| out.write(PostAttachment.find(attachment.id).verified_bytes) }
        { file: file }
      end
      visible_avatars = members.unsuspended.where.not(avatar_version: nil).where.not(password_digest: [nil, ""])
      table(Avatar.where(member_id: visible_avatars.select(:id)), %i[id member_id created_at updated_at]) do |avatar|
        { file: jpeg("avatar-#{avatar.id}.jpg", Avatar.where(id: avatar.id).pick(:jpeg_data)) }
      end
      manifest = {
        format: "rubyboard-portable", version: 1, encoding: "UTF-8", generated_at: @snapshot,
        private: true, board: @board.slice(:name, :tagline, :announcement, :time_zone),
        tables: @counts, sha256: @checksums
      }
      write("manifest.json") { |file| file.puts(JSON.pretty_generate(manifest)) }
    end

    def table(scope, keys)
      name = "#{scope.table_name}.jsonl"
      @counts[name] = 0
      write(name) do |file|
        scope.select(*keys).find_each do |record|
          row = keys.to_h do |field|
            value = record[field]
            value = value.utc.iso8601(6) if value.respond_to?(:utc)
            [field, value]
          end
          row.merge!(yield(record)) if block_given?
          file.puts(JSON.generate(row))
          @counts[name] += 1
        end
      end
    end
  end
end
