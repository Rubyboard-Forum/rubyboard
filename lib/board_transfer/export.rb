module BoardTransfer
  class Export
    def self.run(path, ids: nil, include_private: false, preserve_markup: false)
      BoardTransfer.new_file(path) { |io| write(io, ids: ids, include_private: include_private, preserve_markup: preserve_markup) }
    end

    def self.write(io, ids: nil, include_private: false, preserve_markup: false)
      writer = Writer.new(io, "rubyboard")
      ApplicationRecord.uncached do
        ApplicationRecord.transaction do
          forums = include_private ? Forum.all : Forum.visible_to(nil)
          if ids
            forums = forums.where(id: ids)
            raise Invalid, "Missing or restricted forum" unless forums.count == ids.uniq.size
          elsif include_private
            raise Invalid, "List forum IDs explicitly for a restricted export"
          end
          forums.find_each do |forum|
            writer.add("forum", id: forum.id, name: forum.name)
            forum.topics.where(id: Post.select(:topic_id)).find_each do |topic|
              writer.add("topic", id: topic.id, title: topic.title, views: topic.view_count, pinned: topic.pinned?, locked: topic.locked?)
              topic.posts.reorder(nil).preload(:member).find_in_batches(batch_size: 200) do |batch|
                aliases = ImportReference.where(kind: "author", local_id: batch.map(&:member_id)).pluck(:local_id, :original_name).to_h
                batch.each do |post|
                  subject = post[:subject]
                  fields = subject.nil? ? {} : { subject: subject }
                  fields[:markup] = post.markup if preserve_markup
                  writer.add("post", id: post.id, author: post.member_id, name: aliases.fetch(post.member_id, post.member.name),
                    time: post.created_at.to_i, **BoardTransfer.post_text(post.body), **fields)
                end
              end
            end
          end
          writer.finish
        end
      end
    end
  end
end
