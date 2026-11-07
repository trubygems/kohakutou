# Checks lib/kohakutou/database.rb against real SQLite, at each size where the file format changes how a row is stored.
# usage: ruby test/database_test.rb, with a sqlite3 command on the PATH
require 'digest'
require 'tmpdir'
require_relative '../lib/kohakutou/database'

Database = Kohakutou::Database

def sql(db, query)
  out = IO.popen(['sqlite3', db, query], &:read)
  raise "sqlite3 failed on #{query}" unless $?.success?
  out.strip
end

def check(name, rows, version: 1)
  Dir.mktmpdir do |dir|
    db = "#{dir}/db"
    Database.write(db, rows.map { |p, c| [p, c.bytesize, -> { c }] }, user_version: version)
    bad = []
    bad << 'integrity' unless sql(db, 'pragma integrity_check') == 'ok'
    bad << 'version' unless sql(db, 'pragma user_version') == version.to_s
    bad << 'count' unless sql(db, 'select count(*) from files') == rows.size.to_s
    bad << 'page size' unless File.size(db) % Database::PAGE == 0
    # hex(), since a NUL or a bad byte would otherwise be lost on its way out of the command
    got = sql(db, 'select hex(path), size, hex(contents) from files order by path').split("\n")
    want = rows.sort_by { |p, _| p.b }.map { |p, c| "#{p.unpack1('H*').upcase}|#{c.bytesize}|#{c.unpack1('H*').upcase}" }
    bad << 'rows' unless got == want
    rows.first(3).each do |p, c|
      bad << "lookup of #{p}" unless sql(db, "select hex(contents) from files where hex(path)='#{p.unpack1('H*').upcase}'") == c.unpack1('H*').upcase
    end
    # What the runtime asks when it lists a directory, so it needs the index's order to work.
    bad << 'range' unless rows.empty? || sql(db, "select count(*) from files where path>='' and path<x'ff'") == rows.size.to_s
    puts "#{bad.empty? ? 'ok  ' : 'FAIL'} #{name}: #{rows.size} rows, #{File.size(db) / Database::PAGE} pages #{bad.join(', ')}"
    bad.empty?
  end
end

blob = ->(n) { Random.new(n).bytes(n) }
page = Database::PAGE
sizes = [0, 1, 127, 128, Database::MIN_LOCAL, Database::MAX_LOCAL - 40, Database::MAX_LOCAL, Database::MAX_LOCAL + 1,
         page - 100, page - 4, page, page + 1, 2 * page, 16_383, 16_384, 100_000, 3_000_000]
results = [
  check('empty', []),
  check('one row', [['a', 'x']]),
  check('format number', [['a', 'x']], version: 7),
  check('an empty file', [['empty', '']]),
  check('quotes and spaces', [["it's a file", 'x'], ['spaced name/ok.rb', 'y']]),
  check('sorts by byte', [['é', 'a'], ['z', 'b'], ['Z', 'c'], ['a/b', 'd'], ['a-b', 'e'], ['a', 'f']]),
  *sizes.flat_map { |s| [check("one of #{s} bytes", [['f', blob[s]]]), check("a key beside one of #{s} bytes", [['a', blob[s]], ['b', 'x']])] },
  check('every size together', sizes.map { |s| ["f#{s}", blob[s]] }),
  check('fills a leaf', (1..200).map { |i| ["gems/a-#{i}/lib/thing.rb", blob[i]] }),
  check('a two-level tree', (1..3000).map { |i| ["gems/a-#{i}/lib/thing.rb", "x#{i}"] }),
  check('long keys', (1..2000).map { |i| ["#{'d/' * 300}#{i}", blob[i % 50]] }),
  check('a three-level tree', (1..120_000).map { |i| ["#{'stdlib/' * 40}#{i}", ''] }),
]

# Past the page SQLite keeps for its locks, without holding a gigabyte in memory.
Dir.mktmpdir do |dir|
  db = "#{dir}/big"
  chunk = 'x' * (32 << 20)
  rows = (1..35).map { |i| ["f#{i}", chunk.bytesize, -> { chunk }] }
  Database.write(db, rows, user_version: 1)
  ok = sql(db, 'pragma integrity_check') == 'ok' && sql(db, 'select count(*), sum(length(contents)) from files') == "35|#{35 * chunk.bytesize}"
  puts "#{ok ? 'ok  ' : 'FAIL'} past the lock page: #{File.size(db) >> 20}MB"
  results << ok
end

exit results.all? ? 0 : 1
