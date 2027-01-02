class ProfileDetails
  attr_reader :fields, :revision

  def initialize(member, lock: false)
    @member = member
    @fields = ProfileField.table_exists? ? ProfileField.order(:id).lock(lock).to_a : []
    @values = @fields.empty? ? {} : ProfileValue.where(member: member).index_by(&:profile_field_id)
    @revision = fingerprint
  end

  def answer_for(field)
    @values[field.id] ||= ProfileValue.new(profile_field: field, member: @member)
  end

  # A second tab or an administrator can change the audience while the
  # member is writing. Never apply an answer to a revised question.
  def prepare(data)
    unless data.is_a?(Hash) && data["revision"] == revision && data["answers"].is_a?(Hash) &&
        data["answers"].keys.sort == fields.map { |field| field.id.to_s }.sort
      @member.errors.add(:base, I18n.t("club_fields.changed"))
      return false
    end

    fields.each do |field|
      values = data["answers"].fetch(field.id.to_s)
      unless values.is_a?(Hash) && values["body"].is_a?(String) && values["audience"].is_a?(String)
        raise ActionController::BadRequest
      end

      answer = answer_for(field)
      answer.profile_field = field
      answer.assign_attributes(body: values["body"], audience: values["audience"])
      answer.in_posts = field.in_posts? && answer.audience != "private" && values["in_posts"] == "1"
      next if answer.body.blank?

      if answer.valid?
        SpamProtection.check_edit!(@member, answer.body_was, answer.body) if answer.body_changed?
      else
        @member.errors.add(:base, I18n.t("club_fields.invalid", name: field.name, max: ProfileValue::MAX_LENGTH))
      end
    rescue SpamProtection::Blocked => error
      SpamActivity.record!("profile_answer", error.signal)
      @member.errors.add(:base, "#{field.name} · #{error.message}")
    end
    @member.errors.empty?
  end

  def save!
    @values.each_value do |answer|
      if answer.body.blank?
        answer.destroy! if answer.persisted?
      elsif answer.changed?
        answer.save!
      end
    end
  end

  private

  def fingerprint
    rows = fields.map do |field|
      previous = @values[field.id]
      [field.id, field.lock_version, previous&.id, previous&.updated_at&.iso8601(6)]
    end
    Digest::SHA256.hexdigest([@member.id, rows].to_json)
  end
end
