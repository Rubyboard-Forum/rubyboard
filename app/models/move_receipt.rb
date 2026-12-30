# Persist counts only. Keep the original data, review notes and individual
# exclusions in the operator's private copy, outside the web application.
class MoveReceipt < ApplicationRecord
  def retained(kind)
    outcomes.dig(kind, "retained").to_i
  end

  def alert_settings_count
    outcomes.dig("display", "alert_settings").to_i
  end

  def review
    tables = BoardMove::Inventory::CATALOG_TABLES.keys.to_h { |kind| [kind, outcomes.dig("#{kind}_record", "native_tables") || []] }
    tables["community"] = outcomes.dig("history", "native_tables") || []
    tables["history"] = tables["community"]
    BoardMove::Inventory.review(engine, table_counts, packaged, captured: tables,
      thresholds: outcomes.dig("rank", "thresholds").to_i,
      artwork: outcomes.fetch("artwork", {}), notification_rules: outcomes.dig("display", "notification_rules").to_i)
  end
end
