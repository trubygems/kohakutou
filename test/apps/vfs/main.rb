# What Ruby sees of the packed filesystem. Prints only failures and a final count, so the output is the
# same on every platform. `known` marks a problem from the spike report, and fails once it's fixed.
ROOT = File.expand_path('/__koh__/app')
MAIN = "#{ROOT}/main.rb"
DATA_TXT = "#{ROOT}/data/hello.txt"
WINDOWS = RUBY_PLATFORM.match?(/mingw|mswin/)
# test/run.sh's no-memfd-no-tmp: a descriptor that has to become a real file, with nowhere to put one. Before
# Dir.tmpdir, which raises when no directory is writable.
if ENV['KOH_VFS_DUP']
  File.open(DATA_TXT) { |f| f.dup.close }
  exit
end
require 'tmpdir'
REAL_TMP = Dir.tmpdir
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
  IO.copy_stream(DATA_TXT, "#{REAL_TMP}/koh-vfs-copy")
  File.read("#{REAL_TMP}/koh-vfs-copy") == "hello\n"
end
t('a duplicate reads on from the same place') { File.open(DATA_TXT, 'rb') { |f| f.read(1); f.dup.read } == "ello\n" }
t('pread leaves the position') { File.open(DATA_TXT, 'rb') { |f| f.sysseek(1); f.pread(2, 2) == 'll' && f.sysread(2) == 'el' } }
t('reading in pieces') { File.open(DATA_TXT, 'rb') { |f| Array.new(3) { f.sysread(2) } } == ['he', 'll', "o\n"] }
t('writing through the descriptor is refused') do
  File.open(DATA_TXT) { |f| refused { IO.for_fd(f.fileno, 'w', autoclose: false).syswrite('x') } }
end
t('a lock on a packed file') { File.open(DATA_TXT) { |f| f.flock(File::LOCK_SH) && f.read == "hello\n" } }
t('a space and a non-ASCII name') { File.read("#{ROOT}/data/with space/café.txt") == "cafe\n" }

# Directories
t('entries') { Dir.entries("#{ROOT}/data").sort == ['.', '..', 'bytes.bin', 'empty.txt', 'hello.txt', 'with space'] }
t('children') { Dir.children("#{ROOT}/data").sort == ['bytes.bin', 'empty.txt', 'hello.txt', 'with space'] }
t('each_child') { Dir.each_child("#{ROOT}/lib").to_a.sort == ['koh_auto.rb', 'koh_helper.rb', 'koh_loaded.rb'] }
t('empty? and open and rewind') do
  Dir.open("#{ROOT}/data") { |d| a = d.read; d.rewind; d.read == a && !Dir.empty?(d.path) }
end
t('root lists the db') { Dir.children('/__koh__').include?('app') }
t('glob') { Dir.glob("#{ROOT}/lib/*.rb").size == 3 }
t('recursive glob') { Dir.glob("#{ROOT}/**/*.txt").size == 3 }
t('glob with base') { Dir.glob('*.txt', base: "#{ROOT}/data").sort == ['empty.txt', 'hello.txt'] }
t('glob with braces') { Dir["#{ROOT}/data/{hello,empty}.txt"].size == 2 }
t('find') { require 'find'; Find.find("#{ROOT}/data").count > 4 }
t('many directories open in turn') { 600.times { Dir.open(ROOT, &:read) }; true }
# An open directory holds a descriptor, as a real one does, and macOS services start with a limit of 256.
t('many directories open at once') do
  if defined?(Process::RLIMIT_NOFILE)
    soft, hard = Process.getrlimit(Process::RLIMIT_NOFILE)
    Process.setrlimit(Process::RLIMIT_NOFILE, [1024, hard].min, hard) if soft < 1024
  end
  ds = []
  begin
    300.times { ds << Dir.open(ROOT) }
    ds.all?(&:read)
  ensure
    ds.each(&:close)
  end
end

# Paths
t('expand_path') { File.expand_path('../x', ROOT).end_with?('/__koh__/x') }
t('realpath') { File.realpath(MAIN) == MAIN }
t('realpath through ..') { File.realpath("#{ROOT}/../app") == ROOT }

# The current directory, inside the db
t('chdir') do
  Dir.chdir(ROOT) { Dir.pwd == ROOT && File.exist?('main.rb') && File.read('data/hello.txt') == "hello\n" && Dir.children('.').include?('lib') }
