# What Ruby sees of the packed filesystem. Prints only failures and a final count, so the output is the
# same on every platform. `known` marks a problem from the spike report, and fails once it's fixed.
ROOT = File.expand_path('/__crate__/app')
MAIN = "#{ROOT}/main.rb"
DATA_TXT = "#{ROOT}/data/hello.txt"
WINDOWS = RUBY_PLATFORM.match?(/mingw|mswin/)
$checks = 0; $failed = false

def fail_check(name, why) = ($failed = true; puts("FAIL #{name}: #{why}"))

def t(name)
  $checks += 1
  fail_check(name, 'false') unless yield
rescue Exception => e # rubocop:disable Lint/RescueException
  fail_check(name, "#{e.class}: #{e.message[0, 120]}")
end

def known(name, applies = true)
  $checks += 1
  return unless applies

  fail_check(name, 'works now, so make this a t') if yield
rescue StandardError
  nil
end

def refused
  yield
  false
rescue SystemCallError
  true
end

# Files
t('exist') { File.exist?(MAIN) && !File.exist?("#{ROOT}/nope") }
t('file?') { File.file?(MAIN) && !File.file?(ROOT) }
t('directory?') { File.directory?(ROOT) && !File.directory?(MAIN) }
t('ftype') { File.ftype(MAIN) == 'file' && File.ftype(ROOT) == 'directory' }
t('size') { File.size(DATA_TXT) == 6 && File.size?("#{ROOT}/data/empty.txt").nil? }
t('zero?') { File.zero?("#{ROOT}/data/empty.txt") && !File.zero?(DATA_TXT) }
t('stat') { s = File.stat(DATA_TXT); s.file? && s.size == 6 && s.mtime.is_a?(Time) && s.readable? }
t('stat of a directory') { File.stat(ROOT).directory? }
t('lstat') { !File.lstat(DATA_TXT).symlink? }
t('readable and not writable') { File.readable?(DATA_TXT) && !File.symlink?(DATA_TXT) }
t('mtime') { File.mtime(DATA_TXT).is_a?(Time) }

# Reading
t('read') { File.read(DATA_TXT) == "hello\n" }
t('read empty') { File.read("#{ROOT}/data/empty.txt") == '' }
t('binread keeps bytes') { File.binread("#{ROOT}/data/bytes.bin").bytes == [0, 255, 10, 13, 0, 128] }
t('binread encoding') { File.binread(DATA_TXT).encoding == Encoding::BINARY }
t('readlines') { File.readlines(DATA_TXT, chomp: true) == ['hello'] }
t('each_line') { File.foreach(DATA_TXT).to_a == ["hello\n"] }
t('seek') { File.open(DATA_TXT, 'rb') { |f| f.seek(1); f.read(3) } == 'ell' }
t('seek from end') { File.open(DATA_TXT, 'rb') { |f| f.seek(-2, IO::SEEK_END); f.read } == "o\n" }
t('pread') { File.open(DATA_TXT, 'rb') { |f| f.pread(2, 2) } == 'll' }
t('eof') { File.open(DATA_TXT) { |f| f.read; f.eof? } }
t('fstat through an open file') { File.open(DATA_TXT) { |f| f.stat.size == 6 } }
t('copy to a real file') do
  IO.copy_stream(DATA_TXT, '/tmp/koh-vfs-copy')
  File.read('/tmp/koh-vfs-copy') == "hello\n"
end
t('a space and a non-ASCII name') { File.read("#{ROOT}/data/with space/café.txt") == "cafe\n" }

# Directories
t('entries') { Dir.entries("#{ROOT}/data").sort == ['.', '..', 'bytes.bin', 'empty.txt', 'hello.txt', 'with space'] }
t('children') { Dir.children("#{ROOT}/data").sort == ['bytes.bin', 'empty.txt', 'hello.txt', 'with space'] }
t('each_child') { Dir.each_child("#{ROOT}/lib").to_a.sort == ['koh_auto.rb', 'koh_helper.rb', 'koh_loaded.rb'] }
t('empty? and open and rewind') do
  Dir.open("#{ROOT}/data") { |d| a = d.read; d.rewind; d.read == a && !Dir.empty?(d.path) }
end
t('root lists the db') { Dir.children('/__crate__').include?('app') }
t('glob') { Dir.glob("#{ROOT}/lib/*.rb").size == 3 }
t('recursive glob') { Dir.glob("#{ROOT}/**/*.txt").size == 3 }
t('glob with base') { Dir.glob('*.txt', base: "#{ROOT}/data").sort == ['empty.txt', 'hello.txt'] }
t('glob with braces') { Dir["#{ROOT}/data/{hello,empty}.txt"].size == 2 }
t('find') { require 'find'; Find.find("#{ROOT}/data").count > 4 }
t('many directories open in turn') { 600.times { Dir.open(ROOT, &:read) }; true }
t('many directories open at once') { ds = 100.times.map { Dir.open(ROOT) }; ds.each(&:close); ds.size == 100 }

