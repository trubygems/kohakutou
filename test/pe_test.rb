# Checks lib/kohakutou/pe.rb and join.rb on a PE built here, so it runs on any platform with any Ruby. Running what it
# writes is in the Windows job of .github/workflows/kohakutou.yml.
# usage: ruby test/pe_test.rb
require 'tmpdir'
require_relative '../lib/kohakutou/join'

PE = Kohakutou::PE
Join = Kohakutou::Join
FILE_ALIGN = 0x200
SECTION_ALIGN = 0x1000
COFF = 0x44
OPT = COFF + 20
OPT_SIZE = 240
TABLE = OPT + OPT_SIZE

$failed = 0
def check(name, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{name}"
  $failed += 1 unless ok
end

def refuses(name, text)
  yield
  check(name, false)
rescue Kohakutou::Error => e
  check(name, e.message.include?(text))
end

# A PE with two sections, the second bigger in memory than on disk.
def made_up(headers: 0x400)
  bin = "\0".b * headers
  bin[0, 2] = 'MZ'
  bin[0x3c, 4] = [COFF - 4].pack('V')
  bin[COFF - 4, 4] = "PE\0\0"
  bin[COFF + 2, 2] = [2].pack('v')
  bin[COFF + 16, 2] = [OPT_SIZE].pack('v')
  bin[OPT, 2] = [PE::PE32_PLUS].pack('v')
  bin[OPT + 8, 4] = [FILE_ALIGN].pack('V')
  bin[OPT + 32, 8] = [SECTION_ALIGN, FILE_ALIGN].pack('VV')
  bin[OPT + 56, 8] = [0x4000, headers].pack('VV')
  bin[OPT + 64, 4] = [0x1234].pack('V')
  bin[TABLE, 40] = ['.text', 0x100, 0x1000, FILE_ALIGN, headers, 0, 0, 0, 0, 0x60000020].pack('a8VVVVVVvvV')
  bin[TABLE + 40, 40] = ['.reloc', 0x1800, 0x2000, FILE_ALIGN, headers + FILE_ALIGN, 0, 0, 0, 0, 0x42000040].pack('a8VVVVVVvvV')
  bin << 'T'.b * FILE_ALIGN << 'R'.b * FILE_ALIGN
end

def sections(bin) = Array.new(bin[COFF + 2, 2].unpack1('v')) { |i| PE.section(bin, TABLE + i * 40) }
def db_in(bin)
  s = sections(bin).last
  bin[s[:raw_at], s[:size]]
end

runtime = made_up
db = 'the database'.b * 100
one = PE.swap(runtime, db)
last = sections(one).last

check 'the section is added last', sections(one).map { |s| s[:name] } == %w[.text .reloc .kohdb]
check 'it holds the database', db_in(one) == db
check 'its address follows the last by memory size', last[:address] == 0x4000
check 'its data follows the last on disk', last[:raw_at] == runtime.bytesize
check 'the file is rounded to the file alignment', (one.bytesize % FILE_ALIGN).zero?
check 'the image size covers it', one[OPT + 56, 4].unpack1('V') == 0x5000
check 'the checksum is cleared', one[OPT + 64, 4].unpack1('V').zero?
check 'the rest of the image is unchanged', one[0x400, FILE_ALIGN * 2] == runtime[0x400, FILE_ALIGN * 2]
check 'what it was given is untouched', sections(runtime).size == 2

small = 'small'.b
two = PE.swap(one, small)
check 'a second database replaces the first', sections(two).size == 3 && db_in(two) == small
check 'and the file shrinks to fit', two.bytesize == runtime.bytesize + FILE_ALIGN
check 'and the database added counts once', two[OPT + 8, 4].unpack1('V') == FILE_ALIGN * 2
check 'replacing gives what adding gives', two == PE.swap(runtime, small)

signed = runtime + 'S'.b * 64
signed[OPT + 144, 8] = [runtime.bytesize, 64].pack('VV')
dropped = PE.swap(signed, small)
check 'a signature is dropped', dropped == PE.swap(runtime, small)

resigned = one + 'S'.b * 64
resigned[OPT + 144, 8] = [one.bytesize, 64].pack('VV')
check 'also where a section is replaced', PE.swap(resigned, small) == PE.swap(runtime, small)

with_bss = runtime.dup
with_bss[TABLE + 40, 40] = ['.bss', 0x1800, 0x2000, 0, 0, 0, 0, 0, 0, 0xc0000080].pack('a8VVVVVVvvV')
with_bss = with_bss[0, runtime.bytesize - FILE_ALIGN]
check 'a section with nothing on disk is no limit on the headers', sections(PE.swap(with_bss, small)).last[:address] == 0x4000

refuses('an empty database', 'empty') { PE.swap(runtime, '') }
refuses('not a PE', 'not a PE') { PE.swap('MZ'.b + "\0" * 100, db) }
refuses('data after the sections', 'after its sections') { PE.swap(runtime + 'x', db) }
refuses('no room for a header', 'no room') { PE.swap(made_up(headers: TABLE + 80), db) }
with_symbols = runtime.dup
with_symbols[COFF + 8, 4] = [1].pack('V')
refuses('a symbol table', 'symbol table') { PE.swap(with_symbols, db) }
pe32 = runtime.dup
pe32[OPT, 2] = [0x10b].pack('v')
refuses('32-bit', '64-bit') { PE.swap(pe32, db) }
middle = runtime.dup
middle[TABLE, 8] = ['.kohdb'].pack('a8')
refuses('the section in the middle', "isn't the last") { PE.swap(middle, db) }

Dir.mktmpdir do |dir|
  File.binwrite("#{dir}/runtime.exe", runtime)
  File.binwrite("#{dir}/db", db)
  Join.write("#{dir}/runtime.exe", "#{dir}/db", "#{dir}/out.exe")
  check 'join goes through here for a PE', File.binread("#{dir}/out.exe") == one
end

abort "#{$failed} failed" if $failed > 0
puts 'PE checks passed'
