# Checks lib/kohakutou/app.rb and lockfile.rb on files written here, with no network. Installing from a Gemfile.lock and
# running the result is in test/tool-inner.sh.
# usage: ruby test/app_test.rb
require 'fileutils'
require 'tmpdir'
require_relative '../lib/kohakutou/app'
require_relative '../lib/kohakutou/prebuilt'

App = Kohakutou::App
Lockfile = Kohakutou::Lockfile

$failed = 0
def check(name, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{name}"
  $failed += 1 unless ok
end

def refuses(name, text)
  yield
  check(name, false)
  puts "     should have said: #{text}"
rescue Kohakutou::Error => e
  check(name, e.message.include?(text))
  puts "     said: #{e.message}" unless e.message.include?(text)
end

# web needs shared. dev is the only thing needing dev-only, and also needs shared.
LOCK = <<~LOCK
  GEM
    remote: https://gems.example/
    specs:
      dev (1.0)
        dev-only
        shared
      dev-only (2.0)
      shared (3.0)
      unused (4.0)
      web (5.0)
        bundler
        shared

  PLATFORMS
    ruby

  DEPENDENCIES
    dev
    web

  BUNDLED WITH
    4.0.20
LOCK

GIT_LOCK = <<~LOCK
  GIT
    remote: https://git.example/forked.git
    revision: 0123456789012345678901234567890123456789
    specs:
      forked (1.0)

  GEM
    remote: https://gems.example/
    specs:
      web (5.0)
        forked

  PLATFORMS
    ruby

  DEPENDENCIES
    forked!
    web
LOCK

def spec(home, full)
  FileUtils.mkdir_p("#{home}/specifications")
  name, version, platform = full.match(/\A(.+?)-(\d[^-]*)(?:-(.+))?\z/).captures
  File.write("#{home}/specifications/#{full}.gemspec", <<~RUBY)
    Gem::Specification.new { |s| s.name = #{name.dump}; s.version = #{version.dump}; s.platform = #{(platform || 'ruby').dump}; s.summary = 'x'; s.authors = ['x'] }
  RUBY
end

def app(files)
  Dir.mktmpdir do |dir|
    files.each { |file, text| File.write("#{dir}/#{file}", text) }
    yield dir
  end
end

app('Gemfile.lock' => LOCK) do |dir|
  a = App.new(dir)
  check 'a lock walks from its dependencies', a.wanted == [['dev', '= 1.0'], ['dev-only', '= 2.0'], ['shared', '= 3.0'], ['web', '= 5.0']]
  check 'a lock gives its sources', a.remotes == ['https://gems.example/']
  check 'a lock is resolved', a.resolved?
  refuses("a gem from the lock that isn't installed", "dev 1.0 from Gemfile.lock isn't installed") { a.gem_names(dir) }
end

app('Gemfile.lock' => LOCK, 'koh.yml' => "exclude: [dev]\n") do |dir|
  a = App.new(dir)
  check 'exclude drops what only it needed', a.wanted == [['shared', '= 3.0'], ['web', '= 5.0']]
  %w[shared-3.0 web-5.0 dev-1.0].each { |full| spec(dir, full) }
  spec(dir, 'shared-3.0-x86_64-linux')
  check 'the plain gem wins over a variant', a.gem_names(dir) == %w[shared-3.0 web-5.0]
  File.delete("#{dir}/specifications/shared-3.0.gemspec")
  check 'a variant is taken if it is all there is', a.gem_names(dir) == %w[shared-3.0-x86_64-linux web-5.0]
end

app('Gemfile.lock' => LOCK, 'koh.yml' => "exclude: [nonesuch]\n") do |dir|
  refuses('excluding what the lock lacks', 'nonesuch') { App.new(dir).wanted }
end
app('Gemfile.lock' => GIT_LOCK) do |dir|
  refuses('a gem from git', 'forked in') { App.new(dir).wanted }
end
app('Gemfile.lock' => "this is not\n<<<<<<< a lock\n") do |dir|
  refuses('a lock with conflicts', 'Gemfile.lock') { App.new(dir).wanted }
end

app('Gemfile.lock' => LOCK, 'koh.gems' => "web\n") do |dir|
  refuses('a lock and koh.gems', 'both') { App.new(dir) }
end
app('Gemfile' => "gem 'web'\n") do |dir|
  refuses('a Gemfile with no lock', 'bundle lock') { App.new(dir) }
end

app('koh.gems' => "web dev\n", 'koh.yml' => "exclude: [dev]\n") do |dir|
  a = App.new(dir)
  check 'koh.gems takes any version', a.wanted == [['web', '>= 0']]
  check 'koh.gems is not resolved', !a.resolved?
  spec(dir, 'web-5.0')
  check 'koh.gems goes through Closure', a.gem_names(dir) == %w[web-5.0]
end
app('koh.gems' => "web\n", 'koh.install' => "web -v 5.0 -- --with-x\n\nshared\n") do |dir|
  check 'koh.install gives versions', App.new(dir).wanted == [['web', '5.0'], ['shared', '>= 0']]
end
app({}) do |dir|
  a = App.new(dir)
  check 'no list means no gems', a.wanted.empty? && a.gem_names(dir).empty?
  check 'the name is the directory', a.name == File.basename(dir)
  check 'a trailing slash goes', App.new("#{dir}/").dir == dir
  check 'no main.rb, nothing to run', !a.entry?
end

app('koh.yml' => "name: tool\nbin: exe/tool\ntrim: false\ncompress: true\n") do |dir|
  a = App.new(dir)
  check 'name from the config', a.name == 'tool'
  check 'settings from the config', a.settings == { trim: false, compress: true }
  check 'a bin that is missing', !a.entry?
  FileUtils.mkdir_p("#{dir}/exe"); File.write("#{dir}/exe/tool", '')
  check 'a bin that is there', a.entry?
end
app('koh.yml' => "targets: [linux]\n") { |dir| refuses('an unknown key', 'unknown key targets') { App.new(dir) } }
app('koh.yml' => "exclude: dev\n") { |dir| refuses('a key of the wrong type', 'exclude should be a list') { App.new(dir) } }
app('koh.yml' => "trim: maybe\n") { |dir| refuses('a setting of the wrong type', 'trim should be true or false') { App.new(dir) } }
app('koh.yml' => "- a\n- b\n") { |dir| refuses('a config that is a list', 'mapping') { App.new(dir) } }
app('koh.yml' => "a: [\n") { |dir| refuses('a config that is not YAML', 'koh.yml') { App.new(dir) } }
app('koh.yml' => "ruby: '< 1'\n") { |dir| refuses('another Ruby', 'asks for Ruby < 1') { App.new(dir) } }
app('koh.yml' => "ruby: 'nonsense'\n") { |dir| refuses('a Ruby that is no requirement', 'koh.yml') { App.new(dir) } }
app('koh.yml' => "ruby: '>= 3.4'\n") { |dir| check 'this Ruby', App.new(dir).name == File.basename(dir) }

# Groups come from the Gemfile; development and test are left out unless koh.yml says otherwise.
GEMFILE = "source 'https://gems.example/'\ngem 'web'\ngroup :development, :test do\n  gem 'dev'\nend\n"
app('Gemfile.lock' => LOCK, 'Gemfile' => GEMFILE) do |dir|
  check 'a development group is left out', App.new(dir).wanted == [['shared', '= 3.0'], ['web', '= 5.0']]
end
app('Gemfile.lock' => LOCK, 'Gemfile' => GEMFILE, 'koh.yml' => "without: []\n") do |dir|
  check 'without: [] keeps every group', App.new(dir).wanted.map(&:first) == %w[dev dev-only shared web]
end

# CHECKSUMS are checked against a cached .gem.
app('Gemfile.lock' => LOCK.sub("BUNDLED WITH", "CHECKSUMS\n  web (5.0) sha256=#{'0' * 64}\n\nBUNDLED WITH")) do |dir|
  a = App.new(dir)
  %w[dev-1.0 dev-only-2.0 shared-3.0 web-5.0].each { |full| spec(dir, full) }
  FileUtils.mkdir_p("#{dir}/cache"); File.write("#{dir}/cache/web-5.0.gem", 'tampered')
  refuses('a gem that differs from its checksum', 'web-5.0') { a.gem_names(dir) }
  File.delete("#{dir}/cache/web-5.0.gem")
  check 'a gem with no cached .gem passes', a.gem_names(dir).size == 4
end

# Without a lock, a dependency takes the newest version its requirements allow.
def dspec(home, name, version, deps = {})
  FileUtils.mkdir_p("#{home}/specifications")
  File.write("#{home}/specifications/#{name}-#{version}.gemspec", <<~RUBY)
    Gem::Specification.new { |s| s.name = #{name.dump}; s.version = #{version.dump}; s.summary = 'x'; s.authors = ['x']; #{deps.map { |n, r| "s.add_dependency #{n.dump}, #{r.dump}" }.join('; ')} }
  RUBY
end
Dir.mktmpdir do |home|
  dspec(home, 'web', '1.0', 'rack' => '~> 2.0')
  dspec(home, 'rack', '2.2'); dspec(home, 'rack', '3.1', 'extra' => '>= 0'); dspec(home, 'extra', '1.0')
  check 'a requirement picks an older version', Kohakutou::Closure.of(home, %w[web]) == %w[rack-2.2 web-1.0]
  dspec(home, 'other', '1.0', 'rack' => '>= 3')
  refuses('requirements nothing installed meets', 'no installed rack satisfies') { Kohakutou::Closure.of(home, %w[web other]) }
end

# A gem installed for several platforms resolves to this one's.
here = Gem::Platform.local.to_s
Dir.mktmpdir do |home|
  FileUtils.mkdir_p("#{home}/specifications")
  ["aaa-other", here].each { |pl| File.write("#{home}/specifications/native-1.0-#{pl}.gemspec", '') }
  lock = Lockfile.allocate
  lock.instance_variable_set(:@gems, [Lockfile::Locked.new('native', '1.0')]); lock.instance_variable_set(:@checksums, {})
  check "an installed variant for #{here} wins", lock.full_names(home) == ["native-1.0-#{here}"]
end
check 'a lock variant for this platform wins', Lockfile.pick(['aaa-other', 'ruby', here]) { |p| p } == here
check 'the plain gem comes next', Lockfile.pick(%w[aaa-other ruby]) { |p| p } == 'ruby'

# Libraries to link, for any OS, keep an app off a prebuilt runtime.
app('koh.libs.windows' => "-lpq\n") do |dir|
  check 'a per-OS koh.libs needs linking', Kohakutou::Prebuilt.blockers(dir, App.new(dir)) == ['the app has a koh.libs.windows, which needs linking']
end

# A gem's pack takes this Ruby's rbconfig.rb, and what it adds makes the platform and version the runtime's. These are
# what each released 4.0.9 runtime's own rbconfig.rb says.
require_relative '../lib/kohakutou/packer'
{
  'x86_64-linux-musl' => %w[x86_64-linux-musl x86_64-pc-linux-musl x86_64 linux-musl pc so so],
  'aarch64-linux-musl' => %w[aarch64-linux-musl aarch64-unknown-linux-musl aarch64 linux-musl unknown so so],
  'x86_64-darwin27' => %w[x86_64-darwin27 x86_64-apple-darwin27 x86_64 darwin27 apple bundle dylib],
  'arm64-darwin27' => %w[arm64-darwin27 arm64-apple-darwin27 arm64 darwin27 apple bundle dylib],
  'x64-mingw-ucrt' => %w[x64-ucrt x64-w64-mingw32 x64 mingw32 w64 so dll .exe],
  'aarch64-mingw-ucrt' => %w[aarch64-ucrt aarch64-w64-mingw32 aarch64 mingw32 w64 so dll .exe]
}.each_with_index do |(platform, (sitearch, triplet, cpu, os, vendor, dlext, soext, exeext)), i|
  src = File.read($LOADED_FEATURES.find { |f| f.end_with?('/rbconfig.rb') }) + Kohakutou::Packer::FOLLOW_RUNTIME
  src = src.gsub('module RbConfig', "module RbConfigFor#{i}").sub('RUBY_PLATFORM, RUBY_VERSION', "#{platform.dump}, '9.8.7'")
  eval(src, TOPLEVEL_BINDING, "rbconfig for #{platform}")
  mod = Object.const_get("RbConfigFor#{i}")
  want = { 'arch' => platform, 'sitearch' => sitearch, 'host' => triplet, 'target' => triplet, 'host_cpu' => cpu,
           'target_cpu' => cpu, 'host_os' => os, 'target_os' => os, 'host_vendor' => vendor, 'target_vendor' => vendor,
           'DLEXT' => dlext, 'SOEXT' => soext, 'EXEEXT' => exeext.to_s, 'MAJOR' => '9', 'MINOR' => '8', 'TEENY' => '7',
           'RUBY_PROGRAM_VERSION' => '9.8.7' }
  wrong = want.reject { |k, v| mod::CONFIG[k] == v && mod::MAKEFILE_CONFIG[k] == v }
  check "a gem's pack says it's #{platform}#{" (not #{wrong.keys.join(', ')})" unless wrong.empty?}", wrong.empty?
end

abort "#{$failed} failed" if $failed > 0
puts 'app checks passed'
