require_relative "post_likes"
require_relative "native_member_fingerprints"
require_relative "native_post_identity"
require_relative "native_post_likes"

module BoardMove
  # Installing a like on SMF can reveal the member's name. Keep the
  # relationship private unless the operator chooses native restoration.
  # Never back a live like with a second copy that could undo an unlike.
  class PostLikeTransfer
    BATCH = 200
    KIND = PostLikes::KIND
    TABLE = "post_likes".freeze

    def self.validate!(row)
      data = row["data"]
      unless ENGINES.include?(row["engine"]) && row["kind"] == KIND && row["table"] == TABLE &&
          !row.key?("expires") && row.fetch("time").between?(0, 2**32 - 1) &&
          row.slice(*HistoryRecord::LINKS) == row.fetch("original") && row.fetch("original").keys.sort == %w[member post] &&
          data.keys.sort == %w[author owner] && data.values.all? { |s| s.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(s) }
        raise Invalid, "Invalid protected thanks"
      end
      row
    end

    def initialize(db, engine, issue:)
      @engine, @issue = engine, issue
      @native = NativePostLikes.new(db, engine, issue: issue)
      @posts = NativePostIdentity.new(db, engine)
      @members = NativeMemberFingerprints.new(db, engine)
    end

    def approval_input = @mode

    def apply(likes, posts, members, history)
      return if likes.records.empty?
      if @engine == "smf21" && BoardMove.restore_post_likes?
        @mode = "native"
        likes.records.each_value do |row|
          unless @native.write(row, posts: posts, members: members)
            raise Invalid, "SMF cannot restore these likes. Review the destination or leave RESTORE_POST_LIKES off for a protected return"
          end
        end
        raise Invalid, "Missing native likes" unless @native.finish == likes.records.size
      else
        raise Invalid, "Prepare protected history to retain post thanks" unless history.prepared?
        @mode = "protected"
        @issue.call(KIND, 0, "Post thanks retained privately for a verified return")
        likes.records.each_slice(BATCH) do |page|
          remapped = page.to_h do |(post, member), row|
            [[posts.fetch(post), members.fetch(member)], row.fetch("time")]
          end
          fingerprints(remapped) do |post, member, time, data|
            raise Invalid, "Unverified destination for post thanks" unless data
            history.save_post_like(post, member, time, data)
          end
        end
      end
    rescue KeyError
      raise Invalid, "No destination for post thanks"
    end

    def export(package, posts:, members:, saved:)
      # A native action supersedes a private copy for the same pair.
      remaining = saved.dup
      if @engine == "smf21"
        @native.read(posts: posts, members: members) do |row|
          remaining.delete(row.values_at("post", "member"))
          package.add(KIND, **row)
        end
      end
      remaining.each_slice(BATCH) do |page|
        fingerprints(page.to_h) do |post, member, previous, current|
          if previous && current && previous.fetch("data") == current && previous.fetch("time") <= Time.now.to_i
            package.add(KIND, post: post, member: member, time: previous.fetch("time"))
          else
            @issue.call(KIND, post, "Post thanks could not be verified against current accounts and posts")
          end
        end
      end
    end

    private

    def fingerprints(page)
      posts, members = page.keys.transpose
      authors = @posts.capture_many(posts.uniq)
      owners = @members.fetch(members.uniq)
      page.each do |(post, member), value|
        signature = if authors[post] && owners[member]
          { "author" => authors.fetch(post), "owner" => owners.fetch(member) }
        end
        yield post, member, value, signature
      end
    end
  end
end
