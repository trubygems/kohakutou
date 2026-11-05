# Pact through the Rust core, as a single binary: the pact-ffi gem and libpact_ffi are linked in.
#   pactffi version
#   pactffi roundtrip <dir holding the broker and client binaries>   the end-to-end check
require 'json'; require 'net/http'; require 'socket'; require 'tmpdir'
require 'pact/ffi'; require 'pact/ffi/http_consumer'; require 'pact/ffi/mock_server'; require 'pact/ffi/verifier'

CONSUMER = 'KohConsumer'; PROVIDER = 'KohProvider'; GREETING = { 'greeting' => 'hello' }

# Records what a consumer expects by talking to the mock server in libpact_ffi, and writes the pact.
def write_pact(dir)
  pact = PactFfi::HttpConsumer.new_pact(CONSUMER, PROVIDER)
  i = PactFfi::HttpConsumer.new_interaction(pact, 'a request for a greeting')
  PactFfi::HttpConsumer.upon_receiving(i, 'a request for a greeting')
  PactFfi::HttpConsumer.with_request(i, 'GET', '/greeting')
  PactFfi::HttpConsumer.response_status(i, 200)
  PactFfi::HttpConsumer.with_body(i, 1, 'application/json', GREETING.to_json)
  port = PactFfi::MockServer.create_for_transport(pact, '127.0.0.1', 0, 'http', nil)
  raise "mock server failed: #{port}" unless port > 0
  body = JSON.parse(Net::HTTP.get(URI("http://127.0.0.1:#{port}/greeting")))
  raise "mock server answered #{body}" unless body == GREETING
  raise PactFfi::MockServer.mismatches(port) unless PactFfi::MockServer.matched(port)
  rc = PactFfi::MockServer.write_pact_file(port, dir, false)
  raise "write_pact_file: #{rc}" unless rc == 0
  PactFfi::MockServer.cleanup(port)
end

def verify(provider_port, broker, version)
  v = PactFfi::Verifier.new_for_application('kohakutou', '1')
  PactFfi::Verifier.set_provider_info(v, PROVIDER, 'http', '127.0.0.1', provider_port, '/')
  PactFfi::Verifier.set_verification_options(v, 0, 5000)
  PactFfi::Verifier.set_publish_options(v, version, nil, nil, 0, 'main')
  PactFfi::Verifier.broker_source(v, broker, nil, nil, nil)
  PactFfi::Verifier.execute(v)
ensure
  PactFfi::Verifier.shutdown(v) if v
end

# A provider in its own process: the verifier holds the GVL while it runs.
def serve(port, body)
  s = TCPServer.new('127.0.0.1', port)
  loop do
    c = s.accept
    while (l = c.gets) && l != "\r\n"; end
    c.write "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
    c.close
  end
end

def roundtrip(bin_dir)
  ext = Gem.win_platform? ? '.exe' : ''
  broker_bin = File.join(bin_dir, "broker#{ext}"); client_bin = File.join(bin_dir, "client#{ext}"); me = File.join(bin_dir, "pactffi#{ext}")
  bport = 19394; pport = 19395; broker = "http://127.0.0.1:#{bport}"; failed = 0; pids = []
  check = lambda do |name, ok|
    puts "#{ok ? 'ok   ' : 'FAIL '} #{name}"; failed += 1 unless ok
  end
  client = ->(*a) { system(client_bin, *a, '--broker-base-url', broker, out: File::NULL) }
  provider = lambda do |mode|
    pid = spawn(me, 'provider', pport.to_s, mode); pids << pid
    50.times { begin TCPSocket.new('127.0.0.1', pport).close; break; rescue SystemCallError; sleep 0.1 end }
    pid
  end
  stop = ->(pid) { Process.kill(:KILL, pid); Process.wait(pid); pids.delete(pid) }
  Dir.mktmpdir('koh-ffi') do |dir|
    check['library version', PactFfi.version == '0.5.8'] rescue check['library version', false]
    write_pact(dir)
    pact = Dir["#{dir}/*.json"].first
    check['consumer test wrote a pact', pact && JSON.parse(File.read(pact))['interactions'].size == 1]
    pids << spawn({ 'PORT' => bport.to_s, 'PACT_BROKER_DATABASE_NAME' => "#{dir}/b.sqlite3" }, broker_bin, out: "#{dir}/broker.log", err: [:child, :out])
    300.times { begin break if Net::HTTP.get_response(URI("#{broker}/diagnostic/status/heartbeat")).code == '200'; rescue SystemCallError; end; sleep 0.1 }
    check['client publishes the pact', client[ 'publish', pact, '--consumer-app-version', '1.0.0', '--branch', 'main']]
    check['can-i-deploy refuses before verification', !client['can-i-deploy', '--pacticipant', CONSUMER, '--version', '1.0.0', '--pacticipant', PROVIDER, '--latest']]
    p1 = provider['broken']
    check['verifier fails a broken provider', verify(pport, broker, '1.9.9') == PactFfi::Verifier::Response['VERIFICATION_FAILED']]
    stop[p1]
    check['can-i-deploy refuses the broken provider', !client['can-i-deploy', '--pacticipant', CONSUMER, '--version', '1.0.0', '--pacticipant', PROVIDER, '--version', '1.9.9']]
    p2 = provider['good']
    check['verifier passes the provider', verify(pport, broker, '2.0.0') == PactFfi::Verifier::Response['VERIFICATION_SUCCESSFUL']]
    stop[p2]
    check['can-i-deploy allows it', client['can-i-deploy', '--pacticipant', CONSUMER, '--version', '1.0.0', '--pacticipant', PROVIDER, '--version', '2.0.0']]
  ensure
    pids.each { |p| Process.kill(:KILL, p) rescue nil; Process.wait(p) rescue nil }
  end
  puts failed == 0 ? 'round trip passed' : "round trip: #{failed} failed"
  exit(failed == 0)
end

case ARGV[0]
when 'version' then puts PactFfi.version
when 'provider' then serve(ARGV[1].to_i, (ARGV[2] == 'good' ? GREETING : { 'greeting' => 'wrong' }).to_json)
when 'roundtrip' then roundtrip(ARGV[1])
else abort 'usage: pactffi version | roundtrip <bin dir>'
end