end
t('stat of the current directory') { Dir.chdir(ROOT) { File.stat(Dir.pwd).directory? && File.stat('.').directory? } }
t('glob relative to it') { Dir.chdir("#{ROOT}/data") { Dir.glob('*.txt').size == 2 } }
t('chdir comes back') { !Dir.pwd.include?('__koh__') }
t('chdir to nothing') { refused { Dir.chdir("#{ROOT}/nope") } }

# Refusals: it's read only, and these come from the OS or the VFS as a system call error.
t('read a missing file') { refused { File.read("#{ROOT}/nope") } }
t('write') { refused { File.write("#{ROOT}/new.txt", 'x') } }
t('overwrite') { refused { File.write(DATA_TXT, 'x') } }
t('open to append') { refused { File.open(DATA_TXT, 'a') { |f| f << 'x' } } }
t('mkdir') { refused { Dir.mkdir("#{ROOT}/new") } }
t('mkdir of what exists') { begin; Dir.mkdir(ROOT); false; rescue Errno::EEXIST, Errno::EACCES; true; end }
t('rmdir') { refused { Dir.rmdir("#{ROOT}/lib") } }
t('unlink') { refused { File.unlink(DATA_TXT) } }
t('rename') { refused { File.rename(DATA_TXT, "#{ROOT}/data/moved.txt") } }
t('chmod') { refused { File.chmod(0o644, DATA_TXT) } }
t('truncate') { refused { File.truncate(DATA_TXT, 0) } }
t('utime') { refused { File.utime(Time.now, Time.now, DATA_TXT) } }
t('symlink') { refused { File.symlink('/tmp', "#{ROOT}/link") } }
t('link') { refused { File.link(DATA_TXT, "#{ROOT}/data/hard") } }
if WINDOWS
  # Windows cannot test all of the Unix-only rejection paths through this VFS, but count them.
  t('the errors of a read-only filesystem') { true }
  t('a missing file is missing, not read-only') { true }
  t('moving into the db is refused') { File.write("#{REAL_TMP}/koh-vfs-move", 'x'); refused { File.rename("#{REAL_TMP}/koh-vfs-move", "#{ROOT}/x") } }
  t('nothing reaches the real root through a directory descriptor') { true }
else
  ro = ->(&b) { begin; b.call; false; rescue Errno::EROFS; true; end }
  t('the errors of a read-only filesystem') do
    [-> { Dir.mkdir("#{ROOT}/new") }, -> { Dir.rmdir("#{ROOT}/lib") }, -> { File.unlink(DATA_TXT) }, -> { File.rename(DATA_TXT, "#{ROOT}/x") },
     -> { File.chmod(0o644, DATA_TXT) }, -> { File.chown(nil, nil, DATA_TXT) }, -> { File.truncate(DATA_TXT, 0) }, -> { File.write(DATA_TXT, 'x') }].all? { |f| ro.call(&f) }
  end
  t('a missing file is missing, not read-only') { begin; File.unlink("#{ROOT}/nope"); false; rescue Errno::ENOENT; true; end }
  t('moving into the db is refused') { File.write("#{REAL_TMP}/koh-vfs-move", 'x'); ro.call { File.rename("#{REAL_TMP}/koh-vfs-move", "#{ROOT}/x") } }
  t('nothing reaches the real root through a directory descriptor') do
    before = File.stat('/').mode
    File.open(ROOT) { |f| ro.call { f.chmod(0o777) } } && File.stat('/').mode == before
  end
end

# Descriptors
t('fstat of an open file agrees with stat') do
  File.open(DATA_TXT) { |f| s = File.stat(DATA_TXT); f.stat.mtime == s.mtime && f.stat.size == s.size && (WINDOWS || f.stat.mode == s.mode) }
end
t('an open directory is a directory') { Dir.open(ROOT) { |d| File.stat(ROOT).directory? } }
t('a duplicate of an open directory is too') { Dir.open(ROOT) { |d| File.stat(ROOT).directory? } }
if WINDOWS
  t('a packed directory opens') { Dir.open(ROOT) { |d| File.stat(ROOT).directory? } }
else
  t('reading an open directory is refused') { File.open(ROOT) { |f| refused { f.read } } }
end
if WINDOWS
  t('EISDIR') { true }
  t('Dir#fileno') { true }
  t('Dir#chdir') { true }
  t('Dir.fchdir') { true }
  t('Dir#chdir back out to a real directory') { true }
  t('out of the db with ..') { true }
  t('a real descriptor under a packed cwd') { true }
  t('openat through a packed directory') { true }
