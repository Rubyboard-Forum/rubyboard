class Admin::ProfileFieldsController < Admin::BaseController
  before_action :load_field, only: %i[edit update destroy]

  def index
    @fields = ProfileField.order(:id)
    @counts = ProfileValue.group(:profile_field_id).count
    @field ||= ProfileField.new
  end

  def create
    @field = ProfileField.new
    save_field(:index, :created)
  end

  def edit
    @count = @field.profile_values.count
  end

  def update
    return changed if submitted_secret(:revision) != @field.lock_version.to_s

    save_field(:edit, :saved)
  end

  def destroy
    @field.with_lock do
      return changed if submitted_secret(:revision) != @field.lock_version.to_s
      if submitted_secret(:confirm_name) == @field.name
        @field.destroy!
        redirect_to admin_profile_fields_path, notice: t("club_fields.deleted"), status: :see_other
      else
        redirect_to edit_admin_profile_field_path(@field), alert: t("club_fields.confirm_exact"), status: :see_other
      end
    end
  end

  private

  def load_field
    @field = ProfileField.find(params[:id])
  end

  def save_field(view, notice)
    attributes = params.expect(profile_field: %i[name hint audience in_posts])
    raise ActionController::BadRequest if attributes.key?(:in_posts) && !%w[0 1].include?(attributes[:in_posts])

    @field.configure!(attributes)
    redirect_to admin_profile_fields_path, notice: t("club_fields.#{notice}"), status: :see_other
  rescue ActiveRecord::StaleObjectError
    changed
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    @field.errors.add(:name, :taken) if @field.errors.empty?
    view == :edit ? edit : index
    render view, status: :unprocessable_content
  end

  def changed
    redirect_to edit_admin_profile_field_path(@field), alert: t("club_fields.changed"), status: :see_other
  end
end
