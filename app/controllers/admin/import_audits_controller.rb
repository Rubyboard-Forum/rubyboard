class Admin::ImportAuditsController < Admin::BaseController
  def show
    @source = params[:id]
    refs = ImportReference.where(source: @source)
    raise ActiveRecord::RecordNotFound unless refs.exists?(kind: "forum")

    @totals = refs.group(:kind).count
    history = ImportedHistory.reviewable.where(source: @source)
    @history_count = history.count
    @has_historical_reports = history.exists?(kind: "report")
    @access_snapshot_counts = ImportedHistory.access_snapshot_counts(@source)
    @case_counts = ImportedHistory.available.where(source: @source, kind: BoardMove::CaseReview::KINDS).group(:kind).count
    @staff_history_counts = ImportedHistory.staff_history_counts(@source)
    @receipt = MoveReceipt.find_by(source: @source)
    if @receipt && BoardMove::FieldGuide::PROFILES.key?(@receipt.engine)
      @field_guide = BoardMove::FieldGuide.new(profile: @receipt.engine)
    end
    @earlier_links = %w[forum topic post].flat_map do |kind|
      LegacyAlias.where(batch: @source, kind: kind).order(:id).limit(2).to_a
    end
    @has_smileys = ImportedSmileyRecord.exists?(source: @source)
    @has_artwork = ForumArtwork.exists?(source: @source)
    @has_activity = ImportedActivityRecord.exists?(source: @source)
    @has_calendar = ImportedCalendarRecord.exists?(source: @source)
    @has_help = ImportedHelpRecord.exists?(source: @source)
    @has_notices = ImportedNoticeRecord.notices.exists?(source: @source)
    @has_reasons = ImportedReasonRecord.definitions.exists?(source: @source)
    @has_ranks = ImportedRank.exists?(source: @source)
    @has_rules = ForumRule.exists?(source: @source)
    @has_site_settings = ImportedSiteSetting.exists?(source: @source)
    @forums = Forum.where(id: refs.where(kind: "forum").select(:local_id)).in_board_order
    @guest = ForumAccess.new(nil)
    @guest_readable = @forums.count { |forum| @guest.allowed?(forum, :read) }
    @guest_listed = @forums.count { |forum| @guest.allowed?(forum, :view) } - @guest_readable
    if @receipt
      @summary = BoardMove::Summary.imported(@receipt.outcomes)
      @backup = BoardMove::Summary.backup(@receipt.review) if @receipt.table_counts.present?
      if BoardMove::Guide::PROFILES.key?(@receipt.engine)
        @guest_changes = ImportedAccessComparison.guest_changes(@source)
      end
    end
    @evidence = ImportedAccessRecord.where(source: @source)
    @counts = @evidence.group(:kind).count
    @kind = params[:kind].to_s
    @evidence = @evidence.where(kind: @kind) if BoardMove::AccessRecord::KINDS.include?(@kind)
    set_pagination(@evidence.count, per_page: 30)
    @evidence = @evidence.order(:position).offset(@offset).limit(30)
    @groups = Group.where(id: @evidence.map(&:local_group_id)).index_by(&:id)
    @members = Member.where(id: @evidence.map(&:local_member_id)).index_by(&:id)
  end
end
