module Kohakutou
  # Writes the runtime's database directly in SQLite's file format, so packing needs no SQLite of its own. A packer
  # running inside a runtime can't reach the one linked into it, and a machine with no toolchain has no sqlite3
  # command. It only writes one table, once, in key order, which is far simpler than updating a b-tree:
  # https://www.sqlite.org/fileformat2.html
  class Database
    PAGE = 4096
    SCHEMA = 'CREATE TABLE files(path text primary key, size int, contents blob) WITHOUT ROWID'
    # The most of a record an index page keeps in its cell, and the least it keeps if the rest overflows.
    MAX_LOCAL = (PAGE - 12) * 64 / 255 - 23
    MIN_LOCAL = (PAGE - 12) * 32 / 255 - 23
    # SQLite keeps the page holding the byte at 1GB for its locks, so nothing can go there.
    LOCK_PAGE = (1 << 30) / PAGE + 1
    INDEX_LEAF, INDEX_INTERIOR, TABLE_LEAF = 0x0a, 0x02, 0x0d

    # rows:: [path, size, contents] in any order, with unique paths. contents is a proc, called once, so that
    #        only one file is in memory at a time.
    def self.write(out, rows, user_version:)
      require 'zlib'
      File.open(out, 'wb+') { |io| new(io, user_version).write(rows) }
    end

    def initialize(io, user_version)
      @io, @user_version = io, user_version
      @pages = 1  # page 1 is written last, as it holds the root's number and the page count
    end

    def write(rows)
      root = tree(rows.sort_by { |path, _, _| path.b }.map { |path, size, contents| cell(path.b, size, contents.call) })
      @io.pwrite(first_page(root), 0)
      @io.truncate(@pages * PAGE)
      # Checksum everything but application_id (bytes 68..71) itself, streamed so a packed
      # database can be arbitrarily large without doubling memory.
      @io.flush
      @io.pos = 0
      checksum = Zlib.crc32(@io.read(68))
      @io.pos = 72
      while (chunk = @io.read(1 << 20))
        checksum = Zlib.crc32(chunk, checksum)
      end
      @io.pwrite([checksum].pack('N'), 68)
      @io.flush
    end

    private

    def cell(path, size, contents)
      record = record([path, :text], [size, :int], [contents, :blob])
      local = local_size(record.bytesize)
      return varint(record.bytesize) + record if local == record.bytesize
      varint(record.bytesize) + record.byteslice(0, local) + [overflow(record, local)].pack('N')
    end

    def record(*values)
      types = +''.b
      body = +''.b
      values.each do |value, kind|
        case kind
        when :text then types << varint(13 + 2 * value.bytesize); body << value
        when :blob then types << varint(12 + 2 * value.bytesize); body << value
        when :int
          type, bytes = int(value)
          types << varint(type); body << bytes
        end
      end
      varint(types.bytesize + 1) + types + body  # the longest header here is well under the 128 bytes of a one-byte size
    end

    def int(n)
      return [8, ''.b] if n == 0
      return [9, ''.b] if n == 1
      type, len = [[1, 1], [2, 2], [3, 3], [4, 4], [5, 6], [6, 8]].find { |_, l| n < 1 << (8 * l - 1) }
      [type, [n].pack('Q>').byteslice(-len, len)]
    end

    def varint(n)
      bytes = [n & 0x7f]
      bytes.unshift((n & 0x7f) | 0x80) while (n >>= 7) > 0
      bytes.pack('C*')
    end

    def local_size(total)
      return total if total <= MAX_LOCAL
      k = MIN_LOCAL + (total - MIN_LOCAL) % (PAGE - 4)
      k <= MAX_LOCAL ? k : MIN_LOCAL
    end

    def next_page
      @pages += 1
      @pages += 1 if @pages == LOCK_PAGE
      @pages
    end

    def put(page, bytes)
      @io.pwrite(bytes.ljust(PAGE, "\0"), (page - 1) * PAGE)
    end

    # Each overflow page starts with the next one's number, or 0 on the last. Returns the first's.
    def overflow(record, pos)
      first = page = next_page
      loop do
        chunk = record.byteslice(pos, PAGE - 4)
        pos += chunk.bytesize
        following = pos < record.bytesize ? next_page : 0
        put(page, [following].pack('N') + chunk)
        return first if following == 0
        page = following
      end
    end

    # Builds the b-tree bottom up, returning the root's page. Each level holds its cells across pages, and the
    # cell between two pages goes up a level to divide them.
    def tree(cells, children = nil)
      header = children ? 12 : 8
      size = ->(i) { 2 + cells[i].bytesize + (children ? 4 : 0) }
      dividers, pages, from = [], [], 0
      loop do
        to, used = from, header
        while to < cells.size && used + size[to] <= PAGE
          used += size[to]
          to += 1
        end
        if to == cells.size
          pages << page(from...to, cells, children)
          break
        end
        to -= 1 if to == cells.size - 1  # the last page can't be empty, so leave it a cell
        pages << page(from...to, cells, children)
        dividers << cells[to]
        from = to + 1
      end
      dividers.empty? ? pages.first : tree(dividers, pages)
    end

    # The range's cells, and for an interior page the child to the right of them all.
    def page(range, cells, children)
      number = next_page
      body = range.map { |i| children ? [children[i]].pack('N') + cells[i] : cells[i] }
      put(number, assemble(children ? INDEX_INTERIOR : INDEX_LEAF, body, children && children[range.end], 0))
      number
    end

    # A page: a header, then pointers to its cells, which fill up from the end. Offsets count from the page's start,
    # which is why page 1 passes the length of the file header that comes first.
    def assemble(type, cells, right, start)
      top = PAGE
      pointers = cells.map { |c| top -= c.bytesize; top }
      head = [type, 0, cells.size, top, 0].pack('CnnnC')
      head << [right].pack('N') if right
      used = start + head.bytesize + 2 * cells.size
      head + pointers.pack('n*') + "\0" * (top - used) + cells.reverse.join
    end

    def first_page(root)
      header = "SQLite format 3\0".b + [PAGE, 1, 1, 0, 64, 32, 32].pack('nCCCCCC')
      header << [1, @pages, 0, 0, 1, 4, 0, 0, 1, @user_version, 0, 0].pack('N*')
      header << "\0" * 20 << [1, 3_046_000].pack('N*')
      row = record(['table', :text], ['files', :text], ['files', :text], [root, :int], [SCHEMA, :text])
      header + assemble(TABLE_LEAF, [varint(row.bytesize) + varint(1) + row], nil, header.bytesize)
    end
  end
end
