require "digest"
require "fileutils"
require "json"
require "open3"
require "pathname"
require "securerandom"
require "tmpdir"

module Board
  # The old install, upgrade target and both recovered installations have
  # independent keys directories and database files. No server is started.
  class UpgradeRehearsal
    SOURCE = Pathname.new(__dir__).join("../..").realpath
    BASELINE = "20261219000500"
    RELEASE_FILES = %w[.ruby-version Gemfile Gemfile.lock Rakefile config.ru app lib packages public
      bin/board bin/rails bin/rake db/seeds.rb ops/board ops/snapshot_io.rb ops/rehearsal/probe.rb
      test/fixtures/files/landscape.png].freeze

    def run
      Dir.mktmpdir("rubyboard-upgrade-") do |tmp|
        @root = Pathname.new(tmp).realpath
        @nonce = SecureRandom.hex(32)
        @root.join(".rehearsal").write(@nonce)
        @old = @root.join("previous")
        @current = @root.join("current")
        @source = @root.join("source")
        @candidate = @root.join("candidate")
        @fallback = @root.join("fallback")
        @recovery = @root.join("recovery")

        measure("Copy releases") do
          copy_release(@old, baseline: true)
          copy_release(@current, baseline: false)
        end
        measure("Install baseline") { run_board(@old, @source, "init") }
        measure("Seed and verify baseline") { probe(@old, @source) }
        original = checksum(@source.join("board.sqlite3"))
        prior = measure("Back up baseline") { backup(@old, @source) }
        measure("Copy offline installation") do
          @candidate.mkdir(0o700)
          @source.children.each do |path|
            next if path.basename.to_s == "backups"
            FileUtils.cp_r(path, @candidate, preserve: true)
          end
          @candidate.join("backups").mkdir(0o700)
          require_copy(@source.join("board.sqlite3"), @candidate.join("board.sqlite3"))
        end
        measure("Reject pending schema and concurrent upgrade") do
          invoke(@current, @candidate, "bin/board", "serve", reject: "Pending migrations")
          File.open(@candidate) do |handle|
            handle.flock(File::LOCK_SH)
            invoke(@current, @candidate, "bin/board", "upgrade", reject: "Board busy")
          end
          require_copy(@source.join("board.sqlite3"), @candidate.join("board.sqlite3"))
        end
        measure("Upgrade copy with safety snapshot") do
          run_board(@current, @candidate, "upgrade")
          raise "Missing pre-migration snapshot" unless @candidate.glob("backups/*.rbs").length == 1
        end
        measure("Verify SQLite diagnostics") do
          status = JSON.parse(run_board(@current, @candidate, "status"))
          unless status["database_adapter"] == "SQLite" && !status["database_version"].to_s.empty? &&
              status["database_bytes"].to_i.positive? && status["migrations_pending"] == false && status["mail_enabled"] == false
            raise "Incorrect SQLite upgrade diagnostics"
          end
        end
        measure("Reject old release on new schema") do
          invoke(@old, @candidate, "bin/board", "serve", reject: "Downgrades are disabled")
        end
        measure("Verify upgrade and add new data") { probe(@current, @candidate) }
        upgraded = measure("Back up upgraded board") { backup(@current, @candidate) }
        measure("Restore upgraded board") { restore(@current, upgraded, @recovery) }
        measure("Verify restored upgrade") { probe(@current, @recovery) }
        measure("Restore baseline for rollback") { restore(@old, prior, @fallback) }
        measure("Verify rollback") { probe(@old, @fallback) }
        raise "Baseline changed" unless checksum(@source.join("board.sqlite3")) == original
        puts "PASS  Original database unchanged. All four installations passed the link and privacy checks."
        puts "Final logical bytes in the disposable tree: #{size(@root)}"
      end
    end

    private

    def copy_release(target, baseline:)
      paths = RELEASE_FILES + SOURCE.glob("db/migrate/*.rb").filter_map do |file|
        file.relative_path_from(SOURCE).to_s unless baseline && file.basename.to_s.split("_").first > BASELINE
      end
      paths += SOURCE.join("config").children.filter_map do |file|
        file.relative_path_from(SOURCE).to_s unless %w[credentials credentials.yml.enc master.key].include?(file.basename.to_s)
      end
      paths.each do |path|
        destination = target.join(path)
        destination.dirname.mkpath
        FileUtils.cp_r(SOURCE.join(path), destination)
      end
      # Only the disposable baseline copy gets these adapters. The historical
      # migrations cannot support the additional queries made by current code.
      adapt_baseline(target) if baseline
      # In particular, omit the current schema dump. Migrate from an empty
      # database using only the migrations in this release.
      target.join("tmp").mkdir(0o700)
    end

    def adapt_baseline(target)
      replacements = {
        "app/models/post_image.rb" => {
          /, :download_count\)/ => ")",
          /^  attr_readonly :source_file$/ => "  def download_count = 0"
        },
        "app/models/topic.rb" => {
          /^  def record_view$.*?^  end$/m => "  def record_view = nil\n  def view_count = 0"
        },
        "app/models/post.rb" => {
          /^  scope :counted, .*$/ => "  scope :counted, -> { all }\n  def edit_locked? = false\n  def show_signature? = true"
        },
        "app/models/concerns/post_editing.rb" => { /^  def has_edit_history\? = .*$/ => "  def has_edit_history? = revision_number.positive?" },
        "app/models/post_search/sqlite_index.rb" => {
          /^    POST_TEXT = .*$/ => '    POST_TEXT = "NEW.body"',
          /AFTER UPDATE OF body, subject, topic_id/ => "AFTER UPDATE OF body, topic_id",
          /COALESCE\(posts\.subject \|\| ' ', ''\) \|\| posts\.body/ => "posts.body"
        },
        "app/models/forum_access.rb" => { /^    apply_posting_bans if .*$/ => "" },
        "app/models/alert.rb" => { /^    subscribers = subscribers\.where\.not\(member_id: ForumMute.*$/ => "" },
        "app/models/forum.rb" => { /^      Alert\.publish_new_topic\(post\)$/ => "" },
        "app/models/member.rb" => {
          /^      \.where\.not\(id: ImportReference.*closed_at: nil\)$/ => "",
          /^  scope :attributed, .*$/ => "  scope :attributed, -> { directory }"
        },
        "app/models/draft.rb" => {
          /^  scope :working, .*$/ => "  scope :working, -> { all }\n  def imported? = false",
          /^  scope :available, .*$/ => "  scope :available, ->(*args) { all }"
        },
        "app/models/board_setting.rb" => {
          /^  normalizes :abuse_contact_email, .*$/ => "", /^  validates :abuse_contact_email, .*$/ => ""
        },
        "app/models/private_message.rb" => {
          /^  scope :available, ->\(now = Time\.current\.utc\) \{\n.*?^  \}$/m => '  scope :available, -> { where("created_at > ?", RETENTION.ago) }',
          /^  def self\.retained_by\(member, at:.*?^  end$/m => "  def self.retained_by(member, at: nil)\n    available.where(sender: member).or(available.where(recipient: member))\n  end",
          /recipient: member, recipient_removed_at: nil/ => "recipient: member",
          /^    archived_peers = ConversationArchive.*$/ => "",
          /^    messages = archived \? messages.*$/ => "",
          /^        SpamProtection\.check_message!.*$/ => "",
          /^        ConversationArchive\.reopen!.*$/ => ""
        },
        "app/views/boards/_results.html.erb" => {
          /MemberIgnore\.collapsed_post_ids\(current_member, @posts\.to_a\)/ => "Set.new"
        },
        "app/controllers/topics_controller.rb" => {
          /^    @saved_post_ids = .*$/ => "    @saved_post_ids = Set.new",
          /^    @place = ReadingPlace.*$/ => "",
          /^    @collapsed_authors = MemberIgnore.*$/ => "    @collapsed_authors = Set.new",
          /^    @post_attachments = PostAttachment.*$/ => "    @post_attachments = {}"
        },
        "app/controllers/conversations_controller.rb" => {
          /^    @has_inbox_records = ImportedInboxRecord.*$/ => "    @has_inbox_records = false",
          /^    @has_imported_drafts = ImportedMailDraft.*$/ => "    @has_imported_drafts = false",
          /^    @has_imported_mail = ImportedMessage.*$/ => "    @has_imported_mail = false",
          /^    @ignored_peers = ConversationIgnore.*$/ => "    @ignored_peers = Set.new" },
        "app/views/sessions/new.html.erb" => { /ArchiveIdentity\.pending\.exists\?/ => "false" },
        "app/helpers/forum_rules_helper.rb" => {
          /^  def current_forum_rule\(forum\).*?^  end$/m => "  def current_forum_rule(forum) = nil"
        },
        "app/helpers/forum_artworks_helper.rb" => {
          /^    @custom_smileys \|\|= ForumArtwork.*$/ => "    @custom_smileys ||= []",
          /^  def discussion_icons\(kind, records\).*?^  end$/m => "  def discussion_icons(kind, records) = {}"
        },
        "app/helpers/conversations_helper.rb" => {
          /^      archived = ConversationArchive.*$/ => "",
          /^      ignored = ConversationIgnore.*$/ => "",
          /^      incoming = PrivateMessage\.unread_for\(current_member\).*$/ => "      PrivateMessage.unread_for(current_member).count",
          /^      incoming \+ ImportedMessage.*$/ => ""
        }
      }
      replacements.each do |relative_path, edits|
        path = target.join(relative_path)
        content = path.read
        edits.each do |pattern, replacement|
          raise "Update the baseline adapter for #{relative_path}." unless content.sub!(pattern, replacement)
        end
        path.write(content)
      end
    end

    def invoke(release, installation, *args, reject: nil)
      environment = ENV.keys.grep(/\A(?:RUBYBOARD_|DATABASE_URL|PRIMARY_DATABASE_URL|SECRET_KEY_BASE|RAILS_MASTER_KEY)/).to_h { |key| [key, nil] }
      environment.merge!("BUNDLE_GEMFILE" => SOURCE.join("Gemfile").to_s,
        "RUBYBOARD_DATA" => installation.to_s, "RUBYBOARD_HOST" => "upgrade.example.test",
        "RUBYBOARD_DATABASE" => "sqlite",
        "RUBYBOARD_MAIL_LIMIT" => "100", "RUBYBOARD_REHEARSAL" => @nonce,
        "RAILS_ENV" => "production", "RACK_ENV" => "production", "TMPDIR" => @root.to_s)
      # A schema-check regression must not open a listening socket.
      environment["RUBYBOARD_BIND"] = "disabled" if args.last == "serve"
      out, err, status = Open3.capture3(environment, Gem.ruby, *args, chdir: release.to_s)
      if reject
        raise "Expected CLI rejection: #{reject}" unless !status.success? && err.include?(reject)
        return
      end
      # Setup tokens can appear on stdout. Keep subprocess output private.
      raise "Rehearsal failed at #{args.first}: #{err.lines.first(8).join}" unless status.success?
      out
    end

    def run_board(release, installation, *args)
      invoke(release, installation, "bin/board", *args)
    end

    def probe(release, installation)
      invoke(release, installation, "ops/rehearsal/probe.rb")
      puts "  #{installation.basename} database: #{installation.join("board.sqlite3").size} bytes"
    end

    def backup(release, site)
      path = Pathname.new(run_board(release, site, "backup").lines.last.strip)
      raise "Unexpected backup location" unless path.dirname == site.join("backups")
      kit = @root.join("#{site.basename}-keys")
      kit.mkdir(0o700)
      FileUtils.cp_r(site.join("keys"), kit, preserve: true)
      archive = @root.join("#{site.basename}.rbs")
      FileUtils.cp(path, archive)
      require_copy(path, archive)
      puts "  #{site.basename} archive: #{archive.size} bytes"
      [kit, archive]
    end

    def restore(release, backup, target)
      keys, archive = backup
      raise "Recovery must not use a source database" if keys.join("board.sqlite3").exist?
      run_board(release, keys, "restore", archive.to_s, target.to_s)
      raise "Lost Rails key" unless checksum(keys.join("keys/rails")) == checksum(target.join("keys/rails"))
      raise "Backup key reused" if checksum(keys.join("keys/backup")) == checksum(target.join("keys/backup"))
    end

    def checksum(path) = Digest::SHA256.file(path).hexdigest

    def require_copy(original, copy)
      raise "Invalid copy" if File.identical?(original, copy) || checksum(original) != checksum(copy)
    end

    def size(dir)
      bytes = 0
      dir.find { |path| bytes += path.size if path.file? && !path.symlink? }
      bytes
    end

    def measure(name)
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = yield
      seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
      puts format("%6.2fs  %s", seconds, name)
      result
    end
  end
end
