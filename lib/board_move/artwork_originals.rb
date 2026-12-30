require "base64"
require_relative "artwork_record"

module BoardMove
  # A single multi-alias definition can become several native rows.
  # Recover it only while every row and every displayed image still match.
  class ArtworkOriginals
    def initialize(history, issue)
      @history, @issue = history, issue
    end

    def save(installed, entries)
      by_path = entries.values.group_by(&:path)
      installed.each do |entry, paths|
        group = paths.flat_map { |path| by_path.fetch(path, []) }
        raise Invalid, "Could not re-read new artwork" if group.empty?
        first = group.first
        fields = entry.fields.merge("id" => first.fields["id"])
        next if group.one? && fields == first.fields && entry.bytes == first.bytes && entry.variants == first.variants
        metadata = { "baseline" => baseline(group),
          "fields" => JSON.generate([fields, group.map(&:key)]) }
        store(fields, metadata, "", entry.bytes)
        entry.variants.each { |set, bytes| store(fields, metadata, set, bytes) }
      end
    end

    def recover(entries)
      budget = ArtworkRecord::Budget.new
      active = nil
      @history.artwork_records.each do |record|
        data = record.fetch("data")
        fields, keys = JSON.parse(data.fetch("fields"), max_nesting: 5)
        fields = ArtworkRecord.validate!(fields)
        key = fields.values_at("kind", "id")
        unless record["id"] == fields["id"] && keys.is_a?(Array) && keys.first == key &&
            keys.uniq == keys && keys.size.between?(1, [1, fields["codes"].size].max)
          raise Invalid, "Inconsistent artwork archive"
        end
        label = data.fetch("set")
        if label.empty?
          group = keys.map { |k| entries[k] }
          active = nil
          if group.any?(&:nil?) || baseline(group) != data.fetch("baseline")
            @issue.call("artwork", record["id"], "Original withheld because the native artwork changed or was removed")
            next
          end
          bytes = decode(data)
          budget.accept!(fields, bytes)
          keys.drop(1).each { |k| entries.delete(k) }
          entry = entries.fetch(key)
          entry.fields, entry.bytes, entry.variants = fields, bytes, {}
          active = [key, data["baseline"]]
        elsif active == [key, data["baseline"]]
          unless fields["smiley_set"] && fields["smiley_set"] != label && fields == entries.fetch(key).fields
            raise Invalid, "Inconsistent artwork variant"
          end
          extra = decode(data)
          budget.accept!({ "type" => "artwork_variant", "smiley" => fields["id"], "smiley_set" => label }, extra)
          entries.fetch(key).variants[label] = extra
        end
      end
    rescue JSON::ParserError, ArgumentError
      raise Invalid, "Unreadable artwork archive"
    end

    private

    def store(fields, metadata, set, bytes)
      @history.save_artwork(fields["id"], metadata.merge("set" => set, "bytes" => Base64.strict_encode64(bytes)))
    end

    def decode(data)
      bytes = Base64.strict_decode64(data.fetch("bytes"))
      ArtworkImage.new(bytes)
      bytes
    end

    def baseline(group) = Digest::SHA256.hexdigest(group.map(&:signature).sort.join)
  end
end
