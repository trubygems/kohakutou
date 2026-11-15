# Plan for the three outstanding jobs, 2026-11-14

Follows `docs/REVIEW.md`. Branch `rosetta` @ e8f60d1, pushed, not yet run anywhere.

Order: **A (verify) → B (pg libs) → C (`koh link`)**. Each stage is one agent, one commit, and ends at a
green run. Do not start a stage until the one before is green. Ask the user before every commit, push and dispatch.

Rules for every agent:

- Remote is Gitea. Dispatch with `gt workflow run kohakutou.yml --ref rosetta [-f only=<platform>] -R you54f/kohakutou`,
  watch with `gt run watch`. Never `gh`, never `tea`.
- Branch pushes do not trigger CI; only a dispatch does. One dispatch per stage, not per commit.
- Don't re-run a platform that passed when nothing it builds from changed since.
- No restructuring beyond what the stage names.

## A0. Fix what run 596 found (before anything else)

Run 596 (pull_request, e8f60d1) already ran every platform: 5 of 10 jobs passed (Linux arm64 ×2, Linux amd64 3.4,
Windows arm64 ×2). So the POSIX and Windows VFS changes are verified on those. The five failures, in the order to
take them, cheapest first. Reproduce each locally before any dispatch.

1. **macos-arm64: `corrupt` exits 0, `badformat` gives the wrong message.** Caused by e8f60d1: `runtime/stub.c` now
   skips the archive CRC on Apple silicon. The premise ("the signature covers it") only holds for damage after
   signing; the test damages a file before the join, and it now reads as valid. Fix: restore the CRC as the
   default everywhere and make skipping it the opt-in (`KOH_VERIFY=0`), or check each file as it is inflated. Do
   not edit `koh.refuses` to make the test pass. Repro: `test/native.sh corrupt badformat`.
2. **macos-arm64: `pg` extconf fails.** `examples/pg/koh.setup` changed in e8f60d1. The reason is in `mkmf.log`,
   which CI doesn't print. Repro: `test/native.sh pg`, read `$KOH_WORK/test-logs/pg.log` and the `mkmf.log` it names.
3. **linux amd64, Ruby 4.0 only: `database_test.rb` fails and `unseen.sh` has 11 empty failures.** Ruby 3.4 passes on
   the same emulated runner, so suspect 4.0 under emulation rather than the VM. `database.log` isn't uploaded.
   Repro: `KOH_RUBY_SERIES=4.0 PLATFORM=linux/amd64 test/build.sh out && test/run.sh out`. Add `test-out/*.log` to
   the uploaded artifacts so the next failure is readable without a rerun.
4. **macos-x86_64: dies in 11 s** at `platform/macos/env.sh:26`, "needs full Xcode". The `macos-15-intel` label is
   served by an arm64 macOS VM that has only the command line tools. See stage X below; don't spend runs on it here.
5. **windows-x64, both Rubies:** `make install-nodoc` fails copying a bundled minitest test file that isn't in the
   tree, then exit 127. This is the unfinished `prism` work, not a regression from the review fixes. Leave it to
   that branch; consider `continue-on-error` on the x64 rows so they stop masking the rest.

Done when 1 to 3 pass locally. Then stage A.

## X. macOS x86-64 without a translated shell (separate from A to C)

About 20 dispatches on `rosetta` have failed on this job. `rosetta-sanity` run 522 passed in the same VM: arm64
clang with `-arch x86_64` builds, and Rosetta runs the result. So the VM can already cross-compile and test; what
fails is running the *toolchain* translated (`arch -x86_64 xcrun` needs an x86 `libxcrun`, which only full Xcode has).

Two ways out, pick one:

- **X1, infrastructure, an hour:** install full Xcode in the runner VM image. `env.sh` then proceeds as written.
  Keeps the fragile translated-shell build, but gets a result with no code change. Good as a first data point.
- **X2, the fix REVIEW.md recommends:** build from the native arm64 shell. `./configure --host=x86_64-apple-darwin
  --with-arch=x86_64 --with-baseruby=<the arm64 job's ruby>`, `CC="clang -arch x86_64"`, `SDKROOT` set explicitly.
  Deps (`build-deps.sh`) get the same `-arch`/`--host`. Gems: run the built x86 Ruby itself (Rosetta runs it) for
  `gem install`, with `CC`, `SDKROOT` and `DEVELOPER_DIR` pinned in the environment so mkmf never calls `xcrun`.
  Then delete the `arch -arm64`/xcrun-shim branches from `env.sh`. Emulation is used only to run tests.
  Prove each step on this Mac first (`KOH_ARCH=x86_64 platform/macos/build-ruby.sh`, then `test/native.sh hello cext`)
  and dispatch once at the end with `-f only=macos`.

