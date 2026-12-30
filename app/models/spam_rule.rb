# The source is immutable. Only an owner's local copy is consulted at signup
# and publication. Neither matching path decrypts the source archive.
class SpamRule < ApplicationRecord
  KINDS = %w[word_rule name_rule].freeze
  WORD_LIMIT = 120
  MAX_WORDS = SpamSetting::MAX_RULES

  belongs_to :imported_history
  attr_readonly :imported_history_id, :kind
  encrypts :literal
  encrypts :folded, deterministic: true
  has_many :edits, class_name: "SpamRule::Edit"
  attr_accessor :editor

  class Edit < ApplicationRecord
    self.table_name = "spam_rule_edits"
    belongs_to :spam_rule
    belongs_to :editor, class_name: "Member", optional: true
    encrypts :literal

    def readonly? = persisted?
  end

  scope :active, -> { where(enabled: true) }

  def self.originals
    return ImportedHistory.none unless table_exists?

    ImportedHistory.available.where(kind: KINDS)
  end

  # Treat unknown MyBB regex switches as unsafe. Never try to translate
  # wildcard syntax, replacements, HTML or a parser expression.
  Original = Data.define(:literal, :replacement, :eligible)
  def self.original(history)
    data = history.fields
    text = case [history.kind, history.original_table]
    when ["word_rule", "words"] then data["word"]
    when ["word_rule", "badwords"] then data["badword"]
    when ["name_rule", "disallow"] then data["disallow_username"]
    end
    safe = history.original_table != "badwords" || data["regex"] == 0
    Original.new(text.to_s, data["replacement"].to_s, safe && valid_literal?(history.kind, text))
  end

  def self.valid_literal?(kind, value)
    return false unless value.is_a?(String)
    case kind
    when "name_rule"
      value.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{1,23}\z/)
    when "word_rule"
      value.length.between?(1, WORD_LIMIT) && value.match?(/[[:alnum:]]/) &&
        !value.match?(/[<>*\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/)
    else
      false
    end
  end

  def self.fold(value) = value.squish.downcase(:fold).unicode_normalize

  def self.reserved?(name)
    table_exists? && valid_literal?("name_rule", name) && active.exists?(kind: "name_rule", folded: fold(name))
  end

  def self.flagged?(texts, previous: nil) = matching(texts, previous: previous).any?

  def self.matching(texts, previous: nil)
    return [] unless table_exists?
    words = active.where(kind: "word_rule").order(:id).select(:literal, :folded, :imported_history_id).to_a
    return [] if words.empty?

    approved = bounded(fold(previous)) if previous
    haystacks = texts.compact.map { |text| bounded(fold(text)) }
    words.select do |rule|
      needle = bounded(rule.folded)
      !approved&.include?(needle) && haystacks.any? { |text| text.include?(needle) }
    end
  end

  # Mark both edges of each word. This keeps punctuation literal, e.g.
  # "c++", without finding "art" inside "cart" or compiling user input.
  def self.bounded(text) = text.gsub(/(?<![[:word:]])|(?![[:word:]])/, "\0")
  private_class_method :bounded

  def revision = persisted? ? lock_version.to_s : "new"

  validates :enabled, inclusion: { in: [true, false] }
  validates :imported_history_id, uniqueness: true, on: :create
  validate :check_original, on: :create
  validate :check_literal
  validate :check_capacity
  before_save :authorize_editor
  after_save :log_change

  private

  def check_original
    record = self.class.originals.find_by(id: imported_history_id)
    return if record && record.kind == kind && self.class.original(record).eligible

    errors.add(:base, I18n.t("spam_rules.ineligible"))
  end

  def check_literal
    unless self.class.valid_literal?(kind, literal)
      return errors.add(:base, I18n.t(kind == "name_rule" ? "spam_rules.name_hint" : "spam_rules.word_hint"))
    end
    self.literal = literal.squish
    self.folded = self.class.fold(literal)
    if self.class.where.not(id: id).exists?(kind: kind, folded: folded)
      errors.add(:base, I18n.t("spam_rules.duplicate"))
    end
  end

  def check_capacity
    return unless enabled? && kind == "word_rule" && will_save_change_to_enabled?
    if self.class.active.where(kind: kind).count >= MAX_WORDS
      errors.add(:base, I18n.t("spam_rules.limit", count: MAX_WORDS))
    end
  end

  def authorize_editor
    raise ForumWrite::Forbidden unless ForumAccess.new(editor).owner?
  end

  def log_change
    return unless saved_change_to_literal? || saved_change_to_enabled?
    edits.create!(editor: editor, literal: literal, enabled: enabled)
  end
end
