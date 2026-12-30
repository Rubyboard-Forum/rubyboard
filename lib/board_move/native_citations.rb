require "set"
require_relative "quote_references"
require_relative "legacy_markup"
require_relative "native_post_bodies"

module BoardMove
  # The PHP writer preserves markup as literal text. Never enable a whole
  # post's BBCode merely to add one hyperlink. The optional history table
  # keeps both mapped IDs and checks the text at both ends on return.
  class NativeCitations
    attr_reader :layout

    def initialize(db, engine, package, issue:)
      @db, @engine, @package, @issue = db, engine, package, issue
      @layout = QuoteReferences.new
      @bodies = NativePostBodies.new(db, engine)
      @candidates = Set.new
    end

    def candidate(post, text)
      @candidates << post if text.match?(/\[quote[= \t]/i) && text.match?(/\b(?:post_id|pid|link)=/i)
    end

    def export(posts, locations, format_proofs: {})
      ids = locations.values.flat_map { |entries| entries.map { |row| row.fetch("target") } }
      targets = @bodies.digests(ids.uniq)
      selected = @candidates | locations.keys
      @bodies.each(selected) do |id, text|
        markup = format_proofs[id]
        links = {}
        if markup
          # The verified RubyBoard body already has its original delimiters.
          # A literal native-shaped quote is not a new native citation.
          normalized = text
          earlier = locations.delete(id)
          if markup == "bbcode"
            restore(id, text, normalized, links, earlier, targets)
          elsif earlier
            @issue.call("quote_ref", id, "Protected quote does not belong to the verified BBCode format")
          end
        else
          native = @candidates.include?(id) ? adapter.read(post_id: id, text: text, issue: @issue).to_h : {}
          normalized = LegacyMarkup.normalize(text, @engine) do |start, offset|
            next unless (target = native.delete(start))
            if posts.include?(target) && target != id
              links[offset] = target
            else
              @issue.call("quote_ref", id, "Quoted post was not included in this move")
            end
          end
          @issue.call("quote_ref", id, "Unsupported quote header retained as text") if native.any?
          restore(id, text, normalized, links, locations.delete(id), targets)
        end
        QuoteReferences.export(@package, post: id, text: normalized, links: links)
      end
      locations.each_key { |id| @issue.call("quote_ref", id, "Quoting post no longer available") }
    end

    def apply(posts, history)
      return if layout.empty?
      originals = layout.post_ids
      selected = originals.to_set
      target_ids = originals.flat_map { |id| layout.targets(id) }.uniq
      unless (originals + target_ids).all? { |id| posts.key?(id) }
        raise Invalid, "Missing post for quote reference"
      end
      targets = @bodies.digests(target_ids.map { |id| posts.fetch(id) }) if history.prepared?
      reader = BoardTransfer::Reader.new(@package.discussions)
      reader.each do |row|
        next unless row["type"] == "post" && selected.delete?(row["id"])
        post = row.fetch("id")
        raise Invalid, "Quote outside BBCode post" unless row["markup"] == "bbcode"
        text = BoardTransfer.original_body(row)
        links = []
        layout.visit(post, text) { |ref, _, header| links << [ref, header] }
        if history.prepared?
          save(history, post, posts, links, targets)
        else
          @issue.call("quote_ref", post, "Kept quoted text only. Prepare history and supply its key to retain links on return")
        end
      end
      raise Invalid, "Post changed while moving quotes" unless selected.empty? && reader.digest == @package.discussion_digest
    end

    private

    def adapter
      @adapter ||= if @engine.start_with?("phpbb")
        require_relative "phpbb_quote_links"
        PhpbbQuoteLinks.new(@db, @engine)
      else
        require_relative "forum_quote_links"
        ForumQuoteLinks.new(@db, @engine)
      end
    end

    def save(history, original, posts, links, targets)
      post = posts.fetch(original)
      saved = 0
      @bodies.each([post]) do |_, text|
        lines = text.lines
        digest = Digest::SHA256.hexdigest(text)
        links.each do |ref, header|
          line, column = ref.values_at("line", "column")
          target = posts.fetch(ref.fetch("target"))
          if lines[line - 1]&.byteslice(column, header.bytesize) == header && targets.key?(target)
            history.save_quote(post, line: line, column: column, target: target,
              text_sha256: digest, target_sha256: targets.fetch(target))
            saved += 1
          else
            @issue.call("quote_ref", original, "Native text changed the position of this quote")
          end
        end
      end
      if saved.positive?
        @issue.call("quote_ref", original, "Native post keeps the text. Verified links are stored in protected history for a return move")
      end
    end

    def restore(post, text, normalized, links, entries, targets)
      return unless entries
      digest = Digest::SHA256.hexdigest(text)
      starts = [0]
      normalized.each_line { |line| starts << starts.last + line.bytesize }
      entries.each do |record|
        target, line, column = record.values_at("target", "line", "column")
        start = starts[line - 1]
        if record["text_sha256"] == digest && record["target_sha256"] == targets[target] &&
            start && starts[line] && start + column < starts[line] && normalized.byteslice(start + column, 7)&.casecmp?("[quote=")
          links[start + column] ||= target
        else
          @issue.call("quote_ref", post, "Quoted or quoting post changed. Link left for review")
        end
      end
    end
  end
end
