module BoardMove
  # Stream a native UTF-8 MEDIUMTEXT value by byte count. A binary SQL slice
  # can end inside a character; move that incomplete character to the next
  # part rather than discarding bytes or recoding the whole database value.
  module Utf8Mediumtext
    PART_BYTES = 128 * 1024
    MIN_FULL_PART = PART_BYTES - 3
    MAX_BYTES = 16_777_215
    MAX_PARTS = (MAX_BYTES + MIN_FULL_PART - 1) / MIN_FULL_PART

    def self.each_part(total, fetch:, label:)
      unless total.is_a?(Integer) && total.between?(PART_BYTES + 1, MAX_BYTES)
        raise Invalid, "Invalid oversized native #{label} length"
      end
      offset = 0
      part = 0
      while offset < total
        wanted = [PART_BYTES, total - offset].min
        text, size = fetch.call(offset + 1, wanted)
        unless text.is_a?(String) && text.bytesize == wanted && size == total
          raise Invalid, "Native #{label} changed during text capture"
        end
        text = text.dup.force_encoding(Encoding::UTF_8)
        if offset + wanted < total && !text.valid_encoding?
          (1..3).each do |trim|
            next if text.bytesize <= trim
            candidate = text.byteslice(0, text.bytesize - trim)
            if candidate.valid_encoding?
              text = candidate
              break
            end
          end
        end
        raise Invalid, "Invalid native #{label} text encoding" unless text.valid_encoding? && !text.empty?
        offset += text.bytesize
        part += 1
        yield part, text
      end
      part
    end
  end
end
