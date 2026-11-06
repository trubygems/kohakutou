# With koh.selfruby, RbConfig.ruby is this binary, and running it from here acts as Ruby rather than rerunning the app.
require 'rbconfig'
puts 'app'
puts File.exist?(RbConfig.ruby)
puts IO.popen([RbConfig.ruby, '-e', 'print 40 + 2', { err: %i[child out] }], &:read)
puts $?.success?
