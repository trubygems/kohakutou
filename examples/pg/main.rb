# The pg gem on a static libpq, against a Postgres server beside it.
require 'pg'
conn = nil
60.times do
  conn = PG.connect(host: '127.0.0.1', user: 'postgres', password: 'example', dbname: 'postgres')
  break
rescue PG::ConnectionBad
  sleep 0.5
end
# Temporary, as the server outlives the run on macOS and Windows, where it isn't a fresh container.
conn.exec('create temp table t (a text)')
conn.exec_params('insert into t values ($1)', ['row'])
puts conn.exec('select a from t').values.inspect
