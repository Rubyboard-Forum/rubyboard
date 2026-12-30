require "uri"

# Entry schemas are fixed by the component. A package can supply content only.
class ClubPluginEntries
  LIMIT = 5
  FIELDS = {
    "club_diary" => { "title" => 80, "date" => 10, "place" => 100, "note" => 200 }.freeze,
    "webring" => { "name" => 80, "url" => 500, "description" => 200 }.freeze,
    "club_faq" => { "question" => 120, "answer" => 400 }.freeze
  }.freeze
  OPTIONAL = %w[place note description].freeze
  DOMAIN_LABEL = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/i
  DOMAIN_SUFFIX = /\A(?:[a-z]{2,63}|xn--[a-z0-9-]{1,59})\z/i

  def self.validate!(component, entries)
    fields = FIELDS.fetch(component)
    unless entries.is_a?(Array) && entries.size <= LIMIT
      invalid!(:count, count: LIMIT)
    end
    entries.each_with_index do |entry, index|
      unless entry.is_a?(Hash) && (entry.keys - fields.keys).empty?
        invalid!(:fields)
      end
      fields.each do |field, limit|
        value = entry.fetch(field, "")
        next if OPTIONAL.include?(field) && value == ""

        error = field_error(field, value, limit)
        next unless error

        label = I18n.t("club_plugins.#{component}.#{field}")
        invalid!(error, row: index + 1, field: label, limit: limit)
      end
    end
  end

  def self.date(value)
    return unless value.is_a?(String) && value.ascii_only? &&
      value.match?(/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/) && !value.start_with?("0000-")

    Date.iso8601(value, Date::GREGORIAN)
  rescue Date::Error
    nil
  end

  def self.https_host(value)
    return unless value.is_a?(String) && value.ascii_only? &&
      !value.match?(/[[:space:][:cntrl:]\\]/) && !value.match?(/%(?:0[0-9a-f]|1[0-9a-f]|5c|7f)/i)

    authority = value[%r{\Ahttps://([^/?#]+)}, 1]
    return unless authority

    uri = URI.parse(value)
    host = uri.host.to_s.downcase
    return unless [host, "#{host}:443"].include?(authority.downcase) && host.length <= 253

    labels = host.split(".", -1)
    host if labels.length >= 2 && labels.all? { |label| DOMAIN_LABEL.match?(label) } && DOMAIN_SUFFIX.match?(labels.last)
  rescue URI::InvalidURIError
    nil
  end

  def self.field_error(field, value, limit)
    case field
    when "date"
      :date_error unless date(value)
    when "url"
      :url_error unless value.is_a?(String) && value.length <= limit && https_host(value)
    else
      text = value.is_a?(String) && value.valid_encoding? && field == "answer" ? value.tr("\n", " ") : value
      :text_error unless BoardExtension.valid_label?(text, limit)
    end
  end

  def self.invalid!(key, **options)
    raise BoardExtension::Invalid, I18n.t("club_plugins.errors.#{key}", **options)
  end

  private_class_method :field_error, :invalid!
end
