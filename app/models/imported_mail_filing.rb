class ImportedMailFiling < ApplicationRecord
  belongs_to :imported_message
  belongs_to :imported_mail_folder

  # A label is a filter, never proof that someone still owns a copy.
  def self.retained_by(member)
    return none unless member&.login_allowed?
    personal = where(imported_mail_folder_id: ImportedMailFolder.where(member: member).select(:id))
    sent = ImportedMessage.mailbox(member, folder: "sent").select(:id)
    incoming = ImportedMessage.mailbox(member, folder: "received").select(:id)
    personal.where(sent: true, imported_message_id: sent).or(personal.where(sent: false, imported_message_id: incoming))
  end
end
