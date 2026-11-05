# Kohakutou spike report

Status on 5 November 2026, at commit `614a350`. The spike works: real Ruby apps run as one static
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

Kohakutou compiles Ruby statically, packs stdlib, gems and app into a SQLite database inside the
executable, and boots from it. The database idea comes from crate. What's new is how the code gets
loaded: there's no custom loader. The binary intercepts file calls, so `/__crate__/...` looks like a
read-only filesystem to Ruby, C extensions and OpenSSL alike.

The crate `reboot` branch wasn't worth continuing. Its 61 MB binary failed to start (exit 6, from a
relative `lib.db` path and no `ruby_options`), and its loader broke `require_relative`. Kohakutou is
a new project of about 2,200 lines that keeps the idea and none of the code.

| Path | Purpose |
|---|---|
| `spike/` | Linux build, plus the shared packer, boot script and dlopen table generator |
| `macos/` | Native macOS build, with its own VFS and stub |
| `windows/` | Native Windows arm64 build, with its own VFS, stub and MSVC shim |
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
| **Ruby** | Static musl, Alpine 3.22 | Static libruby, Homebrew libs | Static, MSYS2 CLANGARM64 |
| **Where the database lives** | Appended to the ELF, read through `/proc/self/exe` | `__KOH,__db` Mach-O section | `.kohdb` PE section |
| **How calls are intercepted** | `--wrap` on libc | Defines the libc symbols, uses `dlsym(RTLD_NEXT)` | lld `--wrap=__imp_X` on kernel32 imports |
| **An opened file becomes** | `memfd` | Unlinked temp file | `FILE_FLAG_DELETE_ON_CLOSE` temp file |
| **Keeping libraries apart** | `ld -r`, `objcopy --keep-global-symbols` | `ld -r -exported_symbols_list` | 132 clashing symbols renamed on Ruby's side |
| **`fork`** | Stress tested | Not stress tested | Not available |

Why each platform is different:

- **macOS** can't take appended data, because that breaks the arm64 signature. A section can be
  signed. It also needs `getattrlist` and `fgetattrlist` wrapped, which Linux has no equivalent of.
- **Windows** has no `--wrap` route through libc, since the UCRT calls kernel32 directly, so it wraps
  the imports. The drive letter is stripped so `C:/__crate__` resolves. A PE section was chosen so
  Authenticode can work, though signing is untested. `windows/msvcshim.c` supplies the MSVC helpers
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
  `spike/dltable.rb` generates the table and `spike/cdl.c` answers `dlopen` and `dlsym` from it, so the
  gem needs no changes. On Windows the same applies to `LoadLibraryExA` and `GetProcAddress`.
- **A CA bundle is packed** unless `KOH_CA=0`, and `SSL_CERT_FILE` points to it unless already set.

| Setting | Default | Effect |
|---|---|---|
| `KOH_TRIM` | 1 | Leave out docs, source maps and other files gems don't run |
| `KOH_Z` | 1 | Compress each packed file |
| `KOH_MIN` | 0 | Drop CJK, EBCDIC, emoji and UTF8-MAC transcoders and rarely used stdlib exts |
| `KOH_UPX` | 0 | Compress the runtime with UPX |
| `KOH_CA` | 1 | Pack the build machine's CA bundle |
| `KOH_LIBDIR` | `/gems/static-libs` | Where static libraries are found, on Linux |
| `KOH_WORK` | `~/.cache/kohakutou/macos`, `~/koh` on Windows | Build directory on macOS and Windows |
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

**Packing could become a separate step.** With a prebuilt runtime and a database, a pure-Ruby app could
be packaged with no compiler on the user's machine. That's untested, and it needs a runtime that
holds every extension the app wants, which conflicts with per-app linking above.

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
- **Gitea shows nothing from a killed or hung step.** `windows/build-ruby.sh` names the current step,
  prints the newest log on failure and writes a heartbeat every minute.
- **Files go through `docker cp`**, since the job may run in a container whose paths the daemon can't see.
- **macpine's `win11` and `tr-test` share SSH port 2355**, so an exec can land on the wrong VM. Run
  `macpine list` first.

One failure was never explained: `configure` hung only on the old `windows11-arm64-qemu-macpine`
runner and the `tr-test` VM (attempts 259 and 263–267), and never on `win11` clones.

## Known problems

**In all builds**

- `RbConfig.ruby` is stale, and a binary that spawns itself reruns the app rather than acting as Ruby.
- `GEM_PATH` leaks into child processes.
- `Etc.getlogin` raises where there's no passwd.
- No YJIT, as the Ruby image has no `rustc`.
- Thor shows `main.rb` as the program name.
- `client` carries `rbs` and `erb` that it probably doesn't need.
- `fiddle` is excluded from Ruby's build on every platform, so gems that need it won't load.
- Reading a directory with `File.read` doesn't fail with `EISDIR` as it would on a real filesystem.
- Directory calls like `mkdir` pass through to the OS. Under `/__crate__` they fail with `EROFS` on
  Linux and macOS and a denied error on Windows, rather than through a deliberate rule in the VFS.

**In the VFS**

- There are fixed limits: `MAXFD` is 4096 for tracking directory fds, and 256 open directories.
- The directory registry has an unlocked race.
- A file is copied whole into memory or a temp file on open, which is why a virtual open costs ten
  times a real one on macOS.

**On macOS**

- Only ad-hoc signed, with no notarization.
- The build paths aren't stripped, and the Homebrew OpenSSL path is compiled in.
- The broker links the system's libiconv and liblzma, so it isn't fully static.
- The build scripts hard-code `/opt/homebrew`, so they assume arm64.

