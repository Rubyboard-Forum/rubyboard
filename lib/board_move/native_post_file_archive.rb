require_relative "protected_post_file"
require_relative "native_post_identity"

module BoardMove
  # The native application has no file row or download for these documents.
  # Only an offline reader can turn them back into quarantined attachments.
  class NativePostFileArchive
    def initialize(db, engine, issue:)
      @issue = issue
      @identity = NativePostIdentity.new(db, engine) if BoardMove.preserve_post_files?
      @parents = Set.new
    end

    def enabled? = !@identity.nil?

    def prime(posts)
      @identity.prime(posts)
    end

    def save(history, row, bytes, post)
      return unless enabled?
      binding = @identity.capture(post)
      raise Invalid, "Cannot verify the destination post for a held file" unless binding
      history.save_post_file({ "released" => false }.merge(row), bytes: bytes, post: post, binding: binding)
      @issue.call("protected_file", row.fetch("id"), "Held post file kept in encrypted history for fresh review")
    end

    def register(header)
      if enabled?
        @parents << header.fetch("post")
      else
        @issue.call("attachment", header.fetch("id"), "Held file remains encrypted. Review PRESERVE_POST_FILES before returning")
      end
    end

    def export(package, history, posts, after:)
      return if @parents.empty?
      prime(@parents & posts)
      ProtectedPostFile.each_file(history.post_files) do |header, bytes|
        post = header.fetch("post")
        data = header.fetch("data")
        unless posts.include?(post) && @identity.matches?(post, data.fetch("binding"))
          @issue.call("attachment", header.fetch("id"), "Held file omitted because the original post or author could not be verified")
          next
        end
        after += 1
        raise Invalid, "No available held file ID" unless HistoryRecord.id?(after)
        metadata = ProtectedPostFile.source_file(data)
        original = metadata ? { source_file: metadata } : {}
        package.image("attachment", bytes, id: after, post: post, name: data.fetch("name"), released: false,
          downloads: FileDownloads.read(data), **original)
      end
    end
  end
end