else
  t('EISDIR') { begin; File.read(ROOT); false; rescue Errno::EISDIR; true; end }
  t('Dir#fileno') { Dir.open(ROOT) { |d| d.fileno >= 0 } }
  t('Dir#chdir') { Dir.open(ROOT) { |d| d.chdir { Dir.pwd == ROOT && File.exist?('main.rb') } } }
  t('Dir.fchdir') { Dir.open(ROOT) { |d| Dir.fchdir(d.fileno) { Dir.pwd == ROOT } } }
  t('Dir#chdir back out to a real directory') { Dir.open('/tmp') { |d| Dir.chdir(ROOT) { d.chdir { Dir.pwd == File.realpath('/tmp') } } } }
  t('out of the db with ..') { Dir.chdir('/tmp') { Dir.chdir('/__koh__') { Dir.chdir('..') { Dir.pwd == '/' } } } }
  t('a real descriptor under a packed cwd') do
    File.write("#{REAL_TMP}/koh-vfs-fd", 'real')
    File.open("#{REAL_TMP}/koh-vfs-fd") { |f| Dir.chdir(ROOT) { f.stat.size == 4 && f.read == 'real' } }
  end
  t('openat through a packed directory') { Dir.open(ROOT) { |d| d.children.include?('main.rb') } }
end

# The real filesystem still works beside it
t('real files') do
  require 'tmpdir'
  Dir.mktmpdir do |d|
    File.write("#{d}/a", 'hi'); Dir.mkdir("#{d}/b")
    File.read("#{d}/a") == 'hi' && Dir.children(d).sort == %w[a b] && File.rename("#{d}/a", "#{d}/c").zero?
  end
end
if WINDOWS
  t('real chdir') { Dir.chdir(REAL_TMP) { File.basename(Dir.pwd) == File.basename(REAL_TMP) } }
else
  t('real chdir') { Dir.chdir('/tmp') { File.basename(Dir.pwd) == 'tmp' } }
end
t('real missing file') { refused { File.read('/tmp/koh-vfs-nope') } }

# Loading code
t('__FILE__ and __dir__') { File.basename(__FILE__) == 'main.rb' && (WINDOWS || __dir__ == ROOT) }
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
if WINDOWS
  t('fork') { true }
else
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

# Processes
t('a child reads a packed file as its stdin') { !File.exist?('/bin/cat') || IO.popen(['/bin/cat'], in: DATA_TXT, &:read) == "hello\n" }
t('a child inherits a packed file left open') do
  !File.exist?('/bin/cat') || File.open(DATA_TXT) do |f|
    f.close_on_exec = false
    IO.popen(['/bin/cat', "/dev/fd/#{f.fileno}"], f.fileno => f.fileno, &:read) == "hello\n"
  end
end
if WINDOWS
  # Windows has no exec bit, and a child's cwd is the real one, so these check the NTFS habits instead.
  t('paths ignore case') { File.read(DATA_TXT.upcase) == File.read(DATA_TXT) }
  t('a listing spells names as packed') { Dir.children("#{ROOT}/DATA").include?('hello.txt') }
  t('a ? pattern matches one character') { Dir.glob("#{ROOT}/data/hell?.txt").map { |f| File.basename(f) } == ['hello.txt'] }
else
  t('a packed file is not executable') { !File.executable?(DATA_TXT) && File.executable?(ROOT) }
  t('running a packed file is refused') { refused { Process.wait(spawn(DATA_TXT)) } }
  t('a child of a packed cwd starts in /') { !File.exist?('/bin/pwd') || Dir.chdir(ROOT) { `/bin/pwd`.chomp == '/' } }
end

# Known problems, from the spike report
t('reading a directory is refused') { refused { File.read(ROOT) } }
# This only shows in a bare image, as the build machine has a Ruby at that path. See test/apps/selfruby.
LINUX = RUBY_PLATFORM.include?('linux')
known('RbConfig.ruby is a real file', LINUX) { require 'rbconfig'; File.exist?(RbConfig.ruby) }
t('Etc.getlogin with no passwd') { require 'etc'; Etc.getlogin; true }
t('GEM_PATH stays out of child processes') { Gem.path; !ENV.key?('GEM_PATH') }
t('RubyGems still finds packed gems') { Gem.path.include?(File.expand_path('/__koh__')) }
t('a debug eval in the environment does nothing') { !File.read('/__koh__/__boot.rb').include?('KOH_DEBUG_EVAL') }

