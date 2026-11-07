require 'fileutils'
require_relative 'version'

module Kohakutou
  # Puts a database in a .kohdb section of a linked Windows PE, with no linker. platform/windows/stub.c finds the section
  # from its own headers, and being part of the image, an Authenticode signature applied afterwards covers it.
  #
  # The loader wants sections in address order with no gaps, so the section is always the last one. A binary that already
  # has one, as a koh binary making a binary from itself does, loses it first. A signature can't survive a change to the
  # image, so it's dropped, and signing is left for after. Anything else after the sections could be something this
  # doesn't know about, so that's refused, as are the symbols a binary should have been linked without.
  module PE
    SECTION = '.kohdb'
    HEADER = 40
    PE32_PLUS = 0x20b
    READ_ONLY_DATA = 0x40000040  # IMAGE_SCN_MEM_READ | IMAGE_SCN_CNT_INITIALIZED_DATA

    def self.pe?(path)
      File.binread(path, 2) == 'MZ'
    end

    def self.write(runtime, db, out)
      bytes = swap(File.binread(runtime), File.binread(db))
      FileUtils.rm_f(out)
      File.binwrite(out, bytes)
      FileUtils.chmod(0o755, out)
    end

    # The bytes of a binary like bin holding db.
    def self.swap(bin, db)
      raise Error, 'an empty database' if db.empty?
      bin = bin.dup.force_encoding(Encoding::BINARY)
      coff = (u32(bin, 0x3c) || 0) + 4
      raise Error, 'not a PE file' unless bin[coff - 4, 4] == "PE\0\0"
      opt = coff + 20
      raise Error, 'only 64-bit PE files are supported' unless u16(bin, opt) == PE32_PLUS
      raise Error, 'the runtime has a symbol table, so link it with -s' unless u32(bin, coff + 8).zero?

      table = opt + u16(bin, coff + 16)
      sections = Array.new(u16(bin, coff + 2)) { |i| section(bin, table + i * HEADER) }
      raise Error, 'the runtime has no sections' if sections.empty?
      raise Error, "#{SECTION} isn't the last section" if sections[0...-1].any? { |s| s[:name] == SECTION }
      data_size = u32(bin, opt + 8)

      old = sections.last[:name] == SECTION ? sections.pop : nil
      data_size -= old[:raw_size] if old
      body = sections.map { |s| s[:raw_at] + s[:raw_size] }.max
      trailing = bin.bytesize - (old ? old[:raw_at] + old[:raw_size] : body)
      trailing -= signature_size(bin, opt)
      raise Error, 'the runtime has data after its sections' unless trailing.zero?

      headers_end = table + (sections.size + 1) * HEADER
      room = [u32(bin, opt + 60), *sections.reject { |s| s[:raw_size].zero? }.map { |s| s[:raw_at] }].min  # .bss has none
      raise Error, 'the runtime has no room for another section header' if headers_end > room

      section_align = u32(bin, opt + 32)
      file_align = u32(bin, opt + 36)
      address = round_up(sections.map { |s| s[:address] + [s[:size], s[:raw_size]].max }.max, section_align)
      raw_at = round_up(body, file_align)
      raw_size = round_up(db.bytesize, file_align)

      bin = bin[0, raw_at].ljust(raw_at, "\0") << db << "\0" * (raw_size - db.bytesize)
      at = table + sections.size * HEADER
      bin[at, HEADER] = [SECTION, db.bytesize, address, raw_size, raw_at, 0, 0, 0, 0, READ_ONLY_DATA].pack('a8VVVVVVvvV')
      put(bin, coff + 2, 'v', sections.size + 1)
      put(bin, opt + 8, 'V', data_size + raw_size)
      put(bin, opt + 56, 'V', round_up(address + db.bytesize, section_align))  # SizeOfImage
      put(bin, opt + 64, 'V', 0)                                                # CheckSum, unused for an exe
      put(bin, opt + 144, 'VV', 0, 0)                                           # the certificate table
      bin
    end

    def self.section(bin, at)
      { name: bin[at, 8].delete("\0"), size: u32(bin, at + 8), address: u32(bin, at + 12),
        raw_size: u32(bin, at + 16), raw_at: u32(bin, at + 20) }
    end

    def self.signature_size(bin, opt) = u32(bin, opt + 148)
    def self.u16(bin, at) = bin[at, 2]&.unpack1('v')
    def self.u32(bin, at) = bin[at, 4]&.unpack1('V')
    def self.round_up(n, to) = (n + to - 1) / to * to
    def self.put(bytes, at, format, *values) = bytes[at, values.pack(format).bytesize] = values.pack(format)
  end
end
