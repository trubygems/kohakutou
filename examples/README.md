# Examples

Each one packages a small app around one kind of dependency, and is tested as it stands by
[`test/run.sh`](../test/README.md). Sizes are for Linux arm64, each file holding Ruby 4.0.9 and the app.

| Example | What it shows | Native code | On disk | Gzipped |
|---|---|---|---|---|
| [`hello`](hello) | No gems | Ruby's own | 16.9 MiB | 8.3 MiB |
| [`stdlib`](stdlib) | OpenSSL, zlib, YAML, sockets, date and others from Ruby | Ruby's own | 16.9 MiB | 8.3 MiB |
| [`cli`](cli) | A command line app with Thor | None added | 17.0 MiB | 8.3 MiB |
| [`bundled`](bundled) | Gems from a `Gemfile.lock` and a `koh.yml`, packaged by the `koh` binary | None added | 17.0 MiB | 8.3 MiB |
| [`cext`](cext) | bcrypt, msgpack, bigdecimal | The gems' C extensions | 17.2 MiB | 8.4 MiB |
| [`json-gem`](json-gem) | A gem replacing Ruby's own copy of an extension | json 3.1 | 17.0 MiB | 8.3 MiB |
| [`sqlite`](sqlite) | sqlite3, on a real database file | Shared with the VFS | 17.0 MiB | 8.3 MiB |
| [`nokogiri`](nokogiri) | HTML, XPath and XSLT | Vendored libxml2 and libxslt | 19.2 MiB | 9.4 MiB |
| [`ffi`](ffi) | FFI on a library linked in, with a callback | Static library through `koh.static` | 17.5 MiB | 8.5 MiB |
| [`sinatra`](sinatra) | Puma, views and static files from inside the binary | puma | 17.8 MiB | 8.8 MiB |
| [`rails`](rails) | Rails with Active Record on sqlite3 | nokogiri, sqlite3 and others | 26.1 MiB | 13.5 MiB |
| [`pg`](pg) | The pg gem on a static libpq, against a real Postgres 17 | libpq through `koh.libs`, or `koh.libs.windows` there | 17.6 MiB | 8.6 MiB |
| [`pact_broker`](pact_broker) | The spike's own round trip: broker, client, pact-ffi | puma, sqlite3, nokogiri, Rust | 26.5 MiB | 14.0 MiB |

A few things these turned up:

- `rails` needs the `tzinfo-data` gem, as a bare image has no system time zones.
- `pg` was tested with password authentication and no TLS. Only Alpine's libpq has been linked, and only
  on Linux.
- `ffi` and `pg` need more than `koh.gems`, as their libraries are built or installed in `koh.setup`.

To build one:

```sh
test/build.sh out sinatra
test/run.sh out sinatra
```

`bundled` only goes through the `koh` binary, so `test/tool.sh out` builds it, and a full `test/build.sh out` runs that too.
