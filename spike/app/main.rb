# frozen_string_literal: true
R = []
def t(name) = (R << [name, (begin; yield.inspect[0, 70]; rescue Exception => e; "FAIL #{e.class}: #{e.message[0,90]}"; end)])
t('ruby') { RUBY_DESCRIPTION[0, 30] }
t('__FILE__') { __FILE__ }
t('__dir__') { __dir__ }
t('require_relative') { require_relative 'lib/helper'; Helper.hi }
t('required __FILE__') { Helper::FILE }
t('locals do not leak') { defined?(leaked_local).nil? }
t('refinement not leaked') { 'a'.respond_to?(:shout) == false && (begin; 'a'.shout; false; rescue NoMethodError; true; end) }
t('frozen magic comment') { 'x'.frozen? }
t('autoload by name') { autoload(:AutoThing, 'auto_thing'); AutoThing.ok }
t('autoload by abs path') { Object.autoload(:AutoAbs, File.join(__dir__, 'lib/nope')); Object.autoload?(:AutoAbs) }
t('data file beside source') { File.read(File.join(__dir__, 'data.txt')).strip }
t('Dir.glob own source') { Dir[File.join(__dir__, 'lib/*.rb')].size }
%w[openssl zlib json yaml psych digest socket set time date csv erb optparse logger uri net/http securerandom stringio pathname tempfile fileutils monitor ripper strscan etc io/console bigdecimal racc rbconfig rubygems bundler objspace coverage].each do |l|
  t("require #{l}") { require l; true }
end
t('openssl works') { [OpenSSL::OPENSSL_VERSION, OpenSSL::Digest::SHA256.hexdigest('x')[0, 8]] }
t('openssl ca paths') { OpenSSL::X509::DEFAULT_CERT_FILE }
t('zlib works') { Zlib.inflate(Zlib.deflate('ok')) }
t('yaml round trip') { YAML.load(YAML.dump('a' => 1)) }
t('encoding transcode') { "é".encode('Shift_JIS', undef: :replace).encoding.to_s + '/' + "é".encode('UTF-16LE').bytes.inspect }
t('fork + thread') { r, w = IO.pipe; pid = fork { w.write 'kid'; exit! }; Process.wait(pid); w.close; [r.read, Thread.new { 1 }.value] }
t('Gem::Version') { Gem::Version.new('1.2') > Gem::Version.new('1.1') }
t('rack') { require 'rack'; s, = Rack::MockRequest.new(->(_e) { [200, {}, ['hi']] }).get('/').status; s }
t('thor') { require 'thor'; Class.new(Thor) { def self.exit_on_failure? = false }.name.nil? }
t('sinatra/base') { require 'sinatra/base'; a = Class.new(Sinatra::Base) { set :environment, :test; get('/') { 'sin' } }; Rack::MockRequest.new(a).get('/').body }
t('activesupport') { require 'active_support'; require 'active_support/core_ext/string'; 'foo_bar'.camelize }
t('zeitwerk') { require 'zeitwerk'; l = Zeitwerk::Loader.new; l.push_dir(File.join(__dir__, 'lib')); l.setup; ZwThing.ok }
t('bcrypt (native)') { require 'bcrypt'; BCrypt::Password.create('s', cost: 4) == 's' }
t('nio4r (native)') { require 'nio'; NIO::Selector.new.backend }
t('puma serves http') do
  require 'puma'; require 'puma/server'; require 'net/http'
  srv = Puma::Server.new(->(_e) { [200, {}, ['from-puma']] }, nil, { log_writer: Puma::LogWriter.null })
  port = srv.add_tcp_listener('127.0.0.1', 0).addr[1]; srv.run
  b = Net::HTTP.get(URI("http://127.0.0.1:#{port}/")); srv.stop(true); b
end
t('real File from db') { File.open(File.join(__dir__, 'data.txt')) { |f| [f.class, f.fileno.is_a?(Integer), f.read.strip] } }
t('write to db rejected') { File.open(File.join(__dir__, 'data.txt'), 'w') { } rescue $!.class }
t('concurrent require') { 8.times.map { Thread.new { require 'tsort'; TSort } }.map(&:value).uniq.size }
t('sinatra via puma') do
  require 'sinatra/base'; require 'puma/server'; require 'net/http'; require 'json'
  app = Class.new(Sinatra::Base) { set :host_authorization, { permitted_hosts: [] }; get('/hi/:n') { content_type :json; { hello: params[:n], ruby: RUBY_VERSION }.to_json } }
  srv = Puma::Server.new(app, nil, { log_writer: Puma::LogWriter.null })
  port = srv.add_tcp_listener('127.0.0.1', 0).addr[1]; srv.run
  b = Net::HTTP.get(URI("http://127.0.0.1:#{port}/hi/crate")); srv.stop(true); b
end
t('activesupport inflect') { require 'active_support'; require 'active_support/core_ext/string/inflections'; 'crate_box'.camelize }
t('__FILE__ == $0') { __FILE__ == $0 }
t('DATA') { DATA.read.strip }
t('Dir.chdir + relative') { Dir.chdir(__dir__) { [Dir.pwd, File.read('data.txt').strip] } }
t('sinatra view') { require 'sinatra/base'; require 'rack/mock'; d = __dir__; c = Class.new(Sinatra::Base) { set :views, d; set :host_authorization, { permitted_hosts: [] }; get('/') { erb :v } }; Rack::MockRequest.new(c).get('/').body.strip }
t('ARGV / $0') { [ARGV, $0] }
w = R.map { |n, _| n.size }.max
R.each { |n, v| puts "#{n.ljust(w)}  #{v}" }
fails = R.count { |_, v| v.start_with?('"FAIL', 'FAIL') }
puts "---- #{R.size - fails} ok, #{fails} failed"
__END__
from-data-section
