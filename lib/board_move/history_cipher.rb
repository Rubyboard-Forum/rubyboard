require "openssl"
require "base64"
require "securerandom"

module BoardMove
  # The same offline key protects the historical section of the transfer
  # and the separate table on a PHP host. Rails uses its own database keys.
  class HistoryCipher
    FORMAT = "rubyboard-history/1"
    MAX_BYTES = 640 * 1024

    def self.generate(path)
      BoardTransfer.new_file(path) do |file|
        file.puts(SecureRandom.hex(32))
        file.flush
        file.fsync
      end
    end

    def self.load!(path = ENV["HISTORY_KEY_FILE"], outside: [])
      raise Invalid, "Set HISTORY_KEY_FILE to the private history key" if path.to_s.empty?
      file = Pathname.new(path)
      unless file.absolute? && file.realpath == file && file.file? && file.stat.owned? &&
          file.stat.nlink == 1 && (file.stat.mode & 0o077).zero? && file.parent.stat.owned? &&
          (file.parent.stat.mode & 0o077).zero? && file.size.between?(64, 65) &&
          file.ascend.none? { |dir| dir.basename.to_s == "public" || outside.include?(dir) }
        raise Invalid, "Use a separate private history key outside the web root and transfer"
      end
      text = file.binread(66).chomp
      raise Invalid, "Invalid history key" unless /\A[a-f0-9]{64}\z/.match?(text)
      new([text].pack("H*"))
    rescue SystemCallError
      raise Invalid, "Cannot open the private history key"
    end

    def initialize(key)
      @key = key
    end

    def seal(fields, context)
      plain = JSON.generate(fields)
      raise Invalid, "Oversized historical record" if plain.bytesize > MAX_BYTES
      cipher = OpenSSL::Cipher.new("aes-256-gcm").encrypt
      cipher.key = @key
      iv = cipher.random_iv
      cipher.auth_data = JSON.generate([FORMAT, *context])
      bytes = cipher.update(plain) + cipher.final
      Base64.strict_encode64(iv + cipher.auth_tag(16) + bytes)
    end

    def open(token, context)
      raise Invalid, "Invalid historical record" unless token.is_a?(String) && token.bytesize <= 900_000
      bytes = Base64.strict_decode64(token)
      raise Invalid, "Invalid historical record size" unless bytes.bytesize.between?(29, MAX_BYTES + 28)
      cipher = OpenSSL::Cipher.new("aes-256-gcm").decrypt
      cipher.key = @key
      cipher.iv = bytes.byteslice(0, 12)
      cipher.auth_tag = bytes.byteslice(12, 16)
      cipher.auth_data = JSON.generate([FORMAT, *context])
      plain = cipher.update(bytes.byteslice(28..)) + cipher.final
      JSON.parse(plain, max_nesting: 4, allow_duplicate_key: false)
    rescue ArgumentError, OpenSSL::Cipher::CipherError, JSON::ParserError
      raise Invalid, "History key or record does not match"
    end
  end
end
