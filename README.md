# Kohakutou

Ship a Ruby app as one fully static binary. A spike for now, not yet a gem. See the
[spike report](docs/SPIKE.md) for results, sizes, known problems and what's left to do.

The idea comes from [crate](https://github.com/copiousfreetime/crate): compile Ruby statically, pack the code into a SQLite
database, and boot from it. Kohakutou differs in how the code is loaded. There is
no custom loader. The binary wraps libc's file calls so that `/__koh__/...` is a
read-only filesystem backed by the database, so Ruby, C extensions and OpenSSL all
see ordinary files.

- `bin/koh-pack`, `lib/kohakutou/`: packs stdlib, gems and app into the database, and joins it to a runtime
- `tool/`: the `koh` binary, which is all of that packed onto a prebuilt runtime, so a pure-Ruby app can be packaged
  on Linux and macOS with no Ruby or compiler
- `runtime/`: what goes in every binary. `stub.c` boots Ruby from the database, `vfs.c` holds the libc
  wrappers and the path index, and `cdl.c` answers `dlopen`
- `platform/linux/`: compiles native gems statically and links the binary, with `-Wl,--wrap=`
- `platform/macos/`: a native build, which has no `--wrap` and embeds the database in a signed Mach-O
  section. See its build script for what differs.
- `platform/windows/`: a native arm64 build, which wraps kernel32 imports rather than libc and embeds
  the database in a PE section, so it has its own `vfs.c` and `stub.c`
- `docker/`: the static musl Ruby image and the `FROM scratch` runtime image

A gem that loads a shared library with FFI works too, if the library has a static build. An
app lists it in `koh.static`, as its name and the prefix of its symbols, and the library links
in. `dlopen` and `dlsym` then answer from a generated table, so the gem is unchanged. See
`runtime/cdl.c` and `examples/pact_broker/pactffi`, which runs a whole contract test in a
`FROM scratch` image through pact-ffi.

[`examples/`](examples/README.md) has an app for each kind of dependency, from no gems to Rails and
Postgres, and [`test/`](test/README.md) runs them. [`compare/`](compare/README.md) packages the same apps
with other Ruby packagers.

The CA bundle of the build machine is packed, and `SSL_CERT_FILE` points at it unless already
set, so HTTPS works anywhere. `KOH_CA=0` leaves it out. The bundle dates from the build, and a
process the binary spawns inherits a path only Kohakutou binaries can read.
