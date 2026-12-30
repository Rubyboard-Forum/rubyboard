require "digest"
require_relative "history_record"

module BoardMove
  # The photo converter may change the length of a previous line. A citation
  # stays on the same line and at the same byte column within that line.
  class QuoteReferences
    FIELDS = %w[body_sha256 column line post target type].freeze
    HEADER = /\A\[quote=[^\[\]\r\n]{1,8192}\]/in

    def initialize
      @posts = {}
    end

    def empty? = @posts.empty?
    def post_ids = @posts.keys
    def targets(post) = @posts.fetch(post).values.map { |row| row.fetch("target") }

    def add(row)
      unless row.keys.sort == FIELDS && row["type"] == "quote_ref" &&
          HistoryRecord.id?(row["post"]) && HistoryRecord.id?(row["target"]) && row["post"] != row["target"] &&
          self.class.position?(row) && self.class.digest?(row["body_sha256"])
        raise Invalid, "Invalid quote reference"
      end
      refs = @posts[row["post"]] ||= {}
      key = row.values_at("line", "column")
      raise Invalid, "Duplicate quote reference" if refs.key?(key)
      refs[key] = row
    end

    def self.position?(row)
      row["line"].is_a?(Integer) && row["line"].between?(1, BoardTransfer::MAX_LINE) &&
        row["column"].is_a?(Integer) && row["column"].between?(0, BoardTransfer::MAX_LINE)
    end

    def self.digest?(value) = value.is_a?(String) && /\A[a-f0-9]{64}\z/.match?(value)

    # Convert parser offsets to coordinates with one scan of the text.
    def self.export(package, post:, text:, links:)
      return if links.empty?
      digest = Digest::SHA256.hexdigest(text)
      pending = links.sort.reverse
      offset = 0
      text.each_line.with_index(1) do |line, number|
        limit = offset + line.bytesize
        while pending.any? && pending.last.first < limit
          start, target = pending.pop
          column = start - offset
          raise Invalid, "Missing quote header" unless header_at(line, column)
          package.add("quote_ref", post: post, target: target, line: number, column: column, body_sha256: digest)
        end
        offset = limit
        break if pending.empty?
      end
      raise Invalid, "Quote outside post" unless pending.empty?
    end

    def self.header_at(line, column)
      return if column.negative? || column >= line.bytesize || line.getbyte(column) != 91
      # Look only as far as the longest supported BBCode header.
      fragment = line.byteslice(column, 8200).b
      match = HEADER.match(fragment)
      match && line.byteslice(column, match[0].bytesize)
    end

    def visit(post, text, verify: true)
      refs = @posts.fetch(post)
      digest = Digest::SHA256.hexdigest(text) if verify
      start = 0
      found = 0
      refs_by_line = refs.values.group_by { |row| row.fetch("line") }
      text.each_line.with_index(1) do |line, number|
        refs_by_line[number]&.each do |row|
          column = row.fetch("column")
          header = self.class.header_at(line, column)
          unless header && (!verify || row["body_sha256"] == digest)
            raise Invalid, "Quote reference does not match the reviewed post"
          end
          yield row, start + column, header
          found += 1
        end
        start += line.bytesize
      end
      raise Invalid, "Quote outside post" unless found == refs.size
    end
  end
end
