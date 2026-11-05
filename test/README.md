# Tests

Each app runs alone in a `FROM scratch` image, so it can't lean on anything from the build machine.

```sh
test/build.sh out        # builds every app in the Ruby image, or name some after out
test/run.sh out          # runs them, and exits non-zero on a failure
```

Set `GEMS_VOLUME` to a Docker volume name to keep gems between local runs. The first build from an empty
volume took about 2 minutes on Apple silicon, with the Ruby image already built.

## What runs

| Layer | Where | What it covers |
|---|---|---|
| Examples | [`../examples`](../examples) | One kind of dependency each, compared with its `koh.expect` |
| VFS | `apps/vfs` | 72 checks of what Ruby sees of the packed filesystem |
| Prebuilt runtime | `inner.sh`, `run.sh` | An app's database on a runtime linked for a different app |
| TLS | `../experiments/tls.rb` | Digests, ciphers, keys and TLS 1.2 and 1.3 |
| Round trip | `../examples/pact_broker/roundtrip.sh` | Broker and client over HTTP, as in CI |
| Pact through FFI | `../examples/pact_broker/pactffi` | A contract test through a Rust library, as in CI |
| Comparison checks | `../compare/check.sh` | The round trip plus 24 features it doesn't touch, for any packager |

## Adding an app

An app is a directory with `main.rb`, `koh.gems` and `koh.expect`. These are optional:

| File | Purpose |
|---|---|
| `koh.install` | One line of `gem install` arguments per gem, with exact versions |
| `koh.setup` | A shell script to run before the gems install, for system packages or a static library |
| `koh.static` | Static libraries to answer `dlopen` with, as name and symbol prefix |
| `koh.libs` | Extra link flags for a gem's static library |
| `koh.args` | Arguments to run it with |
| `koh.service` | `docker run` arguments for a service it needs, reached on `127.0.0.1` |
| `koh.known` | Why it's expected to fail. It's reported as known, and as a failure once it passes |

All apps share one gem directory, and the closure takes the newest version of each gem. So keep versions
the same across apps, or a version an app didn't ask for could be linked.

## Coverage

These run on Linux, in CI and locally, through `build.sh` and `run.sh`.

On macOS, `vfs`, `hello`, `cli`, `stdlib` and `nokogiri` have been built with `KOH_APPS` and compared by
hand, once, on one machine. That isn't in CI, as `run.sh` is Docker-based. Windows hasn't run any of this.
