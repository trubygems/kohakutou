# Checks platform/prune-layers.rb against a server made here, so nothing real is listed or deleted.
# usage: ruby test/prune_test.rb
require 'socket'
require 'stringio'
require 'json'
require_relative '../platform/prune-layers'

$failed = 0
def check(name, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{name}"
  $failed += 1 unless ok
end

K = %w[aaaaaaaaaaaa bbbbbbbbbbbb cccccccccccc dddddddddddd].freeze
def v(version, day, name = 'kohakutou-layers') = { 'name' => name, 'version' => version, 'created_at' => "2026-11-0#{day}T00:00:00Z" }
versions = [
  v("ruby-4.0-macos-arm64-#{K[0]}", 1), v("ruby-4.0-macos-arm64-#{K[1]}", 3), v("ruby-4.0-macos-arm64-#{K[2]}", 2),
  v("ruby-3.4-macos-arm64-#{K[3]}", 1), v("ruby-4.0-windows-arm64-#{K[3]}", 1), v('sha256:abc', 1), v('latest', 1)
]
names = ->(list) { list.map { |x| x['version'] } }
check 'the oldest of a kind goes', names[PruneLayers.plan(versions, 2)] == ["ruby-4.0-macos-arm64-#{K[0]}"]
check 'keeping 1 goes further', names[PruneLayers.plan(versions, 1)] == ["ruby-4.0-macos-arm64-#{K[2]}", "ruby-4.0-macos-arm64-#{K[0]}"]
check 'other series and platforms and other names stay', PruneLayers.plan(versions, 3).empty?

# One page of each package, the other's on the same listing as Gitea's q is a substring match.
server = TCPServer.new('127.0.0.1', 0)
seen = []
listed = versions + [v("deps-arm64-#{K[0]}", 1, 'kohakutou-layers-old')]
thread = Thread.new do
  loop do
    client = server.accept
    line = client.gets
    nil until client.gets.strip.empty?
    method, path = line.split
    seen << "#{method} #{path}"
    body = method == 'GET' && path.include?('type=generic') && path.include?('page=1') ? listed.to_json : '[]'
    client.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
    client.close
  end
end
client = PruneLayers::Client.new("http://127.0.0.1:#{server.addr[1]}", 'me', 'x')
quiet = StringIO.new

check 'a dry run finds it', PruneLayers.run(client, 2, false, quiet) == 1
check 'and deletes nothing', seen.none? { |s| s.start_with?('DELETE') }
check 'and reads every page', seen.any? { |s| s.include?('page=2') }
check 'and says what', quiet.string.include?("would delete ruby-4.0-macos-arm64-#{K[0]}")
seen.clear
check 'deleting does the same', PruneLayers.run(client, 2, true, quiet) == 1
check 'and deletes that one', seen.grep(/^DELETE/) == ["DELETE /api/v1/packages/me/generic/kohakutou-layers/ruby-4.0-macos-arm64-#{K[0]}"]
thread.kill

abort "#{$failed} failed" if $failed > 0
puts 'prune checks passed'
