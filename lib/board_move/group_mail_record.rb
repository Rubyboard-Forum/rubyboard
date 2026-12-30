require_relative "../message_subject"
require_relative "mail_item"

module BoardMove
  # Retain historical addresses without pointing at a live group. Only the
  # original mailbox copies can establish who may read this letter.
  module GroupMailRecord
    def self.build(mail, names:, expires:)
      check_envelope!(mail)
      if mail.key?("imported_until") && mail["imported_until"] != expires
        raise Invalid, "Cannot change the original group mail deadline"
      end
      raise Invalid, "Invalid source group directory" unless names.is_a?(Hash)
      groups = mail.fetch("groups").map do |group|
        name = group.fetch("name") do
          names.fetch(group.fetch("id")) { raise Invalid, "Missing historical group name" }
        end
        check_name!(name)
        { "name" => name.dup.freeze, "blind" => group.fetch("blind"), "retired" => true }.freeze
      end
      validate!(mail.merge("groups" => groups.freeze, "imported_until" => expires))
    end

    def self.validate!(mail)
      check_envelope!(mail)
      mail.fetch("groups").each do |group|
        raise Invalid, "Expected historical group addresses" unless group["retired"] == true
        check_name!(group.fetch("name"))
      end
      deadline = mail["imported_until"]
      unless deadline.is_a?(Integer) && deadline.between?(mail.fetch("time") + 1, 4_294_967_295)
        raise Invalid, "Invalid group mail deadline"
      end
      mail
    end

    # Even a removed copy identifies a person in the historical address
    # list. Bind that identity too, without turning it into a retained copy.
    def self.participants(mail)
      check_envelope!(mail)
      mail.fetch("recipients").map { |copy| copy.fetch("member") }.push(mail.fetch("sender")).uniq.sort
    end

    def self.check_envelope!(mail)
      unless mail.is_a?(Hash) && mail["type"] == "mail_item" && mail.key?("groups")
        raise Invalid, "Expected a group letter"
      end
      MailItem.validate!(mail)
      raise Invalid, "Invalid group mail subject" unless MessageSubject.valid?(mail["subject"])
    rescue EncodingError
      raise Invalid, "Invalid group mail encoding"
    end

    def self.check_name!(name)
      unless name.is_a?(String) && (name.encoding == Encoding::UTF_8 || name.ascii_only?) &&
          MailItem.plain_name?(name, 255) && MessageSubject.valid?(name)
        raise Invalid, "Invalid historical group name"
      end
    end
    private_class_method :check_envelope!, :check_name!
  end
end
