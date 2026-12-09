require_relative 'lib/kohakutou/version'

Gem::Specification.new do |s|
  s.name = 'kohakutou'
  s.version = Kohakutou::VERSION
  s.summary = 'Ship a Ruby app as one fully static binary'
  s.description = 'Packs stdlib, gems and an app into a flat archive, which a static Ruby runtime serves as a filesystem.'
  s.authors = ['Yousaf Nabi']
  s.license = 'MIT'
  s.homepage = 'https://github.com/trubygems/kohakutou'
  # GitHub Packages takes a gem only for the repository this names.
  s.metadata = { 'github_repo' => 'ssh://github.com/trubygems/kohakutou' }
  s.required_ruby_version = '>= 3.4'
  s.files = Dir['lib/**/*.rb', 'runtime/*', 'exe/koh', 'LICENSE', 'README.md']
  s.bindir = 'exe'
  s.executables = ['koh']
end
