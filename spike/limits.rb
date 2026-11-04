require 'timeout'
def t(n); r = begin; Timeout.timeout(15) { yield }.inspect; rescue Exception => e; "FAIL #{e.class}: #{e.message[0,80]}"; end; puts "#{n.ljust(26)} #{r[0,110]}"; end
A = '/__crate__/app/data.txt'
t('__FILE__ == $0 idiom') { [$0, $PROGRAM_NAME] }
t('IO.read') { IO.read(A).strip }
t('IO.readlines') { IO.readlines(A).size }
t('File.foreach') { File.foreach(A).first.strip }
t('File.stat') { File.stat(A).size }
t('File.mtime') { File.mtime(A).class }
t('File.new') { File.new(A).read.strip }
t('Kernel#open') { open(A) { |f| f.read.strip } }
t('Pathname#read') { require 'pathname'; Pathname(A).read.strip }
t('Pathname#exist?') { Pathname(A).exist? }
t('Pathname children') { Pathname('/__crate__/app').children.size }
t('Dir.chdir') { Dir.chdir('/__crate__/app') { Dir.pwd } }
t('File.expand_path') { File.expand_path('x', '/__crate__/app') }
t('Dir.glob base:') { Dir.glob('*.txt', base: '/__crate__/app') }
t('Dir["**/*.rb"]') { Dir['/__crate__/app/**/*.rb'].size }
t('RbConfig.ruby') { require 'rbconfig'; RbConfig.ruby }
t('spawn self') { IO.popen(['/proc/self/exe', '-v'], &:read)[0,40] }
t('Gem without require') { defined?(Gem).inspect }
t('Gem.loaded_specs') { require 'rubygems'; Gem.loaded_specs.size }
t('gem spec lookup') { Gem::Specification.find_by_name('rack').version.to_s }
t('openssl ca_file vfs') { require 'openssl'; s = OpenSSL::X509::Store.new; s.add_file('/__crate__/app/cacert.pem'); :loaded }
t('https, CA from db') { require 'net/http'; h = Net::HTTP.new('rubygems.org', 443); h.use_ssl = true; h.ca_file = '/__crate__/app/cacert.pem'; h.get('/').code }
t('getaddrinfo musl') { require 'socket'; Addrinfo.getaddrinfo('localhost', 80).size }
t('Etc.getlogin') { require 'etc'; Etc.getpwuid&.name }
t('encodings') { Encoding.name_list.size }
t('timezone') { Time.now.zone }
#t('sinatra view') { require 'sinatra/base'; require 'rack/mock'; c = Class.new(Sinatra::Base) { set :views, '/__crate__/app'; set :host_authorization, { permitted_hosts: [] }; get('/') { erb :v } }; Rack::MockRequest.new(c).get('/').status }
t('RubyVM yjit') { [defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?, defined?(RubyVM::ZJIT).inspect] }
t('peak') { File.read('/proc/self/status')[/VmHWM:\s+(\d+)/, 1] + ' kB' }
