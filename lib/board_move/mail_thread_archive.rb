module BoardMove
  class MailThreadArchive
    def self.restore(links, source:, issues:)
      retained = 0
      links.each_slice(200) do |pairs|
        letters = {}
        pairs.flatten(1).group_by(&:first).each do |type, keys|
          ids = ImportReference.where(source: source, kind: type, original_id: keys.map(&:last)).pluck(:local_id, :original_id).to_h
          model = type == "message" ? PrivateMessage : ImportedMessage
          model.where(id: ids.keys).each { |letter| letters[[type, ids.fetch(letter.id)]] = letter }
        end
        pairs.each do |child, head|
          if letters[child] && letters[head]
            MailThreadLink.link!(letters.fetch(child), letters.fetch(head))
            retained += 1
          else
            issues << { "kind" => MailThreads::KIND, "id" => child.last, "reason" => "Conversation link omitted because a letter was excluded" }
          end
        end
      end
      retained
    end

    def self.export(package, direct, at:)
      { PrivateMessage => :child_private_message_id, ImportedMessage => :child_imported_message_id }.each do |model, column|
        children = MailThreadLink.where.not(column => nil).select(column)
        model.available(at).where(id: children).select(:id).find_in_batches(batch_size: 250) do |batch|
          MailThreadLink.roots_for(batch, at: at).each do |child, root|
            MailThreads.write(package, key(child, direct), key(root, direct))
          end
        end
      end
    end

    def self.key(letter, direct)
      return ["mail_item", letter.id] if letter.is_a?(ImportedMessage)
      direct.transfer_key(letter.id)
    end
  end
end
