class NotificationMailController < ApplicationController
  before_action :require_member, except: %i[unsubscribe stop]
  before_action :require_verified_address, except: %i[unsubscribe stop]

  def show
    @preference = AlertMail.for(current_member)
  end

  def update
    if AlertMail.configure(current_member, params.expect(:frequency))
      redirect_to alerts_path, notice: "Email settings saved.", status: :see_other
    else
      @preference = AlertMail.for(current_member)
      flash.now[:alert] = "Could not save your email settings."
      render :show, status: :unprocessable_content
    end
  end

  def unsubscribe
    @token = params.expect(:token)
    raise ActiveRecord::RecordNotFound unless AlertMail.find_by_token_for(:unsubscribe, @token)
  end

  def stop
    raise ActiveRecord::RecordNotFound unless AlertMail.unsubscribe(params.expect(:token))
    redirect_to root_path, notice: "Alert emails switched off. Your board alerts are unchanged.", status: :see_other
  end

  # Development's mailbox only exists inside the web process.
  if Rails.env.development?
    def deliver
      results = AlertDispatch.run(AlertMail.where(member: current_member))
      notice = results[:sent].positive? ? "Alert email delivered locally." : "No alert email due."
      redirect_to local_mail_path, notice: notice, status: :see_other
    end
  end

  private

  def require_verified_address
    forbidden unless AlertMail.eligible?(current_member)
  end
end
