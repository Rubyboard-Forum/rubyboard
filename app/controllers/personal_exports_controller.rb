class PersonalExportsController < ApplicationController
  before_action :require_member
  rate_limit to: 5, within: 10.minutes, only: :create, by: -> { current_member.id }, with: :slow_down

  def show
  end

  def create
    unless current_member.matches_password?(request.request_parameters["current_password"].to_s)
      return show_help(:check_password, :unprocessable_content)
    end

    file = PersonalArchive.new(current_member).build(login: current_login, previous_text: previous_text?)
    send_file_headers!(filename: "rubyboard-#{current_member.id}-#{Date.current}.zip",
      type: "application/zip", disposition: "attachment")
    response.headers["Content-Length"] = file.size.to_s
    response.headers["Cache-Control"] = "private, no-store"
    self.response_body = PrivateDownload.new(file)
  rescue PersonalArchive::SignedOut
    forbidden
  rescue ActiveRecord::Encryption::Errors::Decryption
    render plain: t("personal_archive.unreadable"),
      status: :service_unavailable
  end

  private

  def previous_text?
    request.request_parameters["previous_text"] == "1"
  end

  def slow_down
    response.headers["Retry-After"] = 10.minutes.to_i.to_s
    show_help(:try_later, :too_many_requests)
  end

  def show_help(message, status)
    @show_recovery_help = true
    @previous_text = previous_text?
    flash.now[:alert] = t(message, scope: :personal_archive)
    render :show, status: status
  end
end
