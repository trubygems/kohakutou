require 'fileutils'
require_relative 'version'
require_relative 'macho'
require_relative 'pe'

module Kohakutou
  # Makes a binary from a runtime and a database, where runtime/stub.c looks for it: for Linux a trailer on the end, for
  # macOS and Windows a section. The runtime may be a binary that already has a database, whose database is then
  # replaced, so a tool can make a binary from itself.
  module Join
    MAGIC = 'KOHAKUDB'
    TRAILER = 16

    def self.write(runtime, db, out)
      return MachO.write(runtime, db, out) if MachO.macho?(runtime)
      return PE.write(runtime, db, out) if PE.pe?(runtime)
      File.open(out, 'wb') do |f|
        File.open(runtime, 'rb') { |r| IO.copy_stream(r, f, runtime_size(runtime)) }
        File.open(db, 'rb') { |d| IO.copy_stream(d, f) }
        f.write([File.size(db)].pack('Q<'), MAGIC)
      end
      FileUtils.chmod(0o755, out)
    end

    # How much of a Linux binary is the runtime.
    def self.runtime_size(binary)
      total = File.size(binary)
      return total if total < TRAILER
      File.open(binary, 'rb') do |f|
        f.seek(-TRAILER, IO::SEEK_END)
        size, magic = f.read(8).unpack1('Q<'), f.read(8)
        magic == MAGIC && size <= total - TRAILER ? total - TRAILER - size : total
      end
    end
  end
end
