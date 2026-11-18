# Tests

Each app runs alone in a `FROM scratch` image, so it can't lean on anything from the build machine.

```sh
test/build.sh out        # builds every app in the Ruby image, or name some after out
test/run.sh out          # runs them, and exits non-zero on a failure
```

On a Mac, `test/native.sh` builds and runs the same apps natively, after `platform/macos/build-ruby.sh` or `platform/native-layers.sh ensure`.

Set `GEMS_VOLUME` to a Docker volume name to keep gems between local runs. The first build from an empty
volume took about 2 minutes on Apple silicon, with the Ruby image already built.

## What runs

| Layer | Where | What it covers |
|---|---|---|
| Examples | [`../examples`](../examples) | One kind of dependency each, compared with its `koh.expect` |
| VFS | `apps/vfs` | 96 checks of what Ruby sees of the packed filesystem |
| Prebuilt runtime | `inner.sh`, `run.sh` | An app's database on a runtime linked for a different app |
| The koh binary | `tool.sh`, `run.sh`, `native.sh` | Installing, packaging and refusing with no Ruby or compiler, then running what it made. On Linux in a bare Alpine as an unprivileged user, on macOS under `env -i` |
| Archive writer | `archive_test.rb` | The writer, read back with each codec, from empty files to 3 MB ones |
| Mach-O rewriter | `macho_test.rb` | Replacing the database in a made-up binary and signing it, and refusing what it doesn't know |
| Pruning | `prune_test.rb` | What `platform/prune-layers.rb` keeps, against a made-up server. Only `native.sh` runs it |
| PE rewriter | `pe_test.rb` | Adding and replacing the database section in a made-up binary, and refusing what it doesn't know |
| App reading | `app_test.rb` | What `Gemfile.lock`, `koh.gems`, `koh.install` and `koh.yml` come to, and refusing what's wrong in them |
| TLS | `apps/tls` | Digests, ciphers, keys and TLS 1.2 and 1.3 |
| Round trip | `../examples/pact_broker/roundtrip.sh` | Broker and client over HTTP, as in CI |
| Pact through FFI | `../examples/pact_broker/pactffi` | A contract test through a Rust library, as in CI |
| Comparison checks | `../compare/check.sh` | The round trip plus 24 features it doesn't touch, for any packager |

## Adding an app

An app is a directory with `main.rb`, `koh.gems`, and either `koh.expect` or `koh.refuses`. These are optional:

| File | Purpose |
|---|---|
| `koh.install` | One line of `gem install` arguments per gem, with exact versions |
| `koh.setup` | A shell script to run before the gems install, for system packages or a static library |
| `koh.static` | Static libraries to answer `dlopen` with, as name and symbol prefix |
| `koh.libs` | Extra link flags for a gem's static library |
| `koh.args` | Arguments to run it with |
| `koh.service` | `docker run` arguments for a service it needs, reached on `127.0.0.1` |
| `koh.known` | Why it's expected to fail. It's reported as known, and as a failure once it passes |
| `koh.dbpatch` | Ruby run on the archive after packing (`ruby -I lib koh.dbpatch ARCHIVE`), to test a damaged or mismatched one |
| `koh.refuses` | In place of `koh.expect`: text it must print as it refuses to start, exiting 70 |
| `koh.selfruby` | Lets the binary act as Ruby when it runs itself, see `apps/selfruby` |

`build.sh` and `native.sh` link only apps with a `koh.gems`. `examples/bundled` has a `Gemfile.lock` and `koh.yml`
instead, so it goes only through the `koh` binary, in `tool-inner.sh`, with its `koh.expect` checked as usual.

All apps share one gem directory, and the closure takes the newest version of each gem. So keep versions
the same across apps, or a version an app didn't ask for could be linked.

## Coverage

These run on Linux through `build.sh` and `run.sh`, and on macOS through `native.sh`, in CI and locally.

`native.sh` can't run an app in an empty image, so it checks instead that each binary links only system
libraries. It skips apps with a `koh.service` or `koh.libs`. Its runtime checks are that the bare runtime refuses
its placeholder database, and that what `koh` makes on it is validly signed and runs. The unseen broker/client
feature smoke has a native port, `experiments/unseen-native.sh`, for macOS and Windows; the Linux version also
verifies the FROM scratch image. Windows hasn't run all of `test/` yet.
