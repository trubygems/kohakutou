stop = false; n = 0; bad = []
ts = 8.times.map { Thread.new { until stop
  begin
    raise 'read' unless File.read('/__crate__/app/data.txt').start_with?('hello')
    raise 'stat' unless File.stat('/__crate__/app').directory?
    raise 'ls' unless Dir.children('/__crate__/app').include?('main.rb')
    n += 1
  rescue Exception => e then bad << e.message end
end } }
ok = 0
300.times { pid = fork { exit!(File.read('/__crate__/app/data.txt').start_with?('hello') && Dir.exist?('/__crate__/app') ? 0 : 1) }; Process.wait(pid); ok += 1 if $?.success? }
stop = true; ts.each(&:join)
fds = Dir.children('/proc/self/fd').size
puts "thread_ops=#{n} errors=#{bad.size} #{bad.first} forks_ok=#{ok}/300 open_fds=#{fds}"
