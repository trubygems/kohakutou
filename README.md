# Kohakutou

Ship a Ruby app as one fully static binary. See the [spike report](docs/SPIKE.md) for results, sizes, known problems
and what's left to do.

The idea comes from [crate](https://github.com/copiousfreetime/crate): compile Ruby statically, pack the code into a SQLite
database, and boot from it. Kohakutou packs it into a flat archive instead, each file compressed with zstd and a
dictionary trained on them all, and differs in how the code is loaded. There is
no custom loader. The binary wraps libc's file calls so that `/__koh__/...` is a
read-only filesystem backed by the archive, so Ruby, C extensions and OpenSSL all
see ordinary files.

- `exe/koh`, `lib/kohakutou/`: packs stdlib, gems and app into the database, and joins it to a runtime. Packed onto a
  prebuilt runtime by `platform/build-tool.sh`, that's the `koh` binary, which packages a pure-Ruby app on Linux and
  macOS with no Ruby or compiler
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

## Packaging an app

The `koh` binary from a release needs nothing else. Run it from the app's directory:

```sh
koh install    # installs the gems into .koh/gems
koh build      # writes a binary named after the app
```

`koh fits` says whether an app can use a prebuilt runtime. One that can't, because a gem has a native extension or it
has a `koh.static`, is refused with the reason, and needs linking through `platform/`.

The gems come from `Gemfile.lock`, at the versions it pins and from the sources it names. A lock has no groups, so
everything it holds is packed unless `exclude` says otherwise. Gems from git or a path, and sources needing a
password, aren't handled, and the lock's `CHECKSUMS` aren't verified. An app without a lock can list gems in `koh.gems`
instead, and one with neither has none.

An optional `koh.yml` says how to package it:

```yaml
name: hello         # what build calls the binary, instead of the directory's name
bin: exe/hello      # the file to run, instead of main.rb
ruby: "~> 4.0"      # the Rubies it runs on, refused otherwise
exclude: [rspec]    # gems to leave out, with whatever only they needed
without: [development, test]  # Gemfile groups to leave out, the default
trim: true          # as --trim, on by default in build
compress: true      # as --compress, on by default in build
```

Any other key is refused, rather than silently ignored. Flags win over the file. See
[`examples/bundled`](examples/bundled).

It's also a gem, for `koh pack` and `koh join` from a Ruby of your own. `koh build` runs only from the binary, as it
uses that binary's runtime. `pack` takes the stdlib of the Ruby running it, so that Ruby has to be the runtime's
series: `join` refuses another, and warns about another patch level. Each `rel-*` tag publishes the gem to Gitea:

```sh
gem install kohakutou --source https://git/api/packages/you54f/rubygems
```

To build it:

```sh
gem build kohakutou.gemspec
```

## TLS

The CA bundle of the build machine is packed, and `SSL_CERT_FILE` points at it unless already
set, so HTTPS works anywhere. `KOH_CA=0` leaves it out. The bundle dates from the build, and a
process the binary spawns inherits a path only Kohakutou binaries can read.
