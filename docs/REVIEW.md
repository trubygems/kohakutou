# Review

Static CRuby, a read-only VFS interposed at the libc boundary, an embedded archive and a static `dlopen` table is a
sound design. The weak points are the edges of the VFS, the shell that links extensions, and what isn't released.

## Open, 2026-11-15

From a full read of `rosetta` after every row went green, since merged to `main`. Fixed items have moved to
"Resolved" below.

### Correctness

- glibc's internal `execvp` calls bypass the `--wrap` (known, not fixable by `--wrap`).

### Performance

- Windows `_wfopen` and `CreateFileMapping` of a packed file still write it to a temp file, though the last 16 are
  reopened rather than written again, and `KOH_CACHE` keeps them across runs.

### Tests, CI and release

- The Windows x64 release is wired up but hasn't run end to end yet.

### By design

- `packer.rb` drops `BUILD_DIRS` (`ext`, `ports`, `tmp`, `patches`, `.github`) even with `--no-trim`: they are gem
  build trees, never read at runtime.
- `lockfile.rb` evaluates the Gemfile to find groups, as Bundler does for every command.
- `compare/results` is tracked: it is the measured record the comparisons cite.

## Spikes, in suggested order

1. Done: a flat archive instead of SQLite (`lib/kohakutou/archive.rb`): a sorted index, the paths, then each file's
   bytes, unaligned, read in place from the mapping with no lock. libsqlite3 is now linked only when an app's
   `sqlite3` gem brings it, which may also vendor its own copy now. The SQLite database's overflow pages had cost a
   third of its size; on macOS arm64 the same apps pack 45% smaller (sinatra 3.83 to 2.06 MB, nokogiri 3.37 to
   1.86 MB, tls 3.04 to 1.72 MB), and deflate alone gets most of that.
2. Done: zstd -19 with a 110 KB dictionary trained on the files being packed, in place of per-file deflate. The
   packer runs the `zstd` command (`KOH_ZSTD`) and falls back to deflate without one; runtimes link only the decoder
   (with no legacy formats on macOS). On macOS arm64 the Rails binary is 1.26 MB smaller than with deflate (22.6
   against 23.9 MB) and starts in 331 ms against 362. Packing Rails takes 2.5 s, compressing in parallel, rather
   than 0.4 s with deflate.
3. Precompiled ISeqs in the archive (measured 140 to 63 ms on Rails, see SPIKE.md). Assessed: ISeq binaries carry
   Ruby's version, word size and endianness, not the platform, and `load_from_binary` raises on a mismatch, so a
   `load_iseq` hook in `__boot.rb` can fall back to compiling. The packer can only write them when its Ruby is the
   runtime's exact build, which cross-packing isn't; compiling on first run into `KOH_CACHE` avoids that and
   needs no format change. 7.3 MB more per Rails database if packed, so opt-in either way.
4. Opt-in extraction cache keyed by archive hash, for whatever still needs a real file. Windows has it, as
   `KOH_CACHE` (see `docs/VFS.md`), now used only by `_wfopen`, mappings and `KOH_EXTRACT=1`. Every platform reads
   from memory otherwise, so on Linux and macOS only a descriptor the kernel must read (a dup, a lock, `sendfile`,
   an inherited one) and `fopen` would use it.
5. Differential VFS fuzzing against a real directory, which would have caught the inode and device mismatches fixed
   below. Done as a differential check in `test/apps/vfs`, over a fixed seed's respellings of the tree's paths.

Native cross builds for x86-64 were dropped: both x86-64 targets build natively (macOS without Xcode, Windows
in MSYS2 CLANG64 under Prism), and the llvm-mingw path and its `x64-pins` were removed.

## Resolved, 2026-11-18

- Windows serves `CreateFileW` and `_wopen` reads of a packed file from memory, through a placeholder handle (the
  executable opened for attributes only) that Ruby's `ReadFile`, seek, size, lock, duplicate, `fstat` and CRT
  descriptor calls answer for. `KOH_EXTRACT=1` turns it off.
- C3: the three `build.sh` files call `koh exts` and source its `.exts.rsp` in place of their own loops, and the
  C2 shadow diff is gone.
- `experiments/unseen.sh` takes `NETWORK`, as `roundtrip.sh` does, so its broker checks reach the broker from
  inside the CI container, and it fails the job on any failed check.
- zstd packing compresses files in parallel: Rails packs in 2.5 s rather than 5.2, to the same bytes.

## Resolved, 2026-11-17

- Linux and macOS serve a packed file's `read`, `pread`, `readv`, `lseek`, `fstat` and private `mmap` from memory.
  The descriptor is a placeholder, `/` opened read-only, so an unwrapped read fails with `EISDIR` rather than
  reading the wrong bytes, and it becomes a real copy in place when the kernel must read it, including before an
  `exec` or spawn that inherits it. `cli` starts in 20.2 ms instead of 31.0 on an arm64 Mac.
