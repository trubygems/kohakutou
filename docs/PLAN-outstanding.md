# Outstanding work, 2026-11-15

`rosetta` merged to `main` with every row green: Linux and macOS in run 652, Windows in run 661. Stages A0, X, A, B,
C1 and C2 of the earlier plan are done; their detail is in this file's history and in `docs/REVIEW.md`.

Rules for every change:

- Remote is Gitea. Dispatch with `gt workflow run kohakutou.yml --ref <branch> [-f only=<platform>] -R you54f/kohakutou`.
  Never `gh`, never `tea`.
- Cancel the automatic `pull_request` run after a push while debugging; dispatch only the rows that failed.
- Don't re-run a platform that passed when nothing it builds from changed since.

## Next

1. **C3, below.** C2's shadow check fails the build on any difference, and it has passed on every platform, so
   `koh exts` matches the shell loops.
2. **The Windows x64 release**, untried: the first `rel-*` tag after `main` publishes an x64 layer will show it.
3. **`experiments/unseen.sh`**: its 11 `curl` checks of the broker fail on CI and don't fail the job. Most likely
   the runner can't reach the container's published port; it predates this work.
4. Spikes, in `docs/REVIEW.md`'s order. Spike 4's extraction cache for `dlopen`, `exec` and `mmap` would also cover
   Windows' copy on open, which `KOH_CACHE` already helps.

Known and left: glibc's internal `execvp` bypasses `--wrap`.

## C. `koh exts`

C1 (`lib/kohakutou/exts.rb`, tested by `test/exts_test.rb`) and C2 (`platform/shadow-exts.sh`) are in place.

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
