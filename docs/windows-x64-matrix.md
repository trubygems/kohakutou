# Windows x64 matrix notes

## Goal

Add Windows x86-64 as a parallel target and make CI selectable as either:

- `windows`: arm64 plus x64 where available
- `windows-x64`: x64 only
- `windows-arm64`: arm64 only

## Minimum changes

- Add a Windows x64 job distinct from the existing `windows` job.
- Swap arm64-only MSYS2 packages and Ruby build paths for an x64 toolchain.
- Use separate work dirs (`C:/koh-x64-<series>` or existing convention) so layer keys and Makefiles do not collide with arm64.
- Keep layer names (`windows-x64`, `windows-arm64`) and release filenames (`windows-amd64`, `windows-arm64`) explicitly mapped.
- Do not change the arm64 build path unless required by a common correction.

## Blockers

- No x64 MSYS2/clang toolchain baseline yet.
- pact-ffi's x64 archive differences need testing before any published target is advertised.
- Release artifact names need migration without breaking arm64 consumers.
- Native runtime and unseen checks must run on the new arch before release.

## Initial scope

Documentation plus workflow selection plumbing only.
