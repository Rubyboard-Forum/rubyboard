class Draft < ApplicationRecord
  validates :markup, inclusion: { in: PostMarkup::FORMATS.keys }
  belongs_to :member
  belongs_to :destination, polymorphic: true
  encrypts :body, :subject, :poll_question, :poll_options, :poll_days
  serialize :smf_presentation, coder: JSON
  encrypts :smf_presentation
  attr_readonly :smf_presentation
  validate :valid_smf_presentation
  validates :poll_question, length: { maximum: 160 }
  validates :poll_options, length: { maximum: 1200 }
  validates :poll_days, length: { maximum: 2 }
  has_many :draft_files, dependent: :delete_all
  has_many :draft_photos, dependent: :delete_all
  serialize :reply_context, coder: JSON
  encrypts :reply_context
  validates :subject, length: { maximum: 120 }, unless: :imported?
  validates :body, length: { maximum: 10_000 }, unless: :imported?
  scope :working, -> { where(imported: false) }
  scope :originals, -> { where(imported: true) }
  scope :available, ->(at = Time.current) { where("expires_at IS NULL OR expires_at > ?", at) }
  validates :destination_type, inclusion: { in: %w[Forum Topic] }

  # Even the label may contain a private topic title or forum name.
  def self.visible_to(member, at: Time.current)
    return none unless member&.login_allowed?

    mine = available(at).where(member: member)
    mine.where(destination_type: "Forum", destination_id: Forum.visible_to(member).select(:id))
      .or(mine.where(destination_type: "Topic", destination_id: Topic.visible_to(member).select(:id)))
  end

  def stale_photos?(now = Time.current)
    !imported? && updated_at <= now - DraftPhoto::RETENTION && draft_photos.exists?
  end

  def body_without_photos
    missing = draft_photos.ids.index_with(nil)
    DraftPhoto.rewrite(body, markup, missing)
  end

  def expire_photos!(now)
    return unless stale_photos?(now)
    # Keep the text, poll and reply target even if the files age out.
    context = (reply_context || {}).merge("photos_expired" => true)
    update!(body: body_without_photos, reply_context: context, version: SecureRandom.hex(16))
    draft_photos.delete_all
  end

  def fits_editor?
    subject.length <= 120 && body.length <= 10_000 && (body.present? || subject.present? || poll_question.present?)
  end

  # Never replace newer local writing or transfer the original file to a
  # public post. The normal composition controls handle subsequent edits.
  def copy_for_editing!(writer, expected_version)
    with_lock do
      raise Composition::Conflict unless imported? && version == expected_version && fits_editor?
      raise ActiveRecord::RecordNotFound unless self.class.visible_to(writer).exists?(id)
      reply = destination_type == "Topic"
      ForumWrite.check!(writer, reply ? destination.forum_id : destination.id, reply ? :reply : :create_topic)
      raise Composition::Conflict if reply && destination.locked?
      raise Composition::Conflict if self.class.working.where(member: writer, destination: destination).exists?
      self.class.create!(member: writer, destination: destination, version: SecureRandom.hex(16),
        submission_key: SecureRandom.uuid, body: body, subject: subject, markup: markup,
        poll_question: poll_question, poll_options: poll_options, poll_days: poll_days)
    end
  end

  def label
    return subject if subject.present? && (imported? || destination_type == "Forum")
    return I18n.t("post_drafts.reply", title: destination.title) if destination_type == "Topic"
    I18n.t("post_drafts.topic", name: destination.name)
  end

  private

  def valid_smf_presentation
    return if smf_presentation.nil?
    unless imported? && BoardMove::PostDraft.valid_smf_presentation?(smf_presentation)
      errors.add(:smf_presentation, :invalid)
    end
  end
end