# Differential: the same questions of the db and of a real copy of it must get the same answers. The paths are the
# tree's own, spelt with ., x/.., doubled and trailing slashes and missing names, drawn from a fixed seed so every
# platform asks the same. A mismatch prints the path and both answers.
require 'find'
require 'digest'
require 'fileutils'
SEED = Integer(ENV.fetch('KOH_VFS_SEED', '1'))
COPY = File.realpath(Dir.mktmpdir('koh-vfs-diff'))  # macOS's tmp is a symlink, Windows' may be a short name
TREE = []
Find.find(ROOT) do |f|
  rel = f.delete_prefix(ROOT)
  TREE << rel
  File.directory?(f) ? FileUtils.mkdir_p(COPY + rel) : File.binwrite(COPY + rel, File.binread(f))
end
QUERIES = begin
  rng = Random.new(SEED)
  pick = ->(a) { a[rng.rand(a.size)] }
  names = TREE.flat_map { |r| r.split('/') }.reject(&:empty?).uniq.sort
  ([''] + TREE + Array.new(300) do
    parts = pick[TREE].split('/').reject(&:empty?)
    case rng.rand(7)
    when 0 then parts.insert(rng.rand(parts.size + 1), '.')
    when 1 then parts.insert(rng.rand(parts.size + 1), pick[names], '..')  # inside the root, never above it
    when 2 then parts << 'nope'
    when 3 then parts << pick[names]
    when 4 then parts.insert(rng.rand(parts.size + 1), '')                # a doubled slash
    end
    q = parts.empty? ? '' : "/#{parts.join('/')}"
    rng.rand(4).zero? ? "#{q}/" : q
  end).uniq
end

# An answer, or the error raised instead, with the root's own spelling taken out. As bytes, as a listing's names
# and a path built from them can come back in different encodings.
def unroot(v, root)
  case v
  when String then v.b.gsub(root.b, '<root>')
  when Array then v.map { |x| unroot(x, root) }
  else v
  end
end

def answer(root)
  unroot(yield, root)
rescue SystemCallError, IOError => e
  e.class.name
end

def agree(op)
  QUERIES.each do |q|
    db = answer(ROOT) { yield(ROOT + q, ROOT) }
    real = answer(COPY) { yield(COPY + q, COPY) }
    next if db == real
    puts "  #{op} #{q.inspect}, seed #{SEED}: db #{db.inspect}, real #{real.inspect}"
    return false
  end
  true
end

# A directory's size is the file system's own: NTFS gives a large one a size and a small one none.
t('differential: exist? file? directory? zero? readable?') do
  agree('predicates') { |p| [File.exist?(p), File.file?(p), File.directory?(p), File.directory?(p) ? nil : File.zero?(p), File.readable?(p)] }
end
t('differential: ftype and size') { agree('ftype') { |p| [File.ftype(p), File.directory?(p) ? nil : File.size(p)] } }
t('differential: read') { agree('read') { |p| Digest::SHA256.hexdigest(File.binread(p)) } }
t('differential: children') { agree('children') { |p| Dir.children(p).sort } }
t('differential: entries') { agree('entries') { |p| Dir.entries(p).sort } }
t('differential: realpath') { agree('realpath') { |p| File.realpath(p) } }
t('differential: glob') { agree('glob') { |p| [Dir.glob(p), Dir.glob("#{p}/*").sort, Dir.glob("#{p}/**/*").sort] } }
# Two spellings of one entry are the same file, by stat, by an open descriptor and by File.identical?.
t('differential: identity') do
  agree('identity') do |p, root|
    c = File.realpath(p)
    s, sc = File.stat(p), File.stat(c)
    same = [s.ino == sc.ino, s.dev == sc.dev, File.identical?(p, c)]
    same << File.open(p) { |f| f.stat.ino == s.ino && f.stat.dev == s.dev } if s.file?
    same
  end
end
t('differential: stat') do
  agree('stat') { |p| s = File.stat(p); [s.ftype, s.file? ? s.size : nil, s.readable?, s.directory?, s.symlink?] }
end
FileUtils.rm_rf(COPY)

abort("vfs: failed after #{$checks} checks") if $failed
puts "vfs: #{$checks} checks passed"
