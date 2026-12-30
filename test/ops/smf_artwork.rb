#!/usr/bin/env ruby
# Use a synthetic stock SMF installer schema and local matching stock files.
# DISPOSABLE_TEST=yes PREFIX=rb_art_ TEMPLATE_PREFIX=smfx218_ \
#   SMF_SOURCE=/absolute/SMF-2.1.8 ruby test/ops/smf_artwork.rb smf21
require "set"
require "tmpdir"
require "fileutils"
require "base64"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/smf_artwork"
require_relative "../../lib/board_move/artwork_record"
require_relative "../../lib/board_move/artwork_image"

abort "Choose a disposable synthetic schema" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[smf20 smf21].include?(ARGV.first)
engine = ARGV.first
prefix, template, socket = ENV.values_at("PREFIX", "TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,34}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only synthetic lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Choose an unused scratch prefix" unless db.table_names.empty?
stock = Pathname.new(ENV.fetch("SMF_SOURCE")).realpath
abort "Use local stock art files" unless stock.join("Smileys").directory? && stock.join("Themes/default/images/post").directory?
legacy = engine == "smf20"

def check(value, error)
  raise error unless value
end

def invalid_write
  yield
  raise "Unsafe artwork write accepted"
rescue BoardTransfer::Invalid
  true
end

created = []
old_root = ENV["MEDIA_ROOT"]
begin
  tables = %w[settings themes smileys message_icons boards topics messages categories]
  tables << "smiley_files" unless legacy
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}#{table}")
  end
  # The SMF 2.1 stock SQL creates smiley_files but install.php seeds the
  # mapping once IDs exist. Reproduce precisely the installer list locally.
  unless legacy
    check(db.query("SELECT COUNT(*) FROM {prefix}smiley_files").rows == [[0]], "Expected a fresh installer schema")
    files = %w[smiley wink cheesy grin angry sad shocked cool huh rolleyes tongue embarrassed lipsrsealed undecided kiss cry evil azn afro laugh police angel]
    ids = db.query("SELECT id_smiley FROM {prefix}smileys ORDER BY id_smiley").rows.flatten
    check(ids.size == files.size, "Stock smiley list changed")
    ids.zip(files).each do |id, basename|
      %w[fugue alienine].each { |set| db.insert("smiley_files", id_smiley: id, smiley_set: set, filename: "#{basename}.png") }
    end
  end
  db = BoardTransfer::Database.new(connection, prefix)
  before = %w[smileys message_icons topics messages].to_h { |table| [table, db.query("SELECT * FROM {prefix}#{table}").rows] }
  Dir.mktmpdir("smf-artwork-") do |tmp|
    root = Pathname.new(tmp).realpath
    ENV["MEDIA_ROOT"] = root.to_s
    FileUtils.cp_r(stock.join("Smileys"), root)
    root.join("Themes/default/images").mkpath
    FileUtils.cp_r(stock.join("Themes/default/images/post"), root.join("Themes/default/images"))
    db.snapshot(write: true, commit: false) do
      # These settings belong to the isolated local clone. Never touch
      # or execute the archived installer's original application config.
      configure = lambda do |name, value|
        db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('#{name}',CONVERT(X'#{value.b.unpack1('H*')}' USING utf8mb4)) ON DUPLICATE KEY UPDATE value=VALUES(value)")
      end
      configure.call("smileys_dir", root.join("Smileys").to_s)
      configure.call("smiley_enable", "1")
      configure.call("messageIcons_enable", "1")
      configure.call("messageIconChecks_enable", "1")
      db.query("UPDATE {prefix}themes SET value=CONVERT(X'#{root.join('Themes/default').to_s.b.unpack1('H*')}' USING utf8mb4) WHERE id_theme=1 AND id_member=0 AND variable='theme_dir'")
      first, board, topic = db.query("SELECT id_first_msg,id_board,id_topic FROM {prefix}topics ORDER BY id_topic LIMIT 1").rows.fetch(0)
      category = db.query("SELECT id_cat FROM {prefix}categories LIMIT 1").rows.dig(0, 0)
      other_board = db.insert("boards", id_cat: category, name: "Fixture other forum", description: "", member_groups: "")
      other_topic = db.insert("topics", id_board: other_board, approved: 1)
      now = Time.now.to_i - 100
      other_post = db.insert("messages", id_topic: other_topic, id_board: other_board, poster_time: now, subject: "Other topic", poster_name: "Fixture", body: "Synthetic text", approved: 1)
      db.update("topics", "id_topic", other_topic, id_first_msg: other_post, id_last_msg: other_post)
      reply = db.insert("messages", id_topic: topic, id_board: board, poster_time: now, subject: "Reply", poster_name: "Fixture", body: "Synthetic text", approved: 1)
      db.update("topics", "id_topic", topic, id_last_msg: reply)
      forums = Set[board, other_board]
      posts = Set[first, reply, other_post]
      topics = Set[topic, other_topic]
      issues = []
      report = ->(*args) { issues << args }
      adapter = BoardMove::SmfArtwork.new(db, engine, issue: report)
      entries = adapter.catalog(forums: forums).to_a
      smileys = entries.select { |fields, _, _| fields["kind"] == "smiley" }
      icons = entries.select { |fields, _, _| fields["kind"] == "icon" }
      check(smileys.size == 22 && icons.size == (legacy ? 12 : 13), "Full stock artwork definition list changed")
      sets = legacy ? %w[default aaron akyhne] : %w[fugue alienine]
      smileys.each do |fields, path, variants|
        BoardMove::ArtworkRecord.validate!(fields)
        check([path, *variants].map { |file| file.split("/")[1] } == sets, "SMF smiley alternate pack mapping changed")
        check([path, *variants].all? { |file| root.join(file).file? }, "Missing stock smiley asset")
      end
      icons.each do |fields, path, variants|
        BoardMove::ArtworkRecord.validate!(fields)
        check(variants.empty? && root.join(path).file?, "Missing stock message icon asset")
      end
      smile = smileys.find { |fields, _, _| fields["codes"] == [":)"] }
      standard = icons.find { |fields, path, _| path.end_with?(legacy ? "/xx.gif" : "/xx.png") }.first.fetch("id")
      grin = icons.find { |fields, path, _| path.end_with?(legacy ? "/grin.gif" : "/grin.png") }.first.fetch("id")
      check(smile.first["visible"], "Stock primary smile disappeared")
      image = BoardMove::ArtworkImage.new(root.join(smile[1]).binread)
      written = []
      install = lambda do |fields, filename, map = {}|
        adapter.install(fields, forums: map, filename: filename, width: image.width, height: image.height) do |path|
          # Mirror the caller's exclusive file handling after validating
          # the adapter's stock relative destination, including GIF for 2.0.
          destination = root.join(path)
          check(destination.dirname.realpath == destination.dirname && destination.to_s.start_with?(root.to_s + "/") && !destination.exist?, "Unsafe native artwork path")
          File.open(destination, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            file.binmode
            file.write(path.end_with?(".gif") ? image.gif : image.png)
          end
          written << path
        end
      end
      custom = { "kind" => "smiley", "id" => 701, "label" => "Café camera", "codes" => [":rbsmile:", ":rbalias:"],
        "position" => 40, "row" => 2, "visible" => true, "popup" => true, "forum" => 0 }
      generated = "rb0123456789abcdef.png"
      smile_id = install.call(custom, generated)
      check(smile_id.is_a?(Integer) && written == sets.map { |set| "Smileys/#{set}/#{generated}" }, "Wrong native smiley install paths")
      new_smiles = adapter.catalog(forums: forums).to_a.select { |fields, _, _| fields["codes"] == custom["codes"] }
      check(new_smiles.one? && new_smiles.first.first.except("id") == custom.except("id") &&
        new_smiles.first.first["id"] == smile_id && [new_smiles.first[1], *new_smiles.first[2]] == written,
        "Native smiley alias, row, popup or alternate mappings changed on return")
      check(written.all? { |path| root.join(path).binread == image.png }, "Smiley bytes changed across packs")
      n = written.size
      check(!install.call(custom.merge("id" => 702, "codes" => [":)"]), "rb1111111111111111.png") && written.size == n, "Stock code collision overwrote native art")
      check(!install.call(custom.merge("id" => 703, "codes" => ["&gt;:D"]), "rb2222222222222222.png") && written.size == n, "Escaped smiley collision accepted")
      check(!install.call(custom.merge("id" => 704, "forum" => 91), "rb3333333333333333.png") && written.size == n, "A scoped smiley became global")
      check(!install.call(custom.merge("id" => 705, "label" => '\" unsafe <tag>'), "rb4444444444444444.png") && written.size == n, "Unsafe stored label accepted")
      check(!install.call(custom.merge("id" => 706, "codes" => ["<script>"]), "rb5555555555555555.png") && written.size == n, "Unsafe smiley code accepted")
      invalid_write { install.call(custom.merge("id" => 707), "../escape.png") }
      icon = { "kind" => "icon", "id" => 801, "label" => "Fixture icon", "codes" => [], "position" => 42, "row" => 0,
        "visible" => true, "forum" => 99 }
      slug = install.call(icon, "rbfedcba9876543210.png", 99 => board)
      path = "Themes/default/images/post/#{slug}.#{legacy ? 'gif' : 'png'}"
      check(slug == "rbfedcba98765432" && slug.length == 16 && written.last == path, "Wrong generated icon slug or extension")
      bytes = root.join(path).binread
      check(legacy ? bytes.start_with?("GIF87a", "GIF89a") : bytes == image.png, "Native icon bytes do not match renderer format")
      installed_icon = adapter.catalog(forums: Set[board]).find { |f, _, _| f["label"] == "Fixture icon" }
      check(installed_icon && installed_icon.first.except("id") == icon.except("id").merge("forum" => board) && installed_icon[1] == path, "Scoped icon definition changed")
      check(adapter.catalog(forums: Set[other_board]).none? { |f, _, _| f["label"] == "Fixture icon" }, "Scoped icon exported to unrelated forum")
      check(adapter.link(kind: "topic", target: topic, icon: slug), "SMF topic icon link failed")
      check(adapter.link(kind: "post", target: reply, icon: slug), "SMF reply icon link failed")
      check(!adapter.link(kind: "post", target: other_post, icon: slug), "Scoped icon applied in an unrelated forum")
      icon_id = installed_icon.first["id"]
      links = adapter.links(posts: posts, topics: topics).to_a
      check(links.include?(["topic", topic, icon_id]) && links.include?(["post", first, icon_id]) && links.include?(["post", reply, icon_id]), "Topic/first-message/reply links not returned")
      check(adapter.link(kind: "post", target: first, icon: grin), "Existing catalog icon ID could not be reused")
      check(!adapter.link(kind: "topic", target: topic, icon: slug), "A conflicting topic link overwrote the explicit post link")
      check(adapter.link(kind: "post", target: other_post, icon: standard), "Existing global icon ID failed")
      links = adapter.links(posts: posts, topics: topics).to_a
      check(links.include?(["topic", topic, grin]) && links.include?(["post", first, grin]) && links.include?(["post", reply, icon_id]), "Native first-message edit not reflected in topic link")
      # An orphan slug already used on a native post is not a free filename.
      db.update("messages", "id_msg", other_post, icon: "rbaaaaaaaaaaaaaa")
      check(!install.call(icon.merge("id" => 802, "forum" => 0), "rbaaaaaaaaaaaaaaaa.png"), "Orphan message icon was overwritten")
      check(!install.call(icon.merge("id" => 803, "visible" => false, "forum" => 0), "rb6666666666666666.png"), "Hidden icon was made selectable")
      # Source file paths and configuration cannot escape the stock roots.
      if legacy
        db.update("smileys", "id_smiley", smile_id, filename: "../private.gif")
      else
        db.query("UPDATE {prefix}smiley_files SET filename='../private.png' WHERE id_smiley=#{smile_id}")
      end
      check(adapter.catalog(forums: forums).none? { |f, _, _| f["codes"].include?(custom["codes"].first) }, "Unsafe source path returned")
      configure.call("smiley_sets_known", "#{sets.first},../outside")
      unsafe = BoardMove::SmfArtwork.new(db, engine, issue: report)
      check(!unsafe.install(custom.merge("id" => 808, "codes" => [":new:"]), forums: {}, filename: "rb7777777777777777.png", width: 10, height: 10) { raise "Unsafe pack path emitted" }, "Unsafe pack configuration accepted")
      check(issues.any? { |kind, id, reason| kind == "artwork" && id == 702 && reason.include?("conflicts") } &&
        issues.all? { |kind, id, reason| kind == "artwork" && id.is_a?(Integer) && reason.is_a?(String) }, "Missing generic artwork review issues")
    end
  end
  before.each { |table, rows| check(db.query("SELECT * FROM {prefix}#{table}").rows == rows, "Synthetic artwork or message links escaped rollback") }
  puts "#{engine}: stock art definitions, pack variants, alias and popup preservation, renderer file formats, scoped icon links and first-post precedence, collision and unsafe path rejection, rollback"
ensure
  ENV["MEDIA_ROOT"] = old_root
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
