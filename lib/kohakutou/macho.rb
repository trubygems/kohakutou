require 'digest/sha2'
require 'fileutils'
require_relative 'version'

module Kohakutou
  # Puts a database in the __KOH,__db section of a linked Mach-O and signs the result ad hoc, with no Apple tools. That
  # makes a binary from a runtime without a linker, on a Mac with nothing installed. See docs/SPIKE.md.
  #
  # The linker puts __KOH just before __LINKEDIT, which is last. So __KOH changes size, __LINKEDIT moves by the
  # difference, and so does everything in the load commands that points into it. The old signature is dropped and a new
  # one written. A load command this doesn't know could hold an offset it would miss, so that's refused.
  module MachO
    MAGIC = 0xfeedfacf
    CPU_ARM64 = 0x0100000c
    LC_SEGMENT_64 = 0x19
    LC_CODE_SIGNATURE = 0x1d
    # What ld rounds segments to on arm64. On x86-64, where they only have to be 4K, it's still valid.
    SEGMENT_ROUND = 0x4000
    # What codesign hashes at a time.
    SIGN_PAGE = { arm64: 0x4000, x86_64: 0x1000 }.freeze

    # Load command => where the u32 file offsets are in it.
    OFFSETS = {
      0x02 => [8, 16],                        # LC_SYMTAB: symoff, stroff
      0x0b => [32, 40, 48, 56, 64, 72],       # LC_DYSYMTAB: tocoff, modtaboff, extrefsymoff, indirectsymoff, extreloff, locreloff
      0x22 => [8, 16, 24, 32, 40],            # LC_DYLD_INFO: rebase, bind, weak_bind, lazy_bind, export
      0x80000022 => [8, 16, 24, 32, 40],      # LC_DYLD_INFO_ONLY
      LC_CODE_SIGNATURE => [8],
      0x26 => [8],                            # LC_FUNCTION_STARTS
      0x29 => [8],                            # LC_DATA_IN_CODE
      0x2b => [8],                            # LC_DYLIB_CODE_SIGN_DRS
      0x2e => [8],                            # LC_LINKER_OPTIMIZATION_HINT
      0x80000033 => [8],                      # LC_DYLD_EXPORTS_TRIE
      0x80000034 => [8]                       # LC_DYLD_CHAINED_FIXUPS
    }.freeze
    # The ones with no file offsets.
    KNOWN = OFFSETS.keys + [
      LC_SEGMENT_64, 0x0c, 0x0e, 0x1b, 0x2a, 0x32, 0x80000028, # dylib, dylinker, uuid, source version, build version, main
      0x18, 0x1f, 0x20, 0x23 # weak, reexport, lazy and upward dylibs
    ].freeze

    SECTION = 72 # where the first section is in a segment command
    CD_HEADER = 88 # the CodeDirectory's fixed part, at version 0x20400
    BLOB_HEADER = 20 # a SuperBlob with one index entry
    SHA256_SIZE = 32

    def self.macho?(path)
      File.binread(path, 4)&.unpack1('L<') == MAGIC
    end

    # A new file every time, as the kernel keeps a binary's signature state by vnode: overwriting one it has run gets
    # the new one killed.
    def self.write(runtime, db, out)
      bytes = swap(File.binread(runtime), File.binread(db), File.basename(out))
      FileUtils.rm_f(out)
      File.binwrite(out, bytes)
      FileUtils.chmod(0o755, out)
    end

    # The bytes of a binary like bin holding db, signed as identifier.
    def self.swap(bin, db, identifier)
      raise Error, 'an empty database' if db.empty?
      cmds = commands(bin)
      unknown = cmds.map(&:first).uniq - KNOWN
      raise Error, format('this binary has load commands not handled here: %s', unknown.map { format('0x%x', _1) }.join(' ')) unless unknown.empty?
      koh, link, text = layout(bin, cmds)
      section = koh[:at] + SECTION
      sig_cmd = cmds.find { _1[0] == LC_CODE_SIGNATURE } or raise Error, 'this binary is not signed, so its __LINKEDIT has no known end'
      sig_off = bin[sig_cmd[1] + 8, 4].unpack1('L<')

      linkedit = bin.byteslice(link[:fileoff], sig_off - link[:fileoff])
      new_size = round_up(db.bytesize, SEGMENT_ROUND)
      delta = new_size - koh[:filesize]
      head = bin.byteslice(0, koh[:fileoff])

      put(head, koh[:at] + 32, 'Q<', new_size)         # vmsize
      put(head, koh[:at] + 48, 'Q<', new_size)         # filesize
      put(head, section + 40, 'Q<', db.bytesize)       # the section's size
      move_offsets(bin, head, cmds, link, delta)

      new_link = link[:fileoff] + delta
      # Where the signature starts, which codesign keeps at a multiple of 16.
      limit = round_up(new_link + linkedit.bytesize, 16)
      page = sign_page(bin)
      sig_size = BLOB_HEADER + CD_HEADER + identifier.bytesize + 1 + slots(limit, page) * SHA256_SIZE
      put(head, sig_cmd[1] + 8, 'L<2', limit, sig_size)
      put(head, link[:at] + 24, 'Q<', link[:vmaddr] + delta)
      put(head, link[:at] + 32, 'Q<', round_up(limit + sig_size - new_link, SEGMENT_ROUND))
      put(head, link[:at] + 40, 'Q<', new_link)
      put(head, link[:at] + 48, 'Q<', limit + sig_size - new_link)

      body = head + db.b + ("\0".b * (new_size - db.bytesize)) + linkedit
      body << ("\0".b * (limit - body.bytesize))
      body << signature(body, identifier, text, page)
    end

    def self.round_up(n, to) = (n + to - 1) / to * to
    def self.slots(size, page) = (size + page - 1) / page
    def self.put(bytes, at, format, *values)
      packed = values.pack(format)
      bytes[at, packed.bytesize] = packed
    end

    def self.sign_page(bin)
      SIGN_PAGE[bin[4, 4].unpack1('L<') == CPU_ARM64 ? :arm64 : :x86_64]
    end

    # [command, where it is, its size] for each load command.
    def self.commands(bin)
      magic, _cpu, _sub, _type, ncmds = bin.unpack('L<5')
      raise Error, 'not a thin 64-bit Mach-O' unless magic == MAGIC
      at = 32
      Array.new(ncmds) do
        cmd, size = bin[at, 8].unpack('L<2')
        [cmd, at, size].tap { at += size }
      end
    end

    def self.segment(bin, at)
      vmaddr, vmsize, fileoff, filesize = bin[at + 24, 32].unpack('Q<4')
      { name: bin[at + 8, 16].unpack1('Z*'), at:, vmaddr:, vmsize:, fileoff:, filesize:, nsects: bin[at + 64, 4].unpack1('L<') }
    end

    # Finds the three segments it needs, and refuses a layout the rest wasn't written for.
    def self.layout(bin, cmds)
      segs = cmds.select { _1[0] == LC_SEGMENT_64 }.map { segment(bin, _1[1]) }
      koh = segs.find { _1[:name] == '__KOH' } or raise Error, 'this binary has no __KOH segment, so it is not a runtime'
      link = segs.find { _1[:name] == '__LINKEDIT' } or raise Error, 'this binary has no __LINKEDIT segment'
      text = segs.find { _1[:name] == '__TEXT' } or raise Error, 'this binary has no __TEXT segment'
      raise Error, '__LINKEDIT is not the last segment' unless segs.last == link
      raise Error, '__KOH is not just before __LINKEDIT' unless segs[-2] == koh
      raise Error, '__KOH does not touch __LINKEDIT in the file' unless koh[:fileoff] + koh[:filesize] == link[:fileoff]
      raise Error, '__KOH does not touch __LINKEDIT in memory' unless koh[:vmaddr] + koh[:vmsize] == link[:vmaddr]
      raise Error, '__KOH should hold one section' unless koh[:nsects] == 1
      section = koh[:at] + SECTION
      raise Error, 'the section in __KOH is not __db' unless bin[section, 16].unpack1('Z*') == '__db'
      raise Error, 'the __db section does not start __KOH' unless bin[section + 48, 4].unpack1('L<') == koh[:fileoff]
      [koh, link, text]
    end

    def self.move_offsets(bin, head, cmds, link, delta)
      cmds.each do |cmd, at, _size|
        OFFSETS.fetch(cmd, []).each do |pos|
          off = bin[at + pos, 4].unpack1('L<')
          next if off.zero?
          raise Error, format('offset %d of load command 0x%x is before __LINKEDIT', pos, cmd) if off < link[:fileoff]
          raise Error, 'too big for a 32-bit file offset' if off + delta > 0xffffffff
          put(head, at + pos, 'L<', off + delta)
        end
      end
    end

    # An ad hoc signature, as codesign -s - makes: a SuperBlob of one CodeDirectory, with no entitlements or requirements.
    def self.signature(body, identifier, text, page)
      ident = "#{identifier}\0".b
      hash_offset = CD_HEADER + ident.bytesize
      count = slots(body.bytesize, page)
      cd = [0xfade0c02, hash_offset + count * SHA256_SIZE, 0x20400, 0x2, hash_offset, CD_HEADER, 0, count, body.bytesize].pack('N9') + # magic, length, version, adhoc, hashes, identifier, no special slots, slots, code limit
           [SHA256_SIZE, 2, 0, page.bit_length - 1].pack('C4') + # hash size, SHA-256, platform, page size as a power of two
           [0, 0, 0, 0].pack('N4') +                             # spare, no scatter, no team, spare
           [0, text[:fileoff], text[:filesize], 1].pack('Q>4') + # no 64-bit limit, the __TEXT range, CS_EXECSEG_MAIN_BINARY
           ident
      raise Error, 'the CodeDirectory header came out the wrong size' unless cd.bytesize == hash_offset
      at = 0
      while at < body.bytesize
        cd << Digest::SHA256.digest(body.byteslice(at, page))
        at += page
      end
      [0xfade0cc0, BLOB_HEADER + cd.bytesize, 1, 0, BLOB_HEADER].pack('N5') + cd
    end
  end
end
