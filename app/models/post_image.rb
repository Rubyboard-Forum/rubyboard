class PostImage < ApplicationRecord
  class Invalid < StandardError; end
  class StaleDescription < StandardError; end

  PER_POST = 4
  MEMBER_QUOTA = 20.megabytes
  ALT_LIMIT = 250

  belongs_to :post
  serialize :source_file, coder: JSON
  encrypts :source_file
  attr_readonly :source_file
  belongs_to :member
  validates :alt_text, presence: true, length: { maximum: ALT_LIMIT },
    format: { without: /[[:cntrl:]\u2028\u2029]/, message: "must be a single line" }

  scope :descriptions, -> { select(:id, :post_id, :member_id, :alt_text, :created_at, :updated_at, :download_count) }

  def description_version = updated_at.utc.iso8601(6)

  # The topic controller supplies one page of visible posts. Never fetch
  # image bytes when rendering a page, including its upload controls.
  def self.for_page(posts)
    descriptions.where(post_id: posts.map(&:id)).order(:id).group_by(&:post_id)
  end

  def self.bytes_for(author)
    where(member_id: author.id).sum("length(jpeg)") + DraftPhoto.for_member(author).sum(:byte_size)
  end

  def self.check_quota!(member, bytes, thumbnail_size: 0)
    if bytes_for(member) + bytes > MEMBER_QUOTA
      raise Invalid, "This photo would exceed your 20 MB allowance. Try a smaller picture or remove another photo."
    end
    MediaBudget.check!(bytes + thumbnail_size)
  end

  # Both upload paths run the decoder before acquiring a write lock.
  def self.prepare!(author, upload, description, draft: false)
    raise Invalid, "Choose a JPEG or PNG file." unless upload.is_a?(ActionDispatch::Http::UploadedFile)
    image = new(member: author, alt_text: description.to_s.strip)
    unless draft && image.alt_text.blank?
      image.validate
      raise Invalid, image.errors.full_messages_for(:alt_text).to_sentence if image.errors[:alt_text].any?
    end
    image.jpeg = BoardImage.process!(upload)
    image
  end

  def self.attach!(post, author, upload, description)
    prepare!(author, upload, description).attach_to!(post)
  end

  def attach_to!(entry)
    self.post = entry
    self.class.with_edit_lock(entry, member) do |actor|
      SpamProtection.check_edit!(actor, "", alt_text, forum_post: true)
      raise Invalid, "A post can hold up to four photos." if self.class.where(post_id: entry.id).count >= PER_POST
      self.class.check_quota!(member, jpeg.bytesize)
      save!
    end
  end

  def self.describe!(post, author, image_id, description, version:)
    with_edit_lock(post, author) do |actor|
      image = descriptions.where(post: post, member: actor).find(image_id)
      raise StaleDescription unless version == image.description_version

      previous = image.alt_text
      image.alt_text = description.is_a?(String) ? description.strip : ""
      raise Invalid, I18n.t("photos.invalid") unless image.valid?

      SpamProtection.check_edit!(actor, previous, image.alt_text, forum_post: true)
      image.save!
    end
  end

  def self.remove!(post, author, image_id, version: nil)
    with_edit_lock(post, author) do |actor|
      image = descriptions.where(post: post, member: actor).find(image_id)
      raise StaleDescription if version && version != image.description_version

      image.delete
      post.remove_photo_placement!(image, actor)
    end
  end

  # Follow the same topic/post lock order as PostEditing. The member lock
  # also serializes quota checks for concurrent uploads on different topics.
  def self.with_edit_lock(post, author)
    topic = post.topic
    uncached do
      topic.with_lock do
        post.lock!
        raise ActiveRecord::RecordNotFound if post.removed? || post.topic_id != topic.id
        post.topic = topic
        actor = Member.lock.find(author.id)
        ForumWrite.check!(actor, topic.forum_id, :edit)
        raise ForumWrite::Forbidden unless post.editable_by?(actor)
        PostingPolicy.check_open!
        yield actor
        post.touch # Invalidate any outstanding moderation confirmation.
      end
    end
  end

end
