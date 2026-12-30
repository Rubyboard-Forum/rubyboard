# Turn an independently reviewed, unambiguous archived report into an
# ordinary local case. Historical statements never enter the live report.
class HistoricalReportReview
  class Conflict < StandardError; end
  Entry = Data.define(:history, :status, :post, :reporter, :author, :report_key, :record_key, :approval) do
    def ready? = status == :ready
  end
  LIMIT = 20
  NOTE_LIMIT = 50
  LABEL = "Reopened historical report".freeze

  def initialize(source, owner)
    @source, @owner = source, owner
    @reviewers = Report::Reviewers.new
  end

  def scope
    ImportedHistory.available.where(source: @source, kind: "report")
  end

  def entries(records)
    records.map { |record| inspect_record(record) }
  end

  def selection(ids)
    unless ids.is_a?(Array) && ids.size.between?(1, LIMIT) && ids.uniq.size == ids.size &&
        ids.all? { |id| id.is_a?(String) && /\A[1-9]\d{0,18}\z/.match?(id) && BoardMove::HistoryRecord.id?(id.to_i) }
      raise Conflict, I18n.t("historical_reports.invalid_selection")
    end
    rows = scope.where(id: ids.map(&:to_i)).order(:id).to_a
    raise Conflict, I18n.t("historical_reports.invalid_selection") unless rows.size == ids.size
    entries(rows)
  end

  def token(entries, page:)
    raise Conflict, I18n.t("historical_reports.changed") unless entries.any? && entries.all?(&:ready?)
    unless entries.map(&:report_key).uniq.size == entries.size && entries.map { |entry| [entry.post.id, entry.reporter.id] }.uniq.size == entries.size
      raise Conflict, I18n.t("historical_reports.duplicate_selection")
    end
    verifier.generate([@source, @owner.id, page, entries.map { |entry| [entry.history.id, entry.approval] }],
      purpose: :reopen, expires_in: 20.minutes)
  end

  def reopen!(approval, confirmed:)
    raise Conflict, I18n.t("historical_reports.confirm_required") unless confirmed == "1"
    verified = verifier.verified(approval.to_s, purpose: :reopen)
    unless verified.is_a?(Array) && verified.size == 4 && verified.first(2) == [@source, @owner.id] &&
        verified.last.is_a?(Array) && verified.last.size.between?(1, LIMIT)
      raise Conflict, I18n.t("historical_reports.changed")
    end
    _, _, page, selections = verified
    HistoricalReportReopening.uncached do
      HistoricalReportReopening.transaction do
        owner = Member.lock.find(@owner.id)
        raise ForumWrite::Forbidden unless owner.staff? && owner.login_allowed?
        @owner = owner
        @reviewers = Report::Reviewers.new
        rows = scope.where(id: selections.map(&:first)).order(:id).lock.to_a
        raise Conflict, I18n.t("historical_reports.changed") unless rows.size == selections.size
        checked = rows.map { |row| inspect_record(row, lock: true) }
        unless checked.all?(&:ready?) && checked.map { |entry| [entry.history.id, entry.approval] } == selections &&
            checked.map(&:report_key).uniq.size == checked.size && checked.map { |entry| [entry.post.id, entry.reporter.id] }.uniq.size == checked.size
          raise Conflict, I18n.t("historical_reports.changed")
        end
        checked.each { |entry| create_report!(entry, owner) }
        [checked.size, page]
      end
    end
  rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid, ActiveRecord::StaleObjectError
    raise Conflict, I18n.t("historical_reports.changed")
  end

  private

  def verifier = Rails.application.message_verifier(:historical_report_reopening)

  def unavailable(record, status)
    Entry.new(record, status, nil, nil, nil, nil, nil, nil)
  end

  def inspect_record(record, lock: false)
    row = verified_row(record)
    raw = row.fetch("data")
    record_key = BoardMove::ReportReopening.key(row["origin"], row["table"], row["id"])
    report_key = raw["reopened_from"] || record_key
    unless record.reopened_report_key == raw["reopened_from"] && record.reopened_predecessor_key == raw["reopened_predecessor"]
      return unavailable(record, :untrusted)
    end
    return unavailable(record, :already_reopened) if HistoricalReportReopening.exists?(report_key: report_key)
    return unavailable(record, :superseded) if ImportedHistory.exists?(reopened_predecessor_key: record_key)
    return unavailable(record, :ambiguous) if raw["reopened_from"] && conflicting_descendants?(record, report_key)

    expected = original_references(row)
    return unavailable(record, expected) if expected.is_a?(Symbol)
    return unavailable(record, :untrusted) unless row["original"] == expected
    forum_id = mapped(record, row, "forum", ["forum"])
    topic_id = mapped(record, row, "topic", ["topic"])
    post_id = mapped(record, row, "post", ["post"])
    author_id = mapped(record, row, "member", %w[author claimed_author])
    return unavailable(record, :unavailable_target) unless forum_id && topic_id && post_id && author_id

    if lock
      Topic.lock.find(topic_id)
      Post.lock.find(post_id)
    end
    post = Post.visible_to(@owner).includes(topic: :forum).find_by(id: post_id)
    return unavailable(record, :unavailable_target) unless post
    unless post.topic_id == topic_id && post.topic.forum_id == forum_id && post.member_id == author_id && post.revision_number.zero?
      return unavailable(record, :changed_target)
    end
    if row["engine"].start_with?("smf")
      note = single_smf_reporter(record, row)
      return unavailable(record, :ambiguous) unless note
      reporter_id = mapped(note, verified_row(note), "actor", %w[author claimed_author])
    else
      reporter_id = mapped(record, row, "actor", %w[author claimed_author])
    end
    return unavailable(record, :closed) if row["engine"] == "rubyboard" && contradictory_decision?(record, row)
    return unavailable(record, :untrusted) unless reporter_id && reporter_id != author_id
    author = trusted_member(author_id, lock: lock)
    reporter = trusted_member(reporter_id, lock: lock)
    return unavailable(record, :untrusted) unless author && reporter
    return unavailable(record, :independent) if [author.id, reporter.id].include?(@owner.id)
    return unavailable(record, :duplicate) if Report.exists?(post_id: post_id, forum_id: forum_id, reporter_id: reporter_id)
    return unavailable(record, :independent) unless @reviewers.available?(post.topic.forum, reporter_id: reporter_id, author_id: author_id)
    if lock
      access = ForumWrite.check!(@owner, forum_id, :moderate)
      raise ForumWrite::Forbidden unless access.owner?
    end
    approval = Digest::SHA256.hexdigest(JSON.generate([record.id, record_key, report_key, record.payload,
      record.slice(:actor_id, :member_id, :forum_id, :topic_id, :post_id), note&.id, note&.payload,
      post.id, post.revision_number, post.body, post.markup, post.updated_at, post.topic_id, post.topic.title,
      post.topic.forum_id, post.topic.forum.name, author.id, author.name, author.updated_at, reporter.id, reporter.name, reporter.updated_at]))
    Entry.new(record, :ready, post, reporter, author, report_key, record_key, approval)
  rescue BoardMove::Invalid, JSON::ParserError, ActiveRecord::Encryption::Errors::Base, ActiveRecord::RecordNotFound
    unavailable(record, :untrusted)
  end

  def verified_row(record)
    row = BoardMove::HistoryRecord.validate!(JSON.parse(record.payload))
    unless row.values_at("origin", "engine", "table", "kind", "id") ==
        [record.origin, record.engine, record.original_table, record.kind, record.original_id]
      raise BoardMove::Invalid, "Historical record identity changed"
    end
    row
  end

  # Original native IDs are immutable, even when the current top-level link
  # IDs have been mapped through an intermediate PHP forum.
  def original_references(row)
    data = row.fetch("data")
    case [row["engine"], row["table"]]
    when ["phpbb30", "reports"], ["phpbb31", "reports"], ["phpbb32", "reports"], ["phpbb33", "reports"]
      return :closed unless data["report_closed"] == 0
      return :untrusted unless data["pm_id"] == 0 && data["report_id"] == row["id"]
      keys = %w[user_id current_poster_id current_forum_id current_topic_id post_id]
    when ["mybb18", "reportedcontent"]
      return :closed unless data["reportstatus"] == 0
      return :ambiguous unless data["reports"] == 1 && data["reporter_ids"] == data["uid"].to_s
      return :untrusted unless ["post", ""].include?(data["type"]) && data["rid"] == row["id"]
      keys = %w[uid post_uid id3 id2 id]
    when ["smf20", "log_reported"], ["smf21", "log_reported"]
      return :closed unless data["closed"] == 0 && data["ignore_all"] == 0
      return :ambiguous unless data["num_reports"] == 1
      return :untrusted unless data["id_report"] == row["id"]
      keys = %w[id_member id_board id_topic id_msg]
      return references(%w[member forum topic post], data.values_at(*keys))
    when ["rubyboard", "reports"]
      return :closed unless data.key?("resolved_at") && data["resolved_at"].nil?
      # RubyBoard export identifies the topic via its original reference.
      keys = %w[reporter_id author_id forum_id]
      return references(%w[actor member forum topic post], [*data.values_at(*keys), row.dig("original", "topic"), data["post_id"]])
    else
      return :untrusted
    end
    references(%w[actor member forum topic post], data.values_at(*keys))
  end

  def references(labels, values)
    return :untrusted unless values.all? { |id| BoardMove::HistoryRecord.id?(id) }
    labels.zip(values).to_h
  end

  def mapped(record, row, role, kinds)
    source_id, local_id = row[role], record["#{role}_id"]
    return unless BoardMove::HistoryRecord.id?(source_id) && local_id
    refs = ImportReference.where(source: @source, kind: kinds, original_id: source_id).pluck(:local_id)
    local_id if refs == [local_id]
  end

  def trusted_member(id, lock:)
    member = (lock ? Member.lock : Member.all).find_by(id: id)
    identity = ArchiveIdentity.find_by(member_id: id)
    return unless member && identity && identity.status != "guest" && !member.closed?
    refs = ImportReference.where(source: @source, kind: %w[author claimed_author], local_id: id).pluck(:kind)
    return unless refs.one?
    return member if refs == ["claimed_author"] && identity.claimed_at?
    member if refs == ["author"] && !identity.claimed_at? && member.suspended? && member.password_digest.blank?
  end

  def related(record, table, kind)
    records = ImportedHistory.available.where(source: @source, origin: record.origin, original_table: table, kind: kind,
      post_id: [record.post_id, nil]).limit(NOTE_LIMIT + 1).to_a
    return if records.size > NOTE_LIMIT
    records
  end

  def single_smf_reporter(record, row)
    notes = related(record, "log_reported_comments", "report_note")
    return unless notes
    matching = notes.select { |note| verified_row(note).dig("data", "id_report") == row["id"] }
    return unless matching.one?
    note = matching.first
    value = verified_row(note)
    fields = value.fetch("data")
    expected = row["original"].merge("actor" => fields["id_member"])
    note if value["original"] == expected && fields["id_comment"] == value["id"] && note.post_id == record.post_id &&
      value.slice("member", "forum", "topic", "post") == row.slice("member", "forum", "topic", "post")
  end

  def contradictory_decision?(record, row)
    decisions = related(record, "report_resolutions", "decision")
    !decisions || decisions.any? { |decision| verified_row(decision).dig("data", "report_id") == row["id"] }
  end

  def conflicting_descendants?(record, key)
    peers = ImportedHistory.where(reopened_report_key: key).limit(NOTE_LIMIT + 1)
      .pluck(:id, :origin, :original_table, :original_id, :reopened_predecessor_key)
    return true if peers.size > NOTE_LIMIT
    parents = peers.map(&:last).to_set
    leaves = peers.reject { |_, origin, table, id, _| parents.include?(BoardMove::ReportReopening.key(origin, table, id)) }
    leaves.map(&:first) != [record.id]
  end

  def create_report!(entry, owner)
    report = Report.create!(post_id: entry.post.id, forum_id: entry.post.topic.forum_id, author: entry.author,
      reporter: entry.reporter, category: "other", reason_label: LABEL)
    report.create_evidence!(body: entry.post.body, title: entry.post.topic.title, revision: entry.post.revision_number,
      expires_at: ReportEvidence::RETENTION.from_now)
    report.events.create!(actor: owner, kind: "reopened")
    HistoricalReportReopening.create!(report: report, imported_history: entry.history, reopened_by: owner,
      report_key: entry.report_key, record_key: entry.record_key)
  end
end
