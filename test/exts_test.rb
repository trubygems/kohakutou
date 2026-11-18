# Checks lib/kohakutou/exts.rb against fixture gems and Makefiles, with nm, ar and make stubbed, so it needs no toolchain.
# usage: ruby test/exts_test.rb
require 'tmpdir'
require 'stringio'
require 'rubygems'
require_relative '../lib/kohakutou/exts'

$failed = 0
def check(name, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{name}"
  $failed += 1 unless ok
end

def write(path, text)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, text)
end

def gem!(home, name, exts = {}, deps: [])
  spec = Gem::Specification.new do |s|
    s.name, s.version, s.summary, s.authors, s.files = name, '1.0', name, ['x'], []
    deps.each { |d| s.add_runtime_dependency d }
  end
  write("#{home}/specifications/#{name}-1.0.gemspec", spec.to_ruby)
  exts.each do |dir, makefile|
    write("#{home}/gems/#{name}-1.0/ext/#{dir}/extconf.rb", '')
    write("#{home}/gems/#{name}-1.0/ext/#{dir}/Makefile", makefile) if makefile
  end
end

def makefile(target, prefix: '', objs: "#{target}.o", libs: '', eol: "\n")
  ["SHELL = /bin/sh", "target_prefix = #{prefix}", "LIBS = #{libs}", "OBJS = #{objs}", "TARGET = #{target}", "all:", '']
    .join(eol)
end

# Reads the rsp as build.sh would source it.
def rsp(path) = File.readlines(path).to_h { |l| k, v = l.chomp.split('=', 2); [k, Shellwords.split(v).join] }

