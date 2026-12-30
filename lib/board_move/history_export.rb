module BoardMove
  # Only archival fields are listed here. Never copy a submission key,
  # password, sign-in record or review capability. Message complaints have
  # their own explicit selection, reviewer conflicts and fixed expiry.
  class HistoryExport
    def initialize(package) = @package = package

    def write
      @removed_files = RemovedPostFiles.new(@package)
      MemberNote.export(@package)
      MessageCases.export(@package)
      return omitted_counts unless ENV.key?("HISTORY_KEY_FILE")
      # Preserve insertion order across batches, including multipart files.
      archived.find_each(batch_size: 8, order: :asc) do |record|
        @package.add_history(record.transfer, preserved: true)
      end
      versions
      moderation
      reports
    end

    private

    def archived = ImportedHistory.available(Time.at(@package.history_cutoff).utc)

    def omitted_counts
      archived.group(:kind).count.each { |kind, count| @package.omit_history(kind, count) }
      { "revision" => PostRevision, "edit" => HistoricalPostEdit.where(post_id: Post.removed.select(:id)),
        "removed" => Post.removed, "moderation" => ModerationEvent,
        "warning" => Sanction, "pending" => PostReview.pending, "review" => PostReview.where.not(decision: nil),
        "report" => Report, "report_note" => ReportEvent, "evidence" => ReportEvidence.available,
        "decision" => ReportResolution, "appeal" => ReportAppeal, ReportReopening::TOMBSTONE => HistoricalReportReopening.where(report_id: nil) }.each do |kind, scope|
        @package.omit_history(kind, scope.count)
      end
    end

    def versions
      PostRevision.where(post_id: Post.select(:id)).preload(post: :topic).find_each(batch_size: 50) do |revision|
        post = revision.post
        add("revision", revision, %i[body markup editor_id post_id], actor: revision.editor_id, member: post.member_id,
          forum: post.topic.forum_id, topic: post.topic_id, post: post.id)
      end
      Post.removed.preload(:topic).find_each(batch_size: 50) do |post|
        parent = add("removed", post, %i[member_id topic_id body markup revision_number removed_at removal_event_id last_edited_at],
          member: post.member_id, topic: post.topic_id, forum: post.topic.forum_id)
        @removed_files.write(post, parent)
      end
      HistoricalPostEdit.where(post_id: Post.removed.select(:id)).find_each do |edit|
        add("edit", edit, %i[post_id editor_id edited_at edit_count reason], time: edit.edited_at, actor: edit.editor_id)
      end
      PostRevision.where(post_id: Post.removed.select(:id)).find_each(batch_size: 50) do |revision|
        add("revision", revision, %i[body markup editor_id post_id], actor: revision.editor_id)
      end
    end

    def moderation
      ModerationEvent.find_each do |event|
        key = event.target_type == "Topic" ? :topic : :post
        add("moderation", event, %i[actor_id forum_id related_forum_id action target_type target_id reason],
          actor: event.actor_id, forum: event.forum_id, key => event.target_id)
      end
      Sanction.find_each do |event|
        add("warning", event, %i[actor_id member_id kind reason expires_at], actor: event.actor_id, member: event.member_id)
      end
      PostReview.find_each(batch_size: 50) do |review|
        fields = %i[member_id reviewer_id forum_id topic_id post_id decision reason updated_at spam_signal]
        fields << :payload unless review.decision
        add(review.decision ? "review" : "pending", review, fields,
          actor: review.reviewer_id, member: review.member_id, forum: review.forum_id,
          topic: review.topic_id, post: review.post_id)
      end
    end

    def reports
      HistoricalReportReopening.where(report_id: nil).find_each do |reopening|
        add(ReportReopening::TOMBSTONE, reopening, [],
          data_extra: { "reopened_from" => reopening.report_key, "reopened_predecessor" => reopening.record_key })
      end
      Report.preload(:historical_reopening).find_in_batches(batch_size: 50) do |batch|
        originals = batch.index_by(&:id)
        batch.each do |report|
          fields = %i[post_id forum_id reporter_id author_id assignee_id category details resolved_at warning_read_at]
          fields += %i[reason_label reason_requires_details] if report.reason_label.present?
          reopening = report.historical_reopening
          provenance = reopening ? { "reopened_from" => reopening.report_key, "reopened_predecessor" => reopening.record_key } : {}
          add("report", report, fields, data_extra: provenance, **report_links(report), actor: report.reporter_id)
        end
        ReportEvent.where(report_id: originals.keys).find_each do |event|
          add("report_note", event, %i[report_id actor_id kind staff_note],
            **report_links(originals.fetch(event.report_id)), actor: event.actor_id)
        end
        ReportEvidence.available.where(report_id: originals.keys).find_each(batch_size: 25) do |evidence|
          add("evidence", evidence, %i[report_id title body revision], **report_links(originals.fetch(evidence.report_id)),
            expires: evidence.expires_at.to_i)
        end
        ReportResolution.where(report_id: originals.keys).find_each do |decision|
          add("decision", decision, %i[report_id resolver_id disposition reason],
            **report_links(originals.fetch(decision.report_id)), actor: decision.resolver_id)
        end
        ReportAppeal.where(report_id: originals.keys).find_each do |appeal|
          add("appeal", appeal, %i[report_id statement reviewer_id outcome review_reason reviewed_at],
            **report_links(originals.fetch(appeal.report_id)), actor: appeal.reviewer_id)
        end
      end
    end

    def report_links(report)
      { forum: report.forum_id, member: report.author_id, post: report.post_id }
    end

    def add(kind, record, fields, time: record.created_at, data_extra: {}, **links)
      data = record.slice(*fields).transform_values do |value|
        value.respond_to?(:utc) ? value.utc.iso8601(6) : value
      end
      row = { "kind" => kind, "table" => record.class.table_name, "id" => record.id,
        "time" => time.to_i, "data" => data.merge(data_extra) }
      @package.add_history(row.merge(links.compact.stringify_keys))
    end
  end
end
