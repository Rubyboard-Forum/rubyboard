module ReportReasonEditor
  private

  def reason_attributes
    fields = params.expect(report_reason: %i[label position enabled require_details])
    %i[enabled require_details].each do |key|
      fields[key] = fields[key] == "1" if fields.key?(key)
    end
    fields
  end

  def write_reason
    ReportReason.uncached do
      ReportReason.transaction do
        raise ForumWrite::Forbidden unless ForumAccess.new(current_member).owner?
        yield
      end
    end
  end

  def invalid_reason(view)
    @reason.errors.add(:label, :taken) if @reason.errors.empty?
    render view, status: :unprocessable_content
  end
end
