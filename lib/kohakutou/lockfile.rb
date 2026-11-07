require 'rubygems'
require_relative 'version'

module Kohakutou
  # The gems a Gemfile.lock pins, walked from what it depends on. It records no groups, so a development gem goes in
  # unless it's excluded, and what only it needed goes with it.
  class Lockfile
    Locked = Struct.new(:name, :version)

    attr_reader :gems, :remotes

    def initialize(path, exclude: [])
      require 'bundler'  # here, as it's slow to load and most commands never need it
      parser = Bundler::LockfileParser.new(File.read(path))
      by_name = parser.specs.group_by(&:name)
      unknown = exclude - by_name.keys
      raise Error, "exclude names #{unknown.join(', ')}, which #{path} doesn't have" if unknown.any?
      seen = {}
      walk = lambda do |name|
        next if seen[name] || exclude.include?(name)
        specs = by_name[name] or next  # bundler itself, which it never locks
        seen[name] = specs.first
        specs.flat_map(&:dependencies).each { |d| walk[d.name] }  # a platform's variant can need more than another's
      end
      parser.dependencies.each_key { |name| walk[name] }
      elsewhere = seen.values.reject { |s| s.source.is_a?(Bundler::Source::Rubygems) }.map(&:name)
      raise Error, "#{elsewhere.join(', ')} in #{path} come from a git or path source, and koh only installs from gem sources" if elsewhere.any?
      @gems = seen.values.map { |s| Locked.new(s.name, s.version.to_s) }.sort_by(&:name)
      @remotes = parser.sources.grep(Bundler::Source::Rubygems).flat_map(&:remotes).map(&:to_s).uniq
    rescue Bundler::LockfileError => e
      raise Error, "#{path}: #{e.message}"
    end

    # A variant for a platform has that in its name, so it's only looked for when the plain gem isn't there.
    def full_names(gem_home)
      gems.map do |g|
        plain = "#{g.name}-#{g.version}"
        next plain if File.exist?("#{gem_home}/specifications/#{plain}.gemspec")
        variant = Dir["#{gem_home}/specifications/#{plain}-*.gemspec"].min
        variant or raise Error, "#{g.name} #{g.version} from Gemfile.lock isn't installed in #{gem_home}. Run koh install first"
        File.basename(variant, '.gemspec')
      end
    end
  end
end
