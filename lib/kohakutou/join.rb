require 'fileutils'

module Kohakutou
  # Makes a binary from a Linux runtime and a database, with the trailer runtime/stub.c looks for.
  # macOS and Windows put the database in a section of the binary at link time instead.
  module Join
    MAGIC = 'KOHAKUDB'

    def self.write(runtime, db, out)
      File.open(out, 'wb') do |f|
        File.open(runtime, 'rb') { |r| IO.copy_stream(r, f) }
        File.open(db, 'rb') { |d| IO.copy_stream(d, f) }
        f.write([File.size(db)].pack('Q<'), MAGIC)
      end
      FileUtils.chmod(0o755, out)
    end
  end
end
