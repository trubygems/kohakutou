# Times binaries packed with KOH_DEBUG=1, the only way one will run the Ruby in KOH_DEBUG_EVAL.
def ms(env, *cmd)
  a = 30.times.map { t = Process.clock_gettime(Process::CLOCK_MONOTONIC); system(env, *cmd, out: File::NULL, err: File::NULL) or raise cmd.inspect; (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000 }.sort
  '%.1f' % a[15]
end
H = 'require %q{sinatra/base}; require %q{active_support}'
puts "median ms, 30 runs"
puts "stock ruby --disable=gems -e 1:  #{ms({}, '/opt/ruby/bin/ruby', '--disable=gems', '-e', '1')}"
puts "stock ruby -e 1:                 #{ms({}, '/opt/ruby/bin/ruby', '-e', '1')}"
puts "ruby-loader boot:                #{ms({'KOH_DEBUG_EVAL'=>'1'}, '/x1/myapp')}"
puts "libc-vfs boot:                   #{ms({'KOH_DEBUG_EVAL'=>'1'}, '/x2/myapp')}"
puts "ruby-loader sinatra+activesupport: #{ms({'KOH_DEBUG_EVAL'=>H}, '/x1/myapp')}"
puts "libc-vfs sinatra+activesupport:    #{ms({'KOH_DEBUG_EVAL'=>H}, '/x2/myapp')}"