# Paths
t('expand_path') { File.expand_path('../x', ROOT).end_with?('/__crate__/x') }
t('realpath') { File.realpath(MAIN) == MAIN }
t('realpath through ..') { File.realpath("#{ROOT}/../app") == ROOT }

# The current directory, inside the db
t('chdir') do
  Dir.chdir(ROOT) { Dir.pwd == ROOT && File.exist?('main.rb') && File.read('data/hello.txt') == "hello\n" && Dir.children('.').include?('lib') }
end
t('stat of the current directory') { Dir.chdir(ROOT) { File.stat(Dir.pwd).directory? && File.stat('.').directory? } }
t('glob relative to it') { Dir.chdir("#{ROOT}/data") { Dir.glob('*.txt').size == 2 } }
t('chdir comes back') { !Dir.pwd.include?('__crate__') }
t('chdir to nothing') { refused { Dir.chdir("#{ROOT}/nope") } }

# Refusals: it's read only, and these come from the OS or the VFS as a system call error.
t('read a missing file') { refused { File.read("#{ROOT}/nope") } }
t('write') { refused { File.write("#{ROOT}/new.txt", 'x') } }
t('overwrite') { refused { File.write(DATA_TXT, 'x') } }
t('open to append') { refused { File.open(DATA_TXT, 'a') { |f| f << 'x' } } }
t('mkdir') { refused { Dir.mkdir("#{ROOT}/new") } }
t('rmdir') { refused { Dir.rmdir("#{ROOT}/lib") } }
t('unlink') { refused { File.unlink(DATA_TXT) } }
t('rename') { refused { File.rename(DATA_TXT, "#{ROOT}/data/moved.txt") } }

# The real filesystem still works beside it
t('real files') do
  require 'tmpdir'
  Dir.mktmpdir do |d|
    File.write("#{d}/a", 'hi'); Dir.mkdir("#{d}/b")
    File.read("#{d}/a") == 'hi' && Dir.children(d).sort == %w[a b] && File.rename("#{d}/a", "#{d}/c").zero?
  end
end
t('real chdir') { Dir.chdir('/tmp') { File.basename(Dir.pwd) == 'tmp' } }
t('real missing file') { refused { File.read('/tmp/koh-vfs-nope') } }

# Loading code
t('__FILE__ and __dir__') { File.basename(__FILE__) == 'main.rb' && __dir__ == ROOT }
t('require from the load path') { require 'koh_helper'; KohHelper.value == 42 }
t('require_relative') { require_relative 'lib/koh_loaded'; KohLoaded::VALUE == :loaded }
t('require is idempotent') { !require('koh_helper') }
t('load') { load "#{ROOT}/lib/koh_helper.rb"; KohHelper.value == 42 }
t('autoload') { Object.autoload(:KohAuto, "#{ROOT}/lib/koh_auto.rb"); KohAuto::VALUE == :auto }
t('require of nothing') { begin; require 'koh_nope'; false; rescue LoadError; true; end }
t('erb template from a file') { require 'erb'; ERB.new(File.read("#{ROOT}/data/hello.txt")).result == "hello\n" }
t('rubygems') { !Gem::Specification.find_by_name('rake').nil? }

# Concurrency
t('threads') { 8.times.map { Thread.new { 200.times.all? { File.read(DATA_TXT) == "hello\n" && File.stat(ROOT).directory? } } }.map(&:value).all? }
t('threads listing') { 4.times.map { Thread.new { 100.times.all? { Dir.children("#{ROOT}/lib").size == 3 } } }.map(&:value).all? }
unless WINDOWS
  t('fork') do
    r, w = IO.pipe
    pid = fork { r.close; w.write(File.read(DATA_TXT)); w.close; exit!(0) }
    w.close; out = r.read; Process.wait(pid)
    out == "hello\n" && $?.success?
  end
end
t('no fd leak') do
  before = Dir.exist?('/proc/self/fd') ? Dir.children('/proc/self/fd').size : 0
  2000.times { File.read(DATA_TXT); File.stat(DATA_TXT) }
  after = Dir.exist?('/proc/self/fd') ? Dir.children('/proc/self/fd').size : 0
  after <= before + 2
end

# Known problems, from the spike report
known('reading a directory is refused') { refused { File.read(ROOT) } }
# These two only show in a bare image: the build machine has a Ruby at that path, and a Mac has a passwd.
LINUX = RUBY_PLATFORM.include?('linux')
known('RbConfig.ruby is a real file', LINUX) { require 'rbconfig'; File.exist?(RbConfig.ruby) }
known('Etc.getlogin works with no passwd', LINUX) { require 'etc'; Etc.getlogin.is_a?(String) }
known('GEM_PATH stays out of child processes') { !ENV.key?('GEM_PATH') }

abort("vfs: failed after #{$checks} checks") if $failed
puts "vfs: #{$checks} checks passed"
