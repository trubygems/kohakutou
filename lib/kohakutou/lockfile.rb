require 'rubygems'
require_relative 'version'

module Kohakutou
  # The gems a Gemfile.lock pins, walked from what it depends on. The lock records no groups, so they come from the
  # Gemfile beside it: a gem only in a group of without is left out, and what only it needed goes with it.
  class Lockfile
    Locked = Struct.new(:name, :version)

    attr_reader :gems, :remotes

    def initialize(path, exclude: [], without: [])
      require 'bundler'  # here, as it's slow to load and most commands never need it
      text = File.read(path)
      parser = Bundler::LockfileParser.new(text)
      @checksums = text[/^CHECKSUMS\n((?:  .*\n)*)/, 1].to_s.scan(/^  (\S+) \(([^)]+)\) sha256=(\h+)/).to_h { |n, v, h| ["#{n}-#{v}", h] }
      by_name = parser.specs.group_by(&:name)
      unknown = exclude - by_name.keys
      raise Error, "exclude names #{unknown.join(', ')}, which #{path} doesn't have" if unknown.any?
      seen = {}
      walk = lambda do |name|
        next if seen[name] || exclude.include?(name)
        specs = by_name[name] or next  # bundler itself, which it never locks
        seen[name] = Lockfile.pick(specs) { |s| s.platform.to_s }
        specs.flat_map(&:dependencies).each { |d| walk[d.name] }  # a platform's variant can need more than another's
      end
      skipped = grouped_out(File.join(File.dirname(path), 'Gemfile'), without.map(&:to_sym))
      parser.dependencies.each_key { |name| walk[name] unless skipped.include?(name) }
      elsewhere = seen.values.reject { |s| s.source.is_a?(Bundler::Source::Rubygems) }.map(&:name)
      raise Error, "#{elsewhere.join(', ')} in #{path} come from a git or path source, and koh only installs from gem sources" if elsewhere.any?
      @gems = seen.values.map { |s| Locked.new(s.name, s.version.to_s) }.sort_by(&:name)
      @remotes = parser.sources.grep(Bundler::Source::Rubygems).flat_map(&:remotes).map(&:to_s).uniq
    rescue Bundler::LockfileError => e
      raise Error, "#{path}: #{e.message}"
    end

    # Of a gem's variants, the one for this platform, else the plain gem, else the first. A lock for several
    # platforms can pin each its own version, and an install can hold variants for more than this one.
    def self.pick(items)
      platforms = Gem.platforms.grep(Gem::Platform)
      items.find { |i| platforms.any? { |pl| pl === Gem::Platform.new(yield(i)) } } ||
        items.find { |i| yield(i) == Gem::Platform::RUBY } || items.first
    end

    # A variant for a platform has that in its name, so it's only looked for when the plain gem isn't there.
    def full_names(gem_home)
      gems.map do |g|
        plain = "#{g.name}-#{g.version}"
        full = if File.exist?("#{gem_home}/specifications/#{plain}.gemspec") then plain
               else
                 variant = Lockfile.pick(Dir["#{gem_home}/specifications/#{plain}-*.gemspec"].sort) { |f| File.basename(f, '.gemspec').delete_prefix("#{plain}-") }
                 variant or raise Error, "#{g.name} #{g.version} from Gemfile.lock isn't installed in #{gem_home}. Run koh install first"
                 File.basename(variant, '.gemspec')
               end
        cached = "#{gem_home}/cache/#{full}.gem"
        verify(full, cached) if File.exist?(cached)
        full
      end
    end

    # Checks a .gem against the lock's CHECKSUMS, when it has them. A gem the lock has no sum for passes, as Bundler
    # leaves some out (a platform it didn't fetch).
    def verify(full_name, gem_path)
      want = @checksums[full_name] or return
      require 'digest'
      got = Digest::SHA256.file(gem_path).hexdigest
      raise Error, "#{full_name}: #{gem_path} has sha256 #{got}, but Gemfile.lock says #{want}" unless got == want
    end

    private

    # Gems the Gemfile lists only in groups of without. Evaluating it runs it, as Bundler does.
    def grouped_out(gemfile, without)
      return [] if without.empty? || !File.exist?(gemfile)
      dsl = Bundler::Dsl.new
      Dir.chdir(File.dirname(gemfile)) { dsl.eval_gemfile(gemfile) }
      dsl.dependencies.select { |d| (d.groups - without).empty? }.map(&:name)
    end
  end
end
