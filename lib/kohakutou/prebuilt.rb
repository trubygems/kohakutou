require 'rubygems'
require_relative 'version'

module Kohakutou
  # Whether an app can run on a prebuilt runtime, which holds Ruby's own extensions and nothing else.
  module Prebuilt
    NATIVE = /\.(so|bundle|dylib|dll)\z/

    # Why it can't, one reason each, or nothing if it can. A gem with an extension of its own would find it missing, and
    # one replacing an extension of Ruby's, such as json, would load its Ruby files on top of the runtime's native code
    # at another version, which crashes.
    def self.blockers(gem_home, app)
      linked = Dir.glob(%w[koh.static koh.libs koh.libs.*], base: app.dir).sort
      reasons = linked.map { |f| "the app has a #{f}, which needs linking" }
      return reasons if reasons.any?  # its gems may not be installed, as nothing here could build them
      app.gem_names(gem_home).each do |full|
        spec = Gem::Specification.load("#{gem_home}/specifications/#{full}.gemspec") or raise Error, "no spec: #{full}"
        reasons << "#{full} has a native extension" if native?(spec, "#{gem_home}/gems/#{full}")
      end
      reasons
    end

    def self.native?(spec, dir)
      spec.extensions.any? || !spec.platform.to_s.eql?(Gem::Platform::RUBY) || File.directory?("#{dir}/ext") ||
        Dir.glob('**/*', base: dir).grep(NATIVE).any?
    end
  end
end
