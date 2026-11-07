require 'fileutils'
require_relative 'version'

module Kohakutou
  # Makes a binary from a Linux runtime and a database, with the trailer runtime/stub.c looks for.
  # macOS and Windows put the database in a section of the binary at link time instead.
  module Join
    MAGIC = 'KOHAKUDB'
    TRAILER = 16

    def self.write(runtime, db, out, runtime_size: File.size(runtime))
      File.open(out, 'wb') do |f|
        File.open(runtime, 'rb') { |r| IO.copy_stream(r, f, runtime_size) }
        File.open(db, 'rb') { |d| IO.copy_stream(d, f) }
        f.write([File.size(db)].pack('Q<'), MAGIC)
      end
      FileUtils.chmod(0o755, out)
    end

    # How much of a joined binary is the runtime, so a tool can make another binary from its own.
    def self.runtime_size(binary)
      File.open(binary, 'rb') do |f|
        f.seek(-TRAILER, IO::SEEK_END)
        size, magic = f.read(8).unpack1('Q<'), f.read(8)
        raise Error, "#{binary} has no database" unless magic == MAGIC
        File.size(binary) - TRAILER - size
      end
    end
  end
end
