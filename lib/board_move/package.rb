require "fileutils"
require_relative "file_downloads"
require_relative "source_file"
require "set"
require_relative "artwork_record"
require_relative "rank_record"
require_relative "forum_rule_record"
require_relative "help_record"
require_relative "calendar_record"
require_relative "activity_record"
require_relative "smiley_record"
require_relative "reason_record"
require_relative "notice_record"
require_relative "history_record"
require_relative "post_formats"
require_relative "post_controls"
require_relative "discussion_link"
require_relative "mail_parts"
require_relative "mail_threads"
require_relative "mail_folder_record"
require_relative "history_cipher"

module BoardMove
  class Package
    KINDS = (DiscussionLink::KINDS + %w[site_settings section branch forum_rule help_record calendar_record activity_record smiley_record reason_record notice_record inbox_record member profile profile_archive saved_search display contact poll poll_ballot follow message mail_item mail_thread mail_folder mail_draft mail_file image inline_photo post_format post_render post_control post_like quote_ref avatar attachment edit
      rank rank_holder artwork artwork_variant artwork_link issue table draft draft_file preference history access_group access_member access_rule access_ban]).freeze
    MEDIA = %w[artwork artwork_variant image avatar attachment mail_file draft_file].freeze
    MAX_LINE = 1024 * 1024
    MAX_IMAGE = 5 * 1024 * 1024
    MAX_ATTACHMENT = 16 * 1024 * 1024
    attr_reader :directory, :discussions, :counts, :approval, :engine, :discussion_digest, :history_cutoff, :post_formats, :post_controls, :post_likes, :mail_threads

    def initialize(path)
      @directory = Pathname.new(path.to_s)
      unless directory.absolute? && directory.realpath == directory && directory.directory? &&
          directory.stat.owned? && (directory.stat.mode & 0o077).zero? &&
          !directory.ascend.any? { |dir| dir.basename.to_s == "public" }
        raise Invalid, "Use a private 0700 directory outside the web root"
      end
      @discussions = directory.join("discussions.jsonl")
      @details = directory.join("records.jsonl")
      @counts = Hash.new(0)
    end

    def write(engine)
      raise Invalid, "Choose an empty directory" unless directory.children.empty?
      @engine = engine
      @history_cutoff = Time.now.to_i
      @hidden_files = HiddenFile::Verifier.new
      @access_snapshots = AccessSnapshot::Verifier.new
      @history_origin = SecureRandom.hex(16)
      history_key if ENV.key?("HISTORY_KEY_FILE")
      @history_omitted = Hash.new(0)
      BoardTransfer.new_file(@details) do |out|
        @out = out
        @digest = Digest::SHA256.new
        line(format: FORMAT, engine: engine)
        yield self
        @hidden_files.finish!
        @access_snapshots.finish!
        @history_omitted.each do |kind, count|
          add("issue", kind: "history", id: 0, reason: "#{count} #{kind} records omitted. Set HISTORY_KEY_FILE for protected history.")
        end
        reader = BoardTransfer::Reader.new(discussions)
        @counts.merge!(reader.each { |_| })
        raise Invalid, "Mismatched board" unless engine == reader.engine
        footer = { discussions: reader.digest, counts: counts }
        if counts["history"].positive?
          footer[:history] = history_key.seal({ digest: @digest.hexdigest, discussions: reader.digest },
            ["footer", engine, @history_origin, counts["history"]])
        elsif counts["post_format"].positive?
          footer[:formats] = history_key.seal({ digest: @digest.hexdigest, discussions: reader.digest },
            ["formats", engine, counts["post_format"]])
        end
        line(footer)
        @approval = @digest.hexdigest
        out.puts JSON.generate(sha256: approval)
      end
      counts
    end

    def add(kind, **row)
      raise Invalid, "Unknown section" unless KINDS.include?(kind)
      line(row.merge(type: kind))
      @counts[kind] += 1
    end

    def omit_history(kind, count)
      @history_omitted[kind] += count if count.positive?
    end

    def add_history(fields, preserved: false)
      raise Invalid, "Native metadata requires a verified source" if HistoryRecord::NATIVE_ONLY.include?(fields["kind"])
      row = preserved ? HistoryRecord.validate!(fields) : HistoryRecord.build(fields, engine: engine, origin: @history_origin)
      return if HistoryRecord.expired?(row, @history_cutoff)
      unless ENV.key?("HISTORY_KEY_FILE")
        omit_history(row.fetch("kind"), 1)
        return
      end
      @hidden_files.accept(row)
      @access_snapshots.accept(row)
      context = ["transfer", engine, @history_origin, counts["history"] + 1]
      add("history", batch: @history_origin, sealed: history_key.seal(row, context))
      row
    end

    def history_key
      @history_key ||= HistoryCipher.load!(outside: [directory, ENV["MEDIA_ROOT"] && Pathname.new(ENV["MEDIA_ROOT"]).realpath])
    end

    def image(kind, bytes, **row)
      raise Invalid, "Empty or oversized media" unless bytes.bytesize.between?(1, byte_limit(kind))
      hash = Digest::SHA256.hexdigest(bytes)
      path = directory.join(hash)
      BoardTransfer.new_file(path) { |io| io.write(bytes) } unless path.exist?
      add(kind, **row, file: hash)
    end

    def bytes(row)
      hash = row.fetch("file")
      raise Invalid, "Invalid media name" unless /\A[a-f0-9]{64}\z/.match?(hash)
      path = directory.join(hash)
      private_file!(path)
      limit = byte_limit(row.fetch("type"))
      data = path.binread(limit + 1)
      raise Invalid, "Damaged media" unless data && data.bytesize.between?(1, limit) && Digest::SHA256.hexdigest(data) == hash
      data
    end

    # Every pass checks both files. Verify a second time inside the actual
    # transaction so the review cannot be reused with swapped records.
    def each(on_access_record: nil)
      [discussions, @details].each { |path| private_file!(path) }
      reader = BoardTransfer::Reader.new(discussions)
      @counts = Hash.new(0).merge(reader.each { |_| })
      @discussion_digest = reader.digest
      @engine = reader.engine
      hash = Digest::SHA256.new
      hidden_files = HiddenFile::Verifier.new
      access_snapshots = AccessSnapshot::Verifier.new(&on_access_record)
      formats = PostFormats.new(engine)
      threads = MailThreads.new unless @mail_threads
      likes = PostLikes.new unless @post_likes
      controls = PostControls.new unless @post_controls
      trailer = false
      batch = nil
      linked_rules = Set.new
      help_keys = Set.new
      calendar_keys = Set.new
      calendar_engines = {}
      sequences = {}
      validators = { "inbox_record" => InboxRecord::Sequence, "notice_record" => NoticeRecord::Sequence, "reason_record" => ReasonRecord::Sequence,
        "activity_record" => ActivityRecord::Sequence, "smiley_record" => SmileyRecord::Sequence }
      @details.open("r:UTF-8") do |io|
        io.each_line(MAX_LINE + 1) do |line|
          raise Invalid, "Invalid line #{io.lineno}" unless line.valid_encoding? && line.end_with?("\n") && line.bytesize <= MAX_LINE
          data = JSON.parse(line, max_nesting: 5, allow_duplicate_key: false)
          raise Invalid, "Expected an object" unless data.is_a?(Hash)
          if trailer
            raise Invalid, "Private checksum mismatch" unless io.eof? && data == { "sha256" => hash.hexdigest }
            raise Invalid, "Private records changed" if approval && approval != hash.hexdigest
            hidden_files.finish!
            access_snapshots.finish!
            sequences.each_value(&:finish!)
            formats.verify!(reader, discussion_digest) unless @post_formats
            @post_formats = formats
            if likes
              likes.verify!(reader, discussion_digest)
              @post_likes = likes
            end
            if threads
              threads.verify!
              @mail_threads = threads.links
            end
            if controls
              controls.verify!(reader, discussion_digest)
              @post_controls = controls
            end
            @approval = hash.hexdigest
            return counts
          end
          before_footer = hash.hexdigest if data.key?("discussions")
          hash.update(line)
          if io.lineno == 1
            raise Invalid, "Wrong move format" unless data == { "format" => FORMAT, "engine" => engine }
          elsif data.key?("discussions")
            if batch
              seal = history_key.open(data.delete("history"), ["footer", engine, batch, counts["history"]])
              unless seal == { "digest" => before_footer, "discussions" => discussion_digest }
                raise Invalid, "History belongs to another package"
              end
            elsif counts["post_format"].positive?
              seal = history_key.open(data.delete("formats"), ["formats", engine, counts["post_format"]])
              unless seal == { "digest" => before_footer, "discussions" => discussion_digest }
                raise Invalid, "Post formats belong to another package"
              end
            end
            raise Invalid, "Mismatched discussion file or totals" unless data == { "discussions" => discussion_digest, "counts" => counts }
            trailer = true
          else
            if data["type"] == "mail_header"
              data = MailParts.read(data) { read_part(io, hash) }
            end
            kind = data.fetch("type")
            raise Invalid, "Unknown move section" unless KINDS.include?(kind)
            FileDownloads.read(data) if FileDownloads::TYPES.include?(kind)
            if data.key?("source_file")
              raise Invalid, "Unexpected source file metadata" unless SourceFile::TYPES.include?(kind)
              SourceFile.read(data)
            end
            @counts[kind] += 1
            threads&.observe(data)
            if (validator = validators[kind])
              sequence = sequences[[kind, data["catalog"]]] ||= validator.new
              sequence.accept(data)
            elsif kind == "member"
              SignatureRecord.validate!(data)
              MemberEvidence.validate!(data)
              likes&.register(data)
            elsif kind == PostLikes::KIND
              likes&.add(data)
            elsif kind == "calendar_record"
              CalendarRecord.validate!(data)
              calendar_engine = calendar_engines[data["catalog"]] ||= data["engine"]
              unless calendar_engine == data["engine"] && calendar_keys.add?(data.values_at("catalog", "kind", "id"))
                raise Invalid, "Duplicate entry or inconsistent engine in a calendar catalog"
              end
            elsif kind == "help_record"
              HelpRecord.validate!(data)
              unless help_keys.add?(data.values_at("catalog", "kind", "id"))
                raise Invalid, "Duplicate entry in a help catalog"
              end
            elsif kind == PostControls::KIND
              controls&.add(data)
            elsif kind == PostRendering::KIND
              formats.add_rendering(data)
            elsif kind == "post_format"
              formats.add(data)
            elsif kind == "forum_rule"
              ForumRuleRecord.validate!(data)
              if data["forum"].positive? && !linked_rules.add?(data["forum"])
                raise Invalid, "Duplicate rules for a discussion forum"
              end
            elsif kind == "history"
              batch ||= data.fetch("batch")
              unless batch.is_a?(String) && /\A[a-f0-9]{32}\z/.match?(batch) && batch == data["batch"] &&
                  data.keys.sort == %w[batch sealed type]
                raise Invalid, "Invalid historical batch"
              end
              context = ["transfer", engine, batch, @counts[kind]]
              fields = history_key.open(data.fetch("sealed"), context)
              data = { "type" => kind, "record" => HistoryRecord.validate!(fields) }
              raise Invalid, "Unexpected native metadata" if HistoryRecord::NATIVE_ONLY.include?(fields["kind"])
              hidden_files.accept(fields)
              access_snapshots.accept(fields)
            end
            yield data
          end
        end
      end
      raise Invalid, "Incomplete private package"
    rescue JSON::ParserError, KeyError
      raise Invalid, "Malformed private record"
    end

    private

    def byte_limit(kind)
      raise Invalid, "Unknown media section" unless MEDIA.include?(kind)
      return ArtworkRecord::MAX_BYTES if %w[artwork artwork_variant].include?(kind)
      %w[attachment mail_file draft_file].include?(kind) ? MAX_ATTACHMENT : MAX_IMAGE
    end

    def private_file!(path)
      stat = path.lstat
      raise Invalid, "Check private file permissions" unless stat.file? && stat.owned? && (stat.mode & 0o077).zero?
    end

    def read_part(io, hash)
      line = io.gets(MAX_LINE + 1)
      unless line && line.valid_encoding? && line.end_with?("\n") && line.bytesize <= MAX_LINE
        raise Invalid, "Invalid mail part"
      end
      hash.update(line)
      JSON.parse(line, max_nesting: 5, allow_duplicate_key: false)
    end

    def line(record)
      value = JSON.generate(record) + "\n"
      if value.bytesize > MAX_LINE
        raise Invalid, "Oversized record" unless record[:type] == "mail_item"
        return MailParts.write(record) { |part| line(part) }
      end
      @digest.update(value)
      @out.write(value)
    end
  end
end