Dir.mktmpdir do |t|
  log = "#{t}/tools.log"
  bin = "#{t}/bin"
  # nm says an archive defines the Init_ its name holds; make and ar only log, and ar makes the archive.
  write("#{bin}/nm", <<~'SH')
    #!/bin/sh
    for a; do case "$a" in -*) ;; *) echo "0000 T ${KOH_TEST_PREFIX}Init_$(basename "$a" .a)" ;; esac; done
  SH
  write("#{bin}/make", %(#!/bin/sh\necho "make $*" >> #{log}\n))
  write("#{bin}/ar", %(#!/bin/sh\necho "ar $*" >> #{log}\n[ -f "$2" ] && echo "stale $2" >> #{log}\n: > "$2"\n))
  FileUtils.chmod(0o755, Dir["#{bin}/*"])

  rb = "#{t}/ruby"
  write("#{rb}/ext/extinit.c", <<~C)
    init(Init_parser, "json/ext/parser");
    init(Init_objspace, "objspace");
    init(Init_coverage, "coverage");
    init(Init_date_core, "date_core");
  C
  %w[parser objspace coverage date_core].each { |n| write("#{rb}/ext/#{n}/#{n}.a", '') }

  home = "#{t}/gems"
  gem!(home, 'app-root', deps: %w[foo json nio4r prism])
  gem!(home, 'foo', { 'foo' => makefile('foo', libs: '-lfoo $(LIBRUBYARG) /x/libz.a -lfoo -llzma -l$(X) -llibbar -lm') })
  gem!(home, 'json', { 'json/ext/parser' => makefile('parser', prefix: '/json/ext', objs: 'parser.o', eol: "\r\n"),
                       'json/ext/ports/x' => makefile('ignored') })
  gem!(home, 'nio4r', { 'nio4r' => makefile('') })
  gem!(home, 'prism', { 'prism' => makefile('prism') })
  gem!(home, 'sqlite3', { 'sqlite3' => makefile('sqlite3_native', libs: '-lm') })
  gem!(home, 'sqlite3-system', { 'sqlite3' => makefile('sqlite3_native', libs: '-lsqlite3 -lm') })

  app = "#{t}/app"
  write("#{app}/koh.gems", "app-root\n")
  write("#{app}/koh.libs", "# a comment\n-lpgcommon ${KOH_TEST_DIR}/libq.a\r\n-lfoo\n")
  write("#{app}/koh.libs.windows", "-lpq $KOH_TEST_DIR/libw.a\n")
  libdir = "#{t}/static-libs"
  write("#{libdir}/libfoo.a", '')

  # Through sh, as Windows' Ruby doesn't run a script by its #! line.
  sh = ->(tool) { "sh #{Shellwords.escape("#{bin}/#{tool}")}" }
  env = { 'NM' => sh['nm'], 'AR' => sh['ar'], 'MAKE' => sh['make'], 'KOH_TEST_DIR' => '/d', 'KOH_LIBDIR' => libdir }
  run = lambda do |os, **o|
    FileUtils.rm_f(log)
    work = "#{t}/w-#{os}-#{o.hash.abs}"
    out = StringIO.new
    ENV['KOH_TEST_PREFIX'] = os == 'macos' ? '_' : ''
    e = Kohakutou::Exts.new(gem_home: home, app_dir: app, work: work, ruby_build: rb, os: os, name: 'app',
                            env: env, out: out, **o).run
    [e, work, out.string, File.exist?(log) ? File.read(log) : '']
  end

  # Linux, building.
  _, w, said, tools = run['linux']
  r = rsp("#{w}/app.exts.rsp")
  check 'a gem replacing a stdlib extension drops its archive', r['ALLA'] == 'ext/coverage/coverage.a ext/date_core/date_core.a ext/objspace/objspace.a'
  check 'and its extinit.c line', !File.read("#{w}/extinit.c").include?('json/ext/parser') && File.read("#{w}/extinit.c").include?('"objspace"')
  check 'each extension is archived under its feature name', r['EXTA'] == "#{w}/gem_foo.a #{w}/gem_json_ext_parser.a"
  check 'a CRLF Makefile reads like any other', said.include?('static ext: json/ext/parser.so')
  check 'ports and tmp are left out', !said.include?('ignored')
  check 'no TARGET is no native code', said.include?('no native code: nio4r-1.0')
  check 'prism is left to stdlib', File.read("#{w}/app.skip") == "prism-1.0\n" && said.include?('stdlib keeps: prism-1.0')
  check 'Linux keeps LIBS libraries once, in order, then koh.libs as is',
        r['GEMLIBS'] == '-lfoo /x/libz.a -llzma -l$(X) -llibbar -lm -lpgcommon /d/libq.a -lfoo'
  h = File.read("#{w}/static_exts.h")
  check 'static_exts.h registers each extension',
        h == " void Init_foo(void); void Init_parser(void);\nextern void ruby_init_ext(const char *, void (*)(void));\n" \
             "static void koh_register_static_exts(void){ ruby_init_ext(\"foo.so\", Init_foo); " \
             "ruby_init_ext(\"json/ext/parser.so\", Init_parser);}\n"
  check 'make runs with -j8 on Linux', tools.include?('make -j8')
  check 'ar archives the OBJS', tools.include?("ar rcs #{w}/gem_json_ext_parser.a parser.o")

  # A second run doesn't add to the archive the first made.
  FileUtils.rm_f(log)
  Kohakutou::Exts.new(gem_home: home, app_dir: app, work: w, ruby_build: rb, os: 'linux', name: 'app', env: env, out: StringIO.new).run
  check 'an old archive is deleted first', !File.read(log).include?('stale')

  # --min, and no build.
  _, w, said, tools = run['linux', min: true, build: false]
  check '--min drops rarely used stdlib extensions', !File.read("#{w}/extinit.c").include?('objspace') &&
                                                      rsp("#{w}/app.exts.rsp")['ALLA'] == 'ext/date_core/date_core.a'
  check '--no-build runs neither make nor ar, but names the archives', tools.empty? && rsp("#{w}/app.exts.rsp")['EXTA'].include?('gem_foo.a')
  check 'gem libs line', said.include?('gem libs: -lfoo')

  # macOS: lzma dropped, -lX resolved to KOH_LIBDIR, koh.libs de-duplicated, symbols with _.
  _, w, _, = run['macos', build: false]
  libs = rsp("#{w}/app.exts.rsp")['GEMLIBS'].split
  check 'macOS drops -llzma and resolves -lfoo to KOH_LIBDIR', !libs.include?('-llzma') && libs.first == "#{libdir}/libfoo.a"
  check 'macOS de-duplicates koh.libs too', libs.count("#{libdir}/libfoo.a") == 1 && libs.last == '/d/libq.a'
  check 'macOS finds stdlib symbols with their _', !rsp("#{w}/app.exts.rsp")['ALLA'].include?('parser')

  # Windows: make variables and -llib dropped, koh.libs.windows wins, make gets ARCH_FLAG.
  _, w, _, tools = run['windows', build: true]
  libs = rsp("#{w}/app.exts.rsp")['GEMLIBS'].split
  check 'Windows drops -l$(...) and -llib*', !libs.any? { |x| x.start_with?('-l$(', '-llib') }
  check 'Windows reads koh.libs.windows over koh.libs', libs.last(2) == %w[-lpq /d/libw.a] && !libs.include?('-lpgcommon')
  check 'Windows make gets ARCH_FLAG', tools.include?('ARCH_FLAG=')

  # SQLite: the runtime no longer links it, so the gem may bring its own copy or use the system's.
  # Gem::Specification.load caches by path, so each case has its own root.
  gem!(home, 'root-vendored', deps: %w[sqlite3])
  gem!(home, 'root-system', deps: %w[sqlite3-system])
  write("#{app}/koh.gems", "root-vendored\n")
  _, _, said, = run['linux', build: false]
  check 'a vendored SQLite links', said.include?('static ext: sqlite3_native.so')
  write("#{app}/koh.gems", "root-system\n")
  _, _, said, = run['linux', build: false]
  check 'a system SQLite links', said.include?('static ext: sqlite3_native.so')

  # The pure functions.
  check 'makefile strips the prefix\'s slash', Kohakutou::Exts.makefile("#{home}/gems/json-1.0/ext/json/ext/parser/Makefile")['target_prefix'] == 'json/ext'
  check 'no koh.libs is no libraries', Kohakutou::Exts.app_libs(t, 'linux').empty?
  check 'drop_init leaves an unknown feature alone', Kohakutou::Exts.drop_init("init(Init_a, \"a\");\n", 'b') == ["init(Init_a, \"a\");\n", nil]
  check 'an unknown --os is refused', (begin; Kohakutou::Exts.new(gem_home: '', app_dir: '', work: '', ruby_build: '', os: 'bsd'); false; rescue Kohakutou::Error; true; end)
end

abort "#{$failed} exts checks failed" if $failed > 0
puts 'exts checks passed'
