require 'rubygems'
require_relative 'version'

module Kohakutou
  # The full names of some installed gems and their runtime dependencies.
  module Closure
    def self.of(gem_home, roots, exclude: [])
      specs = Dir["#{gem_home}/specifications/*.gemspec"].filter_map { |f| Gem::Specification.load(f) }
      newest = specs.group_by(&:name).transform_values { |v| v.max_by(&:version) }
      seen = {}
      walk = lambda do |name|
        next if seen[name] || exclude.include?(name)
        s = newest[name] or next  # not installed here: a default gem that ships with Ruby
        seen[name] = s
        s.runtime_dependencies.each { |d| walk[d.name] }
      end
      roots.each do |r|
        newest[r] or raise Error, "root gem not installed: #{r}"
        walk[r]
      end
      seen.values.map(&:full_name).sort
    end
  end
end
