module BoardMove
  # A package, a rolled back write and a receipt answer different questions.
  # Keep table names, member details and individual warnings in the private log.
  class Summary
    RECORDS = %w[forum topic post member image attachment poll].freeze

    def self.inventory(report)
      packed = report.fetch(:packaged)
      {
        records: RECORDS.to_h { |kind| [kind, packed.fetch(kind, 0)] },
        warnings: report.fetch(:exclusions).size,
        backup: (backup(report.fetch(:table_review)) if report.fetch(:source_table_rows).any?)
      }
    end

    def self.backup(review)
      { partial: review.fetch(:partial_mapping).size, unmapped: review.fetch(:no_mapping).size,
        different: review.fetch(:source_minus_package).size }
    end

    def self.imported(outcomes)
      return if outcomes.empty?

      {
        records: RECORDS.to_h { |kind| [kind, outcomes.dig(kind, "retained").to_i] },
        held: outcomes.values.sum { |values| values.fetch("held") },
        skipped: outcomes.values.sum { |values| values.fetch("skipped") }
      }
    end

    def self.native(target, applied:)
      { stage: applied ? "committed" : "rolled_back",
        mapped: { forums: target.forums.size, topics: target.topics.size, posts: target.posts.size,
          accounts: target.accounts.ids.size },
        warnings: target.issues.size, renamed: target.accounts.aliases.size,
        audience: applied ? "holds_applied_readers_unverified" : "unchanged" }
    end

    # bin/forum-move runs on a PHP host without Rails or the i18n gem.
    def self.text(report, spanish: false)
      require "yaml"
      language = spanish ? "es-ES" : "en"
      path = File.expand_path("../../config/locales/move_summary.#{language}.yml", __dir__)
      labels = YAML.safe_load_file(path).fetch(language).fetch("move_summary")
      summary = inventory(report)
      counts = summary.fetch(:records)
      backup = summary[:backup]
      [
        labels.fetch("package"),
        labels.fetch("discussions") % counts.transform_keys(&:to_sym),
        labels.fetch("extras") % counts.transform_keys(&:to_sym),
        labels.fetch("warnings") % { total: summary.fetch(:warnings) },
        backup ? labels.fetch("table_counts") % backup : labels.fetch("unknown_tables"),
        labels.fetch("package_audience")
      ].join("\n")
    end
  end
end