- Windows keeps its 16 most recently extracted files open and reopens one rather than writing it again.
- Making a copy real deadlocked on Linux: musl's `futimens` calls `utimensat`, which `--wrap` sends back to the VFS
  while it holds its lock. The copy now calls the real `utimensat`.
- `test/run.sh`'s `no-memfd-no-tmp` asks for a real copy on purpose, as reading no longer needs one.

## Resolved, from the 2026-11-15 review

- Linking: each OS reads its own `koh.libs.<os>`, else `koh.libs`, and Windows no longer adds `-lpq` for any app
  with one; `examples/pg` has a `koh.libs.windows`, so `test/windows.sh` and `test/native.sh` now build it. A
  per-OS file blocks a prebuilt runtime as `koh.libs` does.
- `lockfile.rb` picks a gem's variant for this platform, then `ruby`, both from the lockfile and from installed
  gemspecs, instead of the lexically first.
- `runtime/vfs.c`: the index build checks its allocations and prepares; `readdir`'s `d_ino` matches `stat`'s;
  `statx` sets the device; the hash is computed once.
- `platform/windows/vfs.c`: the `__koh__` pre-check ignores case like the comparison after it;
  `GetFinalPathNameByHandleW` names the cwd's drive; the index build checks its prepares; `koh_vfs_has` uses that
  index, so `stub.c` no longer prepares its own.
- `runtime/stub.c` checks `calloc` and maps the executable read-only; `platform/windows/stub.c` `as_ruby` compares
  file identity (volume and file index), not path spelling.
- `join.rb` checks the file is longer than the trailer; `macho.rb` `put` packs once; `cdl.c`'s `dlerror` message is
  per thread.
- `platform/windows/build.sh` no longer prints its debug lines; Linux deletes a gem's old archive before `ar`, as
  macOS and Windows did, so a stale object can't link.
- `release-runtime.yml` collects Windows x64 too, with the same MSYS2 packages as `kohakutou.yml`, which the arm64
  job didn't have (no `unzip` or `ruby`), so its layer keys couldn't match main's.
- The built `.gem` is no longer tracked; `.gitignore` covers `*.gem` and `.claude/worktrees/`.
- `docs/windows-x64-matrix.md` describes the x64 build as it is.
- `KOH_VERIFY=0` skips the start-up CRC on Windows too, where WDAC or Smart App Control checks the Authenticode
  signature that covers the section. On by default, as Windows doesn't otherwise check it at launch.
- The POSIX and Windows VFS share one index, `runtime/vfs-index.h`: normalising, the hash (ignoring case on
  Windows), the format check and the index build, with each directory linking its entries. POSIX listings use those
  links too, rather than a range query under the lock.
- The differential VFS check's first Linux run found four disagreements with a real tree, each fixed in
  `runtime/vfs.c`: a path under a packed file fails with `ENOTDIR`, not `ENOENT`; `.`, `..` and a trailing slash
  need what comes before them to be a directory, as the kernel walks it; a packed directory's size isn't 0; and
  `fstat` of a packed file's descriptor gives the packed file's inode and device, not its copy's.
- On Windows, the same check found three, fixed in `platform/windows/vfs.c`: a packed directory opens only with
  `FILE_FLAG_BACKUP_SEMANTICS`, as on NTFS, where a made-up handle had crashed Ruby's `fcntl`; a packed file named
  with a trailing separator fails with `ERROR_DIRECTORY` (`ENOTDIR`) through both `CreateFileW` and `_wopen`; and
  `GetFileInformationByHandleEx` answers `FileIdInfo`, which `File.identical?` needs. The check no longer compares
  `zero?` for directories, whose size is the file system's own.
- The Windows toolchain is pinned: `platform/windows/msys2-arm64.lock` and `msys2-x64.lock` hold run 661's
  packages, which `msys2-lock.sh apply` installs from repo.msys2.org.

## Resolved, from the 2026-11-12 review

All fixed on `rosetta` unless listed above:

- VFS: the virtual cwd is locked, and `chdir` moves the real cwd somewhere real; `execve`, `posix_spawn`,
  `freopen`, `creat`, `statfs`, `pathconf`, `utimes` and macOS `scandir` are wrapped; `X_OK` fails; `readdir`
  returns `d_type`; inflating is outside the lock; POSIX has the cheap `__koh__` pre-check; the `fopen` fd leak and
  unchecked allocations named then are fixed.
- Windows VFS: lookups ignore case; no fixed limit on handles or listings, which use the DOS wildcards and touch
  only the directory's entries; `extract` checks `malloc` and the inflated length; deleting, moving, copying into
  and loading DLLs from the pack are refused.
- Packing: default trimming keeps what gems read at runtime; `closure.rb` honours requirements; `lockfile.rb`
  honours groups and `CHECKSUMS`.
- Build: Linux derives its `--wrap` list from `vfs.o`; macOS links only what `koh.libs` names; the `prism` and
  `rosetta` workarounds were replaced by native builds.
