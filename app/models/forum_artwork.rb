class ForumArtwork < ApplicationRecord
  include ArtworkStorage

  class Conflict < StandardError; end

  belongs_to :forum, optional: true
  has_many :variants, class_name: "ForumArtworkVariant"
  has_many :links, class_name: "ForumArtworkLink"

  scope :published, -> { where.not(enabled_at: nil) }
  scope :catalog, -> { select(:id, :source, :kind, :label, :codes, :position, :picker_row, :visible, :forum_id, :enabled_at) }

  def self.smileys
    catalog.published.where(kind: "smiley").order(:picker_row, :position, :id)
  end

  def fields
    data = { "kind" => kind, "id" => id, "label" => label, "codes" => codes, "position" => position,
      "visible" => visible?, "forum" => forum_id || 0, "row" => picker_row }
    data["popup"] = true if popup?
    data["smiley_set"] = smiley_set if smiley_set
    BoardMove::ArtworkRecord.validate!(data)
  end

  # Preserve every alias in the archive. Only unambiguous shortcuts can
  # join the public editor. Existing posts keep their built-in smileys.
  def shortcuts
    codes.select { |code| /\A:[A-Za-z0-9][A-Za-z0-9_-]{0,38}:\z/.match?(code) && !Smilies::ALIASES.key?(code) }
  end

  def publishable?
    kind == "icon" || (!forum_id && shortcuts.any?)
  end

  def set_published!(enabled)
    with_lock do
      if enabled
        raise Conflict, "kept" unless publishable?
        if kind == "smiley"
          others = self.class.smileys.where.not(id: id)
          conflict = others.any? { |art| shortcuts.intersect?(art.shortcuts) }
          raise Conflict, "taken" if conflict
          raise Conflict, "full" if others.length >= 256
        end
      end
      update!(enabled_at: enabled ? Time.current : nil)
    end
  end
end
