require 'tmpdir'
# sqlite3 sharing the library the VFS links, with a database on the real filesystem.
require 'sqlite3'
db = SQLite3::Database.new(File.join(Dir.tmpdir, 'example.sqlite3'))
db.execute('create table t (a text)'); db.execute('insert into t values (?)', ['row'])
puts SQLite3::VERSION, db.execute('select a from t').inspect
