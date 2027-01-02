class SavedSearch < ApplicationRecord
  LIMIT = 20
  NAME_LIMIT = 48

  belongs_to :member
  belongs_to :forum, optional: true
  encrypts :name, :criteria
  validates :name, presence: true, length: { maximum: NAME_LIMIT },
    format: { without: /[[:cntrl:]\u2028\u2029]/, message: "must be a single line" }

  def self.available_to(member)
    return none unless member&.login_allowed?
    mine = where(member: member)
    mine.where(forum_id: nil).or(mine.where(forum_id: Forum.visible_to(member).select(:id)))
  end

  def self.store!(member, name, search)
    member.with_lock do
      raise ForumWrite::Forbidden unless member.login_allowed?
      if search.forum_id.present?
        raise ActiveRecord::RecordNotFound unless search.forum_id.match?(/\A[1-9]\d{0,18}\z/)
        forum = Forum.visible_to(member).find(search.forum_id)
        ForumWrite.check!(member, forum.id, :read)
      end

      entry = new(member: member, forum: forum, name: name.strip,
        criteria: JSON.generate(search.saved_filters.except(:forum_id)))
      entry.validate
      entry.errors.add(:base, "Enter keywords or choose a filter first.") if search.filters.empty?
      entry.errors.add(:base, search.error) if search.error
      raise ActiveRecord::RecordInvalid, entry if entry.errors.any?

      # The member lock serializes the small, encrypted list without a
      # deterministic index on private names or search terms.
      saved = where(member: member).to_a
      previous = saved.find { |item| item.name.casecmp?(entry.name) }
      if previous
        return previous if previous.filters == entry.filters
        entry.errors.add(:name, "is already in use.")
      elsif saved.size >= LIMIT
        entry.errors.add(:base, "You can save up to #{LIMIT} searches. Delete one before adding another.")
      end
      raise ActiveRecord::RecordInvalid, entry if entry.errors.any?
      entry.save!
      entry
    end
  end

  def filters
    data = JSON.parse(criteria, symbolize_names: true)
    # Imported searches can bind their textual author filter to a mapped
    # identity. Only look up publicly attributed handles and never pass the
    # internal ID to the search or expose it in the member's filter list.
    author_id = data.delete(:author_id)
    if author_id.is_a?(Integer) && author_id.positive? && data[:author]
      handle = Member.attributed.where(id: author_id).pick(:name)
      if handle
        data[:author] = handle unless handle.casecmp?(data[:author])
      elsif Member.attributed.where("LOWER(members.name) = ?", data[:author].downcase).exists?
        # The saved name now belongs to another account. A bracketed name
        # cannot match a member handle; leave the stored criterion intact.
        data[:author] = "[#{data[:author]}]"
      end
    end
    data[:forum_id] = forum_id.to_s if forum_id
    data
  end
end
