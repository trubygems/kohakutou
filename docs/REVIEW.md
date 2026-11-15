# Review, 2026-11-12

Findings from a read of `main`, `prism` and `rosetta`. Nothing here is fixed unless marked.

**2026-11-13:** on `rosetta` (uncommitted), every Correctness and Performance item and the Maintainability items
are addressed except `koh link` (still shell) and the Windows pg libs (still hard-coded in
`platform/windows/build.sh`). Windows changes compile and wait for CI. Line numbers are as of
`rosetta` @ 57a1955.

## Verdict

Static CRuby, a read-only VFS interposed at the libc boundary, an embedded archive and a static `dlopen` table is a
sound design. The weak points are the edges of the VFS and how the two x86-64 targets are built.

## Branches

- `prism` (Windows x64): the x64 `miniruby` segfaults in the build and is worked around, not fixed: `-O0`, pthread
  coroutine, `X_BUILTIN_BINARY=no`, skipped ripper event-id check, system Ruby as `MINIRUBY`, `make install-nodoc || true`.
  `-O0` and `X_BUILTIN_BINARY=no` apply to arm64 too as written, so merging would regress arm64.
- `rosetta` (macOS x86-64): the build runs in a translated shell against an arm64-only toolchain, hence
  `arch -arm64` clang, a forced `DEVELOPER_DIR` and an `xcrun` shim written in two places with different guards
  (`-x` in `env.sh`, `-L` in `install-gems.sh`, never true). The deployment-target `case` has two identical branches.
  `SDK_VERSION` falls back to `15.0` silently.
- Both: cross-compile natively and emulate only to test. macOS: Ruby's `--with-arch=x86_64` from a native arm64
  shell. Windows: llvm-mingw targeting `x86_64-w64-mingw32` with a baseruby, which also pins the toolchain.
  **2026-11-15:** not taken. Both x86-64 targets build natively (macOS without Xcode, Windows in MSYS2 CLANG64
  under Prism), and the llvm-mingw path and its `x64-pins` were removed.

## Correctness

- `runtime/vfs.c:44` `vcwd` is written by `chdir`/`fchdir` and read by every lookup with no lock, without the GVL.
- `chdir` into the VFS leaves the real cwd alone, so children and unwrapped calls see another directory.
- `execve`/`posix_spawn` are not wrapped, so a packed file can't be executed. Also unwrapped: `freopen`, `creat`,
  `statfs`, `pathconf`, `utimes`.
- macOS interposes only calls made from the executable. `glob`, `scandir`, `fts`, `nftw` inside libSystem don't see
  `/__koh__`. The `MISSED` guard doesn't catch this.
- No file mode is packed: `stat` says 0444 while `access(X_OK)` succeeds.
- `platform/windows/vfs.c:84` lookups are case-sensitive.
- `platform/windows/vfs.c:26`, `:131` fixed `MAX`/`FAKE_MAX` of 4096; `FindFirstFileW` handles only `*` and `*.*`
  and scans the whole table per listing; `extract` checks neither `malloc` nor the inflated length.
- Windows `DeleteFileW`, `MoveFileW`, `CopyFileW`, `LoadLibraryW` are unwrapped, unlike POSIX `EROFS`.
- `lib/kohakutou/packer.rb:16-17` default trimming drops `.md`, `.scss`, `.java`, `.map` and any
  `test`/`spec`/`tmp`/`ext` directory, which breaks gems that read those at runtime, only when packed.
- `closure.rb` takes the newest installed version whatever the requirement; `lockfile.rb` ignores groups and
  doesn't verify `CHECKSUMS`.
- `fopen` wrapper leaks the fd if `fdopen` fails; `mkvd` and `realpath(…, NULL)` don't check allocations.

## Performance

- `runtime/stub.c:34` CRCs the whole archive on every start, touching every page. On macOS and Windows the code
  signature already covers it.
- `runtime/vfs.c:206` one global mutex across SQLite step, inflate and copy, so packed opens are serial.
- POSIX `virt()` normalises every path of every open/stat; Windows has a cheap `__koh__` pre-check
  (`platform/windows/vfs.c:64`), POSIX doesn't.
- `runtime/vfs.c:362` `readdir` returns `DT_UNKNOWN`, forcing a `stat` per entry.

## Maintainability

- The extension-linking loop exists three times in shell and parses mkmf Makefiles with `sed`. It assumes
  `Init_$TARGET` and mkmf. Move to Ruby (`koh link`) after the fixes.
- `platform/linux/build.sh:107` keeps the `--wrap=` list by hand; macOS derives its list from `nm vfs.o`.
- macOS hard-codes `-lpq`/`-llzma` and links `libpq.a` whenever `koh.libs` exists, whatever is in it.
- To verify: the runtime's `-lsqlite3` against an app's `sqlite3` gem bringing its own.

## Spikes, in suggested order

1. Native cross builds for x86-64 on macOS and Windows.
2. Flat archive instead of SQLite: sorted index plus page-aligned blobs, no libsqlite3, no global mutex.
3. zstd with a shared dictionary instead of per-file deflate.
4. Precompiled ISeqs in the archive (measured 140 to 63 ms on Rails, see SPIKE.md).
5. Opt-in extraction cache keyed by archive hash, for real `dlopen`, `exec` and `mmap`.
6. Differential VFS fuzzing against a real directory.
