require 'etc'
require 'fileutils'
require 'tmpdir'
require 'zlib'

module Kohakutou
  # The packed code: a flat archive that runtime/vfs-index.h reads in place, from the mapped binary. Everything is
  # little-endian, and offsets count from the archive's first byte.
  #
  #   header  64 bytes   magic "KOHFLAT\0", format u32, crc32 u32 of every byte from 16 on, count u32, codec u32,
  #                      then u64s: index, names and dictionary offsets, the dictionary's length, the archive's length
  #   index   count x 32 data offset u64, stored length u64, size u64, name offset u32 (from the names), 0 u32;
  #                      sorted by path, byte by byte
  #   names              each path, then a NUL
  #   dict               the zstd dictionary the files were compressed with, if any
  #   data               each file's bytes, one after another: as they are when the stored length is the size,
  #                      else compressed with the codec
  #
  # Files aren't aligned: none is used where it lies but through a copy, and padding them to pages cost the SQLite
  # database it replaces a third of its size.
  class Archive
    MAGIC = "KOHFLAT\0".b
    HEADER = 64
    ENTRY = 32
    CODECS = { none: 0, deflate: 1, zstd: 2 }.freeze
    DICT_MAX = 112_640  # zstd's own default

    # rows:: [path, file] in any order, with unique paths. Each file is read when it's written, so only one is
    #        in memory at a time, except while zstd works on copies of them all.
    # codec:: :zstd, :deflate or :none. zstd needs its command (KOH_ZSTD, else zstd on the PATH); without one, deflate.
    # raw:: paths stored as they are, whatever the codec, so their bytes can be found in the archive.
    def self.write(out, rows, format:, codec: :zstd, raw: [])
      codec = :deflate if codec == :zstd && !zstd
      new(out, rows.sort_by { |path, _| path.b }, format, codec, raw).write
    end

    # The zstd command, or nil when there isn't one. KOH_ZSTD=0 says not to use one.
    def self.zstd
      cmd = ENV.fetch('KOH_ZSTD', 'zstd')
      return if cmd.empty? || cmd == '0'
      cmd if system(cmd, '-V', out: File::NULL, err: File::NULL)
    rescue SystemCallError
      nil
    end

    def initialize(out, rows, format, codec, raw)
      @out, @rows, @format, @codec, @raw = out, rows, format, codec, raw.to_h { |r| [r, true] }
    end

    def write
      Dir.mktmpdir('koh-archive') do |tmp|
        @dict, @zst = @codec == :zstd ? zstd_all(tmp) : [''.b, nil]
        File.open(@out, 'wb+') { |io| write_to(io) }
      end
    end

    private

    def write_to(io)
      names = @rows.map { |path, _| path.b + "\0" }
      index_off = HEADER
      names_off = index_off + ENTRY * @rows.size
      dict_off = names_off + names.sum(&:bytesize)
      io.pos = dict_off
      io.write(@dict)
      entries = +''.b
      name_off = 0
      @rows.each_with_index do |(path, file), i|
        data = File.binread(file)
        stored = stored(path, data, i)
        entries << [io.pos, stored.bytesize, data.bytesize, name_off, 0].pack('Q<3L<2')
        io.write(stored)
        name_off += names[i].bytesize
      end
      total = io.pos
      io.pos = index_off
      io.write(entries, names.join)
      io.pos = 16
      io.write([@rows.size, CODECS.fetch(@codec), index_off, names_off, dict_off, @dict.bytesize, total].pack('L<2Q<5'))
      io.flush
      io.pos = 16
      crc = 0
      while (chunk = io.read(1 << 20))
        crc = Zlib.crc32(chunk, crc)
      end
      io.pos = 0
      io.write(MAGIC, [@format, crc].pack('L<2'))
    end

    # The bytes to store for a file, compressed only where that's smaller.
    def stored(path, data, i)
      return data if data.empty? || @raw[path]
      packed =
        case @codec
        when :deflate then Zlib.deflate(data, 9)
        when :zstd then File.binread("#{@zst}/#{i}.zst")
        else data
        end
      packed.bytesize < data.bytesize ? packed : data
    end

    # Compresses every file with zstd: one run trains a dictionary on them all, then a run per CPU compresses a
    # share of them each. They're linked (else copied) to numbered names first, so the files are listed in a fixed
    # order and their outputs can't collide. Returns the dictionary, empty when there were too few files to train
    # one, and where the outputs went.
    def zstd_all(tmp)
      cmd = self.class.zstd
      src, zst = "#{tmp}/src", "#{tmp}/zst"
      FileUtils.mkdir_p([src, zst])
      list = []
      @rows.each_with_index do |(path, file), i|
        next if @raw[path] || File.size(file).zero?
        begin
          # The resolved path, as Linux links a symlink itself, and a relative one would dangle from src.
          File.link(File.realpath(file), "#{src}/#{i}")
        rescue SystemCallError
          FileUtils.cp(file, "#{src}/#{i}")
        end
        list << "#{src}/#{i}"
      end
      return [''.b, zst] if list.empty?
      File.write("#{tmp}/list", list.join("\n") + "\n")
      dict = "#{tmp}/dict"
      quiet = { out: File::NULL, err: File::NULL }
      trained = list.size >= 8 &&
                system(cmd, '-q', '--train', '--filelist', "#{tmp}/list", '-o', dict, "--maxdict=#{DICT_MAX}", **quiet)
      args = [cmd, '-q', '-19', '--no-check', '--no-dictID', '--output-dir-flat', zst]
      args += ['-D', dict] if trained
      # Shares dealt round-robin, so each gets as many large files as the next.
      shares = list.each_with_index.group_by { |_, i| i % [Etc.nprocessors, list.size].min }.values
      pids = shares.each_with_index.map do |share, n|
        File.write("#{tmp}/list.#{n}", share.map(&:first).join("\n") + "\n")
        Process.spawn(*args, '--filelist', "#{tmp}/list.#{n}", out: File::NULL, err: "#{tmp}/err.#{n}")
      end
      failed = pids.each_with_index.reject { |pid, _| Process.wait2(pid).last.success? }
      unless failed.empty?
        raise Error, "#{cmd} couldn't compress the packed files: #{File.read("#{tmp}/err.#{failed[0][1]}").strip}"
      end
      [trained ? File.binread(dict) : ''.b, zst]
    end

    public

    # Reads an archive back, for tests and tools. Lists entries and gives each file's contents.
    class Reader
      Entry = Struct.new(:path, :offset, :stored, :size)
      attr_reader :format, :crc, :codec, :entries, :dict, :bytes

      def initialize(file)
        @file = file
        @bytes = File.binread(file)
        raise Error, "#{file} isn't a packed archive" unless @bytes.start_with?(MAGIC)
        @format, @crc, count, codec, index, names, dict_off, dict_len, @total = @bytes.unpack('@8L<4Q<5')
        @codec = CODECS.key(codec)
        @dict = @bytes.byteslice(dict_off, dict_len)
        @entries = (0...count).map do |i|
          off, stored, size, name = @bytes.unpack("@#{index + i * ENTRY}Q<3L<")
          path = @bytes.byteslice(names + name, @bytes.index("\0", names + name) - names - name)
          Entry.new(path, off, stored, size)
        end
      end

      def valid_crc? = Zlib.crc32(@bytes.byteslice(16..)) == @crc && @total == @bytes.bytesize

      def [](path) = @entries.find { |e| e.path == path }

      def contents(path)
        e = self[path] or return
        data = @bytes.byteslice(e.offset, e.stored)
        return data if e.stored == e.size
        case @codec
        when :deflate then Zlib.inflate(data)
        when :zstd
          Dir.mktmpdir do |d|
            File.binwrite("#{d}/dict", @dict)
            File.binwrite("#{d}/f.zst", data)
            args = [Archive.zstd || 'zstd', '-q', '-d', '-c', "#{d}/f.zst"]
            args += ['-D', "#{d}/dict"] unless @dict.empty?
            IO.popen(args, 'rb', &:read)
          end
        end
      end

      # Puts bytes over the archive's own at offset, and the CRC right again, so tests can damage what's inside.
      def patch(offset, bytes, crc: true)
        @bytes[offset, bytes.bytesize] = bytes.b
        @bytes[12, 4] = [Zlib.crc32(@bytes.byteslice(16..))].pack('L<') if crc
        File.binwrite(@file, @bytes)
      end
    end
  end
end
