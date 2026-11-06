# No loader: the db is a filesystem, so Ruby's own require, autoload and script loading just work.
# expand_path gives Windows its drive letter, without which autoload can't tell a file is already loading.
$LOAD_PATH.replace(File.read('/__koh__/__load_path').split("\n").map { |p| File.expand_path("/__koh__/#{p}") })
module Kernel; def gem(*) = false; private :gem; end
autoload(:Gem, 'rubygems')  # rubygems_hook.rb tells it where the gems are, without touching the environment
# Both OpenSSL and Rust TLS libraries honour this, and a user's own setting wins.
ENV['SSL_CERT_FILE'] ||= '/__koh__/__cacert.pem' if File.exist?('/__koh__/__cacert.pem')
