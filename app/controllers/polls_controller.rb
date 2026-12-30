class PollsController < ApplicationController
  before_action :require_member

  def vote
    choice = params[:choice].to_s
    with_poll do |topic, poll|
      ForumWrite.check!(current_member, topic.forum_id, :reply)
      if topic.locked? || poll.closed?
        redirect_to_poll(topic, alert: "Voting is closed.")
      elsif !choice.match?(/\A(?:[1-9]|10)\z/) || choice.to_i > poll.options.size
        redirect_to_poll(topic, alert: "Choose an option from this poll.")
      else
        poll.votes.create!(member: current_member, choice: choice.to_i)
        redirect_to_poll(topic, notice: "Your vote has been recorded.")
      end
    end
  rescue ActiveRecord::RecordNotUnique
    redirect_to_poll(params[:topic_id], alert: "You’ve already voted in this poll.")
  end

  def close
    with_poll do |topic, poll|
      access = ForumWrite.check!(current_member, topic.forum_id, :read)
      if poll.closable_by?(current_member, access: access)
        poll.update!(closed_at: Time.current)
        redirect_to_poll(topic, notice: "Poll closed.")
      else
        forbidden
      end
    end
  end

  private

  # Use topic then poll lock order, serialising votes with both topic locks
  # and manual closure. A database index arbitrates duplicate ballots.
  def with_poll
    Topic.transaction do
      topic = Topic.visible_to(current_member).lock.find(params[:topic_id])
      PostingPolicy.check_open!
      poll = Poll.lock.find_by!(topic: topic)
      yield topic, poll
    end
  end

  def redirect_to_poll(topic, **message)
    redirect_to topic_path(topic, anchor: "poll"), status: :see_other, **message
  end
end
