require "test_helper"
require "zip"

class HistoricalPollsTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Reader")
    @peer = create_member(name: "Peer")
    @forum = Category.create!(name: "Club").forums.create!(name: "Public history")
    @topic = @forum.start_topic(@reader, "Old vote", "Thread")
    @options = (1..12).map { |i| "Choice #{i} #{'é' * 170}" }
    @counts = [2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
  end

  test "historical option limits can exceed live limits and historical choices never reopen" do
    question = "Q" * 220
    ordinary = Poll.new(topic: @topic, member: @reader, question: question, options: @options)
    assert_not ordinary.valid?
    poll = Poll.create!(topic: @topic, member: @reader, question: question, options: @options,
      historical_counts: @counts, historical_max_choices: 2, historical_guest_voters: 1, closed_at: Time.current)
    assert poll.closed?
    assert_equal @counts, poll.results.values
    assert_equal @options, poll.reload.options
    assert_raises(ActiveRecord::RecordInvalid) { PollVote.create!(poll: poll, member: @reader, choice: 1) }
    HistoricalPollVote.create!(poll: poll, member: @reader, choice: 1)
    HistoricalPollVote.create!(poll: poll, member: @reader, choice: 12)
    HistoricalPollVote.create!(poll: poll, member: @peer, choice: 2)
    get topic_path(@topic)
    assert_response :success
    assert_select ".poll-row", count: 12
    assert_select ".poll-row strong", count: 0
    assert_select ".poll-row input[type=radio]", count: 0
    get print_topic_path(@topic)
    assert_select ".print-poll li", count: 12
    assert_not_includes response.body, "Your vote"
    sign_in(@reader)
    get topic_path(@topic)
    assert_response :success
    assert_select ".poll-row strong", text: /Your vote/, count: 2
    assert_select ".poll-row input[type=radio]", count: 0
    assert_no_difference %w[PollVote.count HistoricalPollVote.count] do
      post poll_votes_path(@topic), params: { choice: 3 }
      assert_redirected_to topic_path(@topic, anchor: "poll")
    end
    assert_equal @counts, poll.reload.results.values
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      rows = zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "historical_vote" }
      assert_equal [1, 12], rows.pluck("choice").sort
      assert_equal [poll.id], rows.pluck("poll_id").uniq
      assert rows.none? { |row| row.key?("member_id") }
    end
    delete session_path
    sign_in(@peer)
    get topic_path(@topic)
    assert_select ".poll-row strong", text: /Your vote/, count: 1
    assert_includes css_select(".poll-row strong").first.parent.text, "Choice 2"
  end

  test "move retains exact aggregate counts, own explicit multi selections, and safe omissions" do
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir).realpath
      stamp = Time.current.to_i
      package = BoardMove::Package.new(root)
      package.write("rubyboard") do |out|
        BoardTransfer.new_file(package.discussions) do |file|
          discussion = BoardTransfer::Writer.new(file, "rubyboard")
          discussion.add("forum", id: 1, name: "Private history")
          [1, 2].each do |i|
            discussion.add("topic", id: i, title: "Historical #{i}", pinned: false, locked: false)
            discussion.add("post", id: i, author: 1, name: "OldWriter", body: "Thread #{i}", time: stamp)
          end
          discussion.finish
        end
        out.add("section", id: 1, name: "Old club", position: 1)
        out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
        [[1, "OldWriter", "active"], [2, "OldPeer", "active"], [3, "OldGuest", "guest"]].each do |id, name, status|
          out.add("member", id: id, name: name, time: stamp, signature: "", status: status)
        end
        out.add("poll", topic: 1, question: "Long historical question", time: stamp, options: @options, counts: @counts, max_choices: 2, guest_voters: 1)
        [[1, 1], [1, 12], [2, 2], [1, 1], [3, 1], [99, 2], [2, 99]].each do |member, choice|
          out.add("poll_ballot", topic: 1, member: member, choice: choice)
        end
        out.add("poll", topic: 2, question: "Inconsistent voters", time: stamp, options: %w[Yes No], counts: [0, 1])
        out.add("poll_ballot", topic: 2, member: 1, choice: 1)
        out.add("poll_ballot", topic: 2, member: 2, choice: 2)
      end
      trial = BoardMove::Import.new(root, source: "historical-polls")
      assert_no_difference %w[Poll.count HistoricalPollVote.count] do
        trial.run
      end
      assert trial.issues.any? { |row| row["reason"].include?("exceed option totals") }
      committed = BoardMove::Import.new(root, source: "historical-polls")
      committed.run(apply: trial.approval)
      first, second = Poll.order(:id).to_a
      assert_equal @counts, first.results.values
      assert_equal @options, first.options
      assert_equal 1, first.historical_guest_voters
      assert_equal 2, first.historical_max_choices
      assert_equal [1, 12], first.historical_votes.where(member: Member.find_by!(name: "OldWriter")).order(:choice).pluck(:choice)
      assert_equal [2], first.historical_votes.where(member: Member.find_by!(name: "OldPeer")).pluck(:choice)
      assert_empty first.votes
      assert_equal({1 => 0, 2 => 1}, second.results)
      assert_empty second.historical_votes
      assert first.closed? && second.closed?
      assert_equal "staff", first.topic.forum.access_mode
      Dir.mktmpdir do |output|
        output = Pathname.new(output).realpath
        BoardMove::Export.run(output)
        rows = []
        BoardMove::Package.new(output).each { |row| rows << row }
        historical = rows.find { |row| row["type"] == "poll" && row["topic"] == first.topic_id }
        assert_equal @counts, historical["counts"]
        assert_equal @options, historical["options"]
        assert_equal 1, historical["guest_voters"]
        choices = rows.select { |row| row["type"] == "poll_ballot" }.map { |row| [row["member"], row["choice"]] }
        writer = Member.find_by!(name: "OldWriter")
        peer = Member.find_by!(name: "OldPeer")
        assert_equal [[writer.id, 1], [writer.id, 12], [peer.id, 2]].sort, choices.sort
      end
    end
  end
end
