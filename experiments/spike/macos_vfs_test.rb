p __FILE__, __dir__
p Dir.glob('/__koh__/app/*')
p Dir.glob('/__koh__/gems/*/lib/*.rb').size
p Dir.glob('**/*.rb', base: '/__koh__/app')
p Dir['/__koh__/gems/rake-*/lib/rake/{task,dsl_definition}.rb'].size
p Dir.children('/__koh__/app')
p File.directory?('/__koh__/app'), File.file?('/__koh__/app/main.rb'), File.size('/__koh__/app/main.rb'), File.stat('/__koh__/app/main.rb').mode.to_s(8)
p File.realpath('/__koh__/app/main.rb'), File.expand_path('../x', '/__koh__/app')
Dir.chdir('/__koh__/app') { p Dir.pwd, File.exist?('main.rb'), File.read('main.rb').size, Dir.glob('*') }
p Dir.pwd
begin; File.write('/__koh__/app/x','y'); rescue SystemCallError => e; p e.class; end
begin; File.read('/__koh__/nope'); rescue SystemCallError => e; p e.class; end
p File.read('/__koh__/app/main.rb').encoding
require 'openssl'; p OpenSSL::VERSION, OpenSSL::Digest::SHA256.hexdigest('x')[0,8]
require 'net/http'; require 'yaml'; p YAML.load('a: 1')
p Gem::Specification.find_by_name('rake').version.class
pid = fork { p [:child, File.exist?('/__koh__/app/main.rb')] }; Process.wait pid
t = Time.now; 2000.times { File.read('/__koh__/app/main.rb') }; puts "vopen+read: #{((Time.now-t)/2000*1e6).round} us"
t = Time.now; 2000.times { File.read('/etc/hosts') }; puts "real file open+read: #{((Time.now-t)/2000*1e6).round} us"