## A. Verify (after A0)

**Done**: every row green on `rosetta` before the 2026-11-15 review.

e8f60d1 changed `runtime/vfs.c` (227 lines), `runtime/stub.c` and `platform/linux/build.sh`, so **Linux needs a run
too**, not only macOS and Windows. Steps 1 to 3 below are the A0 repro commands run in full; step 4 is one dispatch.

1. Unit tests on this Mac, seconds each: `ruby test/app_test.rb`, `database_test.rb`, `macho_test.rb`, `pe_test.rb`,
   `prune_test.rb`. Stop on a failure.
2. `bash platform/native-layers.sh ensure runtime`, then `test/native.sh vfs hello cext sqlite` (the apps that
   exercise the changed VFS and the link loop). If green, `test/native.sh` in full. Run in the background; it is long.
3. Linux locally, cheaper than a CI round: `test/build.sh out vfs hello cext sqlite && test/run.sh out`. The Linux
   build links with `--wrap`, so a wrapper added in vfs.c with a wrong signature only shows here.
4. One dispatch with no `only`, so all three platforms run once. Windows is the only place the Windows `vfs.c`
   (205 lines) and `env.sh` changes are exercised at all.
5. On failure: fix on `rosetta`, re-dispatch with `-f only=<the failed platform>` only.

Done when: one run is green on all three jobs. Update the dated note at the top of `docs/REVIEW.md`.

Also remove in this stage, as it is leftover debugging and build-neutral: the `koh cli sanity:` / `gem list:` lines
in `platform/windows/build.sh` `build_app`. Fold into stage B's commit to save a run.

## B. Windows pg libs out of build.sh

**Done 2026-11-15**, with the debug lines above: each OS reads `koh.libs.<os>`, else `koh.libs`; see `REVIEW.md`.

Today: `platform/windows/build.sh:83` adds a fixed pg list whenever `koh.libs` exists, ignoring its content.
Linux and macOS read the file. `examples/pg/koh.libs` holds `-lpgcommon_shlib -lpgport_shlib`, which is not what
Windows needs.

Chosen approach: **a per-platform file wins over the shared one**. Lookup order `koh.libs.<os>` then `koh.libs`,
`<os>` being `linux`, `macos`, `windows`. It matches the existing one-file-per-concern `koh.*` convention and is
data only.

1. Add `examples/pg/koh.libs.windows` with exactly today's list, minus the group flags:
   `-lpq -lpgport -lpgcommon -lpgcommon_shlib -lpgport_shlib -lintl -lwldap32 -lsecur32 -lcrypt32`
2. `platform/windows/build.sh`: replace line 83 with reading the file (strip `\r`, skip `#` lines), and wrap the
   whole of `$GEMLIBS` in `-Wl,--start-group … -Wl,--end-group` at the link line, as Linux already does. That keeps
   the link command equivalent to today's for pg and makes ordering a non-issue for every other app.
3. Linux and macOS `build.sh`: same lookup (`koh.libs.linux` / `koh.libs.macos`, else `koh.libs`). No behaviour
   change, as neither file exists.
4. `test/windows.sh:43` skips any non-pg app that has `koh.libs`. Change the test to: skip only if the app has a
   `koh.service`, or has `koh.libs` and no `koh.libs.windows`.
5. `lib/kohakutou/prebuilt.rb`: check whether `koh.libs` is a blocker there; if so `koh.libs.*` must be one too.
   Add the case to `test/app_test.rb`.
6. Document the lookup in `README.md` / `examples/README.md` where `koh.libs` is described.
7. Dispatch `-f only=windows`. Compare the `gem libs:` log line for pg with the previous green run: same tokens.
   Linux and macOS need no run for this stage if step 3 is a pure fallback; `test/native.sh pg cext` locally covers
   macOS.

Rejected: deriving the list from `pkg-config --static --libs libpq`. It would remove the file, but macOS builds
deliberately run with `PKG_CONFIG_LIBDIR=/nonexistent`, and the MSYS2 `.pc` names libraries the static link doesn't
use. Rejected: `[windows]` sections inside `koh.libs`, since every reader (three shells) would need a parser.

## C. `koh link`, incrementally

Don't port the whole link. The triplicated part is **discovery**, not linking; the compiler and linker command
lines differ for good reasons and should stay in each `build.sh`. So Ruby takes over only what is duplicated, and
is proven against the shell on every platform before the shell is deleted. That removes the reason it was deferred.

### C1. `koh exts` (new command, `lib/kohakutou/exts.rb`), unused by builds

