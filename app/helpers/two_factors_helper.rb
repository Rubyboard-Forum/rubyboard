require "rqrcode_core"

module TwoFactorsHelper
  # The image and the manual key belong to the same short-lived challenge.
  # Keep the provisioning URI out of HTTP requests, logs and image caches.
  def authenticator_qr(key, member)
    issuer = board_config.name.tr(":", " ").squish.presence || "RubyBoard"
    account = member.name.tr(":", " ").squish
    uri = ROTP::TOTP.new(key, issuer: issuer).provisioning_uri(account)
    matrix = RQRCodeCore::QRCode.new(uri, level: :m)
    # Leave an unprinted border four modules wide on all sides.
    size = matrix.module_count + 8
    squares = +""
    matrix.modules.each_with_index do |row, y|
      row.each_with_index do |dark, x|
        squares << "M#{x + 4} #{y + 4}h1v1h-1z" if dark
      end
    end

    tag.svg(viewBox: "0 0 #{size} #{size}", class: "authenticator-qr", role: "img",
      aria: { label: t("account_flow.second_factor.qr_label") }) do
      safe_join([tag.rect(width: size, height: size, fill: "white"), tag.path(d: squares, fill: "black")])
    end
  end
end
