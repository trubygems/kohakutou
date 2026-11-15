require 'optparse'
require 'tmpdir'
require_relative 'version'
require_relative 'app'
require_relative 'packer'
require_relative 'closure'
require_relative 'dltable'
require_relative 'join'
require_relative 'prebuilt'
require_relative 'install'
require_relative 'exts'

module Kohakutou
  module CLI
    USAGE = <<~TEXT
      usage: koh <command>

        install [--app DIR] [--gems DIR]                  install an app's gems, none with native extensions
        build [--app DIR] [--gems DIR] [--out FILE] ...   make a binary with this tool's prebuilt runtime
        fits [--app DIR] [--gems DIR]                     say whether an app can use a prebuilt runtime
        pack [--app DIR] [--gems DIR] --out FILE ...      pack an app and its gems into a database
        closure GEM_HOME ROOT...                          print the gems those roots need
        dltable OUT LIBDIR NM < koh.static                generate the dlopen table
        join RUNTIME DB OUT                               make a binary from a runtime and a database
        exts --gems DIR --app DIR --work DIR --ruby-build DIR --os OS [--min] [--no-build]
                                                          build an app's gem extensions for a static link
        --version

      The app is the current directory unless --app says otherwise, its gems go in .koh/gems inside it unless --gems
      does, and build names the binary after it unless --out does. An app lists its gems in a Gemfile.lock or koh.gems.
      A koh.yml can set name, bin, ruby, exclude, without, trim and compress.
    TEXT

    def self.run(argv)
      command = argv.shift
      case command
      when 'install' then install(argv)
      when 'build' then build(argv)
      when 'fits' then fits(argv)
      when 'pack' then pack(argv)
      when 'closure'
        home = argv.shift or usage
        puts Closure.of(home, argv)
      when 'dltable'
        usage unless argv.size == 3
        DlTable.write(*argv, $stdin.read)
      when 'exts' then exts(argv)
      when 'join'
        usage unless argv.size == 3
        Join.write(*argv)
      when '--version', '-v' then puts VERSION
      else usage
      end
    rescue Error, OptionParser::ParseError, Gem::Exception => e
      abort "koh: #{e.message}"
    end

    def self.pack(argv)
      o = options(argv, 'pack [options]', packing: true)
      o[:out] or raise Error, 'needs --out'
      Packer.new(**o).pack
    end

    def self.exts(argv)
      o = { build: true, min: false }
      OptionParser.new do |p|
        p.banner = 'usage: koh exts [options]'
        p.on('--gems DIR', 'the gem home') { |v| o[:gem_home] = v }
        p.on('--app DIR', 'the app, with its koh.gems') { |v| o[:app_dir] = v }
        p.on('--work DIR', 'where to write extinit.c, static_exts.h, <name>.skip and <name>.exts.rsp') { |v| o[:work] = v }
        p.on('--ruby-build DIR', 'the Ruby build tree, with ext/extinit.c and the stdlib extension archives') { |v| o[:ruby_build] = v }
        p.on('--os OS', 'linux, macos or windows') { |v| o[:os] = v }
        p.on('--name NAME', 'what to call the app\'s files, by default its directory\'s name') { |v| o[:name] = v }
        p.on('--min', 'leave out rarely used stdlib extensions') { o[:min] = true }
        p.on('--[no-]build', 'run make and ar, or only say what they would make') { |v| o[:build] = v }
      end.parse!(argv)
      missing = %i[gem_home app_dir work ruby_build os].reject { |k| o[k] }
      raise Error, "exts needs #{missing.map { |k| "--#{k.to_s.tr('_', '-').sub('gem-home', 'gems').sub('app-dir', 'app')}" }.join(', ')}" unless missing.empty?
      Exts.new(**o).run
    end

    def self.install(argv)
      o = options(argv, 'install [options]')
      Install.run(o[:gem_home], o[:app])
    end

    def self.fits(argv)
      o = options(argv, 'fits [options]')
      refuse_blocked(o, 'fits')
      puts 'fits a prebuilt runtime'
    end

    def self.build(argv)
      raise Error, 'build runs from a koh binary, as it uses that binary\'s runtime. Otherwise, use pack, then join with a runtime' unless Packer::SELF_HOSTED
      # On by default here, unlike pack: nobody asks for a bigger binary or one without a CA bundle.
      defaults = { trim: true, compress: true }
      own_ca = "#{Packer::SELF}/__cacert.pem"
      defaults[:ca_file] = own_ca if File.exist?(own_ca)
      o = options(argv, 'build [options]', defaults, packing: true)
      out = o[:out] || "#{o[:app].name}#{'.exe' if PE.pe?(::KOH_EXE)}"
      raise Error, "#{out} is a directory, so say where to write with --out" if File.directory?(out)
      raise Error, "#{o[:app].dir} has nothing to run: no #{o[:app].bin || "main.rb, and no bin in #{App::CONFIG}"}" unless o[:app].entry?
      refuse_blocked(o, 'build')
      Dir.mktmpdir('koh') do |dir|
        Packer.new(**o, out: "#{dir}/db", leave_out: [File.expand_path(out)]).pack
        # The binary this tool is running as holds the runtime for what it builds. stub.c sets this.
        Join.write(::KOH_EXE, "#{dir}/db", out)
      end
      puts "built #{out}"
    end

    def self.refuse_blocked(o, command)
      blockers = Prebuilt.blockers(o[:gem_home], o[:app])
      return if blockers.empty?
      raise Error, "#{command}: #{o[:app].dir} needs a runtime linked for it, not a prebuilt one:\n  #{blockers.join("\n  ")}"
    end

    # What a command runs with: its own defaults, then the app's koh.yml, then what's on the command line.
    def self.options(argv, banner, defaults = {}, packing: false)
      flags = {}
      OptionParser.new do |p|
        p.banner = "usage: koh #{banner}"
        p.on('--app DIR', 'the app, by default the current directory') { |v| flags[:app] = v }
        p.on('--gems DIR', 'the gem home for the app\'s gems, by default .koh/gems in the app') { |v| flags[:gem_home] = v }
        if packing
          p.on('--out FILE', 'the file to write') { |v| flags[:out] = v }
          p.on('--skip-file FILE', 'gems to leave to stdlib, one a line') { |v| flags[:skip_file] = v }
          p.on('--skip-ext LIST', Array, 'more file extensions to leave out, such as bundle,dylib') { |v| flags[:skip_ext] = v }
          p.on('--[no-]trim', 'leave out docs, source maps and other files gems don\'t run') { |v| flags[:trim] = v }
          p.on('--[no-]compress', 'compress each packed file') { |v| flags[:compress] = v }
          p.on('--ca-file FILE', 'a CA bundle to pack') { |v| flags[:ca_file] = v }
          p.on('--debug', 'run the Ruby in KOH_DEBUG_EVAL and exit. Not for a binary you ship') { flags[:debug] = true }
        end
      end.parse!(argv)
      app = App.new(flags[:app] || '.')
      o = defaults.merge(packing ? app.settings : {}).merge(flags)
      o[:app] = app
      o[:gem_home] ||= "#{app.dir}/.koh/gems"
      o
    end

    def self.usage
      abort USAGE
    end
  end
end
