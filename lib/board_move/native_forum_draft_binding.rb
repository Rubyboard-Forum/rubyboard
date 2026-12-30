require "digest"
require "json"

module BoardMove
  # Bind held bytes and original text to an exact, still-private native
  # forum draft. A submitted, edited, reallocated or reassigned draft cannot
  # recover the snapshot's files or composer metadata.
  class NativeForumDraftBinding
    def initialize(db, engine)
      @db, @engine = db, engine
    end

    def fingerprint(row, id)
      return unless PostDraft.positive?(id)
      values = @db.query(query(id)).rows
      return unless values.one? && values.first.take(4) == row.values_at("member", "forum", "topic", "time")
      Digest::SHA256.hexdigest(JSON.generate([@engine, id, values.first]))
    end

    private

    def query(id)
      case @engine
      when "smf21"
        @presentation ||= @db.query("SHOW COLUMNS FROM {prefix}user_drafts").rows.map(&:first) & %w[locked is_sticky smileys_enabled icon]
        fields = (%w[id_member id_board id_topic poster_time subject body type] + @presentation).join(",")
        <<~SQL
          SELECT #{fields}
          FROM {prefix}user_drafts WHERE id_draft=#{id} AND type=0
        SQL
      when "mybb18"
        <<~SQL
          SELECT p.uid,p.fid,IF(t.visible=-2,0,t.tid),p.dateline,p.subject,p.message,p.visible,p.tid,
            t.visible,t.uid,t.firstpost,t.fid,t.closed,f.allowmycode,p.includesig,p.smilieoff,
            IF(t.visible=-2,t.subject,''),IF(t.visible=-2,t.dateline,0)
          FROM {prefix}posts p JOIN {prefix}threads t ON t.tid=p.tid AND t.fid=p.fid
          JOIN {prefix}forums f ON f.fid=p.fid AND f.type='f' AND f.linkto=''
          WHERE p.pid=#{id} AND p.visible=-2 AND
            ((t.visible=-2 AND t.uid=p.uid AND t.firstpost=p.pid) OR
            (t.visible=1 AND t.closed NOT LIKE 'moved|%'))
        SQL
      else
        raise Invalid, "Unsupported native forum draft binding" unless @engine.start_with?("phpbb")
        <<~SQL
          SELECT user_id,forum_id,topic_id,save_time,draft_subject,draft_message
          FROM {prefix}drafts WHERE draft_id=#{id} AND (forum_id<>0 OR topic_id<>0)
        SQL
      end
    end
  end
end
