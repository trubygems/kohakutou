require 'optparse'
require 'tmpdir'
require_relative 'version'
require_relative 'packer'
require_relative 'closure'
require_relative 'dltable'
require_relative 'join'
require_relative 'prebuilt'
require_relative 'install'

module Kohakutou
  module CLI
    # The binary a tool made from a prebuilt runtime is running as, which holds the runtime for what it builds.
    SELF_EXE = '/proc/self/exe'

    USAGE = <<~TEXT
      usage: koh-pack <command>

        install --gems DIR --app DIR                      install an app's gems, none with native extensions
        build --gems DIR --app DIR --out FILE [options]   make a Linux binary with this tool's prebuilt runtime
        fits --gems DIR --app DIR                         say whether an app can use a prebuilt runtime
        pack --gems DIR --app DIR --out FILE [options]    pack an app and its gems into a database
        closure GEM_HOME ROOT...                          print the gems those roots need
        dltable OUT LIBDIR NM < koh.static                generate the dlopen table
        join RUNTIME DB OUT                               make a Linux binary from a runtime and a database
        --version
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
      when 'join'
        usage unless argv.size == 3
        Join.write(*argv)
      when '--version', '-v' then puts VERSION
      else usage
      end
    rescue Error, OptionParser::ParseError, Gem::Exception => e
      abort "koh-pack: #{e.message}"
    end

    def self.pack(argv)
      Packer.new(**options(argv, 'pack --gems DIR --app DIR --out FILE [options]', %i[gem_home app out], packing: true)).pack
    end

    def self.install(argv)
      o = options(argv, 'install --gems DIR --app DIR', %i[gem_home app])
      Install.run(o[:gem_home], o[:app])
    end

    def self.fits(argv)
      o = options(argv, 'fits --gems DIR --app DIR', %i[gem_home app])
      refuse_blocked(o, 'fits')
      puts 'fits a prebuilt runtime'
    end

    def self.build(argv)
      raise Error, 'build runs from a koh binary, as it uses that binary\'s runtime' unless Packer::SELF_HOSTED
      # On by default here, unlike pack: nobody asks for a bigger binary or one without a CA bundle.
      o = { trim: true, compress: true }
      own_ca = "#{Packer::SELF}/__cacert.pem"
      o[:ca_file] = own_ca if File.exist?(own_ca)
      o = options(argv, 'build --gems DIR --app DIR --out FILE [options]', %i[gem_home app out], o, packing: true)
      refuse_blocked(o, 'build')
      Dir.mktmpdir('koh') do |dir|
        Packer.new(**o, out: "#{dir}/db").pack
        Join.write(SELF_EXE, "#{dir}/db", o[:out], runtime_size: Join.runtime_size(SELF_EXE))
      end
      puts "built #{o[:out]}"
    end

    def self.refuse_blocked(o, command)
      blockers = Prebuilt.blockers(o[:gem_home], o[:app])
      return if blockers.empty?
      raise Error, "#{command}: #{o[:app]} needs a runtime linked for it, not a prebuilt one:\n  #{blockers.join("\n  ")}"
    end

    def self.options(argv, banner, required, o = {}, packing: false)
      o = { skip_ext: [] }.merge(o) if packing
      OptionParser.new do |p|
        p.banner = "usage: koh-pack #{banner}"
        p.on('--gems DIR', 'the gem home the app\'s gems are installed in') { |v| o[:gem_home] = v }
        p.on('--app DIR', 'the app, with its koh.gems') { |v| o[:app] = v }
        if packing
          p.on('--out FILE', 'the file to write') { |v| o[:out] = v }
          p.on('--skip-file FILE', 'gems to leave to stdlib, one a line') { |v| o[:skip_file] = v }
          p.on('--skip-ext LIST', Array, 'more file extensions to leave out, such as bundle,dylib') { |v| o[:skip_ext] = v }
          p.on('--[no-]trim', 'leave out docs, source maps and other files gems don\'t run') { |v| o[:trim] = v }
          p.on('--[no-]compress', 'compress each packed file') { |v| o[:compress] = v }
          p.on('--ca-file FILE', 'a CA bundle to pack') { |v| o[:ca_file] = v }
          p.on('--debug', 'run the Ruby in KOH_DEBUG_EVAL and exit. Not for a binary you ship') { o[:debug] = true }
        end
      end.parse!(argv)
      required.each { |k| o[k] or raise Error, "needs --#{k == :gem_home ? 'gems' : k}" }
      o
    end

    def self.usage
      abort USAGE
    end
  end
end
