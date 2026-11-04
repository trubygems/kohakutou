# usage: pack.rb out.db  -- collects stdlib, gems and app, recording require_paths
require 'rbconfig'; require 'rubygems'; require 'find'
out, gem_home, app = ARGV
files = {}
add = ->(dir, prefix) { next unless File.directory?(dir)
  Find.find(dir) { |f| next unless File.file?(f); next if f =~ /\.(o|a|so|c|h|cc|cpp|gemspec)\z/
    files["#{prefix}/#{f.delete_prefix(dir + '/')}"] = f } }
lp = []
add[RbConfig::CONFIG['rubylibdir'], 'stdlib']; lp << 'stdlib'
add[RbConfig::CONFIG['archdir'], 'stdlib-arch']; lp << 'stdlib-arch'
[Gem.default_dir, gem_home].each do |home|
  Dir["#{home}/specifications/**/*.gemspec"].each do |sf|
    s = Gem::Specification.load(sf) or next
    next if %w[json prism].include?(s.name) && home == gem_home  # stdlib's static json wins
    base = "#{home}/gems/#{s.full_name}"
    s.require_paths.each { |rp| next if rp.start_with?('/') || rp.include?('extensions')
      add["#{base}/#{rp}", "gems/#{s.full_name}/#{rp}"]; lp << "gems/#{s.full_name}/#{rp}" }
  end
end
add[app, 'app']; lp.unshift('app/lib')
File.write('/tmp/__lp', lp.uniq.join("\n"))
sql = +"create table files(path text primary key, contents blob) without rowid;\nbegin;\n"
files.each { |k, f| sql << "insert into files values('#{k.gsub("'", "''")}', readfile('#{f.gsub("'", "''")}'));\n" }
sql << "insert into files values('__boot.rb', readfile('/spike/boot.rb'));\n"
sql << "insert into files values('__load_path', readfile('/tmp/__lp'));\ncommit;\nvacuum;\n"
File.write('/tmp/pack.sql', sql)
File.delete(out) if File.exist?(out)
system("sqlite3 #{out} < /tmp/pack.sql") or abort 'sqlite failed'
puts "packed #{files.size} files, load path #{lp.uniq.size}"
