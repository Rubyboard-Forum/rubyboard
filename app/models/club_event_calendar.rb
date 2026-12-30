class ClubEventCalendar
  def self.key(event)
    Digest::SHA256.hexdigest(event.values_at("date", "title", "place", "note").to_json)
  end

  def initialize(plugin, event, origin:)
    @plugin = plugin
    @event = event
    @uid = Digest::SHA256.hexdigest([origin, plugin.id, self.class.key(event)].to_json)
  end

  def body
    start = ClubPluginEntries.date(@event.fetch("date"))
    lines = [
      "BEGIN:VCALENDAR",
      "VERSION:2.0",
      "PRODID:-//RubyBoard//Club Diary//EN",
      "CALSCALE:GREGORIAN",
      "BEGIN:VEVENT",
      "UID:#{@uid}@rubyboard",
      "DTSTAMP:#{@plugin.updated_at.utc.strftime('%Y%m%dT%H%M%SZ')}",
      "DTSTART;VALUE=DATE:#{start.strftime('%Y%m%d')}",
      "SUMMARY:#{escape(@event.fetch('title'))}"
    ]
    lines << "LOCATION:#{escape(@event['place'])}" if @event["place"].present?
    lines << "DESCRIPTION:#{escape(@event['note'])}" if @event["note"].present?
    lines.concat(["END:VEVENT", "END:VCALENDAR"])
    lines.map { |line| fold(line) }.join("\r\n") + "\r\n"
  end

  private

  def escape(value)
    value.gsub(/[\\,;]/) { |character| "\\#{character}" }
  end

  # iCalendar limits lines to 75 octets. Keep UTF-8 characters intact.
  def fold(line)
    segments = [+""]
    line.each_char do |character|
      segments << +" " if segments.last.bytesize + character.bytesize > 75
      segments.last << character
    end
    segments.join("\r\n")
  end
end
