# A command line app with one pure-Ruby gem.
require 'thor'
class App < Thor
  def self.exit_on_failure? = true

  desc 'greet NAME', 'Say hello'
  option :loud, type: :boolean
  def greet(name)
    line = "hello #{name}"
    puts options[:loud] ? line.upcase : line
  end
end
App.start
