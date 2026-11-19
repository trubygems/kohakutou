# Outstanding work, 2026-11-18

`rosetta` merged to `main` with every row green: Linux and macOS in run 652, Windows in run 661. Stages A0, X, A, B,
C1 and C2 of the earlier plan are done; their detail is in this file's history and in `docs/REVIEW.md`.

Since then, on `main`: Linux and macOS serve a packed file's reads from memory, with no temp file, and Windows reopens
the last 16 files it extracted rather than writing them again (`docs/VFS.md`). Green on every row: macOS and Windows in
run 690, Linux in run 696. `cli` starts in 20.2 ms instead of 31.0 on an arm64 Mac, and `hello` in 6.6 instead of 7.5.

Rules for every change:

- Remote is Gitea. Dispatch with `gt workflow run kohakutou.yml --ref <branch> [-f only=<platform>] -R you54f/kohakutou`.
  Never `gh`, never `tea`.
- Cancel the automatic `pull_request` run after a push while debugging; dispatch only the rows that failed.
- Don't re-run a platform that passed when nothing it builds from changed since.
- Each area of work goes on its own branch, merged to `main` once every row it touches is green.

## Next

On `improvements`: Windows reads from memory, C3, `unseen.sh` on CI and parallel zstd packing (`docs/REVIEW.md`,
"Resolved, 2026-11-18"), waiting on one full run.

1. **The Windows x64 release**, untried: the first `rel-*` tag after `main` publishes an x64 layer will show it.
2. Spikes, in `docs/REVIEW.md`'s order. Spike 4's extraction cache now matters only for what still needs a real
   file: Windows `_wfopen` and mappings, and on Linux and macOS a descriptor the kernel has to read, and `fopen`.

Known and left: glibc's internal `execvp` bypasses `--wrap`.

## C. `koh exts`

C1 (`lib/kohakutou/exts.rb`, tested by `test/exts_test.rb`), C2's shadow check and C3, switching every
`build.sh` over to `koh exts` and its `.exts.rsp`, are done.

### C4. Optional, only if wanted later

`dltable` symbol isolation (`ld -r` + `objcopy` on Linux, `-force_load` on macOS, `--redefine-syms` on Windows)
and the final link are three different mechanisms, not duplication. Leave them in shell.

## What this plan deliberately leaves alone

- `platform/linux/build.sh` `KOH_MIN` moves into `koh exts` only for the ext list; the transcoder `sed` stays.
- The REVIEW.md ISeq spike. It isn't blocked by, and doesn't block, the above. The flat archive and zstd spikes
  are done.
