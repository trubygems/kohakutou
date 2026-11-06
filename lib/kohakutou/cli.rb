require 'optparse'
require_relative 'version'
require_relative 'packer'
require_relative 'closure'
require_relative 'dltable'
require_relative 'join'

module Kohakutou
  module CLI
    USAGE = <<~TEXT
      usage: koh-pack <command>

        pack --gems DIR --app DIR --out FILE [options]    pack an app and its gems into a database
        closure GEM_HOME ROOT...                          print the gems those roots need
        dltable OUT LIBDIR NM < koh.static                generate the dlopen table
        join RUNTIME DB OUT                               make a Linux binary from a runtime and a database
        --version
    TEXT

    def self.run(argv)
      command = argv.shift
      case command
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
    rescue Error, OptionParser::ParseError => e
      abort "koh-pack: #{e.message}"
    end

    def self.pack(argv)
      o = { skip_ext: [] }
      OptionParser.new do |p|
        p.banner = 'usage: koh-pack pack --gems DIR --app DIR --out FILE [options]'
        p.on('--gems DIR', 'the gem home the app\'s gems are installed in') { |v| o[:gem_home] = v }
        p.on('--app DIR', 'the app, with its koh.gems') { |v| o[:app] = v }
        p.on('--out FILE', 'the database to write') { |v| o[:out] = v }
        p.on('--skip-file FILE', 'gems to leave to stdlib, one a line') { |v| o[:skip_file] = v }
        p.on('--skip-ext LIST', Array, 'more file extensions to leave out, such as bundle,dylib') { |v| o[:skip_ext] = v }
        p.on('--trim', 'leave out docs, source maps and other files gems don\'t run') { o[:trim] = true }
        p.on('--compress', 'compress each packed file') { o[:compress] = true }
        p.on('--ca-file FILE', 'a CA bundle to pack') { |v| o[:ca_file] = v }
        p.on('--debug', 'run the Ruby in KOH_DEBUG_EVAL and exit. Not for a binary you ship') { o[:debug] = true }
      end.parse!(argv)
      %i[gem_home app out].each { |k| o[k] or raise Error, "pack needs --#{k == :gem_home ? 'gems' : k}" }
      Packer.new(**o).pack
    end

    def self.usage
      abort USAGE
    end
  end
end
