# A web app with a native server, and views and static files inside the binary. It requests its own pages,
# as FROM scratch has nothing else to do that with.
require 'sinatra/base'
require 'puma'
require 'puma/server'
require 'net/http'

class App < Sinatra::Base
  set :root, __dir__
  set :environment, :production
  set :host_authorization, { permitted_hosts: [] }
  get('/') { @name = 'packed'; erb :index }
end

server = Puma::Server.new(App, nil, { min_threads: 1, max_threads: 2, log_writer: Puma::LogWriter.null })
server.add_tcp_listener('127.0.0.1', 0)
server.run
http = Net::HTTP.new('127.0.0.1', server.connected_ports.first)
puts http.get('/').body
css = http.get('/style.css')
puts css['content-type'].split(';').first, css.body
puts http.get('/nope').code
server.stop(true)
