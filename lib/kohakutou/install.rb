require 'rubygems'
require 'fileutils'
require_relative 'version'
require_relative 'prebuilt'

module Kohakutou
  # Installs an app's gems for a prebuilt runtime, with no Ruby or compiler on the machine. Takes koh.install if
  # there is one, as a gem and its version on each line, or else koh.gems.
  module Install
    def self.run(gem_home, app)
      require 'rubygems/dependency_installer'
      FileUtils.mkdir_p(gem_home)
      # Stop before a build, as there's nothing to build with and the reason would be lost in its output.
      Gem.pre_install do |installer|
        spec = installer.spec
        raise Error, "#{spec.full_name} has a native extension, so it needs a build that links it" if spec.extensions.any?
      end
      wanted(app).each do |name, version|
        installer = Gem::DependencyInstaller.new(install_dir: gem_home, bin_dir: "#{gem_home}/bin", document: [], domain: :both, prerelease: false)
        installer.install(name, Gem::Requirement.new(version || '>= 0'))
        installer.installed_gems.each { |s| puts "installed #{s.full_name}" }
      end
    end

    def self.wanted(app)
      file = "#{app}/koh.install"
      return File.read("#{app}/koh.gems").split.map { |name| [name, nil] } unless File.exist?(file)
      File.readlines(file, chomp: true).reject(&:empty?).map do |line|
        args = line.split.take_while { |a| a != '--' }  # what follows is for building an extension
        i = args.index('-v') || args.index('--version')
        version = i && args.slice!(i, 2).last
        [args.find { |a| !a.start_with?('-') }, version]
      end
    end
  end
end