**Done 2026-11-15.** Differences from below: `NM`, `AR` and `MAKE` may carry arguments (the tests run their stubs
through `sh`, as Windows' Ruby ignores `#!`); `ruby extconf.rb` fails loudly everywhere, not only on Windows; an empty
`TARGET` says "no native code" on every OS. `ALLA` is in Ruby's byte order where the shell used `sort`'s locale
order, which C2 will show if it matters. Run with `--no-build` for C2.

`koh exts --gems GEM_HOME --app DIR --work W --ruby-build RB --os linux|macos|windows [--min]`

Does what the loop does today, per gem in `Closure.of`:

- find `ext/**/extconf.rb`, excluding `/ext/.*/(ports|tmp)/`; run `ruby extconf.rb` if no Makefile, failing loudly
- read `TARGET`, `target_prefix`, `OBJS`, `LIBS` from the Makefile
- empty `TARGET` → skip with a message (today Windows only; harmless everywhere)
- `sqlite3_native` without `-lsqlite3` in `LIBS` → error, same message
- `prism` → write gem name to `W/<name>.skip`, continue
- `drop_stdlib_ext`: remove the `init(Init_x, "feature")` line from `W/extinit.c` and the archive defining it
  from the stdlib archive list
- `make`, then archive `OBJS` into `W/gem_<prefix_target>.a` (always delete the old archive first; Linux doesn't
  today, which is a latent stale-object bug)
- collect `LIBS` tokens (`*.a`, `-l*`), de-duplicated, in first-seen order
- read `koh.libs.<os>` / `koh.libs`

Platform differences, all of which become a small per-OS table rather than code paths:

| | linux | macos | windows |
|---|---|---|---|
| nm | `nm --defined-only` | `nm -g` | `llvm-nm -g` |
| symbol prefix | none | `_` | none |
| ar | `ar` | `ar` | `llvm-ar` |
| make args | `-j8` | `-j8` | `-jN ARCH_FLAG="$STATIC_DEFS"` |
| LIBS tokens dropped | none | `-llzma` | `-l$(…`, `-llib*` |
| `-lX` → `$KOH_LIBDIR/libX.a` if present | no | yes | no |
| `KOH_MIN` ext and transcoder trimming | yes | no | no |

Take tool names from the environment (`NM`, `AR`, `MAKE`) with those defaults, so Ruby holds no toolchain paths.

Outputs, all files in `W`, so the shell stays the consumer:

- `extinit.c` (edited), `static_exts.h`, `<name>.skip`
- `<name>.exts.rsp`: one line each for `ALLA`, `EXTA`, `GEMLIBS`, in a `KEY=value` form the shell can `.` source
- stdout: the same `static ext:`, `gem replaces stdlib:`, `stdlib keeps:`, `gem libs:` lines as today

Still assumes mkmf and `Init_$TARGET`. That limit is noted in REVIEW.md and is out of scope here; keep the
Makefile reading behind one method so a later change touches one place.

Tests, `test/exts_test.rb`, runnable on the Mac with no toolchain: fixture Makefiles (plain, with prefix, empty
TARGET, vendored sqlite, prism, CRLF line endings, `LIBS` with `-l$(…)`), a fixture `extinit.c`, and stubbed
`nm`/`ar`/`make` scripts on `PATH`. Assert the three outputs per OS. Add to the Windows job's unit test step and to
`test/native.sh` beside `prune_test.rb`.

### C2. Shadow run

**In place 2026-11-15**: `platform/shadow-exts.sh`, sourced by each `build.sh`. Waiting on its first dispatch.

In each `build.sh`, after the existing loop and before the link, run `koh exts` into `W/shadow/` and `diff` its
`extinit.c`, `static_exts.h`, `.skip` and the three variables against the shell's. A difference prints both and
**fails the build**. Skip the `make` in shadow mode (`--no-build`), since the objects already exist.

One dispatch, all platforms. Fix `exts.rb` until all three are green. This is the proof the earlier attempt lacked.

### C3. Switch over

Replace each shell loop and `drop_stdlib_ext` with the `koh exts` call plus `. W/<name>.exts.rsp`. Delete the
shadow diff. About 35 lines go from each `build.sh`. One dispatch, all platforms, and compare binary sizes with
`platform/sizes.sh` output from the C2 run: they should match to within signing noise.

### C4. Optional, only if wanted later

`dltable` symbol isolation (`ld -r` + `objcopy` on Linux, `-force_load` on macOS, `--redefine-syms` on Windows)
and the final link are three different mechanisms, not duplication. Leave them in shell.

## What this plan deliberately leaves alone

- `platform/linux/build.sh` `KOH_MIN` moves into `koh exts` only for the ext list; the transcoder `sed` stays.
- The REVIEW.md spikes (flat archive, zstd, ISeqs). None is blocked by, or blocks, the above.
