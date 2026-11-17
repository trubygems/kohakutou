# Ruby packagers compared

The same two apps packaged with each tool, then tested in the same way. `pact_broker` is the hard case:
a web app with puma, sqlite3 and nokogiri. `pact_broker-client` is the simple one, and it talks to the
broker over HTTP.

Of the tools that package any app, Kohakutou is the smallest, has the quickest client command, and is the
only one whose output also ran on Alpine without a separate build. rubytranspiler beats it on all three,
at half the download and with 37 of 39 checks passed, but it is a port of these two apps to mruby rather
than a packager, so it only shows how far that route goes. Kohakutou starts about as fast as plain Ruby
without Bundler, so packing adds no real cost at launch, but it isn't faster than that. Its costs are a
compiler at packaging time and a long Ruby image build. Only traveling-ruby passes on the broker without a compiler, by shipping a
directory instead of a file.

![Download size and start time for each packager](sizes.svg)

All of this is Linux arm64 only. Ocran, Tebako, Kompo and traveling-ruby also target other platforms,
and those haven't been tried here. Kohakutou's macOS and Windows numbers are in the
[spike report](../docs/SPIKE.md#binary-sizes).

## Results

Sizes are MiB, gzipped being what a download would be. Each output ran in a bare `debian:bookworm-slim`
image, or on Alpine for `truby-musl`, with no compiler or Ruby.

| Tool | Ruby | Checks passed | Broker gz | Client gz | Files | Broker restart | Client command | Broker memory | Written at launch | Runs on Alpine |
|---|---|---|---|---|---|---|---|---|---|---|
| **Kohakutou** | 4.0.9 | 39 of 39 | 14.0 | 11.3 | 1 | 614 ms | 63 ms | 105 MB | None | Yes, same file |
| **traveling-ruby** (truby) | 4.0.9 | 39 of 39 | 28.5 | 13.7 | 5171 and 2992 | 587 ms | 128 ms | 117 MB | None | With its musl target, see below |
| **Ocran** | 4.0.9 | 39 of 39 | 40.9 | 36.1 | 1 | 1974 ms | 1316 ms | 106 MB | 113 MB, every launch | No |
| **Tebako v1** (0.15.9) | 4.0.6 | 39 of 39 | 45.7 | 23.7 | 1 | 1303 ms | 125 ms | 261 MB | 12 MB | No |
| **Tebako v2** (2.8.68) | 4.0.5 | 39 of 39 | 93.9 | 76.4 | 1 | 2474 ms | 512 ms | 256 MB | 228 MB | No |
| **Kompo** (a26b516) | 4.0.9 | 39 of 39, on pact_broker 2.119.0 | 40.7 | 32.9 | 1 | 529 ms | 121 ms | 128 MB | None | No |
| **rubytranspiler** (v0.0.3) | mruby 4.0 | 37 of 39, on pact_broker 2.121.2 | 7.1 | 3.2 | 1 | 314 ms | 46 ms | 42 MB | None | Yes, same file |
| **CosmoRuby** (via Ocran) | 4.0.6 | Client only: 39 of 39 | Not possible | 20.8 | 1 | | 139 ms | | None | Yes, client only |
| **ruby-packer** (2023) | 3.2.2 | 11 of 39 | Doesn't start | 71.3 | 1 | | | | 12 MB | Not tried |
| Plain CRuby, `bundle exec` | 4.0.9 | 39 of 39 | 30.7 + Ruby | 11.9 + Ruby | 4384 and 2104 + Ruby | 724 ms | 179 ms | 109 MB | None | Not tried |
| Plain CRuby, no Bundler | 4.0.9 | 39 of 39 | 30.7 + Ruby | 11.9 + Ruby | 4386 and 2106 + Ruby | 523 ms | 77 ms | 103 MB | None | Not tried |

"Client only" means that tool's client ran all the checks against traveling-ruby's broker. Timings come
from the last run of each, and a restart can move by 100 ms between runs, so gaps smaller than that don't
mean much. A broker's first start isn't in the table because migrations dominate it, and it ranged from
about 2 to 8 seconds without a clear order. None of this is a load test.

Plain CRuby is the speed baseline, in the official `ruby:4.0.9-slim-bookworm` image. Its sizes are the app
and gems only, and don't count Ruby, which is about 96 MB on disk in that image. That's why it isn't in the
chart.

`results/summary.tsv` has every figure, including on-disk sizes and build times.

### What each tool needed

| Tool | Compiler when packaging | Installed on the target | Changes to the app |
|---|---|---|---|
| **Kohakutou** | Yes, in its Ruby image | Nothing | None |
| **traveling-ruby** | No | Nothing | nokogiri moved from 1.19.7 to 1.19.5, prism from 2.1.0 to 1.9.0, `--keep pact_broker/public` |
| **Ocran** | Only for `gem install` | Nothing | A dependency-run hook that requires what's loaded late; webrick |
| **Tebako v1** | Yes | `libyaml` | Built with `--runtime=source`, as the prebuilt arm64 runtime failed to extract |
| **Tebako v2** | For native gems | `libssl3`, `libyaml` | Ruby 4.0.5, the newest it could build without further work; webrick |
| **Kompo** | Yes, and Rust | Nothing beyond glibc and libffi | Built from its repo with Rust 1.90.0, no lockfile, `force_ruby_platform`; pact_broker 2.119.0 with json and psych held at Ruby's versions; `File.readable?` replaced in the broker |
| **rubytranspiler** | Yes, in its own CI | Nothing | A port: shims and mruby patches for these two apps, so its release is tested rather than `apps/` |
| **CosmoRuby** | Only for `gem install` | A shell to start it | rdoc below 8, as rbs can't load |

The checks are in `check.sh`: client runs, the 12-step round trip, 24 features the round trip doesn't
touch, 2 checks that data survives a restart, and a check for load errors.

## What this shows

**The native code has to match the Ruby files.** This is the question behind per-app linking, and three
tools show it from three sides:

- traveling-ruby ships prebuilt extensions, so its `truby check` refused nokogiri 1.19.7 and prism 2.1.0
  until they moved to the versions it had built. That's a clean failure, before anything was packaged.
- Kompo links extensions per app, but keeps Ruby's own json and psych. `pact_broker` 2.120 and later
  require json 2.19.9 or later and Ruby 4.0.9 has 2.18, so json 3.1's Ruby files load over 2.18's native
  code and the broker crashes at startup. It's the same crash Kohakutou hit with one shared runtime, which
  `drop_stdlib_ext` in `platform/linux/build.sh` now fixes by letting a gem replace Ruby's copy. An older
  `pact_broker` gets around it, but then psych 5.5's Ruby files over Ruby's 5.3 native code make
  `YAML.load_file` return nil, with no error at that point. Holding both at Ruby's versions works, at the
  cost of running a `pact_broker` three releases behind.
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

**Bundler is most of plain Ruby's start time.** Dropping `bundle exec` takes the client from about 180 ms
to about 75 ms, and a broker restart from about 680 ms to about 515 ms. Across three or four runs each:

| | Broker restart | Client command |
|---|---|---|
| Plain CRuby, `bundle exec` | 628 to 724 ms | 176 to 183 ms |
| Plain CRuby, no Bundler | 510 to 523 ms | 74 to 77 ms |
| Kohakutou | 513 to 614 ms | 59 to 63 ms |
| Kompo | 515 to 598 ms | 121 to 125 ms |

The client's edge over no-Bundler Ruby is about 15 ms, and the restart ranges overlap. Running the client's
`version` in a loop inside the container, so without `docker exec` in the timing, gave 23 ms for Kohakutou,
141 ms with `bundle exec`, 37 ms without Bundler and 20 ms with RubyGems off too. Neither side had YJIT on,
and YJIT made that short command slower, at 49 ms. So the VFS costs nothing you'd notice, but SQLite isn't making
Ruby start faster. The no-Bundler run also needed the `Gem.loaded_specs` entries written out by hand, as
`representable` reads them.

**A VFS has to cover the whole file API.** Kompo's `File.exist?` and `File.size` work on packed files, but
`File.readable?` is false and `File.stat` raises, so `Rack::Files` answers 404 for every asset while the
pages work. Without the one-line replacement, Kompo passes 36 of 39, with the stylesheet, HAL browser and
asset checks failing.

**A port to mruby is smaller and quicker, and gives up compatibility.** rubytranspiler's
[release](https://git/you54f/rubytranspiler/releases) compiles the two apps' Ruby to mruby bytecode and
links one static executable each, so its broker is 7.1 MiB gzipped, restarts in about 310 ms and holds
42 MB. Each run here failed the same two checks. The pact page shows the raw JSON with "could not be
parsed to a v1 or v2 Pact", and the CSV export answers 500, as mruby's `StringIO` has no
`internal_encoding` for the `csv` gem. Both are gaps a shim could close, but every gem an app adds needs
the same work, and it only covers `pact_broker` and `pact_broker-client`. Its broker listens on loopback
unless `BROKER_BIND` says otherwise, which `tools/rubytranspiler.sh` sets.

**Not everything here is a fair fight.** Kompo's and Tebako's samples are built around their own usage,
and each tool got only as much tuning as it took to pass. None had size work comparable to Kohakutou's.
Kohakutou's build time of 105 seconds also leaves out its Ruby image, which took far longer. Kompo's 107
seconds and Tebako v1's 104 seconds leave out their cached Ruby builds. Kompo also runs an older
`pact_broker` than the rest, so its sizes and timings aren't quite on the same code.

## ruby.wasm

[ruby.wasm](https://github.com/ruby/ruby.wasm) 2.10.1 can't run either app usefully, so it isn't in the
table. `tools/rubywasm.sh` packs the client's gems onto the prebuilt WASI Ruby and runs it under wasmtime,
and `results/rubywasm.txt` has its output.

- The WASI build has no `socket` extension, so `net/http` can't load. The client's `version` command works
  and every command that talks to a broker fails. Without sockets, puma can't serve either, so the broker
  wasn't tried.
- Gems with C extensions need `rbwasm build`, which has no WASI SDK for arm64 Linux. Under the prebuilt
  Ruby, `bigdecimal` doesn't load.
- The prebuilt Ruby is 4.0.0, not 4.0.9, and the npm build of it needs a JavaScript host, so it won't start
  under wasmtime alone.
- `client.wasm` is 128.7 MiB, or 41.5 MiB gzipped, with no trimming. It also needs a Wasm runtime, and
  wasmtime adds 16.4 MiB gzipped.
- The first run took 6.9 seconds while wasmtime compiled the module, and later runs of `version` 510 ms.

It's the only output here that isn't tied to one CPU, which suits sandboxed code and browsers more than
packaging a server or a networked CLI.

## Other packagers

Not tested, as each is either a narrower case or no longer maintained:

| Tool | What it is |
|---|---|
| [Aibika](https://github.com/tamatebako/aibika) | A remix of OCRA, Windows only |
| [OCRA](https://github.com/larsch/ocra) | Ocran's unmaintained parent, Windows only |
| [rb2exe](https://github.com/loureirorg/rb2exe) | A wrapper around traveling-ruby |
| [Warbler](https://github.com/jruby/warbler) | JRuby `.jar` and `.war`, so needs a JVM and isn't CRuby |
| [metanorma/ruby-packer](https://github.com/metanorma/ruby-packer) and [pmq20/ruby-packer](https://github.com/pmq20/ruby-packer) | Older forks of the ruby-packer tested here |

## Repeating this

```sh
tools/truby.sh          # likewise kohakutou, ocran, tebako1, tebako2, kompo, cosmo, rubypacker, cruby
TOOL=cruby-standalone tools/cruby.sh
tools/rubytranspiler.sh # downloads its latest release with gt, as it can't package apps/
tools/rubywasm.sh       # a probe, without the checks
./run-all.sh            # repeats the checks one at a time, so timings aren't disturbed
python3 report.py       # writes results/summary.tsv
node chart.js           # draws sizes.svg
```

Each tool builds inside Docker, with `PLATFORM` defaulting to `linux/arm64`, and writes to `out/`. Run
`tools/truby.sh` before `cosmo` and `rubypacker`, as they use its broker. Kompo, Tebako v1 and
ruby-packer take a long time on their first run, while they compile Ruby into a cache.
