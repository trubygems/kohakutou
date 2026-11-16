require 'rbconfig'
require 'find'
require 'fileutils'
require 'rubygems'
require 'zlib'
require_relative 'version'
require_relative 'database'
require_relative 'join'

module Kohakutou
  # Packs stdlib, an app's gems and the app into a SQLite database, which the runtime serves as a filesystem.
  class Packer
    RUNTIME = File.expand_path('../../runtime', __dir__)
    # Native libraries too: the runtime links extensions statically and won't dlopen from the pack, so a Ruby's own
    # .bundle, .so or .dll files are dead weight, as are the debug symbols beside them.
    SKIP_EXT = %w[o a so bundle dylib dll c h cc cpp gemspec].freeze
    SKIP_DEBUG = %r{\.dSYM(/|\z)}
    # Gems read data files outside their require paths (pact_broker's db/ and public/), so take the
    # whole gem apart from its build tree, and its tests when trimming. A require path is always kept.
    BUILD_DIRS = %w[ext ports tmp patches gumbo-parser .github].freeze
    TEST_DIRS = %w[spec test].freeze
    # Trimming leaves out what CRuby can't run (JRuby's sources) and a gem's top-level docs. Files inside the gem,
    # such as stylesheets, source maps and templates in Markdown, stay, as gems serve and read them.
    TRIM_FILE = /\.(jar|java)\z/
    TRIM_DOC = %r{\Agems/[^/]+/(docs?/|[^/]+\.(md|rdoc|ronn|txt)\z)}
    LICENCE = /licen[cs]e|copying/i
    # Where a packer running from its own binary finds what an installed Ruby keeps in RbConfig's directories.
    SELF = '/__koh__'
    SELF_HOSTED = File.exist?("#{SELF}/__boot.rb")
    TRIM_STD = %r{\Astdlib/(bundler(/|\.rb)|prism/translation)}
    TRIM_SPEC = %w[bundler].freeze
    # What koh and its neighbours keep in an app's directory, none of which the app runs.
    SKIP_APP_DIR = %r{\A(\.koh|\.git|\.bundle)(/|\z)}

    # app::       the App to pack.
    # leave_out:: more files of the app's not to pack, as a binary built into its own directory.
    # skip_file:: gems whose stdlib copy stays, one a line. A build writes it when a gem's extension can't be linked.
    # skip_ext::  more file extensions to leave out, as a platform's native libraries differ.
    # trim::      leave out docs, source maps and other files gems don't run.
    # compress::  deflate each packed file.
    # ca_file::   a CA bundle to pack, for a machine without one.
    # debug::     make the binary run the Ruby in KOH_DEBUG_EVAL and exit, for experiments. Never on by
    #             default: a shipped binary shouldn't run code from its environment.
    def initialize(out:, gem_home:, app:, leave_out: [], skip_file: nil, skip_ext: [], trim: false, compress: false, ca_file: nil, debug: false, runtime: RUNTIME)
      @out, @gem_home, @app, @leave_out = out, gem_home, app, leave_out
      @skip = skip_file && File.exist?(skip_file) ? File.readlines(skip_file, chomp: true) : []
      @skip_file = /\.(#{(SKIP_EXT + skip_ext).join('|')})\z/
      @trim, @compress, @ca_file, @debug, @runtime = trim, compress, ca_file, debug, runtime
      @files = {}
    end

    def pack
      full_names = @app.gem_names(@gem_home)
      specs = full_names.map { |full| Gem::Specification.load("#{@gem_home}/specifications/#{full}.gemspec") or raise Error, "no spec: #{full}" }
      check_skipped(specs)
      kept = specs.reject { |s| @skip.include?(s.full_name) }
      load_path = add_code(kept)
      add_entry
      add_specs(kept)
      add_runtime(load_path)
      add_self_ruby if File.exist?("#{@app.dir}/koh.selfruby")
      add_ca if @ca_file
      trim if @trim
      write_db
      puts "packed #{@app.name}: #{@files.size} files, #{full_names.size} gems, load path #{load_path.size}"
    end

    private

    def add(dir, prefix, skip_dir = nil)
      return unless File.directory?(dir)
      Find.find(dir) do |f|
        next unless File.file?(f)
        next if f =~ @skip_file || f =~ SKIP_DEBUG
        rel = f.delete_prefix(dir + '/')
        next if skip_dir && rel =~ skip_dir
        @files["#{prefix}/#{rel}"] = f
      end
    end

    def skip_dir(spec)
      tops = spec.require_paths.map { |rp| rp.split('/').first }
      names = BUILD_DIRS + (@trim ? TEST_DIRS : []) - tops
      %r{\A(#{names.map { |n| Regexp.escape(n) }.join('|')})(/|\z)}
    end

    # A skipped gem is replaced by stdlib's copy, which must still satisfy everything that depends on it.
    def check_skipped(specs)
      specs.select { |s| @skip.include?(s.full_name) }.each do |gem|
        std = Dir["#{default_specs}/#{gem.name}-[0-9]*.gemspec"].filter_map { |f| Gem::Specification.load(f) }.first
        raise Error, "#{gem.full_name} was skipped but stdlib has no #{gem.name}" unless std
        specs.each do |s|
          s.runtime_dependencies.select { |d| d.name == gem.name }.each do |d|
            raise Error, "#{s.full_name} needs #{gem.name} #{d.requirement}, stdlib has #{std.version}" unless d.requirement.satisfied_by?(std.version)
          end
        end
        puts "stdlib #{std.full_name} replaces #{gem.full_name}"
      end
    end

    def default_specs
      SELF_HOSTED ? "#{SELF}/specifications" : Gem.default_specifications_dir
    end

    def add_code(kept)
      lp = ['app/lib']
      add(SELF_HOSTED ? "#{SELF}/stdlib" : RbConfig::CONFIG['rubylibdir'], 'stdlib')
      add(SELF_HOSTED ? "#{SELF}/stdlib-arch" : RbConfig::CONFIG['archdir'], 'stdlib-arch')
      kept.each do |s|
        add("#{@gem_home}/gems/#{s.full_name}", "gems/#{s.full_name}", skip_dir(s))
        s.require_paths.each { |rp| lp << "gems/#{s.full_name}/#{rp}" unless rp.start_with?('/') || rp.include?('extensions') }
      end
      lp.push('stdlib', 'stdlib-arch', 'koh-lib')  # gems first, so a gem replaces its stdlib version
      follow_runtime unless SELF_HOSTED
      add(@app.dir, 'app', SKIP_APP_DIR)
      @files.reject! { |path, file| path.start_with?('app/') && @leave_out.include?(File.expand_path(file)) }
      lp.uniq
    end

    # Run from a gem, rbconfig.rb is the packing Ruby's, which can be another platform's (an arm64 Ruby packing for
    # Rosetta, glibc packing for musl) or patch level. Gems ask it which platform and Ruby they're on, so what says
    # that is taken from the runtime when it loads. The build settings stay the packing Ruby's: nothing in a koh binary
    # builds an extension.
    FOLLOW_RUNTIME = <<~'RUBY'

      # Added by koh pack: the platform and version are the runtime's, whichever Ruby packed this.
      module RbConfig
        platform, version = RUBY_PLATFORM, RUBY_VERSION
        cpu, os = platform.split('-', 2)
        major, minor, teeny = version.split('.')
        dlext, soext, exeext, sitearch = 'so', 'so', '', platform
        case os
        when /\Adarwin/ then vendor, dlext, soext = 'apple', 'bundle', 'dylib'
        when /\Amingw/ then vendor, os, soext, exeext, sitearch = 'w64', 'mingw32', 'dll', '.exe', "#{cpu}-#{os.split('-').last}"
        else vendor = cpu == 'x86_64' ? 'pc' : 'unknown'
        end
        triplet = "#{cpu}-#{vendor}-#{os}"
        { 'arch' => platform, 'sitearch' => sitearch, 'host' => triplet, 'target' => triplet,
          'host_cpu' => cpu, 'target_cpu' => cpu, 'host_os' => os, 'target_os' => os, 'host_vendor' => vendor,
          'target_vendor' => vendor, 'DLEXT' => dlext, 'SOEXT' => soext, 'EXEEXT' => exeext, 'MAJOR' => major,
          'MINOR' => minor, 'TEENY' => teeny, 'PATCHLEVEL' => RUBY_PATCHLEVEL.to_s, 'RUBY_PROGRAM_VERSION' => version }.each do |k, v|
          CONFIG[k] = v.dup
          MAKEFILE_CONFIG[k] = v.dup
        end
      end
    RUBY

    def follow_runtime
      rc = @files['stdlib-arch/rbconfig.rb'] or raise Error, "no rbconfig.rb in #{RbConfig::CONFIG['archdir']}"
      patched = "#{@out}.rbconfig-runtime"
      File.write(patched, File.read(rc) + FOLLOW_RUNTIME)
      @files['stdlib-arch/rbconfig.rb'] = patched
    end

    # The runtime starts app/main.rb, so a bin gets one that runs it as if it had been run itself.
    def add_entry
      return unless @app.bin
      @files["app/#{@app.bin}"] or raise Error, "#{App::CONFIG} says bin is #{@app.bin}, which isn't in #{@app.dir}"
      main = "#{@out}.main"
      File.write(main, "$0 = #{"#{SELF}/app/#{@app.bin}".dump}\nload $0\n")
      @files['app/main.rb'] = main
    end

    # RubyGems loads on the first use of Gem, and from then on Kernel#gem is real, so it needs specs to
    # find. The binary is its own GEM_PATH: gems/ is packed already, and this adds specifications/.
    # Extensions are linked in, so the specs must not ask for built ones.
    def add_specs(kept)
      dir = "#{@out}.specs"
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(dir)
      default = Dir["#{default_specs}/*.gemspec"].filter_map { |f| Gem::Specification.load(f) }
      names = kept.map(&:name)
      (kept + default.reject { |s| names.include?(s.name) }).each do |s|
        s.extensions = []
        path = "#{dir}/#{s.full_name}.gemspec"
        File.write(path, s.to_ruby)
        @files["specifications/#{s.full_name}.gemspec"] = path
      end
    end

    def add_runtime(load_path)
      lp = "#{@out}.lp"
      File.write(lp, load_path.join("\n"))
      @files['__load_path'] = lp
      @files['koh-lib/rubygems/defaults/operating_system.rb'] = "#{@runtime}/rubygems_hook.rb"
      boot = "#{@runtime}/boot.rb"
      if @debug
        debug = "#{@out}.boot"
        File.write(debug, File.read(boot) + "if (d = ENV.delete('KOH_DEBUG_EVAL')) then eval(d, TOPLEVEL_BINDING); exit end\n")
        boot = debug
      end
      @files['__boot.rb'] = boot
      # The Ruby whose stdlib this is, which join checks against the runtime's. Too short to deflate, so join can find
      # it in the db's bytes.
      version = "#{@out}.ruby"
      File.write(version, "#{Join::RUBY_MARK}#{RUBY_VERSION}\n")
      @files['__ruby_version'] = version
    end

    # koh.selfruby: RbConfig.ruby is this binary, which acts as Ruby when the app runs it. See stub.c.
    def add_self_ruby
      rc = @files['stdlib-arch/rbconfig.rb'] or raise Error, 'no rbconfig.rb to pack'
      patched = "#{@out}.rbconfig"
      File.write(patched, File.read(rc) + <<~RUBY)
        if (exe = ENV['KOH_RUBY'])
          RbConfig::CONFIG['bindir'] = File.dirname(exe)
          RbConfig::CONFIG['EXEEXT'] = File.extname(exe)
          RbConfig::CONFIG['ruby_install_name'] = RbConfig::CONFIG['RUBY_INSTALL_NAME'] = File.basename(exe, File.extname(exe))
        end
      RUBY
      @files['stdlib-arch/rbconfig.rb'] = patched
      @files['__self_ruby'] = "#{@app.dir}/koh.selfruby"
    end

    def add_ca
      raise Error, "no CA bundle at #{@ca_file}" unless File.file?(@ca_file)
      @files['__cacert.pem'] = @ca_file
    end

    def trim
      @files.reject! do |k, _|
        k =~ TRIM_STD || (k.start_with?('gems/') && (k =~ TRIM_FILE || k =~ TRIM_DOC) && File.basename(k) !~ LICENCE) ||
          TRIM_SPEC.any? { |n| k.start_with?("specifications/#{n}-") }
      end
    end

    def write_db
      rows = @files.map { |path, file| [path, File.size(file), -> { contents(file) }] }
      Database.write(@out, rows, user_version: DB_FORMAT)
    end

    def contents(file)
      data = File.binread(file)
      return data unless @compress && !data.empty?
      z = Zlib.deflate(data, 9)
      z.bytesize < data.bytesize ? z : data
    end
  end
end
