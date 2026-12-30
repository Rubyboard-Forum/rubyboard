#!/usr/bin/env ruby
# Socket-only disposable fixtures for encrypted historical poll aggregates.
require 'securerandom'
require 'trilogy'
require_relative '../../lib/board_transfer'
require_relative '../../lib/board_transfer/database'
require_relative '../../lib/board_move'
require_relative '../../lib/board_move/native_history'
require_relative '../../lib/board_move/native_poll_metadata'

abort 'Choose a disposable native lab' unless ENV['DISPOSABLE_TEST'] == 'yes' && File.socket?(ENV.fetch('DB_SOCKET'))
options = { socket: ENV.fetch('DB_SOCKET'), username: ENV.fetch('DB_USER'), encoding: 'utf8mb4',
  password: (File.read(ENV['DB_PASSWORD_FILE']).chomp if ENV['DB_PASSWORD_FILE']) }
admin = Trilogy.new(**options, database: ENV.fetch('DB_NAME', 'rb_lab'))
abort 'Choose a socket-only server' unless admin.query('SELECT @@skip_networking').rows == [[1]]
schema = "rb_poll_test_#{SecureRandom.hex(6)}"
admin.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
connection = Trilogy.new(**options, database: schema)

Package = Struct.new(:history_key)
KIND = BoardMove::NativePollMetadata::KIND

def check(pass, message)
  raise message unless pass
end

def invalid
  yield
  raise 'Invalid protected history was accepted'
rescue BoardMove::Invalid
  # Expected rejection.
end

def table(db, name, **values)
  # The fixture has stock field names and matching integer/string types.
  fields = values.map do |field, value|
    type = value.is_a?(Integer) ? 'BIGINT' : 'TEXT'
    "#{field} #{type} NOT NULL"
  end
  db.query("CREATE TABLE {prefix}#{name} (#{fields.join(',')}) ENGINE=InnoDB")
  db.insert(name, values)
end

def seed(db, engine)
  if engine.start_with?('phpbb')
    state = engine == 'phpbb30' ? 'approved' : 'visibility'
    table(db, 'users', user_id: 7)
    table(db, 'forums', forum_id: 2, parent_id: 1, forum_name: 'Club', forum_type: 1)
    table(db, 'topics', topic_id: 10, forum_id: 2, topic_first_post_id: 23, topic_poster: 7,
      topic_time: 100, topic_title: 'Thread', topic_status: 0, topic_type: 0, topic_moved_id: 0,
      "topic_#{state}" => 1, poll_title: 'When?', poll_start: 100, poll_length: 1, poll_max_options: 2, poll_vote_change: 0)
    table(db, 'posts', post_id: 23, topic_id: 10, forum_id: 2, poster_id: 7, post_time: 100,
      post_username: '', post_subject: 'Thread', "post_#{state}" => 1, bbcode_uid: '', bbcode_bitfield: '', post_text: 'Message')
    table(db, 'poll_options', topic_id: 10, poll_option_id: 1, poll_option_text: 'Now', poll_option_total: 3)
    db.insert('poll_options', topic_id: 10, poll_option_id: 2, poll_option_text: 'Later', poll_option_total: 1)
    table(db, 'poll_votes', topic_id: 10, vote_user_id: 7, poll_option_id: 1)
    ['poll_options', 'poll_option_total', 3, 'poll_votes', 'poll_option_id', 'posts', 'post_text']
  elsif engine.start_with?('smf')
    table(db, 'members', id_member: 7)
    table(db, 'boards', id_board: 2, id_parent: 0, id_cat: 1, name: 'Club', redirect: '')
    table(db, 'topics', id_topic: 10, id_board: 2, id_first_msg: 23, id_member_started: 7, id_poll: 34, locked: 0, approved: 1)
    table(db, 'messages', id_msg: 23, id_topic: 10, id_board: 2, id_member: 7, poster_time: 100,
      poster_name: 'Peer', subject: 'Thread', approved: 1, body: 'Message')
    table(db, 'polls', id_poll: 34, question: 'When?', voting_locked: 1, max_votes: 2, expire_time: 100,
      hide_results: 0, change_vote: 0, guest_vote: 0, num_guest_voters: 0, reset_poll: 0, id_member: 7, poster_name: 'Peer')
    table(db, 'poll_choices', id_poll: 34, id_choice: 1, label: 'Now', votes: 3)
    db.insert('poll_choices', id_poll: 34, id_choice: 2, label: 'Later', votes: 1)
    table(db, 'log_polls', id_poll: 34, id_member: 7, id_choice: 1)
    ['poll_choices', 'votes', 3, 'log_polls', 'id_choice', 'messages', 'body']
  else
    table(db, 'users', uid: 7)
    table(db, 'forums', fid: 2, pid: 0, name: 'Club', type: 'f', linkto: '')
    table(db, 'threads', tid: 10, fid: 2, firstpost: 23, uid: 7, dateline: 100, subject: 'Thread', poll: 34, visible: 1, closed: '0')
    table(db, 'posts', pid: 23, tid: 10, fid: 2, uid: 7, dateline: 100, username: 'Peer', subject: 'Thread', visible: 1, message: 'Message')
    table(db, 'polls', pid: 34, tid: 10, question: 'When?', dateline: 100,
      options: 'Now||~|~||Later', votes: '3||~|~||1', numoptions: 2, numvotes: 4, timeout: 0, closed: 1, multiple: 1, public: 0, maxoptions: 2)
    table(db, 'pollvotes', pid: 34, uid: 7, voteoption: 1, dateline: 0)
    ['polls', 'numvotes', 4, 'pollvotes', 'voteoption', 'posts', 'message']
  end
