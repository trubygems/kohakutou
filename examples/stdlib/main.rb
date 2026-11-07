# Every part of Ruby's standard library with native code that apps commonly reach for.
require 'digest'; require 'openssl'; require 'json'; require 'yaml'; require 'zlib'; require 'date'; require 'time'
require 'socket'; require 'stringio'; require 'strscan'; require 'erb'; require 'ripper'; require 'etc'; require 'io/console'; require 'fcntl'
puts Digest::SHA256.hexdigest('x')
c = OpenSSL::Cipher.new('aes-128-gcm').encrypt; key = "k" * 16; c.key = key; iv = c.random_iv; c.auth_data = ''
data = c.update('secret') + c.final; tag = c.auth_tag
d = OpenSSL::Cipher.new('aes-128-gcm').decrypt; d.key = key; d.iv = iv; d.auth_tag = tag; d.auth_data = ''
puts d.update(data) + d.final
puts File.exist?(ENV['SSL_CERT_FILE']) || File.exist?('/__koh__/__cacert.pem')
puts JSON.generate(JSON.parse('{"a":[1,2]}'))
puts YAML.load("a: [1, 2]\n").inspect
puts Zlib.inflate(Zlib.deflate('zlib'))
puts Date.new(2026, 11, 5).strftime('%A') + ' ' + Time.utc(2026, 11, 5).iso8601
s = TCPServer.new('127.0.0.1', 0); t = Thread.new { x = s.accept; x.write('socket'); x.close }
puts TCPSocket.new('127.0.0.1', s.addr[1]).read; t.join
puts StringScanner.new('strscan').scan(/\w+/)
puts ERB.new('<%= 1 + 1 %>').result
puts Ripper.sexp('1').first
puts "café".encode('UTF-16LE').bytesize, "あ".encode('Shift_JIS').bytes.inspect
