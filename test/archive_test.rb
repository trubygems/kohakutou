# Checks lib/kohakutou/archive.rb by reading back what it writes, with each codec.
# usage: ruby test/archive_test.rb. The zstd cases need a zstd command, and are skipped without one.
require 'tmpdir'
require_relative '../lib/kohakutou/version'
require_relative '../lib/kohakutou/archive'

Archive = Kohakutou::Archive

def check(name, rows, codec:, raw: [], format: 2)
  Dir.mktmpdir do |dir|
    files = rows.each_with_index.map do |(path, data), i|
      File.binwrite("#{dir}/#{i}", data)
      [path, "#{dir}/#{i}"]
    end
    out = "#{dir}/archive"
    Archive.write(out, files, format: format, codec: codec, raw: raw)
    r = Archive::Reader.new(out)
    bad = []
    bad << 'crc' unless r.valid_crc?
    bad << 'format' unless r.format == format
    bad << "codec #{r.codec}" unless r.codec == codec
    bad << 'order' unless r.entries.map(&:path) == rows.map { |p, _| p.b }.sort
    rows.each do |path, data|
      e = r[path.b]
      bad << "size of #{path}" unless e&.size == data.bytesize
      bad << "contents of #{path}" unless r.contents(path.b) == data.b
    end
    raw.each { |p| bad << "#{p} not raw" unless r.bytes.include?(rows.to_h[p]) }
    stored = r.entries.sum(&:stored)
    puts "#{bad.empty? ? 'ok  ' : 'FAIL'} #{name} (#{codec}): #{rows.size} files, #{rows.sum { |_, d| d.bytesize }} " \
         "bytes stored in #{stored}, archive #{File.size(out)} #{bad.join(', ')}"
    bad.empty?
  end
end

blob = ->(n) { Random.new(n).bytes(n) }
text = ->(i) { "class Thing#{i}\n  def call(x) = x * #{i}\nend\n" * (1 + i % 40) }
sizes = [0, 1, 15, 100, 4095, 4096, 4097, 100_000, 3_000_000]
codecs = [:none, :deflate]
codecs << :zstd if Archive.zstd
puts 'no zstd command, so skipping zstd' unless Archive.zstd

results = codecs.flat_map do |codec|
  [
    check('empty', [], codec: codec),
    check('one file', [['a', 'x']], codec: codec),
    check('an empty file', [['empty', '']], codec: codec),
    check('sorts by byte', [['é', 'a'], ['z', 'b'], ['Z', 'c'], ['a/b', 'd'], ['a-b', 'e'], ['a', 'f']], codec: codec),
    check('random bytes stay as they are', sizes.map { |s| ["f#{s}", blob[s]] }, codec: codec),
    check('text compresses', (1..300).map { |i| ["gems/a-#{i}/lib/thing.rb", text[i]] }, codec: codec),
    check('a raw file', [['__ruby_version', "koh-ruby 3.4.7\n"], *(1..50).map { |i| ["lib/#{i}.rb", text[i]] }],
          codec: codec, raw: ['__ruby_version']),
  ]
end

# Without a zstd command, zstd falls back to deflate.
Dir.mktmpdir do |dir|
  File.write("#{dir}/f", 'x' * 1000)
  old = ENV['KOH_ZSTD']
  ENV['KOH_ZSTD'] = '0'
  Archive.write("#{dir}/a", [['f', "#{dir}/f"]], format: 2)
  ENV['KOH_ZSTD'] = old
  ok = Archive::Reader.new("#{dir}/a").codec == :deflate
  puts "#{ok ? 'ok  ' : 'FAIL'} KOH_ZSTD=0 falls back to deflate"
  results << ok
end

exit results.all? ? 0 : 1