**On Windows**

- Rust panics and Lua's `longjmp` haven't been exercised.
- `/GS` security cookies aren't checked in the MSVC shim.
- Not tested against antivirus, which may flag binaries of this shape.
- Authenticode signing is untested.

**Untested**

- `mysql2`. `pg` works on Linux with Alpine's static libpq, tested with password authentication and no
  TLS, but hasn't been built on macOS or Windows.
- Any gem whose library exists only as a shared build. These need a static build, or an
  extract-at-runtime fallback that doesn't exist yet.
- Load: all timings and memory figures come from single runs, not from a load test.

## Compared with traveling-ruby

Where Kohakutou stands against [traveling-ruby](https://github.com/trubygems/traveling-ruby) 4.0.9-2,
which is the level to reach.

| | traveling-ruby | Kohakutou today |
|---|---|---|
| **Ruby versions** | 3.3.13, 3.4.12, 4.0.9 | 4.0.9 |
| **Linux glibc x86-64** | Yes (glibc 2.17+) | Not needed, as static musl runs without glibc; tested in containers only |
| **Linux glibc arm64** | Yes (glibc 2.17+) | Same |
| **Linux musl x86-64** | Yes (musl 1.2.2+, Alpine 3.15+) | Emulated in CI only |
| **Linux musl arm64** | Yes | Yes |
| **macOS arm64** | Yes (12.2+) | Yes, built for 13.0+, run on one OS version |
| **macOS x86-64** | Yes | Not built |
| **Windows x86-64** | Yes (10+) | Not built |
| **Windows arm64** | Yes (11, Ruby 3.4+) | Yes, on one OS version |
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

### Now, to finish the spike

Small jobs that make the existing results more trustworthy.

- [ ] Run `experiments/unseen.sh` in CI. It's Docker-based, so Linux only until it's ported.
- [ ] Add native x86-64 Linux, as it has only run under emulation.
- [x] Try `pg` with static libpq. It works on Linux, see [`examples/pg`](../examples/pg).
- [ ] Make `mkdir`, `rmdir`, `unlink` and `rename` return `EROFS` from the VFS deliberately, and reading a
      directory return `EISDIR`.
- [ ] Run `test/` on macOS and Windows. `run.sh` is Docker-based, and macOS has only been compared by hand.
- [ ] Lock the directory registry and decide what happens at the fixed VFS limits.
- [ ] Fix `RbConfig.ruby`, the `GEM_PATH` leak and the Thor program name.
- [ ] Adopt LTO and custom OpenSSL behind a setting, on Linux first, with `experiments/tls.rb` as a
      check.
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
  a newer json than Ruby's.

In jitea, which this spike didn't change:

- [ ] Detach the Windows runner from `sh`, for example with WMI as in
      `scripts/update-windows-runner.ps1`, so `setup-msys2`'s `update: true` can't kill it.
- [ ] Write the CA variables as Windows paths with `cygpath -m`.
- [ ] Remove the stale `windows11-arm64-qemu-macpine` runner.

### Productionizing, to traveling-ruby's level

In rough order, as each stage depends on the ones before it. A stage's size is a guess at relative
effort, not an estimate.

**1. Make it a tool** (medium)

- [ ] Turn the scripts into the `kohakutou` gem and CLI, using one build path per platform.
- [ ] Resolve gems from `Gemfile.lock`, replacing `koh.gems`.
- [ ] Add a config file like `truby.yml`: name, bin, targets, Ruby, excluded gems, prune rules and
      size settings.
- [ ] Merge what the three `cvfs.c` and `stub.c` copies have in common.
- [ ] Fail clearly when a gem has no static build, naming the gem and what to do.
- [ ] Package from a prebuilt runtime without a compiler, with the check described under Decisions. The
      packer also needs Ruby to run, so it has to ship in the tool.

**2. Complete the platform matrix** (medium)

- [ ] macOS x86-64, which needs the `$INODE64` symbol variants in the VFS and a Homebrew path other
      than `/opt/homebrew`.
- [ ] Windows x86-64, on a real runner. Only arm64 has been done, and pact_ffi's x86-64 archive may
      differ.
- [ ] Ruby 3.3 and 3.4. Start with a build, since the patches in `windows/build-ruby.sh` are specific
      to 4.0.9.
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

- [ ] macOS Developer ID signing and notarization.
- [ ] Windows Authenticode, then test the PE section's survival and antivirus reactions.
- [ ] Use the OS certificate store where available, and report the CA bundle's date.
- [ ] A way to tell users which versions of OpenSSL, zlib and others a binary contains, and a plan
      for rebuilding on security fixes. Static linking means that every app must be rebuilt.

**6. Hardening** (medium)

- [ ] YJIT, with `rustc` in the Ruby image.
- [ ] Streaming or `mmap` instead of copying each file on open, and removing the fixed limits.
- [ ] Fuzz the VFS against real file behaviour on each platform.
- [ ] Have the macOS build own its OpenSSL and strip build paths.
- [ ] Opt-in, per-library shaking, with unseen checks required.
- [ ] Reduce the size of `client`, such as by dropping `rbs` and `erb`.

**7. Docs** (small)

- [ ] Using, tutorial, reducing size and building guides, plus an examples repo.
- [ ] A clear page on when to use Kohakutou and when to use traveling-ruby.

A likely first real test is shipping the pact tools. pact-standalone is the workload this spike was
built around, and it would show whether six separate binaries are acceptable or whether one
multi-command binary is needed to keep the total down.
