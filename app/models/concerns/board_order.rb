module BoardOrder
  extend ActiveSupport::Concern

  included do
    # Untouched rows retain creation order. New rows follow ordered siblings.
    scope :in_board_order, -> { order(arel_table[:position].asc.nulls_last, :id) }
  end

  def name_limit
    validation_context == :migration ? 255 : [80, name_in_database.to_s.length].max
  end

  def move_in_board!(direction)
    offset = { "up" => -1, "down" => 1 }.fetch(direction)
    with_lock do
      group = board_siblings.in_board_order.lock.to_a
      index = group.index(self)
      target = index + offset
      next false unless target.between?(0, group.size - 1)

      group[index], group[target] = group[target], group[index]
      group.each_with_index do |record, position|
        record.update_columns(position: position) if record.position != position
      end
      true
    end
  end
end
