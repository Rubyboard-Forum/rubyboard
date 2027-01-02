class Admin::TransfersController < Admin::BaseController
  MAX_BYTES = 5.megabytes
  MAX_RECORDS = 2_000
  rate_limit to: 8, within: 10.minutes, only: [:create, :download], by: -> { current_member.id }, with: :slow_down
  rescue_from BoardTransfer::Invalid, with: :invalid

  def show
    @forums = Forum.visible_to(nil).order(:id)
    # Use the same guest scope, hidden posts and empty topic rules as Export.
    posts = Post.where(topic_id: Topic.where(forum_id: @forums.select(:id)).select(:id))
    @public_counts = { forum: @forums.size, topic: posts.distinct.count(:topic_id), post: posts.count }
    imported = ImportReference.where(kind: "forum")
    @sources = imported.distinct.order(:source).pluck(:source)
    @imports = imported.order(id: :desc).limit(50)
    @destinations = Forum.where(id: @imports.map(&:local_id)).index_by(&:id)
  end

  def guide
    if params.key?(:engine) || params.key?(:direction) || params.key?(:keep) || params.key?(:restore) || request.format.text?
      @guide = BoardMove::Guide.new(engine: params[:engine], direction: params[:direction], keep: params.fetch(:keep, []),
        restore: request.query_parameters.fetch("restore", {}))
      response.headers["Cache-Control"] = "private, no-store"
    end
    respond_to do |format|
      format.html
      format.text do
        send_data @guide.text, filename: "rubyboard-#{@guide.engine}-#{@guide.direction}.txt",
          type: "text/plain; charset=utf-8", disposition: "attachment"
      end
    end
  rescue BoardTransfer::Invalid
    head :not_found
  end

  def fields
    @reference = BoardMove::FieldGuide.new(profile: params.fetch(:profile, "phpbb33"),
      handling: params.fetch(:handling, BoardMove::FieldGuide::DEFAULT_HANDLING), query: params.fetch(:q, ""))
    response.headers["Cache-Control"] = "private, no-store"
    respond_to do |format|
      format.html do
        set_pagination(@reference.size, per_page: 25)
        @fields = @reference.results.slice(@offset, 25)
      end
      format.json do
        send_data @reference.original, filename: "rubyboard-#{@reference.profile}-fields.json",
          type: "application/json; charset=utf-8", disposition: "attachment"
      end
    end
  rescue BoardMove::Invalid
    head :not_found
  end

  def download
    file = Tempfile.create("rubyboard-discussions", binmode: true)
    File.unlink(file.path)
    BoardTransfer::Export.write(file)
    file.rewind
    send_file_headers!(filename: "rubyboard-discussions.jsonl", type: "application/octet-stream", disposition: "attachment")
    response.headers["Content-Length"] = file.size.to_s
    self.response_body = PrivateDownload.new(file)
  rescue StandardError
    file&.close
    raise
  end

  def create
    fields = request.request_parameters
    @source = fields["source"].to_s
    upload = fields["package"]
    unless upload.is_a?(ActionDispatch::Http::UploadedFile) && upload.size.between?(1, MAX_BYTES)
      raise BoardTransfer::Invalid, t("discussion_move.choose_file")
    end

    job = BoardTransfer::Import.new(upload.tempfile.path, source: @source)
    if fields["confirm"] == "yes"
      job.run(apply: approved_digest!(fields["current_password"]), max_records: MAX_RECORDS)
      redirect_to admin_transfer_path, status: :see_other, notice: t("discussion_move.imported")
    else
      @preview = DiscussionPreview.new
      @counts = job.run(max_records: MAX_RECORDS) { |row| @preview.record(row) }
      @engine = job.reader.engine
      @aliases = job.renamed
      @holds = job.holds
      @filename = upload.original_filename.to_s.truncate(120)
      session[:reviewed_import] = [current_login.id, @source, job.reader.digest, Time.current.to_i]
      show_import
    end
  end

  private

  def approved_digest!(password)
    login, source, digest, at = session.delete(:reviewed_import)
    unless login == current_login.id && source == @source && digest.present? && at.to_i > 15.minutes.ago.to_i
      raise BoardTransfer::Invalid, t("discussion_move.expired")
    end
    unless password.is_a?(String) && current_member.matches_password?(password)
      raise BoardTransfer::Invalid, t("discussion_move.bad_password")
    end
    digest
  end

  def slow_down
    response.set_header("Retry-After", "600")
    @source = request.request_parameters["source"].to_s if action_name == "create"
    @import_error = t("discussion_move.limited")
    show_import(status: :too_many_requests)
  end

  def invalid(error)
    @import_error = error.message
    @counts = nil
    show_import(status: :unprocessable_content)
  end

  def show_import(status: :ok)
    if request.xhr?
      render partial: "import", status: status
    else
      show
      render :show, status: status
    end
  end
end
