require "json"
require_relative "site_settings_record"

module BoardMove
  # Readable values and approval decisions are separate. A site may adopt
  # only part of a source configuration. On return, preserve any later edits
  # made by the destination owner, including a deliberate removal.
  class NativeSiteSettings
    attr_reader :approval_input

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
    end

    def add(row)
      raise Invalid, "Duplicate board settings" if @row
      SiteSettingsRecord.validate!(row)
      @row = row
    end

    def apply(history)
      return unless @row
      restore = ENV.fetch("RESTORE_SITE_SETTINGS", "no")
      raise Invalid, "Set RESTORE_SITE_SETTINGS to yes or no" unless %w[yes no].include?(restore)

      before = read
      fields = @row.fetch("fields")
      if restore == "yes"
        adapter.write(fields: fields, issue: @issue)
        current = read
      else
        current = before
        review("Destination board settings unchanged. Use RESTORE_SITE_SETTINGS=yes to adopt supported fields")
      end
      @approval_input = [restore, before.sort, current.sort]
      return if fields == current && @row["engine"] == @engine

      if history.prepared?
        history.save_site_settings(original: JSON.generate(@row), written: JSON.generate(current))
      elsif fields != current
        review("Board settings differ. Prepare protected history to retain unmatched fields")
      end
    end

    def export(package, saved:)
      current = read
      engine = @engine
      if saved
        original = JSON.parse(saved.fetch("original"))
        fields = SiteSettingsRecord.validate!(original)
        written = JSON.parse(saved.fetch("written"))
        SiteSettingsRecord.validate_fields!(written) unless written == {}
        engine = original.fetch("engine")
        if current == written
          current = fields
        else
          review("Native board settings changed. Current values take precedence for the edited fields")
          current = merged(fields, current, written)
        end
      end
      return if current.empty?
      package.add("site_settings", fields: SiteSettingsRecord.validate_fields!(current), engine: engine)
    rescue JSON::ParserError
      raise Invalid, "Unreadable protected board settings"
    end

    private

    def read
      data = adapter.read(issue: @issue)
      data == {} ? {} : SiteSettingsRecord.validate_fields!(data)
    end

    def merged(original, current, written)
      values = original.dup
      # Never combine a changed native offset with an archived city.
      groups = (SiteSettingsRecord::TEXT + SiteSettingsRecord::PAGES).map { |key| [key] }
      groups << SiteSettingsRecord::CLOCK
      groups.each do |keys|
        now = current.slice(*keys)
        next if now == written.slice(*keys)
        values = values.except(*keys).merge(now)
      end
      values
    end

    def review(reason) = @issue.call("site_settings", 0, reason)

    def adapter
      @adapter ||= case @engine
      when "mybb18"
        require_relative "mybb_site_settings"
        MybbSiteSettings.new(@db, @engine)
      when "smf20", "smf21"
        require_relative "smf_site_settings"
        SmfSiteSettings.new(@db, @engine)
      else
        require_relative "phpbb_site_settings"
        PhpbbSiteSettings.new(@db, @engine)
      end
    end
  end
end
