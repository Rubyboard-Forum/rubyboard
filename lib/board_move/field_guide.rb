module BoardMove
  # Versioned examples for planning a move. These contain no member data
  # and never connect to the operator's source database.
  class FieldGuide
    PROFILES = { "phpbb33" => "phpBB 3.3.20", "smf21" => "SMF 2.1.8", "mybb18" => "MyBB 1.8.41" }.freeze
    LABELS = {
      "all" => "All fields", "unmapped" => "Needs mapping", "partial" => "Limited transfer",
      "preserved" => "Preserved", "lookup" => "Used for lookup", "rebuilt" => "Rebuilt", "excluded" => "Excluded"
    }.freeze
    DEFAULT_HANDLING = "partial"
    Field = Data.define(:table, :column, :handling, :note, :source)

    attr_reader :profile, :handling, :query, :counts, :tables, :results

    def initialize(profile: "phpbb33", handling: DEFAULT_HANDLING, query: "")
      unless PROFILES.key?(profile) && LABELS.key?(handling) && query.is_a?(String) &&
          query.size <= 120 && !query.match?(/[[:cntrl:]]/)
        raise Invalid, "Choose an installation, a handling option and a short search."
      end

      @profile, @handling, @query = profile, handling, query.strip
      fields = JSON.parse(original, symbolize_names: true).map { |values| Field.new(**values) }
      @counts = fields.map(&:handling).tally(Hash.new(0)).merge("all" => fields.size)
      @tables = fields.map(&:table).to_set.freeze
      terms = @query.downcase.split
      @results = fields.select do |field|
        next false unless handling == "all" || handling == field.handling
        next true if terms.empty?
        text = "#{field.table}.#{field.column} #{field.note}".downcase
        terms.all? do |term|
          # Receipt links end in a dot so "users." cannot also match
          # a plugin table such as "archived_users".
          term.end_with?(".") ? field.table == term.delete_suffix(".") : text.include?(term)
        end
      end
    end

    def original = @original ||= Rails.root.join("config/field_guides", "#{profile}.json").read
    def title = PROFILES.fetch(profile)
    def table_count = tables.size
    def size = results.size
    def filters = { profile: profile, handling: handling, q: query }
  end
end
