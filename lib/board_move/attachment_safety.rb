module BoardMove
  module AttachmentSafety
    ACTIVE_EXTENSIONS = %w[html htm xhtml shtml mhtml mht svg svgz php php3 php4 php5 php7 php8 phtml phar
      asp aspx jsp cgi pl rb py sh bash zsh fish ksh cmd bat ps1 psd1 psm1 exe com dll scr msi msp app
      jar class wasm js jse mjs cjs jsx ts tsx vb vbs vbe wsf wsh hta sct lnk reg desktop apk ipa
      dylib so elf sys drv ocx deb rpm dmg css swf docm xlsm pptm dotm xlam ppam].freeze

    module_function

    def active_file?(name, bytes)
      return true if name.to_s.match?(/[[:cntrl:]\u2028\u2029]/)
      extensions = name.downcase.split(/[.\/\\]/).drop(1).map(&:strip)
      return true if extensions.any? { |extension| ACTIVE_EXTENSIONS.include?(extension) }
      return true if bytes.start_with?("MZ".b, "\x7fELF".b, "\xfe\xed\xfa\xce".b, "\xce\xfa\xed\xfe".b,
        "\xfe\xed\xfa\xcf".b, "\xcf\xfa\xed\xfe".b, "\xca\xfe\xba\xbe".b, "\0asm".b)
      # Released archives and documents are retained as opaque downloads.
      # They are not opened or unpacked to inspect their internal content.
      return false if bytes.start_with?("PK\x03\x04".b, "PK\x05\x06".b, "PK\x07\x08".b, "\x1f\x8b".b,
        "7z\xbc\xaf\x27\x1c".b, "Rar!\x1a\x07".b, "%PDF-".b, "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1".b)
      prefix = bytes.byteslice(0, 8192)
      if prefix.start_with?("\xff\xfe".b, "\xfe\xff".b)
        encoding = prefix.start_with?("\xff\xfe".b) ? "UTF-16LE" : "UTF-16BE"
        prefix = prefix.byteslice(2..).force_encoding(encoding).encode("UTF-8", invalid: :replace, undef: :replace)
      else
        prefix = prefix.force_encoding("UTF-8").scrub.delete_prefix("\uFEFF")
      end
      prefix.lstrip.start_with?("#!") ||
        prefix.match?(/<(?:\?php\b|\?=|!doctype\s+html\b|html\b|script\b|svg\b|iframe\b)/i)
    end
  end
end
