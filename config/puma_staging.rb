require_relative "../ops/staging/instance"

stage = Staging::Instance.new
stage.activate!
environment "staging"
workers 0
threads 1, 3
quiet
http_content_length_limit 6 * 1024 * 1024
ssl_bind "127.0.0.1", stage.port, key: stage.key("tls.pem").to_s, cert: stage.certificate.to_s, no_tlsv1_1: true
