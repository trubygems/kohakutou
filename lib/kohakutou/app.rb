require 'rubygems'
require_relative 'version'
require_relative 'closure'
require_relative 'lockfile'

module Kohakutou
  # An app's directory: the gems it needs, from Gemfile.lock or koh.gems, and how it asks to be packed, from koh.yml.
  # koh.gems stays for the apps platform/ links, whose builds read it directly.
  class App
    CONFIG = 'koh.yml'
    KEYS = {
      'name' => [String],                  # what build calls the binary, instead of the directory's name
      'bin' => [String],                   # the file to run, relative to the app, instead of main.rb
      'ruby' => [String],                  # the Rubies it runs on, as a gem requirement such as '~> 4.0'
      'exclude' => [Array],                # gems to leave out, with whatever only they needed
      'without' => [Array],                # Gemfile groups to leave out, by default development and test
      'trim' => [TrueClass, FalseClass],   # as --trim
      'compress' => [TrueClass, FalseClass] # as --compress
    }.freeze

    attr_reader :dir

    def initialize(dir)
      @dir = dir.chomp('/')
      raise Error, "no app at #{dir}" unless File.directory?(dir)
      @config = read_config
      check_sources
      check_ruby
    end

    def name = @config['name'] || File.basename(File.expand_path(dir))
    def bin = @config['bin']
    def entry? = has?(bin || 'main.rb')
    def exclude = @config.fetch('exclude', []).map(&:to_s)
    def without = @config.fetch('without', %w[development test]).map(&:to_s)
    def settings = %w[trim compress].select { |k| @config.key?(k) }.to_h { |k| [k.to_sym, @config[k]] }

    # The full names of the gems to pack, which have to be installed in gem_home.
    def gem_names(gem_home)
      lockfile ? lockfile.full_names(gem_home) : Closure.of(gem_home, roots - exclude, exclude: exclude)
    end

    # What to install, each a gem name and a requirement. Gems in a lockfile are already resolved, so nothing is left to
    # work out from their dependencies.
    def wanted
      return lockfile.gems.map { |g| [g.name, "= #{g.version}"] } if lockfile
      list = has?('koh.install') ? install_lines : roots.map { |name| [name, '>= 0'] }
      list.reject { |name, _| exclude.include?(name) }
    end

    def resolved? = !lockfile.nil?
    def remotes = lockfile ? lockfile.remotes : []
    def verify(full_name, gem_path) = lockfile&.verify(full_name, gem_path)

    private

    def has?(file) = File.exist?("#{dir}/#{file}")

    def lockfile
      return unless has?('Gemfile.lock')
      @lockfile ||= Lockfile.new("#{dir}/Gemfile.lock", exclude: exclude, without: without)
    end

    def roots
      has?('koh.gems') ? File.read("#{dir}/koh.gems").split : []
    end

    def install_lines
      File.readlines("#{dir}/koh.install", chomp: true).reject(&:empty?).map do |line|
        args = line.split.take_while { |a| a != '--' }  # what follows is for building an extension
        i = args.index('-v') || args.index('--version')
        version = i && args.slice!(i, 2).last
        [args.find { |a| !a.start_with?('-') }, version || '>= 0']
      end
    end

    def check_sources
      if has?('Gemfile.lock')
        both = %w[koh.gems koh.install].select { |f| has?(f) }
        raise Error, "#{dir} has both a Gemfile.lock and #{both.join(' and ')}, so remove what it shouldn't use" if both.any?
      elsif has?('Gemfile') && !has?('koh.gems')
        raise Error, "#{dir} has a Gemfile but no Gemfile.lock. Run bundle lock first"
      end
    end

    def check_ruby
      wanted = @config['ruby'] or return
      return if Gem::Requirement.new(wanted).satisfied_by?(Gem::Version.new(RUBY_VERSION))
      raise Error, "#{CONFIG} asks for Ruby #{wanted}, and this is #{RUBY_VERSION}"
    rescue Gem::Requirement::BadRequirementError => e
      raise Error, "#{CONFIG}: #{e.message}"
    end

    def read_config
      return {} unless has?(CONFIG)
      require 'yaml'
      config = YAML.safe_load(File.read("#{dir}/#{CONFIG}")) || {}
      raise Error, "#{CONFIG} should be a mapping" unless config.is_a?(Hash)
      config.each do |key, value|
        types = KEYS[key] or raise Error, "#{CONFIG}: unknown key #{key}. It knows #{KEYS.keys.join(', ')}"
        raise Error, "#{CONFIG}: #{key} should be #{types.first == String ? 'a quoted string' : types.first == Array ? 'a list' : 'true or false'}" unless types.any? { |t| value.is_a?(t) }
      end
      config
    rescue Psych::Exception => e
      raise Error, "#{CONFIG}: #{e.message}"
    end
  end
end
