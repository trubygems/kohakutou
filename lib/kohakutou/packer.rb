require 'rbconfig'
require 'find'
require 'fileutils'
require 'rubygems'
require 'zlib'
require_relative 'version'
require_relative 'closure'

module Kohakutou
  # Packs stdlib, an app's gems and the app into a SQLite database, which the runtime serves as a filesystem.
  class Packer
    RUNTIME = File.expand_path('../../runtime', __dir__)
    SKIP_EXT = %w[o a so c h cc cpp gemspec].freeze
    # Gems read data files outside their require paths (pact_broker's db/ and public/), so take the
    # whole gem apart from its build tree and its tests.
    SKIP_DIR = %r{\A(ext|ports|tmp|spec|test|patches|gumbo-parser|\.github)(/|\z)}
    TRIM_FILE = /\.(map|md|rdoc|ronn|scss|jar|java|gemspec)\z/
    LICENCE = /licen[cs]e|copying/i
    TRIM_STD = %r{\Astdlib/(bundler(/|\.rb)|prism/translation)}
    TRIM_SPEC = %w[bundler].freeze

    # skip_file:: gems whose stdlib copy stays, one a line. A build writes it when a gem's extension can't be linked.
    # skip_ext::  more file extensions to leave out, as a platform's native libraries differ.
    # trim::      leave out docs, source maps and other files gems don't run.
    # compress::  deflate each packed file.
    # ca_file::   a CA bundle to pack, for a machine without one.
    # debug::     make the binary run the Ruby in KOH_DEBUG_EVAL and exit, for experiments. Never on by
    #             default: a shipped binary shouldn't run code from its environment.
    def initialize(out:, gem_home:, app:, skip_file: nil, skip_ext: [], trim: false, compress: false, ca_file: nil, debug: false, runtime: RUNTIME)
      @out, @gem_home, @app = out, gem_home, app
      @skip = skip_file && File.exist?(skip_file) ? File.readlines(skip_file, chomp: true) : []
      @skip_file = /\.(#{(SKIP_EXT + skip_ext).join('|')})\z/
      @trim, @compress, @ca_file, @debug, @runtime = trim, compress, ca_file, debug, runtime
      @files = {}
    end

    def pack
      roots = File.read("#{@app}/koh.gems").split
      full_names = Closure.of(@gem_home, roots)
      specs = full_names.map { |full| Gem::Specification.load("#{@gem_home}/specifications/#{full}.gemspec") or raise Error, "no spec: #{full}" }
      check_skipped(specs)
      kept = specs.reject { |s| @skip.include?(s.full_name) }
      load_path = add_code(kept)
      add_specs(kept)
      add_runtime(load_path)
      add_self_ruby if File.exist?("#{@app}/koh.selfruby")
      add_ca if @ca_file
      trim if @trim
      write_db
      puts "packed #{File.basename(@app)}: #{@files.size} files, #{full_names.size} gems, load path #{load_path.size}"
    end

    private

    def add(dir, prefix, skip_dir = nil)
      return unless File.directory?(dir)
      Find.find(dir) do |f|
        next unless File.file?(f)
        next if f =~ @skip_file
        rel = f.delete_prefix(dir + '/')
        next if skip_dir && rel =~ skip_dir
        @files["#{prefix}/#{rel}"] = f
      end
    end

    # A skipped gem is replaced by stdlib's copy, which must still satisfy everything that depends on it.
    def check_skipped(specs)
      specs.select { |s| @skip.include?(s.full_name) }.each do |gem|
        std = Dir["#{Gem.default_specifications_dir}/#{gem.name}-[0-9]*.gemspec"].filter_map { |f| Gem::Specification.load(f) }.first
        raise Error, "#{gem.full_name} was skipped but stdlib has no #{gem.name}" unless std
        specs.each do |s|
          s.runtime_dependencies.select { |d| d.name == gem.name }.each do |d|
            raise Error, "#{s.full_name} needs #{gem.name} #{d.requirement}, stdlib has #{std.version}" unless d.requirement.satisfied_by?(std.version)
          end
        end
        puts "stdlib #{std.full_name} replaces #{gem.full_name}"
      end
    end

    def add_code(kept)
      lp = ['app/lib']
      add(RbConfig::CONFIG['rubylibdir'], 'stdlib')
      add(RbConfig::CONFIG['archdir'], 'stdlib-arch')
      kept.each do |s|
        add("#{@gem_home}/gems/#{s.full_name}", "gems/#{s.full_name}", SKIP_DIR)
        s.require_paths.each { |rp| lp << "gems/#{s.full_name}/#{rp}" unless rp.start_with?('/') || rp.include?('extensions') }
      end
      lp.push('stdlib', 'stdlib-arch', 'koh-lib')  # gems first, so a gem replaces its stdlib version
      add(@app, 'app')
      lp.uniq
    end

    # RubyGems loads on the first use of Gem, and from then on Kernel#gem is real, so it needs specs to
    # find. The binary is its own GEM_PATH: gems/ is packed already, and this adds specifications/.
    # Extensions are linked in, so the specs must not ask for built ones.
    def add_specs(kept)
      dir = "#{@out}.specs"
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p(dir)
      default = Dir["#{Gem.default_specifications_dir}/*.gemspec"].filter_map { |f| Gem::Specification.load(f) }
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
      @files['__self_ruby'] = "#{@app}/koh.selfruby"
    end

    def add_ca
      raise Error, "no CA bundle at #{@ca_file}" unless File.file?(@ca_file)
      @files['__cacert.pem'] = @ca_file
    end

    def trim
      @files.reject! do |k, _|
        k =~ TRIM_STD || (k.start_with?('gems/') && k =~ TRIM_FILE && File.basename(k) !~ LICENCE) ||
          TRIM_SPEC.any? { |n| k.start_with?("specifications/#{n}-") }
      end
    end

    def write_db
      zdir = "#{@out}.z"
      FileUtils.rm_rf(zdir)
      FileUtils.mkdir_p(zdir)
      sql = +"pragma user_version = #{DB_FORMAT};\ncreate table files(path text primary key, size int, contents blob) without rowid;\nbegin;\n"
      @files.each_with_index do |(k, f), i|
        size = File.size(f)
        src = f
        if @compress && size > 0
          z = Zlib.deflate(File.binread(f), 9)
          if z.bytesize < size
            src = "#{zdir}/#{i}"
            File.binwrite(src, z)
          end
        end
        sql << "insert into files values('#{k.gsub("'", "''")}', #{size}, readfile('#{src.gsub("'", "''")}'));\n"
      end
      sql << "commit;\nvacuum;\n"
      File.write("#{@out}.sql", sql)
      File.delete(@out) if File.exist?(@out)
      system('sqlite3', @out, in: "#{@out}.sql") or raise Error, 'sqlite failed'
    end
  end
end
