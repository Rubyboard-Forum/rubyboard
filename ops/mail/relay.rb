require "openssl"
require "socket"
require "base64"
require "net/smtp"
require "timeout"

module MailRehearsal
  BOARD = "board.example.test"
  HOST = "smtp.example.test"
  USER = "board"
  FROM = "board@example.test"
  READER = "reader@example.test"

  # One synchronous session per expected message. No relay, forwarding,
  # external DNS, message files or credential logging.
  class Relay
    def initialize(password)
      @password = password
      @key = OpenSSL::PKey::RSA.new(2048)
      @root = certificate("Temporary rehearsal CA")
      @trusted = context(HOST)
      @mismatch = context("wrong.example.test")
    end

    def open
      TCPServer.open("127.0.0.1", 0) do |listener|
        @listener = listener
        port = listener.local_address.ip_port
        # Keep the mail gem's TLS negotiation, hostname and verification
        # untouched. Replace only the endpoint used to open the TCP socket.
        raise "Check the installed net-smtp version." unless Net::SMTP.private_method_defined?(:tcp_socket)
        Net::SMTP.prepend(Module.new do
          define_method(:tcp_socket) do |address, configured_port|
            raise "Unexpected mail endpoint." unless address == HOST && configured_port == 587
            TCPSocket.open("127.0.0.1", port)
          end
          private :tcp_socket
        end)
        yield
      end
    end

    def trust_ca
      OpenSSL::SSL::SSLContext::DEFAULT_CERT_STORE.add_cert(@root)
    end

    def capture(mode = :accept)
      worker = Thread.new do
        Thread.current.report_on_exception = false
        Timeout.timeout(12) do
          client = @listener.accept
          session(client, mode)
        ensure
          client&.close
        end
      end
      yield
      worker.value
    ensure
      worker&.kill&.join if worker&.alive?
    end

    private

    def certificate(name, key = @key)
      cert = OpenSSL::X509::Certificate.new
      cert.version = 2
      cert.serial = SecureRandom.random_number(2**126) + 1
      cert.subject = OpenSSL::X509::Name.parse("/CN=#{name}")
      cert.issuer = @root ? @root.subject : cert.subject
      cert.not_before = Time.now - 60
      cert.not_after = Time.now + 3600
      cert.public_key = key.public_key
      extensions = OpenSSL::X509::ExtensionFactory.new
      extensions.subject_certificate = cert
      extensions.issuer_certificate = @root || cert
      cert.add_extension(extensions.create_extension("basicConstraints", @root ? "CA:FALSE" : "CA:TRUE", true))
      cert.add_extension(extensions.create_extension("keyUsage", @root ? "digitalSignature,keyEncipherment" : "keyCertSign", true))
      if @root
        cert.add_extension(extensions.create_extension("subjectAltName", "DNS:#{name}"))
        cert.add_extension(extensions.create_extension("extendedKeyUsage", "serverAuth"))
      end
      cert.sign(@key, OpenSSL::Digest::SHA256.new)
      cert
    end

    def context(host)
      context = OpenSSL::SSL::SSLContext.new
      context.key = OpenSSL::PKey::RSA.new(2048)
      context.cert = certificate(host, context.key)
      context
    end

    def expect(socket, command)
      raise "Unexpected SMTP command." unless socket.gets("\n", 4096)&.chomp == command
    end

    def session(socket, mode)
      socket.write("220 #{HOST} ready\r\n")
      expect(socket, "EHLO #{BOARD}")
      if mode == :no_tls
        socket.write("250 AUTH PLAIN\r\n")
        raise "Expected disconnect before AUTH." if socket.gets("\n", 4096)
        return
      end
      socket.write("250-#{HOST}\r\n250 STARTTLS\r\n")
      expect(socket, "STARTTLS")
      socket.write("220 Begin TLS\r\n")
      tls = OpenSSL::SSL::SSLSocket.new(socket, mode == :mismatch ? @mismatch : @trusted)
      begin
        tls.accept
      rescue OpenSSL::SSL::SSLError
        return if %i[mismatch untrusted].include?(mode)
        raise
      end
      raise "Invalid certificate accepted." if %i[mismatch untrusted].include?(mode)
      expect(tls, "EHLO #{BOARD}")
      tls.write("250-#{HOST}\r\n250 AUTH PLAIN\r\n")
      expect(tls, "AUTH PLAIN " + Base64.strict_encode64("\0#{USER}\0#{@password}"))
      tls.write("235 OK\r\n")
      expect(tls, "MAIL FROM:<#{FROM}>")
      tls.write("250 OK\r\n")
      expect(tls, "RCPT TO:<#{READER}>")
      tls.write("250 OK\r\n")
      expect(tls, "DATA")
      tls.write("354 Send mail\r\n")
      raw = +""
      loop do
        line = tls.gets("\n", 4096)
        raise "Incomplete SMTP data." if !line || raw.bytesize > 65_536
        break if line == ".\r\n"
        raw << line.delete_prefix(".")
      end
      tls.write(mode == :defer ? "451 Try later\r\n" : "250 Queued\r\n")
      quit = tls.gets("\n", 4096)
      tls.write("221 Bye\r\n") if quit&.chomp == "QUIT"
      Mail.read_from_string(raw)
    ensure
      tls&.close
    end
  end
end
