class ProfilesController < ApplicationController
  before_action :require_member
  before_action :previous_preferences

  def edit
    @member = current_member
    @profile_details = ProfileDetails.new(@member)
  end

  def update
    @member = Member.find(current_member.id)
    saved = @member.with_lock do
      raise ForumWrite::Forbidden unless @member.login_allowed? && @member.sessions.active.exists?(current_login.id)
      @member.assign_attributes(profile_attributes)
      details = request.request_parameters["profile_details"]
      @profile_details = ProfileDetails.new(@member, lock: details.present?)
      next false if details && !@profile_details.prepare(details)
      if !@member.staff? && @member.name_changed? && !@member.name_was.casecmp?(@member.name.to_s)
        SpamProtection.check_name!(@member.name)
      end
      if @member.signature_changed?
        SpamProtection.check_edit!(@member, @member.signature_was, @member.signature)
      end
      next false unless @member.save
      @profile_details.save! if details

      if (selection = request.request_parameters["discard_earlier_visibility"])
        EarlierVisibility.discard!(@member, selection)
      end
      if @member.saved_change_to_signature? || request.request_parameters["discard_archived_signature"] == "1"
        identity = ArchiveIdentity.find_by(member: @member)
        identity.update!(signature: nil, signature_hidden: false) if identity&.signature
      end
      true
    end
    if saved
      remember_guest_language(@member.locale)
      redirect_to member_path(@member), notice: I18n.t("ui.profile_updated", locale: @member.locale), status: :see_other
    else
      render :edit, status: :unprocessable_content
    end
  rescue SpamProtection::Blocked => error
    name_blocked = error.signal == "reserved_name"
    SpamActivity.record!(name_blocked ? "profile_name" : "profile", error.signal)
    @member.errors.add(name_blocked ? :name : :signature, error.message)
    render :edit, status: :unprocessable_content
  rescue ActiveRecord::RecordNotUnique
    @member.errors.add(:name, :taken)
    render :edit, status: :unprocessable_content
  end

  private

  # Browsers submit textarea line breaks as CRLF. An unchanged preview must
  # keep the original bytes, including any private text beyond the preview.
  def profile_attributes
    attributes = params.expect(member: [:name, :avatar, :signature, :time_zone, :theme, :locale, :show_online,
      :receive_private_messages, *ReadingPreferences::MEDIA_FIELDS])
    ReadingPreferences::MEDIA_FIELDS.each do |field|
      next unless attributes.key?(field)
      raise ActionController::BadRequest unless ["0", "1", false, true].include?(attributes[field])
    end
    if attributes[:signature].is_a?(String)
      text = attributes[:signature].gsub(/\r\n?/, "\n")
      if text == @member.signature.to_s.gsub(/\r\n?/, "\n")
        attributes.delete(:signature)
      else
        attributes[:signature] = text
      end
    end
    attributes
  end

  def previous_preferences
    @earlier_visibility = EarlierVisibility.for_member(current_member)
    identity = ArchiveIdentity.find_by(member: current_member)
    @has_archived_signature = !!identity&.archived_signature_for(current_member)
  end
end
