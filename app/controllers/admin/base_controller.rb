class Admin::BaseController < ApplicationController
  before_action :require_staff

  private

  def member_by_name
    name = params[:member_name].to_s.strip
    return unless name.length.between?(2, 24)
    member = Member.directory.find_by("LOWER(name) = ?", name.downcase)
    member if member&.login_allowed?
  end

  def member_suggestions
    Member.directory.unsuspended.where.not(password_digest: nil).order(:name).limit(100).pluck(:name)
  end
end
