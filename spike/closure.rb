# usage: closure.rb gem_home root_gem...  -- prints the full names of the roots and their runtime deps
require 'rubygems'
home, *roots = ARGV
specs = Dir["#{home}/specifications/*.gemspec"].filter_map { |f| Gem::Specification.load(f) }
newest = specs.group_by(&:name).transform_values { |v| v.max_by(&:version) }
seen = {}
walk = ->(name) {
  next if seen[name]
  s = newest[name] or next  # not installed here: a default gem that ships with Ruby
  seen[name] = s
  s.runtime_dependencies.each { |d| walk[d.name] }
}
roots.each { |r| newest[r] or abort("root gem not installed: #{r}"); walk[r] }
puts seen.values.map(&:full_name).sort
