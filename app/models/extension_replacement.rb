# Replacing an inactive package preserves the room ID and its lines.
# A review lives only in the owner's form. The file stays in the browser.
class ExtensionReplacement
  attr_reader :incoming, :images

  def initialize(installed, bytes)
    @installed = installed
    require_inactive!
    package = ExtensionPackage.new(bytes)
    manifest = package.manifest
    @incoming = BoardExtension.new(slug: manifest["slug"], kind: manifest["kind"], manifest: manifest)
    @images = package.images
    @file_digest = Digest::SHA256.hexdigest(bytes)
    unless incoming.slug == installed.slug && incoming.kind == installed.kind && incoming.component == installed.component
      raise BoardExtension::Invalid, I18n.t("replacement.mismatch", slug: installed.slug)
    end
    incoming.check_template_palette! if installed.templates_editable? && installed.template_overrides.any?
  end

  def confirmation(actor)
    verifier.generate(review, purpose: purpose(actor), expires_in: 15.minutes)
  end

  def apply!(actor, token)
    @installed.with_lock do
      raise ActiveRecord::RecordNotFound unless actor.staff?
      require_inactive!
      unless token.is_a?(String) && token.bytesize <= 4096 &&
          verifier.verified(token, purpose: purpose(actor)) == review
        raise BoardExtension::Invalid, I18n.t("replacement.changed")
      end

      if @installed.theme?
        @installed.theme_images.delete_all(:delete_all)
        ThemeImage.attach!(@installed, images)
      end
      @installed.update!(manifest: incoming.manifest, updated_at: Time.current)
    end
  rescue BoardImage::Invalid => error
    raise BoardExtension::Invalid, error.message
  end

  private

  def require_inactive!
    raise BoardExtension::Invalid, I18n.t("addons.managed") if @installed.server?
    if @installed.templates_editable?
      raise BoardExtension::Invalid, I18n.t("templates.errors.child_file") if @installed.child_theme?
      if @installed.template_children.where(active: true).or(@installed.template_children.where(member_choice: true)).exists?
        raise BoardExtension::Invalid, I18n.t("templates.errors.live_child")
      end
    end
    raise BoardExtension::Invalid, I18n.t("member_themes.active") if @installed.offered?
    raise BoardExtension::Invalid, I18n.t("replacement.active") if @installed.active?
  end

  def verifier = Rails.application.message_verifier("extension-replacement")
  def purpose(actor) = "#{actor.id}:#{@installed.id}"
  def review = [@installed.revision, @file_digest]
end
