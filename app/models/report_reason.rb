class ReportReason < ApplicationRecord
  belongs_to :imported_reason_record, optional: true
  attr_readonly :imported_reason_record_id

  scope :ordered, -> { order(:position, :id) }
  scope :available, -> { where(enabled: true).ordered }

  normalizes :label, with: ->(value) { value.gsub(/\A\p{Zs}+|\p{Zs}+\z/, "") }
  validates :label, presence: true, length: { maximum: 100 },
    format: { without: /[<>\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/, message: :plain_text }
  validates :position, numericality: { only_integer: true, in: 0..65_535 }
  validates :enabled, :require_details, inclusion: { in: [true, false] }
  validates :imported_reason_record_id, uniqueness: true, allow_nil: true, on: :create
  validate :eligible_source, on: :create
  validate :unique_label

  def selector = "reason:#{id}:#{lock_version}"

  private

  def eligible_source
    return if imported_reason_record_id.nil? && !association(:imported_reason_record).target
    return if imported_reason_record_id_before_type_cast.to_s.match?(/\A[1-9]\d{0,18}\z/) &&
      ImportedReasonRecord.find_by(id: imported_reason_record_id)&.post_option?

    errors.add(:imported_reason_record_id, :unavailable)
  end

  # SQLite's LOWER() only folds ASCII. Reserve the same spelling in all cases
  # even for accented names, including canonically equivalent Unicode strings.
  def unique_label
    return if label.blank? || errors[:label].any?

    self.label_key = label.unicode_normalize.downcase(:fold)
    errors.add(:label, :taken) if self.class.where.not(id: id).exists?(label_key: label_key)
  end
end
