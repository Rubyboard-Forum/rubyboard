module PostEditsHelper
  def edit_stamp(edited_at)
    local = edited_at.in_time_zone
    time_tag local, l(local, format: :board), title: Time.zone.name
  end
end
