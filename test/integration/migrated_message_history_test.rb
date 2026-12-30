require "test_helper"

class MigratedMessageHistoryTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @old = 8.years.ago.to_i
    @body = "旧いカメラ " * 900
    @dir = directory("original")
    native_package(@dir)
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a reviewed setting is necessary for older retained correspondence" do
    recent = BoardMove::Import.new(@dir, source: "club")
    recent.run
    assert_equal 1, recent.issues.count { |issue| issue["reason"] == "past retention" }
    assert_raises(BoardMove::Invalid) { retained.run(apply: recent.approval) }
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(@dir, source: "club", message_history: "guess") }
    assert_empty PrivateMessage.all
    assert_empty Member.all
    trial = retained
    trial.run
    retained.run(apply: trial.approval)
    message = PrivateMessage.available.order(:id).first
    assert_equal @old, message.created_at.to_i
    assert_equal @body, message.body
    assert message.read_time_unknown?
    assert_in_delta 180.days.from_now, message.imported_until, 2
    assert_nil PrivateMessage.order(:id).last.read_at
    refute_includes message.body_before_type_cast, "カメラ"
    refute PrivateMessage.new(sender: message.sender, recipient: message.recipient, body: @body,
      submission_key: SecureRandom.hex(16)).valid?
    owner = create_member(name: "Host", role: "owner")
    sign_in(owner)
    get conversation_path(message.recipient)
    assert_response :not_found
    delete session_path
    reader = message.recipient
    reader.update!(suspended_at: nil, email_less_status: "active", password: "correct horse battery staple")
    post session_path, params: { email: reader.name, password: "correct horse battery staple" }
    get conversation_path(message.sender)
    assert_response :ok
    assert_includes response.body, "Imported message"
    assert_includes response.body, "カメラ"
    rows = download_messages(reader)
    assert_equal true, rows.first["read"]
    refute rows.first.key?("read_at")
    assert rows.last["read_at"]
    assert_empty download_messages(owner)
    travel 181.days do
      assert_empty PrivateMessage.available
      assert_empty download_messages(reader)
      PrivateMessage.purge_expired!
      assert_empty PrivateMessage.all
    end
  end

  test "a future direct message is never activated by the historical import policy" do
    @old = 4.weeks.from_now.to_i
    @dir = directory("future")
    native_package(@dir)
    trial = retained
    trial.run
    assert_equal 1, trial.issues.count { |row| row["reason"] == "future sent date" }
    retained.run(apply: trial.approval)
    assert_equal ["Yesterday"], PrivateMessage.available.pluck(:body)
  end

  test "direct mail has the same expiry for every reader across a daylight saving transition" do
    sender = create_member(name: "West")
    recipient = create_member(name: "East")
    sent = Time.utc(2025, 1, 15, 15)
    message = PrivateMessage.create!(sender: sender, recipient: recipient, body: "Same deadline",
      created_at: sent, submission_key: SecureRandom.hex(16))
    travel_to(sent + 180.days - 15.minutes) do
      %w[UTC Europe/Madrid America/New_York].each do |zone|
        Time.use_zone(zone) do
          assert_equal [message], PrivateMessage.available.to_a
          PrivateMessage.purge_expired!
          assert PrivateMessage.exists?(message.id)
        end
      end
    end
    travel_to(sent + 180.days) do
      Time.use_zone("Europe/Madrid") do
        assert_empty PrivateMessage.available
        PrivateMessage.purge_expired!
        refute PrivateMessage.exists?(message.id)
      end
    end
  end

  test "a second move preserves the deadline and never revives expired history" do
    trial = retained
    trial.run
    retained.run(apply: trial.approval)
    first = PrivateMessage.order(:id).first
    next_dir = directory("second")
    BoardMove::Export.run(next_dir)
    travel 50.days do
      make = -> { BoardMove::Import.new(next_dir, source: "second", message_history: "retained") }
      check = make.call
      check.run
      make.call.run(apply: check.approval)
      assert_equal 4, PrivateMessage.available.count
      assert_equal [first.imported_until.to_i], PrivateMessage.all.map { |m| m.imported_until.to_i }.uniq
      assert PrivateMessage.order(:id).third.read_time_unknown?
    end
    travel 181.days do
      check = BoardMove::Import.new(next_dir, source: "expired", message_history: "retained")
      check.run
      assert_equal 2, check.issues.count { |row| row["reason"] == "past retention" }
      assert_empty PrivateMessage.available
    end
  end

  test "a returned direct letter keeps an earlier cutoff even in retained mode" do
    cutoff = 2.hours.from_now.change(usec: 0)
    subject = "Camera & lens " * 10
    path = directory("letters")
    native_package(path, returned: { imported_until: cutoff.to_i, subject: subject })
    %w[recent retained].each do |mode|
      make = -> { BoardMove::Import.new(path, source: mode, message_history: mode) }
      trial = make.call
      trial.run
      make.call.run(apply: trial.approval)
      message = PrivateMessage.order(:id).last
      assert_equal cutoff.to_i, message.imported_until.to_i
      assert_equal subject, message.subject
      assert_includes download_messages(message.recipient).pluck("body"), "Yesterday"
      travel_to(cutoff) do
        refute PrivateMessage.available.exists?(message.id)
        refute_includes download_messages(message.recipient).pluck("body"), "Yesterday"
      end
    end
  end

  test "an already elapsed protected subject cannot revive its direct letter" do
    path = directory("expired")
    native_package(path, returned: { imported_until: 1.hour.ago.to_i, subject: "Conversation" })
    %w[recent retained].each do |mode|
      make = -> { BoardMove::Import.new(path, source: mode, message_history: mode) }
      trial = make.call
      trial.run
      assert trial.issues.any? { |issue| issue["id"] == 2 && issue["reason"] == "past retention" }
      make.call.run(apply: trial.approval)
      refute_includes PrivateMessage.all.pluck(:body), "Yesterday"
    end
  end

  private

  def directory(name)
    @root.join(name).tap { |path| path.mkdir(0o700) }
  end

  def retained
    BoardMove::Import.new(@dir, source: "club", message_history: "retained")
  end

  def download_messages(member)
    stream = PersonalArchive.new(member).build
    rows = []
    Zip::File.open_buffer(stream.read) do |zip|
      rows = zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "message" }
    end
    rows
  ensure
    stream&.close
  end

  def native_package(directory, returned: {})
    package = BoardMove::Package.new(directory)
    package.write("smf21") do |out|
      BoardTransfer.new_file(package.discussions) do |file|
        discussion = BoardTransfer::Writer.new(file, "smf21")
        discussion.add("forum", id: 1, name: "Old cameras")
        discussion.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Author Reader].each_with_index do |name, i|
        out.add("member", id: i + 1, name: name, time: @old, signature: "", status: "active")
      end
      out.add("message", id: 1, sender: 1, recipient: 2, time: @old, read: true, body: @body)
      out.add("message", id: 2, sender: 1, recipient: 2, time: 1.day.ago.to_i, read: false, body: "Yesterday", **returned)
    end
  end
end
