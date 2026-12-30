# A private imported link to the original message in a thread. Membership
# in one mailbox never grants access to the other letter.
class MailThreadLink < ApplicationRecord
  class Invalid < StandardError; end

  belongs_to :child_private_message, class_name: "PrivateMessage", optional: true
  belongs_to :child_imported_message, class_name: "ImportedMessage", optional: true
  belongs_to :root_private_message, class_name: "PrivateMessage", optional: true
  belongs_to :root_imported_message, class_name: "ImportedMessage", optional: true
  attr_readonly :child_private_message_id, :child_imported_message_id, :root_private_message_id, :root_imported_message_id
  validate :valid_thread

  def self.link!(child, root)
    child_key = message_key(child)
    root_key = message_key(root)
    raise Invalid, "Invalid or conflicting mail thread link" unless child_key && root_key && child_key != root_key

    transaction do
      # Lock both endpoints in a consistent order, including mixed
      # direct/imported links. No changes to the letters or their copies.
      [child_key, root_key].group_by(&:first).sort_by { |model, _| model.name }.each do |model, keys|
        ids = keys.map(&:last)
        raise Invalid, "Invalid or missing mail thread endpoint" unless model.where(id: ids).order(:id).lock.ids.size == ids.size
      end

      child_column = endpoint_column(:child, child_key.first)
      root_column = endpoint_column(:root, root_key.first)
      existing = find_by(child_column => child_key.last)
      if existing
        raise Invalid, "Conflicting mail thread link" unless existing.root_key == root_key
        next existing
      end

      create!(child_column => child_key.last, root_column => root_key.last)
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, ActiveRecord::InvalidForeignKey
    raise Invalid, "Invalid or conflicting mail thread link"
  end

  # At most one link per supplied letter. Fetch both endpoint types in
  # batches, using the same retention cutoff even for a long private export.
  # Root objects carry only identity and navigation fields, not letter text.
  def self.roots_for(messages, member: nil, at: Time.current)
    return {} unless table_exists?

    supplied = messages.filter_map do |message|
      key = message_key(message)
      [key, message] if key
    end.to_h
    return {} if supplied.empty?

    ids = supplied.keys.group_by(&:first).transform_values { |keys| keys.map(&:last) }
    links = where(child_private_message_id: ids.fetch(PrivateMessage, []))
      .or(where(child_imported_message_id: ids.fetch(ImportedMessage, [])))
      .where("NOT EXISTS (SELECT 1 FROM mail_thread_links AS roots WHERE roots.child_private_message_id = mail_thread_links.root_private_message_id)")
      .where("NOT EXISTS (SELECT 1 FROM mail_thread_links AS roots WHERE roots.child_imported_message_id = mail_thread_links.root_imported_message_id)")
      .to_a
    return {} if links.empty?

    endpoints = links.flat_map { |link| [link.child_key, link.root_key] }.compact
    scoped = endpoints.group_by(&:first).each_with_object({}) do |(model, keys), records|
      scope = available_for(model, member, at)
      fields = model == PrivateMessage ? %i[id sender_id recipient_id created_at] : %i[id sender_id created_at]
      scope.where(id: keys.map(&:last).uniq).select(*fields).each do |message|
        records[[model, message.id]] = message
      end
    end
    links.each_with_object({}) do |link, result|
      child = supplied[link.child_key]
      root = scoped[link.root_key]
      result[child] = root if child && scoped[link.child_key] && root && link.child_key != link.root_key
    end
  end

  def child_key = endpoint_key(:child)
  def root_key = endpoint_key(:root)

  def self.message_key(message)
    return unless [PrivateMessage, ImportedMessage].include?(message.class) &&
      message.persisted? && message.id.is_a?(Integer) && message.id.positive?

    [message.class, message.id]
  end
  private_class_method :message_key

  def self.endpoint_column(role, model)
    model == PrivateMessage ? "#{role}_private_message_id" : "#{role}_imported_message_id"
  end

  def self.available_for(model, member, at)
    return model.retained_by(member, at: at) if member

    available = model.available(at)
    if model == PrivateMessage
      available.where(sender_removed_at: nil).or(available.where(recipient_removed_at: nil))
    else
      available.where(sent_copy: true).or(available.where(id: ImportedRecipient.retained.select(:imported_message_id)))
    end
  end
  private_class_method :available_for

  private

  def endpoint_key(role)
    direct = self["#{role}_private_message_id"]
    imported = self["#{role}_imported_message_id"]
    return [PrivateMessage, direct] if direct && imported.nil?
    return [ImportedMessage, imported] if imported && direct.nil?
  end

  def valid_thread
    child, root = child_key, root_key
    if !child || !root || child == root
      errors.add(:base, :invalid)
      return
    end

    # Store canonical roots, not arbitrary reply chains. Prevent both a
    # child being used as a root and a root becoming another child.
    root_as_child = self.class.endpoint_column(:child, root.first)
    child_as_root = self.class.endpoint_column(:root, child.first)
    if self.class.exists?(root_as_child => root.last) || self.class.exists?(child_as_root => child.last)
      errors.add(:base, :invalid)
    end
  end
end
