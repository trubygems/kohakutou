require 'rubygems'
require 'fileutils'
require_relative 'version'

module Kohakutou
  # Installs an app's gems for a prebuilt runtime, with no Ruby or compiler on the machine.
  module Install
    def self.run(gem_home, app)
      require 'rubygems/dependency_installer'
      FileUtils.mkdir_p(gem_home)
      # Stop before a build, as there's nothing to build with and the reason would be lost in its output.
      Gem.pre_install do |installer|
        spec = installer.spec
        raise Error, "#{spec.full_name} has a native extension, so it needs a build that links it" if spec.extensions.any?
        app.verify(spec.full_name, installer.gem) if installer.gem
      end
      Gem.sources = app.remotes if app.remotes.any?
      app.wanted.each do |name, version|
        requirement = Gem::Requirement.new(version)
        installer = Gem::DependencyInstaller.new(install_dir: gem_home, bin_dir: "#{gem_home}/bin", document: [], domain: :both,
                                                 prerelease: requirement.prerelease?, ignore_dependencies: app.resolved?)
        installer.install(name, requirement)
        installer.installed_gems.each { |s| puts "installed #{s.full_name}" }
      end
    end
  end
end
