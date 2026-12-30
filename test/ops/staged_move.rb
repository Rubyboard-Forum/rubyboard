# RAILS_ENV=test DATABASE_URL=sqlite3:/private/new-test.sqlite3 bin/rails runner test/ops/staged_move.rb
# Prepare an empty test database via db:migrate first. A successful run keeps
# the synthetic board so a reviewer can check paging and search afterwards.
require "tmpdir"
abort "Use an empty disposable test database." unless Rails.env.test? && Member.none? && Forum.none?
size = Integer(ENV.fetch("POSTS", "10000"))
abort "Use at least 2,000 posts." if size < 2_000

Dir.mktmpdir("move-benchmark") do |dir|
  package = BoardMove::Package.new(dir)
  package.write("smf21") do
    BoardTransfer.new_file(package.discussions) do |out|
      text = BoardTransfer::Writer.new(out, "smf21")
      text.add("forum", id: 1, name: "Fotografía")
      text.add("topic", id: 1, title: "昔のカメラ", pinned: false, locked: false)
      size.times do |index|
        author = (index % 100) + 1
        text.add("post", id: index + 1, author: author, name: "Writer#{author}", time: 1_500_000_000 + index,
          body: "[quote=Amélie]Schöne Kamera[/quote]\n#{'Película en color y en blanco y negro. ' * 8}##{index}")
      end
      text.finish
    end
    size.times do |index|
      package.add("post_control", post: index + 1, edit_locked: index.even?, show_signature: index.odd?,
        counted: !index.zero?, reply_to: index)
    end
    package.add("section", id: 1, name: "Club", position: 1)
    package.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    100.times do |i|
      details = if i == 0
        { email: "private@example.test", earlier_name: "Márta López" }
      else
        { email: "rb-0123456789ab-#{i}@example.invalid" }
      end
      package.add("member", id: i + 1, name: "Writer#{i + 1}", signature: "", status: "active", time: 1_450_000_000, **details)
    end
  end

  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  trial = BoardMove::Import.new(dir, source: "sample")
  trial.run
  raise "Trial leaked data" unless Member.none? && Post.none? && MoveReceipt.none?
  staged = -> { BoardMove::StagedImport.new(dir, source: "sample") }
  catch(:stop) do
    staged.call.resume!(apply: trial.approval) { |count| throw :stop if count >= size / 2 }
  end
  raise "No saved work" unless MoveCheckpoint.sole.processed >= size / 2 && MoveReceipt.none?
  puts "Interrupted at #{Post.count} posts."
  staged.call.resume!(apply: trial.approval)
  raise "Identity drift" unless Member.count == 100 && Member.directory.empty?
  first = ArchiveIdentity.where.not(contact: nil).sole
  raise "Account details changed during resume" unless first.member.name == "Writer1" &&
    first.reference.original_name == "Writer1" && first.earlier_name == "Márta López" && first.contact == "private@example.test" && Member.where.not(email: nil).none?
  raise "Wrong post count" unless Topic.sole.posts.count == size && Post.count == size
  controls = MoveReceipt.sole.outcomes.fetch("post_control")
  raise "Missing post controls" unless controls.values_at("retained", "locked", "signature_hidden", "uncounted", "linked") ==
    [size, (size + 1) / 2, (size + 1) / 2, 1, size - 1]
  raise "Wrong reply chain" unless Post.first.reply_to_id.nil? && Post.last.reply_to == Post.order(id: :desc).offset(1).first
  raise "Wrong last author" unless Post.last.member.name == "Writer#{(size - 1) % 100 + 1}"
  raise "Wrong order" unless Post.last.body.end_with?("##{size - 1}")
  raise "Lost markup" unless PostMarkup.render(Post.last.body, Post.last.markup).include?("<blockquote>")
  raise "Incomplete" unless MoveCheckpoint.none? && ImportReference.where(kind: "post").count == size
  raise "Receipt differs" unless MoveReceipt.sole.packaged.fetch("post") == size
  puts "Passed rehearsal, interruption and resume for #{size} posts in #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start).round(2)}s."
end
