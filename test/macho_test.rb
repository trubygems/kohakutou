# Checks lib/kohakutou/macho.rb and join.rb on a Mach-O built here, so it runs on any platform with any Ruby. Running
# what it writes, and Apple's tools reading it, is in test/native.sh.
# usage: ruby test/macho_test.rb
require 'digest/sha2'
require 'stringio'
require 'tmpdir'
require_relative '../lib/kohakutou/join'

MachO = Kohakutou::MachO
Join = Kohakutou::Join
LC_SYMTAB = 0x02
LC_DYSYMTAB = 0x0b
BASE = 0x100000000
ROUND = 0x4000

$failed = 0
def check(name, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{name}"
  $failed += 1 unless ok
end

def refuses(name, text)
  yield
  check("#{name}: wanted a refusal", false)
rescue Kohakutou::Error => e
  check("refuses #{name}: #{e.message}", e.message.include?(text))
end

def segment_cmd(name, vmaddr, vmsize, fileoff, filesize, sections = '')
  nsects = sections.bytesize / 80
  [MachO::LC_SEGMENT_64, 72 + sections.bytesize].pack('L<2') + [name].pack('a16') +
    [vmaddr, vmsize, fileoff, filesize].pack('Q<4') + [7, 7, nsects, 0].pack('L<4') + sections
end

def section(name, segname, addr, size, offset)
  [name, segname].pack('a16a16') + [addr, size].pack('Q<2') + [offset, 0, 0, 0, 0, 0, 0, 0].pack('L<8')
end

# Laid out as ld lays out a runtime: __TEXT, then __KOH, then __LINKEDIT, whose symbols and strings end at an old
# signature. Options break it in the ways it should refuse.
def runtime(cpu: MachO::CPU_ARM64, seg: '__KOH', sect: '__db', sign: true, extra: '', koh_gap: 0, symoff: nil)
  link_off = ROUND * 2 + koh_gap
  symbols = 'S' * 96
  strings = 'T' * 40
  old_sig = 'J' * 500
  link_size = symbols.bytesize + strings.bytesize + (sign ? old_sig.bytesize : 0)

  cmds = segment_cmd('__TEXT', BASE, ROUND, 0, ROUND)
  cmds += segment_cmd(seg, BASE + ROUND, ROUND, ROUND, ROUND, section(sect, seg, BASE + ROUND, 20, ROUND))
  cmds += segment_cmd('__LINKEDIT', BASE + ROUND * 2 + koh_gap, ROUND, link_off, link_size)
  cmds += [LC_SYMTAB, 24, symoff || link_off, 4, link_off + 96, 40].pack('L<6')
  # All offsets zero but the indirect symbols, as the zero ones must stay zero.
  dysym = Array.new(18, 0)
  dysym[12] = link_off + 8
  cmds += [LC_DYSYMTAB, 80, *dysym].pack('L<*')
  cmds += [MachO::LC_CODE_SIGNATURE, 16, link_off + symbols.bytesize + strings.bytesize, old_sig.bytesize].pack('L<4') if sign
  ncmds = 5 + (sign ? 1 : 0) + (extra.empty? ? 0 : 1)
  cmds += extra

  head = [MachO::MAGIC, cpu, 0, 2, ncmds, cmds.bytesize, 0, 0].pack('L<8') + cmds
  text = head + "\xC3".b * (ROUND - head.bytesize)
  koh = 'P'.b * (ROUND + koh_gap)
  text + koh + symbols + strings + (sign ? old_sig : '')
end

# What a binary says about itself, read separately from the code under test.
def parse(bin)
  ncmds = bin[16, 4].unpack1('L<')
  at = 32
  out = {}
  ncmds.times do
    cmd, size = bin[at, 8].unpack('L<2')
    case cmd
    when MachO::LC_SEGMENT_64
      name = bin[at + 8, 16].unpack1('Z*')
      vmaddr, vmsize, fileoff, filesize = bin[at + 24, 32].unpack('Q<4')
      out[name] = { vmaddr:, vmsize:, fileoff:, filesize: }
      out[:section] = { addr: bin[at + 104, 8].unpack1('Q<'), size: bin[at + 112, 8].unpack1('Q<'), offset: bin[at + 120, 4].unpack1('L<') } if name == '__KOH'
    when LC_SYMTAB then out[:symoff], out[:stroff] = bin[at + 8, 4].unpack1('L<'), bin[at + 16, 4].unpack1('L<')
    when LC_DYSYMTAB then out[:dysym] = bin[at + 8, 72].unpack('L<*')
    when MachO::LC_CODE_SIGNATURE then out[:sig_off], out[:sig_size] = bin[at + 8, 8].unpack('L<2')
    end
    at += size
  end
  out
end

def check_signature(name, bin, identifier, page)
  m = parse(bin)
  sig = bin.byteslice(m[:sig_off], m[:sig_size])
  magic, length, count, slot, cd_off = sig.unpack('N5')
  cd = sig.byteslice(cd_off..)
  cd_magic, cd_len, version, flags, hash_off, ident_off, special, slots, limit = cd.unpack('N9')
  hash_size, hash_type, _platform, page_shift = cd[36, 4].unpack('C4')
  seg_base, seg_limit, seg_flags = cd[64, 24].unpack('Q>3')
  hashes = Array.new(slots) { |i| cd.byteslice(hash_off + i * 32, 32) }
  want = bin.byteslice(0, m[:sig_off]).then { |b| (0...slots).map { |i| Digest::SHA256.digest(b.byteslice(i * page, page)) } }
  check("#{name}: signature is the end of the file", m[:sig_off] + m[:sig_size] == bin.bytesize && m[:sig_off] % 16 == 0)
  check("#{name}: a SuperBlob of one CodeDirectory", magic == 0xfade0cc0 && length == m[:sig_size] && count == 1 && slot == 0 && cd_magic == 0xfade0c02 && cd_len == length - cd_off)
  check("#{name}: ad hoc SHA-256 at version 0x20400", version == 0x20400 && flags == 2 && hash_size == 32 && hash_type == 2 && special == 0)
  check("#{name}: page size", 1 << page_shift == page)
  check("#{name}: covers everything before it", limit == m[:sig_off])
  check("#{name}: identifier", cd.byteslice(ident_off..).unpack1('Z*') == identifier)
  check("#{name}: __TEXT range", seg_base == 0 && seg_limit == ROUND && seg_flags == 1)
  check("#{name}: hashes", hashes == want)
end

blob = ->(n) { Random.new(n).bytes(n) }
bin = runtime
before = parse(bin)

# Bigger than it was, across a page of the section's rounding.
db = blob[ROUND * 2 + 123]
grown = MachO.swap(bin, db, 'grown')
m = parse(grown)
delta = ROUND * 2
check('grow: __KOH holds it, rounded up', m['__KOH'][:filesize] == ROUND * 3 && m['__KOH'][:vmsize] == ROUND * 3)
check('grow: __KOH has not moved', m['__KOH'][:fileoff] == ROUND && m['__KOH'][:vmaddr] == BASE + ROUND)
check('grow: the section is the size of the database', m[:section][:size] == db.bytesize && m[:section][:offset] == ROUND && m[:section][:addr] == BASE + ROUND)
check('grow: the database is in the section', grown.byteslice(m[:section][:offset], db.bytesize) == db)
check('grow: what follows it is zeros', grown.byteslice(ROUND + db.bytesize, ROUND * 3 - db.bytesize) == "\0".b * (ROUND * 3 - db.bytesize))
check('grow: __LINKEDIT moved', m['__LINKEDIT'][:fileoff] == before['__LINKEDIT'][:fileoff] + delta && m['__LINKEDIT'][:vmaddr] == before['__LINKEDIT'][:vmaddr] + delta)
check('grow: __LINKEDIT holds the signature', m['__LINKEDIT'][:fileoff] + m['__LINKEDIT'][:filesize] == grown.bytesize && m['__LINKEDIT'][:vmsize] % ROUND == 0 && m['__LINKEDIT'][:vmsize] >= m['__LINKEDIT'][:filesize])
check('grow: offsets into it moved', m[:symoff] == before[:symoff] + delta && m[:stroff] == before[:stroff] + delta && m[:dysym][12] == before[:dysym][12] + delta)
check('grow: empty offsets stayed empty', m[:dysym].each_with_index.all? { |v, i| i == 12 || v.zero? })
check('grow: symbols and strings came too', grown.byteslice(m[:symoff], 96) == 'S' * 96 && grown.byteslice(m[:stroff], 40) == 'T' * 40)
check('grow: the old signature is gone', !grown.include?('J' * 500))
check('grow: the rest of __TEXT is untouched', grown.byteslice(0x200, ROUND - 0x200) == bin.byteslice(0x200, ROUND - 0x200))
check_signature('grow', grown, 'grown', 0x4000)

# Smaller than it was, from what that just wrote.
shrunk = MachO.swap(grown, 'x', 'shrunk')
m = parse(shrunk)
check('shrink: rounded up to one page', m['__KOH'][:filesize] == ROUND && m[:section][:size] == 1)
check('shrink: __LINKEDIT back where it started', m['__LINKEDIT'][:fileoff] == before['__LINKEDIT'][:fileoff] && m['__LINKEDIT'][:vmaddr] == before['__LINKEDIT'][:vmaddr])
check('shrink: offsets back where they started', m[:symoff] == before[:symoff] && m[:stroff] == before[:stroff])
check_signature('shrink', shrunk, 'shrunk', 0x4000)

# Exactly a page, which mustn't round to another.
m = parse(MachO.swap(bin, blob[ROUND], 'exact'))
check('exact: no spare page', m['__KOH'][:filesize] == ROUND && m[:section][:size] == ROUND)

# The same database and name make the same bytes, whatever it was before.
check('round trip: identical', MachO.swap(MachO.swap(bin, db, 'id'), blob[50], 'id') == MachO.swap(bin, blob[50], 'id'))

check_signature('x86-64', MachO.swap(runtime(cpu: 0x01000007), db, 'intel'), 'intel', 0x1000)
check_signature('a long identifier', MachO.swap(bin, db, 'n' * 300), 'n' * 300, 0x4000)

refuses('an empty database', 'empty') { MachO.swap(bin, '', 'x') }
refuses('a load command it does not know', '0x7777') { MachO.swap(runtime(extra: [0x7777, 8].pack('L<2')), db, 'x') }
refuses('an unsigned binary', 'not signed') { MachO.swap(runtime(sign: false), db, 'x') }
refuses('a binary with no __KOH', 'no __KOH') { MachO.swap(runtime(seg: '__OTHER'), db, 'x') }
refuses('a different section', 'not __db') { MachO.swap(runtime(sect: '__other'), db, 'x') }
refuses('a gap before __LINKEDIT', 'does not touch __LINKEDIT') { MachO.swap(runtime(koh_gap: ROUND), db, 'x') }
refuses('an offset before __LINKEDIT', 'before __LINKEDIT') { MachO.swap(runtime(symoff: 16), db, 'x') }
refuses('a fat binary', 'not a thin') { MachO.swap([0xcafebabe].pack('N') + bin, db, 'x') }

Dir.mktmpdir do |dir|
  File.binwrite("#{dir}/db", db)
  File.binwrite("#{dir}/db2", 'second')

  # Join works out which it has. A Mach-O goes to the rewriter, named after the file it writes.
  File.binwrite("#{dir}/mach", bin)
  check('join: knows a Mach-O', MachO.macho?("#{dir}/mach") && !MachO.macho?("#{dir}/db"))
  Join.write("#{dir}/mach", "#{dir}/db", "#{dir}/out")
  check('join: Mach-O', File.binread("#{dir}/out") == MachO.swap(bin, db, 'out'))
  check('join: Mach-O is executable', File.executable?("#{dir}/out"))
  # Over a file that's there already, which has to be a new one. See MachO.write. The link keeps the old file's inode
  # in use, so the new file can't be given the same number, and shows whether the old one was written to.
  File.link("#{dir}/out", "#{dir}/old")
  old_bytes = File.binread("#{dir}/old")
  Join.write("#{dir}/mach", "#{dir}/db2", "#{dir}/out")
  check('join: Mach-O replaced', File.binread("#{dir}/out") == MachO.swap(bin, 'second', 'out'))
  check('join: Mach-O in a new file', File.stat("#{dir}/out").ino != File.stat("#{dir}/old").ino && File.binread("#{dir}/old") == old_bytes)

  # Anything else takes a trailer, from a bare runtime or a binary that already has one.
  elf = "\x7FELF#{'r' * 60}".b
  File.binwrite("#{dir}/elf", elf)
  trailer = ->(d) { elf + d.b + [d.bytesize].pack('Q<') + Join::MAGIC }
  Join.write("#{dir}/elf", "#{dir}/db2", "#{dir}/one")
  check('join: trailer on a bare runtime', File.binread("#{dir}/one") == trailer['second'])
  check('join: trailer is executable', File.executable?("#{dir}/one"))
  Join.write("#{dir}/one", "#{dir}/db", "#{dir}/two")
  check('join: replaces a trailer', File.binread("#{dir}/two") == trailer[db])
  check('join: sees through a trailer', Join.runtime_size("#{dir}/two") == File.size("#{dir}/elf"))
  check('join: sees a bare runtime', Join.runtime_size("#{dir}/elf") == File.size("#{dir}/elf"))

  # A database packed by another Ruby series is refused, another patch level warned about, and one without the mark
  # (packed before it existed) or a runtime without a version is let through.
  File.binwrite("#{dir}/rt", "#{elf}ruby 4.0.9 (2026-10-23 revision 3e93b23afc) [aarch64-linux]\0")
  db_of = ->(v) { File.binwrite("#{dir}/v#{v}", "SQLite#{v ? "#{Join::RUBY_MARK}#{v}\n" : ''}rest"); "#{dir}/v#{v}" }
  refuses('join: another series', 'packed with Ruby 3.4.12, but the runtime is 4.0.9') { Join.check_ruby("#{dir}/rt", db_of['3.4.12']) }
  warned = lambda do |v|
    old, $stderr = $stderr, StringIO.new
    Join.check_ruby("#{dir}/rt", db_of[v])
    $stderr.string
  ensure
    $stderr = old
  end
  check('join: warns of another patch level', warned['4.0.7'].include?('packed with Ruby 4.0.7, and the runtime is 4.0.9'))
  check('join: quiet for the same Ruby', warned['4.0.9'].empty?)
  check('join: lets through a database without the mark', warned[nil].empty?)
  check('join: lets through a runtime without a version', (Join.check_ruby("#{dir}/elf", db_of['3.4.12']); true))
end

puts($failed.zero? ? 'all passed' : "#{$failed} failed")
exit($failed.zero? ? 0 : 1)
