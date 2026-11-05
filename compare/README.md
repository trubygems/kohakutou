# Ruby packagers compared

The same two apps packaged with each tool, then tested in the same way. `pact_broker` is the hard case:
a web app with puma, sqlite3 and nokogiri. `pact_broker-client` is the simple one, and it talks to the
broker over HTTP.

Kohakutou is the smallest and quickest here, and the only tool whose output also ran on Alpine without
a separate build. Its costs are a compiler at packaging time and a long Ruby image build, and only
traveling-ruby matches it on the broker without a compiler, by shipping a directory instead of a file.

![Download size and start time for each packager](sizes.svg)

All of this is Linux arm64 only. Ocran, Tebako, Kompo and traveling-ruby also target other platforms,
and those haven't been tried here. Kohakutou's macOS and Windows numbers are in the
[spike report](../docs/SPIKE.md#binary-sizes).

## Results

Sizes are MiB, gzipped being what a download would be. Each output ran in a bare `debian:bookworm-slim`
image, or on Alpine for `truby-musl`, with no compiler or Ruby.

| Tool | Ruby | Checks passed | Broker gz | Client gz | Files | Broker restart | Client command | Broker memory | Written at launch | Runs on Alpine |
|---|---|---|---|---|---|---|---|---|---|---|
| **Kohakutou** | 4.0.9 | 39 of 39 | 14.0 | 11.3 | 1 | 513 ms | 59 ms | 108 MB | None | Yes, same file |
| **traveling-ruby** (truby) | 4.0.9 | 39 of 39 | 28.5 | 13.7 | 5171 and 2992 | 587 ms | 128 ms | 117 MB | None | With its musl target, see below |
| **Ocran** | 4.0.9 | 39 of 39 | 40.9 | 36.1 | 1 | 1974 ms | 1316 ms | 106 MB | 113 MB, every launch | No |
| **Tebako v1** (0.15.9) | 4.0.6 | 39 of 39 | 45.7 | 23.7 | 1 | 1303 ms | 125 ms | 261 MB | 12 MB | No |
| **Tebako v2** (2.8.68) | 4.0.5 | 39 of 39 | 93.9 | 76.4 | 1 | 2474 ms | 512 ms | 256 MB | 228 MB | No |
| **Kompo** (a26b516) | 4.0.9 | Client only: 39 of 39 | Doesn't start | 32.9 | 1 | | 109 ms | | None | No |
| **CosmoRuby** (via Ocran) | 4.0.6 | Client only: 39 of 39 | Not possible | 20.8 | 1 | | 139 ms | | None | Yes, client only |
| **ruby-packer** (2023) | 3.2.2 | 11 of 39 | Doesn't start | 71.3 | 1 | | | | 12 MB | Not tried |

"Client only" means that tool's client ran all the checks against traveling-ruby's broker. Timings come
from the last of three runs. A broker's first start isn't in the table because migrations dominate it, and
it ranged from about 2 to 8 seconds without a clear order. None of this is a load test.

`results/summary.tsv` has every figure, including on-disk sizes and build times.

### What each tool needed

| Tool | Compiler when packaging | Installed on the target | Changes to the app |
|---|---|---|---|
| **Kohakutou** | Yes, in its Ruby image | Nothing | None |
| **traveling-ruby** | No | Nothing | nokogiri moved from 1.19.7 to 1.19.5, prism from 2.1.0 to 1.9.0, `--keep pact_broker/public` |
| **Ocran** | Only for `gem install` | Nothing | A dependency-run hook that requires what's loaded late; webrick |
| **Tebako v1** | Yes | `libyaml` | Built with `--runtime=source`, as the prebuilt arm64 runtime failed to extract |
| **Tebako v2** | For native gems | `libssl3`, `libyaml` | Ruby 4.0.5, the newest it could build without further work; webrick |
| **Kompo** | Yes, and Rust | Nothing beyond glibc and libffi | Built from its repo with Rust 1.90.0, no lockfile, `force_ruby_platform` |
| **CosmoRuby** | Only for `gem install` | A shell to start it | rdoc below 8, as rbs can't load |

The checks are in `check.sh`: client runs, the 12-step round trip, 24 features the round trip doesn't
touch, 2 checks that data survives a restart, and a check for load errors.

## What this shows

**The native code has to match the Ruby files.** This is the question behind per-app linking, and three
tools show it from three sides:

- traveling-ruby ships prebuilt extensions, so its `truby check` refused nokogiri 1.19.7 and prism 2.1.0
  until they moved to the versions it had built. That's a clean failure, before anything was packaged.
- Kompo links extensions per app, but keeps Ruby's own json. `pact_broker` requires json 2.19.9 or
  later and Ruby 4.0.9 has 2.18, so json 3.1's Ruby files load over 2.18's native code and the broker
  crashes at startup. It can't be pinned away. It's the same crash Kohakutou hit with one shared runtime,
  which `drop_stdlib_ext` in `spike/build.sh` now fixes by letting a gem replace Ruby's copy.
- CosmoRuby has no `dlopen`, so an app can only use what's built in. The broker can't work at all.

**Extraction works, and it costs.** Ocran writes 113 MB to `/tmp` on every launch, which takes a simple
client command from around 100 ms to over 1.3 seconds. Tebako v2 keeps 208 MB in the home directory after
its first run. Any extraction fallback in Kohakutou should unpack only the one library that needs it.

**Kohakutou's lead comes from what it leaves out.** Per-app linking only carries the extensions an app
uses, each file is compressed, and docs and sources aren't packed. Ocran's single file barely compresses
further because it's already compressed.

**Portability.** Kohakutou's one Linux file ran on both Debian and Alpine. traveling-ruby needs one build
per libc, and passed all 39 checks on Alpine with `TARGET=linux-musl-arm64`, at 28.7 and 13.7 MiB.
CosmoRuby's one file is meant for every OS and CPU, but its client is the only part tested here, on Debian
and Alpine.

**Not everything here is a fair fight.** Kompo's and Tebako's samples are built around their own usage,
and each tool got only as much tuning as it took to pass. None had size work comparable to Kohakutou's.
Kohakutou's build time of 105 seconds also leaves out its Ruby image, which took far longer. Kompo's 92
seconds and Tebako v1's 104 seconds leave out their cached Ruby builds.

## Other packagers

Not tested, as each is either a narrower case or no longer maintained:

| Tool | What it is |
|---|---|
| [Aibika](https://github.com/tamatebako/aibika) | A remix of OCRA, Windows only |
| [OCRA](https://github.com/larsch/ocra) | Ocran's unmaintained parent, Windows only |
| [rb2exe](https://github.com/loureirorg/rb2exe) | A wrapper around traveling-ruby |
| [Warbler](https://github.com/jruby/warbler) | JRuby `.jar` and `.war`, so needs a JVM and isn't CRuby |
| [ruby.wasm](https://github.com/ruby/ruby.wasm) | Runs under a Wasm runtime |
| [metanorma/ruby-packer](https://github.com/metanorma/ruby-packer) and [pmq20/ruby-packer](https://github.com/pmq20/ruby-packer) | Older forks of the ruby-packer tested here |

## Repeating this

```sh
tools/truby.sh          # likewise kohakutou, ocran, tebako1, tebako2, kompo, cosmo, rubypacker
./run-all.sh            # repeats the checks one at a time, so timings aren't disturbed
python3 report.py       # writes results/summary.tsv
node chart.js           # draws sizes.svg
```

Each tool builds inside Docker, with `PLATFORM` defaulting to `linux/arm64`, and writes to `out/`. Run
`tools/truby.sh` before `kompo`, `cosmo` and `rubypacker`, as they use its broker. Kompo, Tebako v1 and
ruby-packer take a long time on their first run, while they compile Ruby into a cache.
