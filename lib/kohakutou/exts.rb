require 'etc'
require 'fileutils'
require 'open3'
require 'shellwords'
require_relative 'version'
require_relative 'closure'

module Kohakutou
  # Finds and builds the native extensions an app's gems link statically, as each platform's build.sh did in shell:
  # which gems have one, what mkmf's Makefile says to archive and link, which stdlib extension a gem replaces. The
  # compile and link lines stay in build.sh; this writes what they read, into the work directory:
  #
  #   extinit.c          Ruby's stdlib extension list, less what gems replace
  #   static_exts.h      the gems' Init_ functions, registered with ruby_init_ext
  #   <name>.skip        gems left to stdlib, for pack --skip-file
  #   <name>.exts.rsp    ALLA, EXTA and GEMLIBS, for build.sh to source
  #
  # Assumes mkmf's Makefiles and Init_$(TARGET), which every gem we link has.
  class Exts
    # What differs between platforms. Tools come from NM, AR and MAKE, each a command and any arguments, so this holds
    # no toolchain paths.
    OS = {
      'linux' => { nm: 'nm', nm_args: %w[--defined-only], prefix: '', ar: 'ar', drop: [], libdir: false },
      # nokogiri adds -llzma whenever the SDK has it, though its libxml2 is built without lzma and never calls it.
      'macos' => { nm: 'nm', nm_args: %w[-g], prefix: '_', ar: 'ar', drop: [/\A-llzma\z/], libdir: true },
      # MSYS2's Makefiles name some libraries through make variables, or as -llibX, neither of which links here.
      'windows' => { nm: 'llvm-nm', nm_args: %w[-g], prefix: '', ar: 'llvm-ar', drop: [/\A-l\$\(/, /\A-llib/], libdir: false }
    }.freeze

    # Dropping these breaks encoding conversions and the extensions' requires, so an app opts in with --min.
    MIN_DROPS = %w[objspace coverage pty continuation digest/bubblebabble digest/rmd160].freeze
    SKIP_DIRS = %r{/ext/.*/(ports|tmp)/}

    attr_reader :alla, :exta, :gemlibs, :skip, :decls, :regs

    def initialize(gem_home:, app_dir:, work:, ruby_build:, os:, name: File.basename(app_dir), min: false, build: true,
                   env: ENV, out: $stdout)
      @os = OS.fetch(os) { raise Error, "--os is linux, macos or windows, not #{os}" }
      @os_name = os
      @gem_home, @app_dir, @work, @rb, @name, @min, @build, @env, @out = gem_home, app_dir, work, ruby_build, name, min, build, env, out
      @nm = Shellwords.split(env['NM'] || @os[:nm])
      @ar = Shellwords.split(env['AR'] || @os[:ar])
      @make = Shellwords.split(env['MAKE'] || 'make')
      @ruby = env['RUBY'] || 'ruby'
    end

    def run
      FileUtils.mkdir_p(@work)
      @extinit = File.binread("#{@rb}/ext/extinit.c")
      @alla = Dir.glob('ext/**/*.a', base: @rb).sort
      @exta, @gemlibs, @skip, @decls, @regs = [], [], [], [], []
      Closure.of(@gem_home, roots).each { |g| gem_exts(g) }
      app_libs
      MIN_DROPS.each { |e| drop_stdlib_ext(e) } if @min
      write
      self
    end

    # A Makefile's assignments that matter here, as `sed -n 's/^X = //p'` read them.
    def self.makefile(path)
      vars = {}
      File.foreach(path) do |line|
        m = line.chomp.delete_suffix("\r").match(/\A(TARGET|target_prefix|OBJS|LIBS) = (.*)\z/) or next
        vars[m[1]] ||= m[2]
      end
      vars['target_prefix'] = vars['target_prefix'].to_s.delete_prefix('/')
      vars
    end

    # The tokens of an app's koh.libs.<os>, else koh.libs: comments dropped and $VAR or ${VAR} expanded, as the
    # shell's `eval echo` did.
    def self.app_libs(app_dir, os, env = ENV)
      file = ["#{app_dir}/koh.libs.#{os}", "#{app_dir}/koh.libs"].find { |f| File.file?(f) } or return []
      File.read(file).delete("\r").lines.reject { |l| l.start_with?('#') }.join(' ')
          .gsub(/\$\{(\w+)\}|\$(\w+)/) { env[$1 || $2].to_s }.split
    end

    # Removes a stdlib extension's line from extinit.c, returning the new text and its Init_ symbol, or nil.
    def self.drop_init(extinit, feature)
      sym = extinit[/init\((Init_[A-Za-z0-9_]*), "#{Regexp.escape(feature)}"\)/, 1] or return [extinit, nil]
      [extinit.lines.reject { |l| l.include?("init(#{sym}, ") }.join, sym]
    end

    private

    def say(line) = @out.puts(line)

    def roots
      File.read("#{@app_dir}/koh.gems").split
    end

    def gem_exts(g)
      ext = "#{@gem_home}/gems/#{g}/ext"
      return unless File.directory?(ext)
      Dir.glob("#{ext}/**/extconf.rb").sort.reject { |c| c.match?(SKIP_DIRS) }.each do |conf|
        d = File.dirname(conf)
        # gem install left a Makefile configured with this gem's build options, so keep it.
        sh!(d, [@ruby, 'extconf.rb'], "extconf failed: #{d}") unless File.file?("#{d}/Makefile")
        mk = Exts.makefile("#{d}/Makefile")
        t, pre = mk['TARGET'].to_s, mk['target_prefix']
        # The VFS links libsqlite3; a gem vendoring its own would put a second copy, and second symbols, in the binary.
        if t == 'sqlite3_native' && !mk['LIBS'].to_s.match?(/(\A|\s)-lsqlite3(\s|\z)/)
          raise Error, "#{g} builds its own SQLite. Install it with -- --enable-system-libraries so it shares the runtime's."
        end
        # nio4r on Windows has a pure Ruby engine and a dummy Makefile.
        next say("no native code: #{g}") if t.empty?
        # Ruby's own parser is prism: its core is inside libruby, so the gem's copy can't be linked with it.
        if t == 'prism'
          say("stdlib keeps: #{g}")
          @skip << g
          next
        end
        feature = pre.empty? ? t : "#{pre}/#{t}"
        drop_stdlib_ext(feature)
        lib = "#{@work}/gem_#{feature.tr('/', '_')}.a"
        archive(d, lib, mk['OBJS'].to_s.split) if @build
        @exta << lib
        # Whatever the extension links against (nokogiri's libxml2.a and friends) joins the final link.
        mk['LIBS'].to_s.split.each do |tok|
          next unless tok.end_with?('.a') || tok.start_with?('-l')
          next if @os[:drop].any? { |re| tok.match?(re) }
          add_lib(tok)
        end
        @decls << "void Init_#{t}(void);"
        @regs << "ruby_init_ext(\"#{feature}.so\", Init_#{t});"
        say("static ext: #{feature}.so")
      end
    end

    # A static library's own dependencies aren't in the gem's Makefile, so an app lists them in koh.libs.
    # macOS de-duplicates and resolves these as it does the Makefile's; Linux and Windows append them as they are.
    def app_libs
      toks = Exts.app_libs(@app_dir, @os_name, @env)
      @os[:libdir] ? toks.each { |t| add_lib(t) } : @gemlibs.concat(toks)
    end

    # Adds a library once. On macOS, -lX becomes $KOH_LIBDIR/libX.a when that exists, so a dylib of the same name can't win.
    def add_lib(tok)
      if @os[:libdir] && tok.start_with?('-l') && @env['KOH_LIBDIR']
        a = "#{@env['KOH_LIBDIR']}/lib#{tok.delete_prefix('-l')}.a"
        tok = a if File.file?(a)
      end
      @gemlibs << tok unless @gemlibs.include?(tok)
    end

    # Stdlib links its extensions statically. A gem providing the same feature replaces stdlib's copy, as RubyGems
    # would activate the gem. extinit.c lists them: Ruby renames these Init_ symbols, so their names don't match the gem's.
    def drop_stdlib_ext(feature)
      @extinit, sym = Exts.drop_init(@extinit, feature)
      return unless sym
      want = " T #{@os[:prefix]}#{sym}"
      @alla.reject! do |a|
        out, = Open3.capture2e(*@nm, *@os[:nm_args], "#{@rb}/#{a}")
        out.each_line.any? { |l| l.chomp.end_with?(want) }
      end
      say("gem replaces stdlib: #{feature}")
    end

    def archive(dir, lib, objs)
      args = [*@make, "-j#{@os_name == 'windows' ? Etc.nprocessors : 8}"]
      args << "ARCH_FLAG=#{@env['STATIC_DEFS']}" if @os_name == 'windows'
      sh!(dir, args, "make failed: #{dir}")
      File.delete(lib) if File.exist?(lib)  # ar adds to an archive, and a stale object would link
      sh!(dir, [*@ar, 'rcs', lib, *objs], "#{@ar.first} failed: #{dir}")
    end

    def sh!(dir, args, failure)
      out, status = Open3.capture2e(*args, chdir: dir)
      return if status.success?
      say(out.lines.last(30).join)
      raise Error, failure
    end

    def write
      File.binwrite("#{@work}/extinit.c", @extinit)
      File.binwrite("#{@work}/static_exts.h",
                 "#{@decls.map { |x| " #{x}" }.join}\nextern void ruby_init_ext(const char *, void (*)(void));\n" \
                 "static void koh_register_static_exts(void){#{@regs.map { |x| " #{x}" }.join}}\n")
      File.binwrite("#{@work}/#{@name}.skip", @skip.map { |g| "#{g}\n" }.join)
      File.binwrite("#{@work}/#{@name}.exts.rsp", { 'ALLA' => @alla, 'EXTA' => @exta, 'GEMLIBS' => @gemlibs }
        .map { |k, v| "#{k}=#{Shellwords.escape(v.join(' '))}\n" }.join)
      say("gem libs:#{@gemlibs.map { |x| " #{x}" }.join}")
    end
  end
end