end

begin
  BoardMove::ENGINES.each_with_index do |engine, index|
    prefix = "p#{index}_"
    db = BoardTransfer::Database.new(connection, prefix)
    count_table, count_field, old_total, ballot_table, choice_field, post_table, body = seed(db, engine)
    cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    package = Package.new(cipher)
    store = BoardMove::NativeHistoryStore.new(db, engine, cipher)
    store.prepare!
    db = BoardTransfer::Database.new(connection, prefix)
    issues = []
    adapter = BoardMove::NativePollMetadata.new(db, engine, issue: ->(*values) { issues << values })
    native = engine.start_with?('smf') ? 0 : nil
    original = engine.start_with?('smf') ? nil : 2
    fingerprint = adapter.fingerprint(10)
    check(fingerprint&.match?(/\A[a-f0-9]{64}\z/), 'Missing fixture identity')
    history = BoardMove::NativeHistory.new(db, engine, package)
    history_rows = -> { BoardMove::NativeHistory.new(db, engine, package).records(KIND).to_a }
    adapter.save(history, topic: 1, native_topic: 10, guest_voters: original)
    check(issues.one?, 'Missing-history omission not reported')
    issues.clear
    [false, true].each do |commit|
      db.snapshot(write: true, commit: commit) do
        history = BoardMove::NativeHistory.new(db, engine, package)
        history.prepare
        adapter.save(history, topic: 1, native_topic: 10, guest_voters: original)
        history.finish
      end
      check(history_rows.call.size == (commit ? 1 : 0), 'Rehearsal or commit leaked/lost a history record')
    end
    rows = history_rows.call
    retained = rows.map { |r| r.fetch('data') }
    check(retained.one? && retained.first.fetch('guest_voters') == original, 'Original value lost in encrypted store')
    check(adapter.recover(10, native, [3, 1], retained) == original, 'Unchanged poll did not recover')
    check(adapter.recover(10, native, [3, 1], retained * 2) == native, 'Duplicate candidate should not recover')
    check(adapter.recover(10, native, [3, 1], [{'signature'=>fingerprint,'guest_voters'=>0}]) == 0, 'Explicit zero was lost')
    row = rows.first
    invalid { BoardMove::HistoryRecord.validate!(row.merge('data'=>retained.first.merge('guest_voters'=>-1))) }
    invalid { BoardMove::HistoryRecord.validate!(row.merge('topic'=>11)) }
    check(!db.query('SELECT entry FROM {prefix}rubyboard_history WHERE seq=1').rows.first.first.include?(fingerprint), 'Unencrypted protected metadata')
    changes = [
      "UPDATE {prefix}#{count_table} SET #{count_field}=#{old_total + 1} LIMIT 1",
      "UPDATE {prefix}#{ballot_table} SET #{choice_field}=2",
      "UPDATE {prefix}#{post_table} SET #{body}='Changed opening message'",
      "DELETE FROM {prefix}#{post_table}"
    ]
    changes.each do |sql|
      db.snapshot(write: true) do
        db.query(sql)
        check(adapter.recover(10, native, [3, 1], retained) == native, 'Changed parent, ballot or total recovered stale count')
      end
      check(adapter.recover(10, native, [3, 1], retained) == original, 'Rollback did not restore original match')
    end
    puts "#{engine}: encrypted original aggregate, explicit zero, rollback, duplicate and changed native state checks passed"
  end
ensure
  connection.close
  admin.query("DROP DATABASE #{schema}")
  admin.close
end
