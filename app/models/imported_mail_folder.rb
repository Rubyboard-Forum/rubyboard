class ImportedMailFolder < ApplicationRecord
  belongs_to :member
  has_many :filings, class_name: "ImportedMailFiling"
  encrypts :name

  def self.visible_to(member)
    return none unless member&.login_allowed?
    own = where(member: member)
    own.where(declared: true).or(own.where(id: ImportedMailFiling.retained_by(member).select(:imported_mail_folder_id)))
  end

  def letters_for(member, folder:)
    return ImportedMessage.none unless member_id == member&.id && member.login_allowed?
    copies = ImportedMailFiling.retained_by(member).where(imported_mail_folder_id: id)
    copies = copies.where(sent: folder == "sent") unless folder == "all"
    ImportedMessage.mailbox(member, folder: folder).where(id: copies.select(:imported_message_id))
  end

  def self.prune_empty!
    where(declared: false).where.not(id: ImportedMailFiling.select(:imported_mail_folder_id)).in_batches.delete_all
  end
end
