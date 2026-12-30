require "digest"
require "json"
require_relative "../historical_poll_format"

module BoardMove
  # The stock engines disagree on whether a distinct anonymous voter count
  # exists. Only recover that aggregate on the unchanged native poll.
  class NativePollMetadata
    KIND = 'poll_guest_count'.freeze
    TABLE = 'poll_guest_counts'.freeze

    def self.validate!(row)
      data = row.fetch('data')
      value = data['guest_voters']
      unless ENGINES.include?(row['engine']) && row['table'] == TABLE &&
          row['original'] == { 'topic' => row['id'] } && row.slice(*HistoryRecord::LINKS) == row['original'] &&
          !row.key?('expires') && data.keys.sort == %w[guest_voters signature] &&
          (value.nil? || (value.is_a?(Integer) && value.between?(0, HistoricalPollFormat::MAX_COUNT))) &&
          data['signature'].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data['signature'])
        raise Invalid, 'Invalid protected poll aggregate'
      end
    end

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @columns = {}
    end

    def self.needed?(engine, guest_voters)
      engine.start_with?('smf') ? guest_voters.nil? : !guest_voters.nil?
    end

    def save(history, topic:, native_topic:, guest_voters:)
      return unless self.class.needed?(@engine, guest_voters)
      signature = fingerprint(native_topic) if history.prepared?
      unless signature
        @issue.call('poll_ballot', topic, 'Distinct anonymous voter total has no matching native field or protected history; option totals kept')
        return
      end
      history.save_poll_guest_count(native_topic, guest_voters: guest_voters, signature: signature)
      @issue.call('poll_ballot', topic, 'Original anonymous voter total retained in protected history; native poll uses its supported value')
    end

    def recover(topic, native_count, counts, saved)
      return native_count if saved.nil? || saved.empty?
      signature = fingerprint(topic)
      matches = saved.select { |data| data['signature'] == signature }
      if matches.one? && HistoricalPollFormat.valid_guest_voters?(matches.first['guest_voters'], counts)
        return matches.first['guest_voters']
      end
      @issue.call('poll_ballot', topic, 'Protected anonymous voter total omitted because the poll or discussion changed or is ambiguous')
      native_count
    end

    # Bind the actual poll, ordered labels/totals, and native voter rows. A
    # reused poll ID, edited opening post, changed forum, reopened poll, or
    # changed total/ballot invalidates the historical aggregate. No IP or
    # credential columns are read. Body bytes are hashed inside the database.
    def fingerprint(topic, empty: false)
      return unless HistoryRecord.id?(topic)
      digest = Digest::SHA256.new
      digest.update(JSON.generate([@engine, topic]))
      success = if @engine.start_with?('phpbb')
        phpbb(digest, topic, empty)
      elsif @engine.start_with?('smf')
        smf(digest, topic, empty)
      else
        mybb(digest, topic, empty)
      end
      digest.hexdigest if success
    end

    private

    def phpbb(digest, topic, empty)
      state = @engine == 'phpbb30' ? 'approved' : 'visibility'
      t = single(digest, 'topics', 'topic_id', topic,
        %W[topic_id forum_id topic_first_post_id topic_poster topic_time topic_title topic_status topic_type topic_moved_id topic_#{state} poll_title poll_start poll_length poll_max_options poll_vote_change])
      return unless t
      forum, first = t.values_at(1, 2)
      post = single(digest, 'posts', 'post_id', first,
        %W[post_id topic_id forum_id poster_id post_time post_username post_subject post_#{state} bbcode_uid bbcode_bitfield], body: 'post_text')
      return unless post && post.values_at(1, 2) == [topic, forum]
      return unless single(digest, 'forums', 'forum_id', forum, %w[forum_id parent_id forum_name forum_type])
      if empty
        title, started = t.values_at(10, 11)
        return title == "" && started == 0 && vacant?("poll_options", "topic_id", topic) &&
          (!@db.table_names.include?("poll_votes") || vacant?("poll_votes", "topic_id", topic))
      end
      return unless rows(digest, 'poll_options', 'topic_id', topic, %w[poll_option_id poll_option_text poll_option_total], require_rows: true)
      rows(digest, 'poll_votes', 'topic_id', topic, %w[vote_user_id poll_option_id], optional: true)
    end

    def smf(digest, topic, empty)
      t = single(digest, 'topics', 'id_topic', topic,
        %w[id_topic id_board id_first_msg id_member_started id_poll locked approved])
      return unless t
      forum, first, poll = t.values_at(1, 2, 4)
      post = single(digest, 'messages', 'id_msg', first,
        %w[id_msg id_topic id_board id_member poster_time poster_name subject approved], body: 'body')
      return unless post && post.values_at(1, 2) == [topic, forum]
      return unless single(digest, 'boards', 'id_board', forum, %w[id_board id_parent id_cat name redirect])
      return poll == 0 if empty
      return unless single(digest, 'polls', 'id_poll', poll,
        %w[id_poll question voting_locked max_votes expire_time hide_results change_vote guest_vote num_guest_voters reset_poll id_member poster_name])
      return unless rows(digest, 'poll_choices', 'id_poll', poll, %w[id_choice label votes], require_rows: true)
      rows(digest, 'log_polls', 'id_poll', poll, %w[id_member id_choice], optional: true)
    end

    def mybb(digest, topic, empty)
      t = single(digest, 'threads', 'tid', topic,
        %w[tid fid firstpost uid dateline subject poll visible closed])
      return unless t
      forum, first, poll = t.values_at(1, 2, 6)
      post = single(digest, 'posts', 'pid', first, %w[pid tid fid uid dateline username subject visible], body: 'message')
      return unless post && post.values_at(1, 2) == [topic, forum]
      return unless single(digest, 'forums', 'fid', forum, %w[fid pid name type linkto])
      return poll == 0 && vacant?("polls", "tid", topic) if empty
      fields = %w[pid tid question dateline options votes numoptions numvotes timeout closed multiple public]
      fields << 'maxoptions' if columns('polls').include?('maxoptions')
      poll_row = single(digest, 'polls', 'pid', poll, fields)
      return unless poll_row && poll_row[1] == topic
      rows(digest, 'pollvotes', 'pid', poll, %w[uid voteoption dateline], optional: true)
    end

    def vacant?(table, key, topic)
      @db.query("SELECT 1 FROM {prefix}#{table} WHERE #{key}=#{topic} LIMIT 1").rows.empty?
    end

    def columns(table)
      @columns[table] ||= @db.query("SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.flatten
    end

    def single(digest, table, key, id, fields, body: nil)
      required = fields + [key]
      required << body if body
      return unless HistoryRecord.id?(id) && (required - columns(table)).empty?
      select = fields.join(',')
      select += ",SHA2(CAST(#{body} AS BINARY),256)" if body
      result = @db.query("SELECT #{select} FROM {prefix}#{table} WHERE #{key}=#{id} LIMIT 2").rows
      return unless result.one?
      digest.update(JSON.generate([table, fields, body, result.first]))
      result.first
    end

    def rows(digest, table, key, id, fields, optional: false, require_rows: false)
      if optional && !@db.table_names.include?(table)
        digest.update(JSON.generate([table, 'absent']))
        return true
      end
      return unless HistoryRecord.id?(id) && (fields + [key] - columns(table)).empty?
      digest.update(JSON.generate([table, fields]))
      # Process one page at a time. Ordering uses the native voter and option
      # keys, including duplicates rather than treating votes as a set.
      offset = 0
      loop do
        page = @db.query("SELECT #{fields.join(',')} FROM {prefix}#{table} WHERE #{key}=#{id} ORDER BY #{fields.join(',')} LIMIT 250 OFFSET #{offset}").rows
        page.each { |row| digest.update(JSON.generate(row) + "\n") }
        offset += page.length
        break if page.length < 250
      end
      !require_rows || offset.positive?
    end
  end
end
