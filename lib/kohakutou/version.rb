module Kohakutou
  VERSION = '0.1.0'
  # What the packer writes as the database's user_version, and what the runtime reads. KOH_DB_FORMAT
  # in runtime/vfs-index.h, which both VFSes include, has to match it. Raise both when a runtime can
  # no longer read what an earlier packer wrote.
  DB_FORMAT = 1

  class Error < StandardError; end
end
