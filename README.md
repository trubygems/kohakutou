# Kohakutou

Ship a Ruby app as one fully static binary. A spike for now, not yet a gem. See the
[spike report](docs/SPIKE.md) for results, sizes, known problems and what's left to do.

The idea comes from crate: compile Ruby statically, pack the code into a SQLite
database, and boot from it. Kohakutou differs in how the code is loaded. There is
no custom loader. The binary wraps libc's file calls so that `/__crate__/...` is a
read-only filesystem backed by the database, so Ruby, C extensions and OpenSSL all
see ordinary files.

- `spike/stub.c`: boots Ruby from the database appended to the executable
- `spike/cvfs.c`: the libc wrappers (`-Wl,--wrap=`) and the path index
- `spike/build.sh`: compiles native gems statically and links the binary
- `spike/pack.rb`: packs stdlib, gems and app into the database
- `docker/`: the static musl Ruby image and the `FROM scratch` runtime image
- `macos/`: the same spike as a native macOS build, which has no `--wrap` and embeds
  the database in a signed Mach-O section. See its build script for what differs.
- `windows/`: the same spike as a native arm64 Windows build, which wraps kernel32 imports
  rather than libc and embeds the database in a PE section.

A gem that loads a shared library with FFI works too, if the library has a static build. An
app lists it in `koh.static`, as its name and the prefix of its symbols, and the library links
in. `dlopen` and `dlsym` then answer from a generated table, so the gem is unchanged. See
`spike/cdl.c` and `examples/pact_broker/pactffi`, which runs a whole contract test in a
`FROM scratch` image through pact-ffi.

[`examples/`](examples/README.md) has an app for each kind of dependency, from no gems to Rails and
Postgres, and [`test/`](test/README.md) runs them. [`compare/`](compare/README.md) packages the same apps
with other Ruby packagers.

The CA bundle of the build machine is packed, and `SSL_CERT_FILE` points at it unless already
set, so HTTPS works anywhere. `KOH_CA=0` leaves it out. The bundle dates from the build, and a
process the binary spawns inherits a path only Kohakutou binaries can read.
