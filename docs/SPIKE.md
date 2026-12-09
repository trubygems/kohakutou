# Kohakutou spike report

Status on 5 November 2026, at commit `614a350`. An 8 November 2026 update follows: `examples/pg` now
builds and runs on Linux, macOS and Windows, and release-runtime run 370 published Linux, macOS and
Windows runtime artifacts successfully. The spike works: real Ruby apps run as one static
binary on Linux, macOS and Windows, and pass a contract test round trip in CI. It isn't a product
yet. There is no gem, no CLI and no release, and two of the eight platforms traveling-ruby ships
have never been built.

- [What was built](#what-was-built)
- [Results](#results)
- [Binary sizes](#binary-sizes)
- [How it works](#how-it-works)
- [What the spike taught us](#what-the-spike-taught-us)
- [Known problems](#known-problems)
- [Compared with traveling-ruby](#compared-with-traveling-ruby)
- [Todo](#todo)

## What was built

Kohakutou compiles Ruby statically, packs stdlib, gems and app into an archive inside the
executable, and boots from it. The idea comes from crate, which packs a SQLite database; Kohakutou did too, until
the flat archive in `lib/kohakutou/archive.rb` replaced it. What's new is how the code gets
loaded: there's no custom loader. The binary intercepts file calls, so `/__koh__/...` looks like a
read-only filesystem to Ruby, C extensions and OpenSSL alike.

The crate `reboot` branch wasn't worth continuing. Its 61 MB binary failed to start (exit 6, from a
relative `lib.db` path and no `ruby_options`), and its loader broke `require_relative`. Kohakutou is
a new project of about 2,200 lines that keeps the idea and none of the code.

| Path | Purpose |
|---|---|
| `exe/`, `lib/kohakutou/` | The packer and dlopen table generator, behind the `koh` command |
| `runtime/` | VFS, stub, dlopen table and boot script. Linux and macOS share the C, Windows the rest |
| `platform/linux/` | Linux build |
| `platform/macos/` | Native macOS build |
| `platform/windows/` | Native Windows arm64 build, with its own VFS, stub and MSVC shim |
| `docker/` | Static musl Ruby image |
| `experiments/` | Size experiments that aren't in the build, and the checks that judged them |
| `examples/pact_broker/` | The three test apps and the round trip script |
| `.github/workflows/kohakutou.yml` | CI for all four targets |

Three apps test it, chosen to be hard in different ways:

| App | Why it's a useful test |
|---|---|
| `broker` (pact_broker, 68 gems) | A real web app: Puma, SQLite, Nokogiri and static assets |
| `client` (pact_broker-client, 28 gems) | A plain CLI, which drives the round trip |
| `pactffi` (pact-ffi 0.5.8.1) | A gem that `dlopen`s a Rust shared library, here linked statically |

## Results

All four targets passed in the same Gitea Actions run, on Ruby 4.0.9. Each job builds Ruby and the
binaries, measures them, then runs both round trips. The first publishes and verifies a pact through
the broker with the client. The second runs a whole contract test through pact-ffi.

| Target | Job time | Broker ready, first start | Broker ready, restart |
|---|---|---|---|
| Linux x86-64 (emulated) | 6m53s | 3940 ms | 1037 ms |
| Linux arm64 | 2m40s | 4513 ms | 677 ms |
| macOS arm64 | 3m18s | 1720 ms | 1084 ms |
| Windows arm64 | 12m42s | 2561 ms | 1562 ms |

These are single runs on one Mac, using its own VMs and containers, so read them as rough figures.
Linux x86-64 runs under emulation, and a first start includes creating the database. Job times
depend on what the runner had cached.

On Linux the pact-ffi round trip runs in a `FROM scratch` image with nothing else in it, needing only
`--tmpfs /tmp`. The arm64 Linux binaries also ran in an OrbStack container outside CI.

Other measurements, from Linux during the spike:

| Measure | Result |
|---|---|
| Broker memory | 73–77 MiB (127 MB on macOS) |
| Bare boot, early simple app | 5.6 ms, against 23.9 ms for stock Ruby (3.7 ms with `--disable=gems`) |
| Sinatra and ActiveSupport load | 97 ms |
| Same load before the path index | 358 ms |
| Early app, stress test | 8 threads and 300 forks, 0 errors |
| Virtual open and read on macOS | About 109 µs, against 10 µs for a real file |

Stock Ruby is faster only with RubyGems disabled.

## Binary sizes

### By platform

![Size of each binary on each platform, on disk and gzipped](sizes.svg)

| Target | broker MiB (gz) | client MiB (gz) | pactffi MiB (gz) |
|---|---|---|---|
| Linux x86-64 | 27.3 (13.9) | 22.3 (11.1) | 33.5 (14.5) |
| Linux arm64 | 26.5 (14.1) | 21.5 (11.3) | 31.8 (15.2) |
| macOS arm64 | 24.0 (12.8) | 19.3 (10.2) | 31.0 (14.8) |
| Windows arm64 | 26.2 (14.1) | 20.4 (10.8) | 32.1 (13.8) |

Exact bytes are in the "Measure the binaries" step of each CI job.

### Size reduction

Compressing each file makes the file on disk much smaller, but the download barely changes, because
compressed files gzip poorly. Compressing alone makes the download bigger (15.1 to 15.9 MiB).
Trimming helps both, which is why the two together became the default.

![On-disk and gzipped size after each reduction](reduction.svg)

| Build (Linux arm64) | broker MiB (gz) | client MiB (gz) | Restart | Memory | Checks | Status |
|---|---|---|---|---|---|---|
| No trim, no compression | 49.9 (15.1) | 36.8 (11.6) | 562 ms | 77 MB | | `KOH_TRIM=0 KOH_Z=0` |
| Trim | 42.1 (13.2) | 33.3 (10.9) | 533 ms | 75 MB | | `KOH_Z=0` |
| Compress each file | 29.0 (15.9) | 22.7 (12.0) | 599 ms | 76 MB | | `KOH_TRIM=0` |
| **Trim + compress** | **26.4 (14.0)** | **21.3 (11.2)** | **548 ms** | **75 MB** | **24/24** | **Default** |
| + LTO | 25.5 (13.7) | 20.5 (10.9) | | | not run | Experiment |
| + LTO, custom OpenSSL | 23.7 (12.7) | 18.7 (9.9) | | | 24/24 | Experiment |
| + LTO, custom OpenSSL, lib-level shaking | 22.7 (12.0) | 14.3 (6.9) | | | 22/24 | Experiment |
| + `-Os` | 24.5 (13.1) | 19.4 (10.3) | 707 ms | 77 MB | | `-Os` was a one-off build |
| + `-Os`, no transcoders or small exts | 21.9 (11.8) | 16.7 (8.9) | 857 ms | 76 MB | | `-Os` was a one-off build; `KOH_MIN=1` |
| + the above and UPX | 14.7 (11.3) | 10.6 (8.5) | 690 ms | 89 MB | | `-Os` was a one-off build; `KOH_UPX=1` |

The sizes come from different points in the spike and aren't one controlled series. The "Checks"
column is `experiments/unseen.sh`: 24 broker and client features that the tracing workload never
touches. A blank means they weren't run for that build. "Experiment" means it isn't in the build
scripts, and [`experiments/`](../experiments/README.md) has what's needed to repeat it.

What each one is worth:

- **Custom OpenSSL and LTO:** worth adopting. They save about 2.7 MiB, and TLS 1.2 and 1.3 with RSA
  and EC keys still passed. OpenSSL wasn't measured without LTO.
- **Tree shaking:** opt-in only, and only per library. Shaking individual files failed 14 of the 24
  unseen checks **while the round trip still passed**, so the round trip can't prove shaking is safe.
  Library-level shaking is fine for the client (all checks pass, 14.3 MiB), but on the broker the
  trace missed the `sanitize` gem. Dropping `ripper` failed at the first request.
- **UPX:** Linux only, costs about 13 MB of memory, and changes the download little. Only useful where
  disk space is what matters.
- **`-Os`:** saves about 2 MiB for a slower start. Not obviously worthwhile.
- **`--gc-sections`:** about 0.1 MiB. Not worth it.

### Against traveling-ruby

![Compressed download size against traveling-ruby and pact-standalone](comparison.svg)

This isn't like for like, and the chart is only about what a user downloads.

- traveling-ruby's packages hold no app, so its plain package is a starting point that gems get
  added to. Kohakutou's sizes include the app and all its gems.
- The closest real comparison is pact-standalone, built on traveling-ruby. It carries six
  commands (`pact-broker`, `pactflow`, mock service, verifier, message and stub), while `client` is only one of them, and
  no Kohakutou binary here has the same contents.
- Each Kohakutou app carries its own copy of Ruby. Several tools can share one traveling-ruby tree,
  but several Kohakutou binaries multiply.
- Unpacked size on disk wasn't measured for the traveling-ruby or pact-standalone packages.

| Compressed, MiB | Linux x86-64 | Linux arm64 | macOS arm64 | macOS x86-64 | Windows x86-64 | Windows arm64 |
|---|---|---|---|---|---|---|
| traveling-ruby 4.0.9-2, plain | 9.6 | 9.9 | 10.2 | 9.8 | 14.8 | 13.5 |
| traveling-ruby 4.0.9-2, full | 70.2 | 71.5 | 60.4 | 60.1 | 81.9 | 78.1 |
| pact-standalone 2.6.4 | 12.7 | 13.0 | 15.1 | 14.9 | 21.2 (zip) | |
| YOU54F pact-standalone 2.6.0 | 12.0 | 12.3 | 12.6 | 12.3 | 14.2 (zip) | |
| Kohakutou client | 11.1 | 11.3 | 10.2 | not built | not built | 10.8 |
| Kohakutou broker | 13.9 | 14.1 | 12.8 | not built | not built | 14.1 |
| Kohakutou pactffi | 14.5 | 15.2 | 14.8 | not built | not built | 13.8 |

The size of a single download isn't where Kohakutou wins. It wins on having one file to ship and
nothing to unpack.

## How it works

Every platform does the same four things in a different way.

| | Linux | macOS | Windows |
|---|---|---|---|
| **Ruby** | Static musl, Alpine 3.22 | Static libruby, libraries built from pinned source | Static, MSYS2 CLANGARM64 |
| **Where the database lives** | Appended to the ELF, read through `/proc/self/exe` | `__KOH,__db` Mach-O section | `.kohdb` PE section |
| **How calls are intercepted** | `--wrap` on libc | Defines the libc symbols, uses `dlsym(RTLD_NEXT)` | lld `--wrap=__imp_X` on kernel32 imports |
| **An opened file is read** | From memory, or a sealed `memfd` once the kernel must read it | From memory, or an unlinked temp file once the kernel must read it | From memory; `_wfopen` and mappings from a `FILE_FLAG_DELETE_ON_CLOSE` temp file, the last 16 reused |
| **Keeping libraries apart** | `ld -r`, `objcopy --keep-global-symbols` | `ld -r -exported_symbols_list` | 132 clashing symbols renamed on Ruby's side |
| **`fork`** | Stress tested | Not stress tested | Not available |

Why each platform is different:

- **macOS** can't take appended data, because that breaks the arm64 signature. A section can be
  signed. It also needs `getattrlist` and `fgetattrlist` wrapped, which Linux has no equivalent of.
- **Windows** has no `--wrap` route through libc, since the UCRT calls kernel32 directly, so it wraps
  the imports. The drive letter is stripped so `C:/__koh__` resolves. A PE section was chosen so
  Authenticode can work, though signing is untested. `platform/windows/msvcshim.c` supplies the MSVC helpers
  that pact_ffi's MSVC archive expects, so no VC++ redistributable is needed.

Parts shared by all three:

- **Per-app link.** One runtime shared by all apps crashed: Ruby code from json 2.18 ran on the native
  part of json 3.1. Now each app links with its own extensions.
- **Gems replace stdlib** as they do under RubyGems. The exception is prism, which is part of libruby,
  so the pack aborts if the stdlib copy doesn't satisfy what the app asks for.
- **Gemspecs are packed**, and the binary acts as its own `GEM_PATH`.
- **Roots come from `koh.gems`.** `padrino-core` has to be listed for the broker, as only its Gemfile
  names it. A real tool should resolve from the lockfile.
- **`dlopen` answers from a table.** `koh.static` lists a library's name and symbol prefix.
  `lib/kohakutou/dltable.rb` generates the table and `runtime/cdl.c` answers `dlopen` and `dlsym` from it, so the
  gem needs no changes. On Windows the same applies to `LoadLibraryExA` and `GetProcAddress`.
- **A CA bundle is packed** unless `KOH_CA=0`, and `SSL_CERT_FILE` points to it unless already set.
- **The archive is read in place.** A sorted index, the paths, a zstd dictionary, then each file's bytes
  (`lib/kohakutou/archive.rb`). The runtime checks its CRC, indexes the paths and decompresses a file only when
  it's opened, with no lock and no SQLite. The packer runs the `zstd` command to train the dictionary and
  compress; without one it falls back to deflate, which the runtime reads too. Runtimes link only zstd's decoder.

| Setting | Default | Effect |
|---|---|---|
| `KOH_TRIM` | 1 | Leave out docs, source maps and other files gems don't run |
| `KOH_Z` | 1 | Compress each packed file: zstd with a shared dictionary, or deflate without a `zstd` command |
| `KOH_ZSTD` | `zstd` | The `zstd` command the packer runs; `0` packs with deflate |
| `KOH_MIN` | 0 | Drop CJK, EBCDIC, emoji and UTF8-MAC transcoders and rarely used stdlib exts |
| `KOH_UPX` | 0 | Compress the runtime with UPX |
| `KOH_CA` | 1 | Pack the build machine's CA bundle |
| `KOH_LIBDIR` | `/gems/static-libs` | Where static libraries are found, on Linux |
| `KOH_WORK` | `~/.cache/kohakutou/macos-<arch>-<series>`, `~/koh` on Windows | Build directory on macOS and Windows |
| `KOH_RUBY_SERIES` | `4.0` | Which line of `platform/ruby-versions` to build. On Linux, a `--build-arg` of the Ruby image |
| `KOH_MACOS_MIN` | `11.0`, `13.0` on x86-64 | The oldest macOS a macOS build targets |
| `KOH_LAYER_SERVER` | `$GITHUB_SERVER_URL`, else `https://git.local` | The Gitea `platform/native-layers.sh` uses |
| `KOH_LAYER_OCI` | unset | An OCI repository to keep the tarballs in instead, one tag each: GitHub's CI uses `ghcr.io/<owner>/kohakutou-layers`, and its Linux images go to `ghcr.io/<owner>/kohakutou-build` through `KOH_LAYER_REGISTRY` |
| `KOH_LAYER_PUBLISH` | off | Build missing layers from clean and upload them, with `KOH_LAYER_USER` and `KOH_LAYER_TOKEN`. Only `main` sets it, with the `PACKAGES_TOKEN` repository secret on Gitea and the job token on GitHub |
| `KOH_LAYER_REBUILD` | off | Build every layer from clean, ignoring what's published. Uploads nothing |
| `KOH_DEBUG` | 0 | Build a binary that runs the Ruby in `KOH_DEBUG_EVAL` and exits. Never for one you ship |
| `KOH_TRACE` | off | At run time, print each packed file opened to stderr |

## What the spike taught us

**Intercepting libc beats a custom loader.** Nothing above the VFS needed to know about it. Ruby's
`require`, `Dir.glob`, `File.read`, OpenSSL's CA loading and native extensions all work unchanged,
which removed the class of bugs that a loader like crate's produces.

**A passing round trip doesn't prove a build is safe.** File-level shaking removed code the round trip
never touched and still passed. Checks the trace had never seen found the failures. Any size work
needs those unseen checks, on every platform.

**Static dlopen tables make FFI gems work.** A Rust library runs unchanged in `FROM scratch`. The cost is finding a static build of every library. Oniguruma inside
pact_ffi clashes with Ruby's Onigmo, so symbol isolation isn't optional.

**The CA bundle has limits.** It's frozen on the day of the build, and a child process inherits a path
that only another Kohakutou binary can read. It's on by default because the Rust verifier panics
without one in `FROM scratch`.

**Packing is a separate step on Linux and macOS.** The `koh` binary is a prebuilt runtime with the packer and
all of Ruby's stdlib in its database, 18.6 MB on Linux and 17.0 MB on macOS. `koh install` and `koh build` take
a pure-Ruby app from nothing to a binary with no Ruby, compiler or `sqlite3` on the machine, packing from the
stdlib inside it and joining the result to the runtime it's running as. That only works for what the runtime
holds, so it refuses the rest, and those still link. Windows has no such tool.

**A Mach-O can be rewritten and signed without Apple's tools.** The database goes in `__KOH`, which `ld` places
just before `__LINKEDIT`. About 140 lines of Ruby do the rest:

1. Resize `__KOH` and its section, rounded to 16K.
2. Move `__LINKEDIT` and every file offset in the load commands by the same amount. No other segment moves,
   so fixups, exports and the code are untouched.
3. Drop the old signature and write a new ad hoc one: a SuperBlob holding a SHA-256 CodeDirectory, hashing 16K
   pages on arm64 and 4K on x86-64, as `codesign` does.

It raises on a load command or layout it doesn't know, so a linker change fails loudly. The output has to be a new
file, because the kernel keeps a binary's signature state by vnode and kills one that's rewritten in place.

What was measured, on one arm64 Mac running macOS 27:

| Check | Result |
|---|---|
| Rewrite time | 20-35 ms, or 222 ms with a 150 MiB database |
| Size, against the same app linked and signed by Apple's tools | 159 bytes smaller, as we leave out two special slots |
| `codesign -v --strict` | Valid, including after shrinking `rails` to `hello`'s database and growing it back |
| `nm -a`, `dyld_info -fixups`, `dyld_info -exports`, `otool -L`, `otool -tV` | Identical to the original |
| Swapping out and back | Byte-identical, given the same identifier |
| `koh` with a 16K placeholder runtime, Ruby 4.0 arm64 | 17.0 MB, 8.4 MB gzipped |
| `koh install`, `fits` and `build` for `cli` and `stdlib`, under `env -i` with no Ruby on the PATH | Right output, each build about 0.5 s |
| `koh` refusing `sinatra` (native extension) and `ffi` (`koh.static`) | Refused |
| `codesign --force -s -` and `--remove-signature` over our output | Both work, and the re-signed binary runs |

Ruby 3.4 and x86-64 passed the same `koh` checks, with x86-64 under Rosetta. Those three used an existing
`out/hello` from before the move away from Homebrew as the runtime, not a placeholder, as they haven't been rebuilt.

Limits:

- **Gatekeeper is unchanged.** `spctl` rejects our signature and Apple's ad hoc one alike, so a quarantined download
  still needs a Developer ID signature and notarization. Neither has been tried on a rewritten binary.
- **Every app from one runtime shares its `LC_UUID`.** Crash reports can't tell them apart by UUID.
- **Old Macs are untested**, as with everything on this platform. Native x86-64 is untested too.

**Static musl means no glibc baseline to worry about**, unlike traveling-ruby's glibc 2.17. This has
only been tested in containers, not across distros.

### CI lessons

These took most of the Windows debugging time.

- **`setup-msys2` with `update: true` can kill the runner.** It runs `taskkill` on everything that has
  `msys-2.0.dll` loaded. jitea starts the Windows runner through `ssh … sh -s`, and on the VM that `sh`
  is Git for Windows' bash, so its own parent gets killed. Every later process then exits `0xC0000142`
  (3221225794). CI now uses `update: false`, which leaves a partial upgrade risk.
- **CA variables can point to a path a different MSYS2 can't see.** jitea sets `SSL_CERT_FILE` and
  `CURL_CA_BUNDLE` to `/tmp/jitea.*/…`, and setup-msys2's MSYS2 has a different `/tmp`, giving
  `curl: (77)`. The Windows scripts now unset them.
- **A clean MSYS2 needs `xz` too**, for `-llzma`. A long-lived VM had hidden that.
- **Gitea shows nothing from a killed or hung step.** `platform/windows/build-ruby.sh` names the current step,
  prints the newest log on failure and writes a heartbeat every minute.
- **Files go through `docker cp`**, since the job may run in a container whose paths the daemon can't see.
- **macpine's `win11` and `tr-test` share SSH port 2355**, so an exec can land on the wrong VM. Run
  `macpine list` first.

One failure was never explained: `configure` hung only on the old `windows11-arm64-qemu-macpine`
runner and the `tr-test` VM (attempts 259 and 263–267), and never on `win11` clones.

## Known problems

**In all builds**

- `RbConfig.ruby` is stale, and a binary that spawns itself reruns the app unless the app opts in to
  acting as Ruby with `koh.selfruby`. See `test/apps/selfruby`.
- No YJIT, as the Ruby image has no `rustc`.
- Thor shows `main.rb` as the program name unless the app sets `$0`, as `examples/pact_broker/client` does.
- `client` carries `rbs` and `erb` that it probably doesn't need.
- `fiddle` is excluded from Ruby's build on every platform, so gems that need it won't load. On Windows that includes `win32/registry`. `win32ole` is excluded on Windows too, which only Sequel's ADO adapter uses.
- `SSL_CERT_FILE` reaches child processes, pointing at a path only Kohakutou binaries can read. It stays
  because Rust TLS libraries read it with `getenv`.

**In the VFS**

- On Windows there are still fixed limits, of 4096 on paths and on fake handles.
- On Windows, `_wfopen` and mappings of a packed file still write it to a temp file, though the last 16 are
  reused and `KOH_CACHE` keeps them across runs. Other opens read from memory.
- On Linux and macOS, `fopen` and a descriptor the kernel must read (a dup, a lock, `sendfile`, one a child
  inherits) still get a whole copy. See "How opens stopped copying".

**How opens stopped copying**

Until 2026-11-17 every virtual open returned a real descriptor holding a copy, so whatever isn't wrapped (`read`,
`fstat`, `dup`, a `FILE*`, a child process) just worked. The worry with anything else was fake descriptors, where a
call missed silently reads the wrong bytes. Measured then on an arm64 Mac with Ruby 4.0 and the Rails example, 3774
files in a 19 MB database:

| | |
|---|---|
| Open, read and close a real file | 10 µs |
| The same for a virtual file on macOS | 188 µs |
| Of which `mkstemp`, `unlink` and `close` | 133 µs |
| Of which `futimens` and `fchmod` | 27 µs |
| Of which writing 8 KB | 20 µs |
| SQLite select, once warm, with and without `mmap_size` | 1.4 µs |
| Decompressing | 15 µs |
| The same open on Linux, with `memfd_create`, under emulation | 12 µs |
| SQLite's heap with and without `mmap_size` | 5 MB |

So the cost was macOS's temp files rather than the copy, and Linux barely had it. At most 1342 opens would cost
0.24 s of a Rails start of 0.97 s, and that counts paths that were only stated.

What made it safe: the descriptor is now a real one of `/`, opened read-only, standing in for the file. The wrapped
calls answer from memory, anything unwrapped (`preadv`, `io_uring`) fails with `EISDIR` instead of reading the
wrong bytes, and whatever needs the kernel to read the file makes it a real copy in that same descriptor first.
Median of 25 starts on an arm64 Mac: `cli` 31.0 to 20.2 ms, `hello` 7.5 to 6.6 ms. Windows doesn't do this yet; it
keeps its last 16 files open and reopens them instead.

What takes longer is Ruby compiling: 140 ms for the 1161 files Rails loads, against 63 ms to load the same code
from `RubyVM::InstructionSequence` binaries, which come to 7.3 MB, or 3.7 MB deflated, for 7 MB of source. That's
8% of a start on every platform, if it's ever wanted, for a database tied to one exact Ruby build.

**On macOS**

- Only ad-hoc signed, with no notarization.
- The build paths aren't stripped.
- Binaries link the system's libSystem, libiconv and libffi, as nothing on a Mac can be fully static.
- Built for macOS 11 on arm64, and checked at build time, but only ever run on the newest macOS. pactffi's prebuilt library declares 12.0 in about half its objects.

**On Windows**

- Rust panics and Lua's `longjmp` haven't been exercised.
- `/GS` security cookies aren't checked in the MSVC shim.
- Not tested against antivirus, which may flag binaries of this shape.
- Authenticode signing is untested.

**Untested**

- `mysql2`. `pg` now builds and runs on Linux, macOS and Windows: a vendored static libpq on macOS, the Windows MSYS2
  PostgreSQL package on Windows, and Alpine's libpq on Linux. Password authentication and no TLS have been exercised;
  TLS and a broader load test remain.
- Any gem whose library exists only as a shared build. These need a static build, or an
  extract-at-runtime fallback that doesn't exist yet.
- Load: all timings and memory figures come from single runs, not from a load test.

## Compared with traveling-ruby

Where Kohakutou stands against [traveling-ruby](https://github.com/trubygems/traveling-ruby) 4.0.9-2,
which is the level to reach.

| | traveling-ruby | Kohakutou today |
|---|---|---|
| **Ruby versions** | 3.3.13, 3.4.12, 4.0.9 | 3.4.12, 4.0.9 |
| **Linux glibc x86-64** | Yes (glibc 2.17+) | Not needed, as static musl runs without glibc; tested in containers only |
| **Linux glibc arm64** | Yes (glibc 2.17+) | Same |
| **Linux musl x86-64** | Yes (musl 1.2.2+, Alpine 3.15+) | Emulated in CI only |
| **Linux musl arm64** | Yes | Yes |
| **macOS arm64** | Yes (12.2+) | Yes, built for 11.0+, run on one OS version. `pactffi` declares 12.0 through its prebuilt library |
| **macOS x86-64** | Yes | Built for 13.0+, run under Rosetta only, and not since moving to source-built libraries |
| **Windows x86-64** | Yes (10+) | Not built |
| **Windows arm64** | Yes (11, Ruby 3.4+) | Yes, on one OS version, Ruby 4.0.9 only |
| **Native gems** | About 45 prebuilt | Whatever an app needs, tested with nokogiri, puma, sqlite3, pg and json among others |
| **Packaging tool** | `truby` gem, `truby.yml` | Shell scripts and `koh.gems` |
| **Reading the lockfile** | Yes, per platform | No |
| **Runtime variants** | Slim and full | Size settings at build time |
| **Releases** | Tagged per Ruby, revision, platform and arch, with `manifest.json` and `SHA256SUMS` | CI artifacts only |
| **Install** | `cli.sh`, GitHub Action, Docker | None |
| **Docs and examples** | Using, tutorial, reducing size, building, examples repo | This report, the README and `examples/` |
| **Output** | Directory tree or `.tar.gz` | One executable |
| **Start without unpacking** | No | Yes |
| **Runs in `FROM scratch`** | Not its purpose | Yes |

## Compared with other packagers

[`compare/`](../compare/README.md) packages the same broker and client with traveling-ruby, Ocran, Tebako
v1 and v2, Kompo, CosmoRuby and ruby-packer, and runs the same checks on each, on Linux arm64. It also has
plain CRuby as a speed baseline: Kohakutou starts about as fast as Ruby without Bundler, and ahead of
`bundle exec`, so the VFS adds no real cost but doesn't speed Ruby up. ruby.wasm was tried too, and can't
run either app usefully, as its WASI build has no sockets.

## Tests and examples

[`test/`](../test/README.md) runs 12 apps, four prebuilt-runtime cases and a TLS check in `FROM scratch`
images. [`examples/`](../examples/README.md) has an app for each kind of dependency, including Rails and
Postgres.

## Todo

### Next, after the restructure

In this order. The ideas under 3 and 4 haven't been measured, so each one needs to earn its place.

**1. Correctness first**

The db format is cheapest to change before anyone has binaries, and the VFS work below touches the
same code.

- [x] Add a checksum of the contents to the db. Stored in SQLite's `application_id` at byte offset 68 (now in the
      archive's header);
      Ruby writes it on pack and both runtime and Windows stubs verify it before use. `test/apps/corrupt`
      covers a file cut short; in-place byte changes now fail with a clear message.
- [x] Close the VFS gaps (`seekdir`, `telldir`, `readdir_r`) on Linux and macOS, and write down what the VFS promises.
- [x] Run `test/` on Windows and `experiments/unseen.sh` in CI, both listed below.

**2. Layered build images and caches**

A full CI run takes about 29 minutes, nearly all of it rebuilding things that haven't changed. Split the
build into layers, publish each to Gitea, and rebuild a layer only when its inputs change.

| Layer | Holds | Rebuilds when |
|---|---|---|
| Dependencies | Toolchain, zlib, yaml, SQLite (for the `sqlite3` gem), zstd, OpenSSL | Base image, pinned versions or flags change |
| Ruby | Ruby for one series, platform and arch | The layer below, Ruby's version or our patches change |
| Runtime | Ruby linked with the VFS, ready to package on | The layer below, `bin`, `lib`, `runtime/` or the build script changes |
| Gems | Compiled gems, one set for the pact binaries and one for the tests | The Ruby layer or an app's gem list changes |
| App | Db and the final binary, plus a link if the app has native code | Every run |

`docker/layers.sh` builds, pulls and publishes the Linux layers. Measured on arm64 with Ruby 4.0, with
every layer already present:

| Step | Before | With layers |
|---|---|---|
| Pact binaries, including gem install | 3.2 min | 29 s |
| Build all the test apps | 6 min | 45 s |

On amd64, the pact binaries took 2 minutes in run 163, down from 9.3. Most of the saving comes from the gems layer and the prebuilt runtime. The Ruby build was already being cached
by the runners' shared Docker daemon, so publishing the Dependencies and Ruby layers adds resilience and a
fixed base rather than speed on this host.

The limits:

- An app with its own native gems still links its own binary. The prebuilt runtime only serves apps
  without any, which was 8 of the 16 test apps. `KOH_MIN`, `KOH_UPX`, `koh.static` and `koh.libs` also
  force a link.
- A gems image holds whatever versions resolved when it was built, so a new release of an unpinned
  transitive dependency doesn't reach a build until the key changes or the weekly rebuild runs.
- `platform/prune-layers.rb` prunes the registry by hand. Nothing prunes old images from the daemon yet.

macOS and Windows can't run in containers, so `platform/native-layers.sh` keeps the same scheme with
tarballs in Gitea's generic package registry, each with a `.sha256` that says it's complete. macOS has
`deps -> ruby -> gems -> runtime`. Windows has `ruby -> gems`, as MSYS2 provides what `deps` builds, so its
package versions go in the key.

The trees hold absolute paths: Ruby's prefix on macOS, and the gems' Makefiles on both, which on Windows
also name MSYS2's includes. So CI uses fixed directories, `/Users/Shared/koh-<series>` and
`C:/koh-<series>`, with MSYS2 at `C:/koh-msys`, and the work directory is in the key.

Measured on an arm64 Mac with Ruby 4.0, against a local stand-in for the registry:

| Step | Time |
|---|---|
| Build all three layers from clean, and upload them | 4 min 35 s |
| Restore all three from tarballs | 11 s |
| `ensure` with everything already there | 0.3 s |
| Pact binaries, on a restored tree | 18 s |
| Examples and tests, on a restored tree | 50 s |

The tarballs are 6 MB, 97 MB and 104 MB. In CI, Ruby and gem installs took about 9.5 of macOS's 11 minutes
and 11 of Windows's 17, so that's what this should save. MSYS2's setup, about 3 minutes, stays.

The limits on these two platforms:

- There's no prebuilt runtime, as the link puts the db inside the binary. Every app links, and gems is the
  top layer. Removing that link is the first item of "Alternatives to try" below.
- Rubygems cleans up after installing, so each link recompiles the gems' extensions with `make`. This is
  in the times above.
- The tests' gems aren't in a layer, as they take about a minute and would need their own key.
- The Windows `ruby` key moves whenever an MSYS2 package updates, unless `platform/windows/msys2-<arch>.lock`
  pins them (`platform/windows/msys2-lock.sh`).
- Publishing needs the `PACKAGES_TOKEN` repository secret, an access token of the repository's owner with
  read and write on packages. The job token can't do it: Gitea 28.2 gives it read access at most to a user's
  packages, so run 157 got 401 from both registries. Only a push to `main` is given the secret, and reading
  needs no credentials.
- If a run dies between its two uploads, the tarball stays without its checksum. Later runs on `main` warn
  and rebuild until that package version is deleted, and other runs ignore it.

Run 159 on `main` was the first to publish, building every layer from clean. Gitea accepted every image and
tarball, the largest being macOS's 113 MB gems layer. Run 163, on a pull request, then pulled or fetched every
layer, built and uploaded none, and passed the same tests.

| Job | Building and publishing | Reusing | Tarballs |
|---|---|---|---|
| Linux amd64, emulated | 29-32 min | 8 min | |
| Linux arm64 | 14-15 min | 5 min | |
| macOS arm64 | 13 min | 4 min | Deps 6.2 MB, Ruby 96-97 MB, gems 112-113 MB |
| Windows arm64 | 13-15 min | 4 min | Ruby 103-110 MB, gems 75-76 MB |

Getting the layers now takes 2 s on Linux, about 25 s on macOS and 13 s on Windows. What's left is the links,
the round trips and the tests, plus about 2 minutes of MSYS2 setup on Windows.

- [x] Linux: split `docker/Dockerfile.ruby` into these layers.
- [x] Linux: publish images for amd64 and arm64 to Gitea's container registry.
- [x] macOS and Windows: publish the same layers as tarballs to Gitea's package registry.
- [x] Have a run pull every published layer, and measure it against the times above.
- [ ] Run the macOS layers on x86-64 too, once those runners are added.
- [x] Linux: tag each layer with a hash of everything that goes into it and the layer below. A date or a
      branch name can't be trusted as a key.
- [x] macOS: do the same, with `KOH_MACOS_MIN` in the key.
- [x] Have CI pull a layer when its key exists, and otherwise build it, publishing only from `main`.
- [x] Rebuild every layer from clean each week and run the tests on it, so that drift upstream shows up as a
      failure. This doesn't compare the result with the published layers, so an input missing from a key can
      still go unnoticed.
- [x] Publish from `main` only, so a pull request can't change what later runs pull.
- [x] Prune old tags and package versions from the registry. `platform/prune-layers.rb` keeps the newest 2 of each
      layer per Ruby series and platform, in `kohakutou-build` and `kohakutou-layers`, and only lists them without
      `--delete`. It is run by hand with a `PACKAGES_TOKEN`, as Gitea age rules would take a current layer that has not
      changed in a while. It has only run against a made-up server so far.
- [ ] Prune old images from the daemon on the runners.
- [x] Release the runtime layer as the prebuilt runtime, as it's the same artifact (stage 4 below). A `rel-*`
      tag runs `.github/workflows/release-runtime.yml`, which attaches each Linux and macOS runtime with
      `manifest.json` and `SHA256SUMS`, and fails unless `main` has published that runtime. The tag can be pushed
      or come from making the release in Gitea's UI, in which case the files join that release. `rel-0.0.2` was
      the first, from a pushed tag in 20 s (run 171), so the UI path has only run against a mock. The `koh` binary
      is released with them, and carries its runtime, so nothing downloads a runtime yet.

**3. Alternatives to try**

- [x] Package without a compiler by adding the db to a prebuilt runtime, on Linux. `koh install` and `koh build`
      run with no Ruby, compiler or `sqlite3` on the machine, as the database is now written in Ruby. See
      `platform/build-tool.sh` and `test/tool.sh`. This only covers pure-Ruby apps and Ruby's own
      extensions, as other native gems still need a static link.
- [x] Spike the same for macOS: replace the db in a linked binary and sign the result, with no linker and no
      Apple tools. It works. The findings are below.
- [x] Build it for macOS. `lib/kohakutou/macho.rb` does the rewrite, `platform/macos/build-runtime.sh` links the
      runtime with a 16 KiB placeholder database and makes `koh`, and `runtime/stub.c` gives Ruby the path of the
      running binary in `KOH_EXE`, as macOS has no `/proc/self/exe`. `test/native.sh` covers it on arm64, and a
      `rel-*` tag releases the files. `rel-0.0.4` was the first to include them, on the real runners (run 178).
      Gatekeeper kills a copy downloaded with a browser (exit 137), as it's quarantined and only ad-hoc signed.
      `xattr -d com.apple.quarantine` is the way round that until the binary is notarized.
- [ ] Run the macOS runtime and `koh` on the oldest macOS we claim, using the homelab runners once they're added.
      Everything so far ran on one arm64 Mac, so native x86-64 hasn't run either.
- [x] A prebuilt runtime for Windows. `lib/kohakutou/pe.rb` adds the database as the last PE section with no linker,
      the stub finds it from its own headers, and every Windows binary is now made this way. Only arm64 so far.
- [x] Stop copying each file on open. Measured first and judged not worth it; done on Linux and macOS with a
      placeholder descriptor, see "How opens stopped copying".
- [x] Pin the Windows toolchain as macOS is pinned, with dependencies built from source instead of MSYS2's
      unpinned packages. A checksummed `llvm-mingw` cross-build of x64 was tried and removed once x64 built natively
      in CLANG64, so pinning now means the MSYS2 packages themselves or a native toolchain per architecture.
      `msys2-lock.sh` does the first: exact versions from repo.msys2.org, though not checksummed beyond pacman's
      own signatures. `platform/windows/msys2-<arch>.lock` holds them, from run 661.
- [ ] Generate the VFS wrappers for each platform from one table of functions, so that one can't be
      covered on one platform and missed on another. Linux and macOS already share their code, but
      Windows keeps its own.

**4. Size**

- [ ] Break down the size of `hello`, 15.4M on macOS, by section before cutting anything.
- [ ] Then try LTO, a smaller OpenSSL and a smaller `client`, with `test/apps/tls` as a check.

**Not worth pursuing**

- Docker for macOS builds. It can't run the macOS toolchain, and a pinned deployment target does the job.
- `zig cc` as one cross-compiler. Gem `extconf` scripts assume they run on the target.
- Replacing the libc-level VFS. It's what lets native extensions and arbitrary Ruby code work unchanged.

**Not yet proven**

- Old Macs. Binaries declare macOS 11 (13 on x86-64) with no weak imports, but have only run on macOS 27.
  This needs the homelab runners on macOS 13 and earlier.
- `pactffi` on macOS 11. Its prebuilt library declares macOS 12, so treat 12 as its minimum.
- macOS x86-64 since the move away from Homebrew, as it hasn't been rebuilt.

### Now, to finish the spike

Small jobs that make the existing results more trustworthy.

- [x] Run `experiments/unseen.sh` in CI. It's Docker-based, so Linux only until it's ported.
- [ ] Add native x86-64 Linux, as it has only run under emulation.
- [x] Try `pg` with static libpq on Linux, macOS and Windows, see [`examples/pg`](../examples/pg).
- [x] Make `mkdir`, `rmdir`, `unlink` and `rename` return `EROFS` from the VFS deliberately, and reading a
      directory return `EISDIR`. On Linux and macOS, as Windows can't be tested yet.
- [x] Run `test/` on macOS, with `test/native.sh`.
- [x] Run the test apps on Windows through `test/windows.sh` and CI; the Linux `experiments/unseen.sh` check remains Linux-only.
- [ ] Run the prebuilt-runtime checks on Windows.
- [x] Lock the directory registry and remove the fixed VFS limits, on Linux and macOS.
- [x] Fix the `GEM_PATH` leak and make `Etc.getlogin` safe with no passwd. `RbConfig.ruby` is opt-in, with
      `koh.selfruby`.
- [ ] Adopt LTO and custom OpenSSL behind a setting, on Linux first, with `test/apps/tls` as a check.
- [ ] Exercise a Rust panic through FFI on Windows.
- [ ] Run a basic load test on the broker, so the performance figures are more than single runs.

Decisions:

- **Static first, with extraction as a fallback.** Try to support both. Static stays the default, and only
  a library with no static build gets unpacked at runtime, one library rather than the whole app, since
  [Ocran's and Tebako's numbers](../compare/README.md) show what unpacking everything costs. Not started.
  A fully static musl binary can't `dlopen` at all, so Linux needs a second, dynamic-capable runtime for
  apps that use this. macOS and Windows can load a library from a temporary file.
- **Both a prebuilt runtime and per-app linking.** Apps with no native code of their own should package
  without a compiler, on a prebuilt runtime. Anything else links its own. `test/` already shows the
  first half: `cli` and `stdlib` pass on a runtime linked for a different app, at the same size as
  their own links, because every link carries Ruby's extensions anyway.

  The risk is a version mismatch, and `test/` shows that too. `json-gem-prebuilt` crashes while loading
  and `cext-prebuilt` can't find its extension. So packaging has to refuse an app, or fall back to a
  link, when a gem has an extension the runtime lacks, or replaces one of Ruby's own at another version.
  `truby check` does this well, and is the model to copy. `pact_broker` would need the link, as it requires
  a newer json than Ruby's. `lib/kohakutou/prebuilt.rb` is that check: a `koh.static` or `koh.libs`, or any gem
  in the closure with an extension, a platform, an `ext` directory or a native library. `koh fits` reports
  it, the build falls back to a link, and `koh build` refuses, as it has nothing to link with.

In jitea, which this spike didn't change:

- [ ] Detach the Windows runner from `sh`, for example with WMI as in
      `scripts/update-windows-runner.ps1`, so `setup-msys2`'s `update: true` can't kill it.
- [ ] Write the CA variables as Windows paths with `cygpath -m`.
- [ ] Remove the stale `windows11-arm64-qemu-macpine` runner.

### Productionizing, to traveling-ruby's level

In rough order, as each stage depends on the ones before it. A stage's size is a guess at relative
effort, not an estimate.

**1. Make it a tool** (medium)

- [x] Turn the scripts into the `kohakutou` gem and `koh` CLI. It builds with `gem build` and isn't published yet.
- [ ] Use one build path per platform. An app with a native gem still goes through `platform/`, not `koh`.
- [x] Resolve gems from `Gemfile.lock`, for apps packaged by `koh`.
- [ ] Replace `koh.gems` everywhere. `platform/` and the test apps still read it, as they install each gem with its own
      build arguments. Gems from git or a path are refused, sources needing a password aren't handled, and `CHECKSUMS`
      aren't verified.
- [x] Add a config file, `koh.yml`: name, bin, Ruby, excluded gems, trim and compress.
- [ ] Add to it targets, prune rules and further size settings, which it refuses by name until then.
- [x] Merge the Linux and macOS `vfs.c` and `stub.c`. Windows wraps a different API, and keeps its own.
- [ ] Fail clearly when a gem has no static build, naming the gem and what to do.
- [x] Package from a prebuilt runtime without a compiler, with the check described under Decisions, on Linux.
      The packer ships in the `koh` binary with the Ruby it needs, released beside the runtimes.

**2. Complete the platform matrix** (medium)

- [ ] macOS x86-64 on a real Intel Mac and in CI. The VFS handles the `$INODE64` variants and the build
      has no arm64 assumptions, but it has only run under Rosetta.
- [ ] Windows x86-64, on a real runner. Only arm64 has been done, and pact_ffi's x86-64 archive may
      differ.
- [x] Ruby 3.4 on Linux and macOS.
- [x] Ruby 3.4 on Windows.
- [ ] A distro test matrix for the static Linux binaries, plus stated minimums for macOS and Windows.

**3. Native gem coverage** (large, and the biggest gap)

- [ ] Static builds, per platform, of the libraries behind traveling-ruby's roughly 45 gems. The hard
      ones are likely `pg` (libpq), `mysql2`, `charlock_holmes` (ICU, which is large) and `rugged`.
- [ ] A per-gem CI job that loads each extension and exercises it.
- [ ] Cache prebuilt static libraries, so packaging doesn't need a compiler for every gem.
- [ ] The shared-library extraction fallback, per the decision above.

**4. Releases and distribution** (medium)

- [ ] A revision scheme, and tags in traveling-ruby's form.
- [ ] Prebuilt runtimes per Ruby, platform and arch, with `manifest.json` and `SHA256SUMS`.
- [ ] Install script, GitHub Action and Docker usage.
- [ ] Pin and checksum everything the build fetches. pact_ffi is already checked, but Ruby's own
      tarball isn't.
- [ ] Automatic updates for Ruby versions, as in traveling-ruby's `versions/`.

**5. Signing and trust** (medium, needs accounts)

- [ ] macOS Developer ID signing and notarization. Without it, Gatekeeper refuses a released binary downloaded
      with a browser.
- [ ] Windows Authenticode, then test the PE section's survival and antivirus reactions.
- [ ] Use the OS certificate store where available, and report the CA bundle's date.
- [ ] A way to tell users which versions of OpenSSL, zlib and others a binary contains, and a plan
      for rebuilding on security fixes. Static linking means that every app must be rebuilt.

**6. Hardening** (medium)

- [ ] YJIT, with `rustc` in the Ruby image.
- [ ] Removing the fixed limits on Windows.
- [ ] Fuzz the VFS against real file behaviour on each platform.
- [x] Have the macOS build own its OpenSSL.
- [ ] Strip build paths from the macOS binaries.
- [ ] Opt-in, per-library shaking, with unseen checks required.
- [ ] Reduce the size of `client`, such as by dropping `rbs` and `erb`.

**7. Docs** (small)

- [ ] Using, tutorial, reducing size and building guides, plus an examples repo.
- [ ] A clear page on when to use Kohakutou and when to use traveling-ruby.

A likely first real test is shipping the pact tools. pact-standalone is the workload this spike was
built around, and it would show whether six separate binaries are acceptable or whether one
multi-command binary is needed to keep the total down.
