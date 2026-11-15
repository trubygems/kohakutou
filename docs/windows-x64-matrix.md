# Windows x64

Windows x86-64 builds natively in MSYS2's CLANG64, alongside arm64 in CLANGARM64. See `platform/windows/env.sh`.

## CI

- `kohakutou.yml`'s Windows job runs both arches; its `arch` input (`arm64` or `x64`) picks one.
- On Gitea, x64 runs on the `windows-11-arm` runner with the whole CLANG64 toolchain under Prism. Where there is an
  x64 runner (GitHub), it runs there.
- Each arch has its own MSYS2 (`C:\koh-msys`, `C:\koh-msys-x64`) and work dirs (`C:/koh-<series>`,
  `C:/koh-x64-<series>`), so a runner can build both at once and their layer keys and Makefiles don't collide.

## Release

- `release-runtime.yml` collects both arches, as `koh-runtime-<ruby>-windows-arm64.exe` and `-windows-x64.exe`, with
  the same MSYS2 setup as `kohakutou.yml`, since the layer key includes the location and the installed packages.
- Not yet run end to end: the first `rel-*` tag after main publishes an x64 layer will show it.

## Pinning

`platform/windows/msys2-x64.lock` (and `msys2-arm64.lock`) pin MSYS2's packages to a green run's. Each CI run records
its packages as `msys2-packages.log` in its logs artifact; to move the toolchain, commit a green run's as the lock.
