# usage: pack.rb out.db gem_home app_dir skip_file  -- packs stdlib, the app's gems and the app
require 'rbconfig'; require 'find'; require 'fileutils'; require 'rubygems'; require 'zlib'
TRIM = ENV['KOH_TRIM'] == '1'; Z = ENV['KOH_Z'] == '1'
TRIM_FILE = /\.(map|md|rdoc|ronn|scss|jar|java|gemspec)\z/; LICENCE = /licen[cs]e|copying/i
TRIM_STD = %r{\Astdlib/(bundler(/|\.rb)|prism/translation)}; TRIM_SPEC = %w[bundler]
out, gem_home, app, skip_file = ARGV
skip = File.exist?(skip_file) ? File.readlines(skip_file, chomp: true) : []
roots = File.read("#{app}/koh.gems").split
full_names = IO.popen([RbConfig.ruby, File.join(__dir__, 'closure.rb'), gem_home, *roots], &:read).split
abort 'closure failed' unless $?.success?

SKIP_FILE = /\.(o|a|so|c|h|cc|cpp|gemspec)\z/
# Gems read data files outside their require paths (pact_broker's db/ and public/), so take the
# whole gem apart from its build tree and its tests.
SKIP_DIR = %r{\A(ext|ports|tmp|spec|test|patches|gumbo-parser|\.github)(/|\z)}
files = {}
add = ->(dir, prefix, skip_dir = nil) { next unless File.directory?(dir)
  Find.find(dir) { |f| next unless File.file?(f); next if f =~ SKIP_FILE
    rel = f.delete_prefix(dir + '/'); next if skip_dir && rel =~ skip_dir
    files["#{prefix}/#{rel}"] = f } }

# A skipped gem is replaced by stdlib's copy, which must still satisfy everything that depends on it.
specs = full_names.map { |full| Gem::Specification.load("#{gem_home}/specifications/#{full}.gemspec") or abort "no spec: #{full}" }
specs.select { |s| skip.include?(s.full_name) }.each do |gem|
  std = Dir["#{Gem.default_specifications_dir}/#{gem.name}-[0-9]*.gemspec"].filter_map { |f| Gem::Specification.load(f) }.first
  abort "#{gem.full_name} was skipped but stdlib has no #{gem.name}" unless std
  specs.each do |s|
    s.runtime_dependencies.select { |d| d.name == gem.name }.each do |d|
      abort "#{s.full_name} needs #{gem.name} #{d.requirement}, stdlib has #{std.version}" unless d.requirement.satisfied_by?(std.version)
    end
  end
  puts "stdlib #{std.full_name} replaces #{gem.full_name}"
end

lp = ['app/lib']
add[RbConfig::CONFIG['rubylibdir'], 'stdlib']
add[RbConfig::CONFIG['archdir'], 'stdlib-arch']
specs.each do |s|
  full = s.full_name
  next if skip.include?(full)  # stdlib keeps its copy
  add["#{gem_home}/gems/#{full}", "gems/#{full}", SKIP_DIR]
  s.require_paths.each { |rp| lp << "gems/#{full}/#{rp}" unless rp.start_with?('/') || rp.include?('extensions') }
end
lp.push('stdlib', 'stdlib-arch')  # gems first, so a gem replaces its stdlib version
add[app, 'app']

# RubyGems loads on the first use of Gem, and from then on Kernel#gem is real, so it needs specs to
# find. The binary is its own GEM_PATH: gems/ is packed already, and this adds specifications/.
# Extensions are linked in, so the specs must not ask for built ones.
FileUtils.rm_rf("#{out}.specs"); FileUtils.mkdir_p("#{out}.specs")
default = Dir["#{Gem.default_specifications_dir}/*.gemspec"].filter_map { |f| Gem::Specification.load(f) }
kept = specs.reject { |s| skip.include?(s.full_name) }.map(&:name)
(specs.reject { |s| skip.include?(s.full_name) } + default.reject { |s| kept.include?(s.name) }).each do |s|
  s.extensions = []
  path = "#{out}.specs/#{s.full_name}.gemspec"
  File.write(path, s.to_ruby)
  files["specifications/#{s.full_name}.gemspec"] = path
end

tmp = "#{out}.lp"
File.write(tmp, lp.uniq.join("\n"))
files['__boot.rb'] = '/spike/boot.rb'; files['__load_path'] = tmp
if (ca = ENV['KOH_CA_FILE']) && !ca.empty?
  abort "no CA bundle at #{ca}" unless File.file?(ca)
  files['__cacert.pem'] = ca
end
if TRIM
  files.reject! { |k, _| k =~ TRIM_STD || (k.start_with?('gems/') && k =~ TRIM_FILE && File.basename(k) !~ LICENCE) || TRIM_SPEC.any? { |n| k.start_with?("specifications/#{n}-") } }
end
zdir = "#{out}.z"; FileUtils.rm_rf(zdir); FileUtils.mkdir_p(zdir)
sql = +"create table files(path text primary key, size int, contents blob) without rowid;\nbegin;\n"
files.each_with_index do |(k, f), i|
  size = File.size(f); src = f
  if Z && size > 0
    z = Zlib.deflate(File.binread(f), 9)
    if z.bytesize < size then src = "#{zdir}/#{i}"; File.binwrite(src, z) end
  end
  sql << "insert into files values('#{k.gsub("'", "''")}', #{size}, readfile('#{src.gsub("'", "''")}'));\n"
end
sql << "commit;\nvacuum;\n"
File.write("#{out}.sql", sql)
File.delete(out) if File.exist?(out)
system("sqlite3 #{out} < #{out}.sql") or abort 'sqlite failed'
puts "packed #{File.basename(app)}: #{files.size} files, #{full_names.size} gems, load path #{lp.uniq.size}"
