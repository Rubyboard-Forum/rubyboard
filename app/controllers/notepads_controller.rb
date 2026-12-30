class NotepadsController < ApplicationController
  before_action :require_member
  before_action :private_response

  def edit
    @pad = notepad
    @body = @pad.body
  end

  def update
    submitted = request.request_parameters["body"]
    raise ActionController::BadRequest unless submitted.is_a?(String)

    current_member.with_lock do
      raise ForumWrite::Forbidden unless current_member.login_allowed? && current_member.sessions.active.exists?(current_login.id)
      @pad = notepad
      @body = submitted.gsub(/\r\n?/, "\n")
      if request.request_parameters["revision"] != @pad.revision
        @conflict = true
        next render :edit, status: :conflict
      end
      if @body.empty?
        @pad.destroy! if @pad.persisted?
      elsif !BoardMove::MemberNotes.valid_text?(@body)
        @invalid = true
        next render :edit, status: :unprocessable_content
      elsif @body != @pad.body.to_s.gsub(/\r\n?/, "\n")
        @pad.update!(body: @body)
      end
      redirect_to edit_notepad_path, status: :see_other, notice: t(@body.empty? ? "notepad.cleared" : "notepad.saved")
    end
  end

  private

  def private_response
    response.headers["Cache-Control"] = "private, no-store"
  end

  def notepad
    MemberNote.pad_for(current_member).first || MemberNote.blank_pad(current_member)
  end
end
