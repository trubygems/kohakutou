# What a slimmer OpenSSL could break. Run as an app, by test/run.sh and experiments.
require 'openssl'
require 'socket'
require 'net/http'
require 'digest'
require 'securerandom'

def check(name)
  r = yield
  puts "ok    #{name}: #{r}"
rescue Exception => e
  puts "FAIL  #{name}: #{e.class}: #{e.message[0, 160]}"
  $failed = true
end

def cert_for(key, sig)
  c = OpenSSL::X509::Certificate.new
  c.version = 2; c.serial = 1; c.public_key = key
  c.subject = c.issuer = OpenSSL::X509::Name.parse('/CN=localhost')
  c.not_before = Time.now - 60; c.not_after = Time.now + 3600
  ef = OpenSSL::X509::ExtensionFactory.new(c, c)
  c.add_extension(ef.create_extension('basicConstraints', 'CA:TRUE', true))
  c.add_extension(ef.create_extension('subjectAltName', 'DNS:localhost,IP:127.0.0.1'))
  c.sign(key, sig)
  c
end

def https(key, cert, min: nil, max: nil, groups: nil)
  ctx = OpenSSL::SSL::SSLContext.new
  ctx.cert = cert; ctx.key = key
  ctx.min_version = min if min
  ctx.max_version = max if max
  tcp = TCPServer.new('127.0.0.1', 0)
  ssl = OpenSSL::SSL::SSLServer.new(tcp, ctx)
  version = nil; cipher = nil
  t = Thread.new do
    s = ssl.accept
    version = s.ssl_version; cipher = s.cipher[0]
    s.readpartial(4096)
    s.write "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi"
    s.close
  end
  store = OpenSSL::X509::Store.new; store.add_cert(cert)
  http = Net::HTTP.new('localhost', tcp.addr[1])
  http.use_ssl = true; http.cert_store = store; http.verify_mode = OpenSSL::SSL::VERIFY_PEER
  http.open_timeout = http.read_timeout = 5
  body = http.get('/').body
  t.join(5)
  raise "body #{body}" unless body == 'hi'
  "#{version} #{cipher}"
end

puts OpenSSL::OPENSSL_LIBRARY_VERSION
check('sha256') { OpenSSL::Digest.new('SHA256').hexdigest('x')[0, 8] }
check('sha1') { OpenSSL::Digest.new('SHA1').hexdigest('x')[0, 8] }
check('md5') { OpenSSL::Digest.new('MD5').hexdigest('x')[0, 8] }
check('Digest::SHA256') { Digest::SHA256.hexdigest('x')[0, 8] }
check('hmac') { OpenSSL::HMAC.hexdigest('SHA256', 'k', 'x')[0, 8] }
check('aes-256-gcm') { c = OpenSSL::Cipher.new('aes-256-gcm').encrypt; c.key = "\0" * 32; c.iv = "\0" * 12; (c.update('x') + c.final).size }
check('aes-128-cbc') { c = OpenSSL::Cipher.new('aes-128-cbc').encrypt; c.key = "\0" * 16; c.iv = "\0" * 16; (c.update('x') + c.final).size }
check('chacha20-poly1305') { c = OpenSSL::Cipher.new('chacha20-poly1305').encrypt; c.key = "\0" * 32; c.iv = "\0" * 12; (c.update('x') + c.final).size }
check('securerandom') { SecureRandom.hex(4).size }
check('pbkdf2') { OpenSSL::KDF.pbkdf2_hmac('p', salt: 's', iterations: 10, length: 16, hash: 'SHA256').size }
rsa = ec = nil
check('rsa keygen') { rsa = OpenSSL::PKey::RSA.new(2048); rsa.n.num_bits }
check('ec keygen') { ec = OpenSSL::PKey::EC.generate('prime256v1'); ec.group.curve_name }
check('ed25519') { OpenSSL::PKey.generate_key('ED25519').oid }
check('pem round trip') { OpenSSL::PKey.read(rsa.to_pem).n == rsa.n }
check('tls 1.3 rsa') { https(rsa, cert_for(rsa, 'SHA256')) }
check('tls 1.3 ec') { https(ec, cert_for(ec, 'SHA256')) }
check('tls 1.2 rsa') { https(rsa, cert_for(rsa, 'SHA256'), max: OpenSSL::SSL::TLS1_2_VERSION) }
check('tls 1.2 ec') { https(ec, cert_for(ec, 'SHA256'), max: OpenSSL::SSL::TLS1_2_VERSION) }
puts($failed ? 'tls check FAILED' : 'tls check passed')
