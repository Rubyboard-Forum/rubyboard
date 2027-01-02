class MembersController < ApplicationController
  def index
    @directory = MemberDirectory.new(current_member, params)
  end

  def show
    @member = Member.attributed.preload(:groups).find(params[:id])
    @profile_values = ProfileValue.on_profile(@member, current_member)
    visible = @member.posts.visible_to(current_member)
    @visible_count = visible.counted.count
    @topic_count = visible.distinct.count(:topic_id)
    @posts = visible.preload(topic: :forum).order(created_at: :desc, id: :desc).limit(20)
    if current_member && current_member != @member
      @blocked = MessageBlock.exists?(member: current_member, blocked: @member)
      @ignored = MemberIgnore.exists?(member: current_member, ignored: @member)
      @contact = MemberContact.exists?(member: current_member, peer: @member)
      @has_history = PrivateMessage.between(current_member, @member).exists?
    end
    @online = Member.online_for(current_member).exists?(@member.id)
  end
end
