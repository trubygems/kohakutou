require 'rubygems'
require_relative 'version'

module Kohakutou
  # The full names of some installed gems and their runtime dependencies. A root takes its newest installed version
  # and a dependency the newest that every requirement on it allows, as RubyGems would activate them.
  module Closure
    def self.of(gem_home, roots, exclude: [])
      specs = Dir["#{gem_home}/specifications/*.gemspec"].filter_map { |f| Gem::Specification.load(f) }
      by_name = specs.group_by(&:name).transform_values { |v| v.sort_by(&:version).reverse }
      wants = Hash.new { |h, k| h[k] = [] }  # name => [[requirement, who asked]]
      chosen = {}
      pick = lambda do |name|
        next if exclude.include?(name)
        all = by_name[name] or next  # not installed here: a default gem that ships with Ruby
        s = all.find { |c| wants[name].all? { |r, _| r.satisfied_by?(c.version) } }
        unless s
          asks = wants[name].map { |r, who| "#{r} from #{who}" }.join(', ')
          raise Error, "no installed #{name} satisfies #{asks}; installed: #{all.map { |c| c.version }.join(', ')}"
        end
        next if chosen[name].equal?(s)
        chosen[name] = s
        s.runtime_dependencies.each do |d|
          wants[d.name] << [d.requirement, s.full_name]
          pick[d.name] if !chosen[d.name] || !d.requirement.satisfied_by?(chosen[d.name].version)
        end
      end
      roots.each do |r|
        by_name[r] or raise Error, "root gem not installed: #{r}"
        pick[r]
      end
      # A gem chosen early and then swapped for an older one may have pulled in dependencies only it needed.
      kept = {}
      keep = lambda do |name|
        next if kept[name] || !chosen[name]
        kept[name] = chosen[name]
        chosen[name].runtime_dependencies.each { |d| keep[d.name] }
      end
      roots.each { |r| keep[r] }
      kept.values.map(&:full_name).sort
    end
  end
end
