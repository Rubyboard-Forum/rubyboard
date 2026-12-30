class PostWarning
  class Conflict < StandardError; end

  def self.allowed?(actor, post, access: ForumAccess.for(actor), require_read: false)
    return false if post.removed? || (post.topic.board_pin? && !access.owner?)

    recipient_allowed?(post.member, post.topic.forum, access: access, require_read: require_read)
  end

  # Direct warnings and report decisions apply the same account protections.
  # A topic page can omit the additional read check when displaying shortcuts.
  def self.recipient_allowed?(author, forum, access:, require_read: true)
    return false unless access.can_moderate_member?(author, forum)
    return true if demo_author?(author)

    author.login_allowed? && (!require_read || ForumAccess.new(author).allowed?(forum, :read))
  end

  # Check the recipient's read rights on the confirmation page and again
  # under lock, without building one access policy per author on every page.
  def self.authorize!(actor, post, access: ForumAccess.for(actor))
    raise ForumWrite::Forbidden unless allowed?(actor, post, access: access, require_read: true)
  end

  def self.demo_author?(author)
    Rails.env.development? && !author.closed? && !author.password_digest? && !author.email? && !author.email_less_status?
  end
  private_class_method :demo_author?

  def self.revision(post)
    Digest::SHA256.hexdigest([PostRemoval.revision(post), post.topic.title, post.topic.board_pin?,
      post.member_id, post.member.name].to_json)
  end

  def self.warned_ids(posts, forum)
    Report.joins(:resolution).where(post_id: posts.map(&:id), forum: forum,
      report_resolutions: { disposition: "warning" }).pluck(:post_id).to_set
  end

  def self.warned?(post)
    warned_ids([post], post.topic.forum).include?(post.id)
  end

  # A direct warning opens and closes its own case in a single transaction.
  # The issuer is also the reporter, so cannot claim the member's appeal.
  def self.issue!(post, actor:, revision:, category:, reason:)
    Report.uncached do
      ForumAccess.with_request_cache do
        Topic.transaction(requires_new: true) do
          topic = Topic.visible_to(actor).lock.find(post.topic_id)
          current = Post.lock.find_by!(topic_id: topic.id, id: post.id)
          current.topic = topic
          current.member = Member.lock.find(current.member_id)
          access = ForumWrite.check!(actor, topic.forum_id, :moderate)
          authorize!(actor, current, access: access)
          raise Conflict, I18n.t("moderation_forms.warning_changed") unless revision == self.revision(current)
          raise Conflict, I18n.t("moderation_forms.warning_duplicate") if warned?(current)

          report = Report.create!(post_id: current.id, forum_id: topic.forum_id, author: current.member,
            reporter: actor, category: category, details: "Warning issued directly from the post.", resolved_at: Time.current)
          report.create_evidence!(body: current.body, title: topic.title, revision: current.revision_number,
            expires_at: ReportEvidence::RETENTION.from_now)
          report.create_resolution!(resolver: actor, disposition: "warning", reason: reason)
          report.events.create!(actor: actor, kind: "resolve")
          ModerationEvent.record!(actor: actor, action: :warn_member, target: current, forum: topic.forum,
            reason: "Warning issued to #{current.member.name} · Report ##{report.id}")
          report
        end
      end
    end
  end
end
