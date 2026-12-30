require_relative "search_record"

module BoardMove
  class SavedSearches
    BATCH = 100

    def self.export(package)
      SavedSearch.preload(:member, :forum).find_in_batches(batch_size: BATCH) do |batch|
        records = batch.filter_map do |search|
          row = export_row(search)
          [search, row]
        rescue Invalid, JSON::ParserError, TypeError, ActiveRecord::Encryption::Errors::Base
          package.add("issue", kind: "saved_search", id: search.id, reason: "invalid or unavailable saved search omitted")
          nil
        end
        bound_ids = records.filter_map { |_, row| row["author_id"] }
        names = records.filter_map { |_, row| row["filters"]["author"]&.downcase unless row.key?("author_id") }.uniq
        attributed = names.empty? ? {} : Member.attributed.where("LOWER(members.name) IN (?)", names).select(:id, :name).index_by { |member| member.name.downcase }
        known = Member.where(id: bound_ids).ids.to_set
        relevant = records.map { |search, _| search.member_id } + bound_ids + attributed.values.map(&:id)
        guests = ArchiveIdentity.where(member_id: relevant, status: "guest").pluck(:member_id).to_set
        guests.merge(ImportReference.where(kind: "author", local_id: relevant).where("original_id < 0").pluck(:local_id))
        records.each do |search, row|
          if guests.include?(search.member_id)
            package.add("issue", kind: "saved_search", id: search.id, reason: "guest saved search omitted")
            next
          end
          if (id = row["author_id"])
            unless known.include?(id) && !guests.include?(id)
              row.delete("author_id")
              package.add("issue", kind: "saved_search", id: search.id, reason: "bound author unavailable; text filter retained")
            end
          elsif (name = row["filters"]["author"]) && (target = attributed[name.downcase]) && !guests.include?(target.id)
            row["author_id"] = target.id
          end
          package.add("saved_search", **SearchRecord.validate!(row).except("type"))
        end
      end
    end

    def self.export_row(search)
      raise Invalid, "Unavailable saved search owner or forum" if !search.member || search.member.closed? || (search.forum_id && !search.forum)
      filters = JSON.parse(search.criteria)
      raise Invalid, "Invalid saved search criteria" unless filters.is_a?(Hash)
      row = { "type" => "saved_search", "member" => search.member_id, "forum" => search.forum_id || 0,
        "name" => search.name, "filters" => filters }
      row["author_id"] = filters.delete("author_id") if filters.key?("author_id")
      SearchRecord.validate!(row)
    end
    private_class_method :export_row

    def initialize(source, authors)
      @authors = authors
      @members = {}
      authors.values.uniq.each_slice(BATCH) do |ids|
        names = ArchiveIdentity.joins(:member).where(member_id: ids).where.not(status: "guest").where(members: { closed_at: nil })
          .pluck(:member_id, "members.name")
        @members.merge!(names.to_h)
      end
      @forums = ImportReference.where(source: source, kind: "forum")
        .joins("INNER JOIN forums ON forums.id = import_references.local_id").pluck(:original_id, :local_id).to_h
      @names = {}
    end

    def add(row)
      SearchRecord.validate!(row)
      member = mapped_member(row.fetch("member"))
      forum = nil
      if row.fetch("forum").positive?
        forum = @forums.fetch(row.fetch("forum")) { raise Invalid, "Unknown saved search forum" }
      end
      name = row.fetch("name")
      names = @names[member] ||= SavedSearch.where(member_id: member).pluck(:name)
      if names.size >= SavedSearch::LIMIT || names.any? { |existing| existing.casecmp?(name) }
        raise Invalid, "Repeated or excessive saved searches"
      end
      criteria = row.fetch("filters").dup
      if row.key?("author_id")
        author = mapped_member(row.fetch("author_id"))
        handle = @members.fetch(author)
        criteria["author"] = handle unless handle.casecmp?(criteria.fetch("author"))
        criteria["author_id"] = author
      end
      # Imported accounts are intentionally disabled. Store writing preferences
      # only: never execute the search or grant forum access in the importer.
      SavedSearch.create!(member_id: member, forum_id: forum, name: name, criteria: JSON.generate(criteria))
      names << name
    end

    private

    def mapped_member(original_id)
      member = @authors[original_id]
      raise Invalid, "Unknown or guest saved search account" unless @members.key?(member)
      member
    end
  end
end
