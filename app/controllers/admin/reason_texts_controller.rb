class Admin::ReasonTextsController < Admin::BaseController
  rate_limit to: 8, within: 10.minutes, by: -> { current_member.id }

  def show
    record = ImportedReasonRecord.definitions.find(params.fetch(:id))
    file = Tempfile.create("rubyboard-reason", binmode: true)
    File.unlink(file.path)
    record.write_description(file)
    file.rewind
    send_file_headers!(filename: "rubyboard-reason-#{record.id}.txt", type: "text/plain; charset=utf-8", disposition: "attachment")
    response.headers["Content-Length"] = file.size.to_s
    response.headers["Cache-Control"] = "private, no-store"
    self.response_body = PrivateDownload.new(file)
  rescue StandardError
    file&.close
    raise
  end
end
