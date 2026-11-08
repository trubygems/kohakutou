# Gem/platform matrix: Windows x86-64 and macOS x86-64 support

Tracking inventory for adding prebuilt/runtime support for `windows-amd64`/`windows-x86_64` and `macos-amd64`/`macos-x86_64`. Current CI and release paths cover Linux `amd64`/`arm64`, macOS `arm64`, and Windows `arm64` only.

## Naming and arch mapping

| OS | Current matrix name | uname/runner arch | Proposed x86-64 name | Manifest arch |
|---|---|---|---|---|
| macOS | `macos-arm64` | `arm64` | `macos-amd64` (files) / `macos-x86_64` (native layer key) | `amd64` |
| Windows | `windows-arm64` | `arm64`/`aarch64` | `windows-amd64` (files) / `windows-x86_64` or `windows-amd64` (native layer key) | `amd64` |
| Linux | `linux/amd64` | `x86_64` | already supported | `amd64` |

`platform/macos/release-runtime.sh` currently maps `x86_64 -> amd64`, while `platform/native-layers.sh` uses `PLATFORM=macos-$(uname -m)`, producing `macos-x86_64`. The native layer key and release filename conventions should be reconciled before adding x86-64 runners.

## Runner inventory

- Linux: `ubuntu-latest` for AMD64; arm64 needs an ARM runner (`ubuntu-24.04-arm` or equivalent).
- macOS arm64: `macos-latest` (arm64).
- macOS x86-64: requires an Intel runner, e.g. `macos-13`, because `macos-latest` is arm64. Rosetta is not suitable for release signing/build verification.
- Windows arm64: `windows-11-arm`.
- Windows x86-64: requires an x64 runner, e.g. `windows-latest`/`windows-2022`, with MSYS2 `CLANG64`.

## Environment paths and native toolkits

macOS:
- `platform/macos/env.sh` already handles x86_64 (`MACOSX_DEPLOYMENT_TARGET` defaults to 13.0; `M=.../macos-$(uname -m)-...`).
- Deployment target for x86-64 remains 13.0 until older-runner validation.
- Install scripts already use `uname -m` for pact-ffi fetches; verify `x86_64-darwin` artifacts exist for all gem series.

Windows:
- `platform/native-layers.sh` hardcodes `OS=windows; PLATFORM=windows-arm64` and MSYS2 `CLANGARM64`.
- Build scripts hardcode `/clangarm64`, `mingw-w64-clang-aarch64-*` packages, and `/clangarm64/bin`.
- `platform/windows/build-ruby.sh` uses `aarch64-ucrt-ruby...`, `llvm-dlltool -m arm64`, and `N=aarch64-ucrt-ruby...`.
- `platform/windows/msvcshim.c` is documented/compiled for arm64.
- For x64, equivalents needed: MSYS2 `CLANG64`, `mingw-w64-clang-x86_64-*`, `/clang64`, `x86_64-ucrt-ruby...`, `llvm-dlltool -m i386:x86-64`.
- `KOH_WORK` and MSYS2 `location` must remain pinned because gems' Makefiles capture include paths.

## Workflow matrix and job inventory

`.github/workflows/kohakutou.yml`:
- `macos` job only covers arm64. Add an x86-64 job or matrix dimension and update artifact names.
- `windows` job only covers arm64. Add an x64 CLANG64 job or matrix dimension and update artifact/log names.
- `inputs.only` currently accepts `linux`, `macos`, `windows`; add arch-specific filters only if matrix dimensions are introduced.
- `platform/windows/*.sh` invocation and `cygpath` conversions are architecture-agnostic, but underlying scripts are not.

`.github/workflows/release-runtime.yml`:
- `macos` job only runs on `macos-latest` (arm64). Add Intel-runner job.
- `windows` job only runs on `windows-11-arm`. Add x64-runner job and artifact upload.
- Collect step merges `macos.entries`/`windows.entries`; ensure x64 entries use the same schema.
- Release body says runtimes for Linux and macOS only; update to include Windows once shipped.

## Native-layer and release-runtime arch logic

Files requiring architecture-aware changes:
- `platform/native-layers.sh` (`PLATFORM`, pacman filter, layer key)
- `platform/windows/build-ruby.sh`
- `platform/windows/build.sh`
- `platform/windows/build-runtime.sh`
- `platform/windows/install-gems.sh`
- `platform/windows/release-runtime.sh` (`arch=arm64`)
- `platform/macos/release-runtime.sh` (x86_64 -> amd64 mapping)
- `platform/linux/release-runtime.sh` (`ARCHES` only Linux)
- `platform/linux/copy-in.sh` (platform default)

Likely reusable without change:
- `lib/kohakutou/macho.rb` (already distinguishes arm64/x86_64 for `SIGN_PAGE`)
- `lib/kohakutou/pe.rb` (PE32+ architecture-neutral)
- `runtime/vfs.c` / `runtime/stub.c` (architecture tied to libc/PE behavior, but already per-platform)

## Known blockers

1. No x64 Windows build scripts exist; CLANG64 toolchain and gem installation paths are not validated.
2. No Intel macOS release runner is configured; `macos-latest` is arm64.
3. Layer registry keys must be regenerated and published from `main`; local manual builds cannot release runtimes.
4. `platform/windows/msvcshim.c` and Ruby DLL tooling are arm64-specific.
5. Gem installation paths and static libraries (ffi, nokogiri, pg, pact-ffi) must provide x86-64 Windows/macOS artifacts and build successfully under the new toolchains.
6. Arch naming inconsistency between native layer keys (`macos-x86_64`) and release filenames/manifest (`macos-amd64`) can cause lookup mismatches.
7. Testing requires real Intel macOS/Windows x64 runners; arm64-only environments cannot validate the final binaries.

## Minimal safe changes made in this branch

- Added this inventory document.
- Created and checked out `gem-platform-matrix`.
