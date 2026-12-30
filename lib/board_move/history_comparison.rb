require "digest"
require "json"
require_relative "package"

module BoardMove
  # The destination may assign new local IDs. The source identity, original
  # references and historical values must survive unchanged.
  class HistoryComparison
    Entry = Data.define(:digest, :links, :expired)
    private_constant :Entry

    def self.compare(before_path, after_path)
      new.compare(before_path, after_path)
    end

    def compare(before_path, after_path)
      @now = Time.now.to_i
      @counts = { before: 0, after: 0, matched: 0, missing: 0, added: 0, modified: 0,
        missing_links: 0, added_links: 0, duplicates_before: 0, duplicates_after: 0,
        expired_before: 0, expired_after: 0 }
      before = index(before_path, :before)
      after = index(after_path, :after)
      before.each do |key, original|
        copy = after.delete(key)
        if copy.nil?
          @counts[:missing] += 1 unless original.expired
        elsif !original.expired || !copy.expired
          # Changing a deadline must not make an expired row a new record.
          @counts[:modified] += 1 if original.digest != copy.digest
          @counts[:missing_links] += (original.links - copy.links).size
          @counts[:added_links] += (copy.links - original.links).size
          @counts[:matched] += 1 if original == copy
        end
      end
      @counts[:added] = after.count { |_, entry| !entry.expired }
      errors = %i[missing modified missing_links added_links duplicates_before duplicates_after]
      @counts.merge(ok: @counts[:before].positive? && errors.all? { |key| @counts[key].zero? })
    end

    private

    def index(path, side)
      rows = {}
      package = Package.new(path)
      package.each do |section|
        package.bytes(section) if Package::MEDIA.include?(section["type"])
        next unless section["type"] == "history"

        row = section.fetch("record")
        key = row.values_at("origin", "table", "id")
        if rows.key?(key)
          @counts[:"duplicates_#{side}"] += 1
          next
        end
        links = HistoryRecord::LINKS.select { |field| row.key?(field) }
        expired = HistoryRecord.expired?(row, @now)
        @counts[expired ? :"expired_#{side}" : side] += 1
        rows[key] = Entry.new(fingerprint(row), links, expired)
      end
      raise Invalid, "Unsupported private board" unless package.engine == "rubyboard" || ENGINES.include?(package.engine)
      rows
    rescue Invalid, SystemCallError, KeyError, TypeError, ArgumentError
      raise Invalid, "Cannot validate the #{side} package. Check both transfer files, media and the shared history key.", cause: nil
    end

    # HistoryRecord restricts data and original to flat maps of scalar values.
    # Retain a fixed-size digest per row, never the text or a review file.
    def fingerprint(row)
      fields = row.except(*HistoryRecord::LINKS).sort.map do |key, value|
        [key, value.is_a?(Hash) ? value.sort : value]
      end
      Digest::SHA256.digest(JSON.generate(fields))
    end
  end
end
