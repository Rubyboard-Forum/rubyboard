class Admin::SlowModesController < Admin::BaseController
  before_action :load_forum

  def edit
  end

  def update
    @forum.with_lock do
      owner = Member.uncached { Member.lock.find(current_member.id) }
      return forbidden unless owner.staff? && owner.login_allowed?

      if params[:previous] != @forum.slow_mode_seconds.to_s
        flash.now[:alert] = "Slow mode changed. Review the current interval."
        return render :edit, status: :conflict
      end

      seconds = params[:slow_mode_seconds]
      unless seconds.to_s.match?(/\A[0-9]{1,5}\z/) && Forum::SLOW_MODE_RANGE.cover?(seconds.to_i)
        flash.now[:alert] = "Enter a whole number between 0 and 86400 seconds."
        return render :edit, status: :unprocessable_content
      end
      @forum.update!(slow_mode_seconds: seconds.to_i)
    end
    redirect_to edit_admin_slow_mode_path(@forum), status: :see_other, notice: "Slow mode saved."
  end

  private

  def load_forum
    @forum = Forum.find(params[:id])
  end
end
