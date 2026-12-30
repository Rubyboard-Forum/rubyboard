require "digest"
require_relative "native_post_bodies"
require_relative "native_post_identity"
require_relative "post_rendering"
require_relative "native_post_rendering"

module BoardMove
  # Native discussions contain an inert textual fallback. Preserve exactly
  # the portable author's format without enabling a whole native formatter
  # or inferring the origin from a resembling native body.
  class NativePostFormats
    KIND = "post_format".freeze
    TABLE = "post_formats".freeze
    FORMATS = %w[plain bbcode markdown].freeze
    FIELDS = %w[body_sha256 identity markup raw_sha256].freeze
    BATCH = 50

    def self.validate!(row)
      unless row.is_a?(Hash) && row["kind"] == KIND && ENGINES.include?(row["engine"]) && row["table"] == TABLE &&
          HistoryRecord.id?(row["post"]) && row["post"] == row["id"] && row["original"] == { "post" => row["post"] } &&
          row.slice(*HistoryRecord::LINKS) == row["original"] && row["time"] == 0 && !row.key?("expires")
        raise Invalid, "Invalid protected post format"
      end
      data = row["data"]
      unless data.is_a?(Hash) && (data.keys - ["render_source"]).sort == FIELDS && FORMATS.include?(data["markup"]) &&
          %w[body_sha256 identity raw_sha256].all? { |key| digest?(data[key]) }
        raise Invalid, "Invalid protected post format proof"
      end
      PostRendering.unpack(data["render_source"]) if data.key?("render_source")
      row
    end

    def self.digest?(value) = value.is_a?(String) && value.valid_encoding? && /\A[a-f0-9]{64}\z/.match?(value)

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @bodies = NativePostBodies.new(db, engine)
      @identity = NativePostIdentity.new(db, engine)
      @native = NativePostRendering.new(db, engine, issue: issue)
      @explicit = 0
      @approval = Digest::SHA256.new
    end

    def inspect_source(row)
      return unless row["type"] == "post" && row.key?("markup")
      raise Invalid, "Unknown post format" unless FORMATS.include?(row["markup"])
      @explicit += 1
    end

    def needed? = @explicit.positive?
    def approval_input = @approval.hexdigest

    # Read the final native post after the inline-photo and quote writers.
    # Any transformed photo placeholder belongs to that reviewed fallback.
    # Neither the original body nor an unbounded copy of native text is kept
    # in the history table.
    def apply(package, posts, history)
      return unless needed?
      rendering = package.post_formats.rendering
      apply_smileys(rendering, posts) if rendering.any?
      unless history.prepared?
        @issue.call(PostRendering::KIND, 0, "Original parser settings require protected history for return") if rendering.any?
        @issue.call(KIND, 0, "#{@explicit} explicit post formats kept as native text. Prepare protected history to retain their formats on return")
        @approval.update("unprepared")
        return
      end
      reader = BoardTransfer::Reader.new(package.discussions)
      page = []
      total = 0
      reader.each do |row|
        next unless row["type"] == "post" && row.key?("markup")
        raise Invalid, "Unknown post format" unless FORMATS.include?(row["markup"])
        source = row.fetch("id")
        page << [source, posts.fetch(source), row.fetch("markup"), rendering[source]]
        total += 1
        if page.length >= BATCH
          save_page(page, history)
          page.clear
        end
      end
      save_page(page, history) if page.any?
      unless reader.engine == "rubyboard" && reader.digest == package.discussion_digest && total == @explicit
        raise Invalid, "Discussions changed while protecting post formats"
      end
    end

    # Data arrives only from an authenticated NativeHistory snapshot which
    # rejected a second claimant for the same post. Recheck the retained
    # native identity and raw format before creating a portable proof row.
    def recover(package, saved)
      verified = {}
      saved.keys.each_slice(BATCH) do |ids|
        identities = @identity.capture_many(ids)
        snapshots = @bodies.format_snapshots(ids)
        ids.each do |id|
          data = saved[id]
          next unless data
          snapshot = snapshots[id]
          if identities[id] == data["identity"] && snapshot &&
              snapshot == data.slice("raw_sha256", "body_sha256")
            markup = data.fetch("markup")
            package.add(KIND, post: id, markup: markup, body_sha256: snapshot.fetch("body_sha256"))
            if data.key?("render_source")
              package.add(PostRendering::KIND, post: id, source: PostRendering.unpack(data["render_source"]))
            end
            verified[id] = markup
          else
            @issue.call(KIND, id, "Protected post format could not be verified against the current native body or identity")
          end
        end
      end
      verified
    end

    # A verified RubyBoard return already has its original settings. The
    # native fallback deliberately disables parsers and cannot tell us what
    # the author chose. Read native preferences on first import or after edits.
    def read_preferences(package, posts, modes)
      posts.each_slice(NativePostRendering::BATCH) do |page|
        ids = page.reject { |id| modes.key?(id) }
        next if ids.empty?
        @native.read(ids).each do |id, fields|
          source = PostRendering.validate!("engine" => @engine, "fields" => fields)
          package.add(PostRendering::KIND, post: id, source: source)
          modes[id] = "plain" if PostRendering.literal?(source)
        end
      end
    end

    private

    def apply_smileys(rendering, posts)
      restore = BoardMove.restore_post_smileys?
      @approval.update(JSON.generate(["smileys", restore]))
      return unless restore

      # The trial may consume native auto-increment IDs. Reconcile against
      # the stable source post number in the trial and the approved run.
      source_id = nil
      reporter = ->(kind, _native, reason) { @issue.call(kind, source_id, reason) }
      writer = NativePostRendering.new(@db, @engine, issue: reporter)
      rendering.each do |id, source|
        next unless (source.fetch("fields").keys & %w[enable_smilies smileys_enabled smilieoff]).any?
        source_id = id
        enabled = PostRendering.switches(source).fetch("smileys_enabled")
        written = writer.write_smileys(posts.fetch(id), enabled)
        @approval.update(JSON.generate([id, enabled, written]))
      end
    end

    def save_page(page, history)
      ids = page.map { |_, native, _| native }
      identities = @identity.capture_many(ids)
      snapshots = @bodies.format_snapshots(ids)
      page.each do |source, native, markup, rendering|
        identity = identities[native]
        body = snapshots[native]
        if identity && body
          data = body.merge("identity" => identity, "markup" => markup)
          data["render_source"] = JSON.generate(rendering) if rendering
          history.save_post_format(native, data)
          @approval.update(JSON.generate([source, markup, true]))
        else
          @issue.call(KIND, source, "Native post format proof could not be verified; kept native text")
          @approval.update(JSON.generate([source, markup, false]))
        end
      end
    end
  end
end
