class ClubEventCalendarsController < ApplicationController
  def show
    diary = BoardExtension.enabled.plugins.find(params[:id])
    unless diary.visible_to?(current_member) && diary.component == "club_diary"
      raise ActiveRecord::RecordNotFound
    end

    event = diary.options.fetch("entries").find { |entry| ClubEventCalendar.key(entry) == params[:entry] }
    raise ActiveRecord::RecordNotFound unless event

    calendar = ClubEventCalendar.new(diary, event, origin: request.base_url)
    send_data calendar.body, filename: "club-event-#{event.fetch('date')}.ics",
      type: "text/calendar; charset=utf-8", disposition: "attachment"
  end
end
