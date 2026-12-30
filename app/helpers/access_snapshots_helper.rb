module AccessSnapshotsHelper
  ENGINE_NAMES = {
    "phpbb30" => "phpBB 3.0", "phpbb31" => "phpBB 3.1", "phpbb32" => "phpBB 3.2", "phpbb33" => "phpBB 3.3",
    "smf20" => "SMF 2.0", "smf21" => "SMF 2.1", "mybb18" => "MyBB 1.8", "rubyboard" => "RubyBoard"
  }.freeze

  def access_snapshot_engines(counts)
    counts.keys.map { |engine| ENGINE_NAMES.fetch(engine) { t("access_snapshots.unknown_profile") } }.uniq.sort.join(", ")
  end
end
