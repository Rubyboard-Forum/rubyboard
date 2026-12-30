require "json"
require "set"

# Historical option totals are the authoritative snapshot. Retained voter
# associations are a separate, optional subset and can never change totals.
module HistoricalPollFormat
  MAX_CHOICES = 255
  MAX_LABEL_BYTES = 65_535
  MAX_TOTAL_BYTES = 512 * 1024
  MAX_COUNT = 4_294_967_295
  MAX_QUESTION = 255

  def self.valid?(question, options, counts)
    return false unless text?(question) && question.length <= MAX_QUESTION && options.is_a?(Array) &&
      options.size.between?(2, MAX_CHOICES) && counts.is_a?(Array) && counts.length == options.length &&
      counts.all? { |count| count.is_a?(Integer) && count.between?(0, MAX_COUNT) }
    return false unless options.all? { |label| text?(label) && label.bytesize <= MAX_LABEL_BYTES }
    return false if options.sum(&:bytesize) + question.bytesize > MAX_TOTAL_BYTES

    JSON.generate([question, options, counts]).bytesize <= 900 * 1024
  end

  def self.valid_guest_voters?(value, counts)
    value.nil? || (value.is_a?(Integer) && value.between?(0, [counts.sum, MAX_COUNT].min))
  end

  def self.valid_max_choices?(value, options)
    value.nil? || (value.is_a?(Integer) && value.between?(1, options.length))
  end

  def self.text?(value)
    value.is_a?(String) && value.valid_encoding? && !value.include?("\0") && !value.strip.empty?
  end

  class Ballots
    attr_reader :selections

    def initialize(counts)
      @counts = counts
      @selections = Set.new
      @tallies = Hash.new(0)
      @invalid = @duplicates = 0
    end

    def add(member, choice)
      if !member.is_a?(Integer) || !member.positive? || !choice.is_a?(Integer) || !choice.between?(1, @counts.length)
        @invalid += 1
      elsif @selections.add?([member, choice])
        @tallies[choice] += 1
      else
        @duplicates += 1
      end
    end

    def consistent?
      @tallies.all? { |choice, count| count <= @counts.fetch(choice - 1) }
    end

    def max_choices
      @selections.group_by(&:first).values.map(&:length).max || 1
    end

    def notices
      result = []
      result << "#{@invalid} invalid or unmapped ballot rows omitted; totals retained" if @invalid.positive?
      result << "#{@duplicates} repeated ballot rows omitted; totals retained" if @duplicates.positive?
      result << "identified ballots exceed option totals; all voter attribution omitted" unless consistent?
      result
    end
  end
end
