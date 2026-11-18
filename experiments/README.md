# Size experiments

What's needed to repeat the experiments in the [spike report](../docs/SPIKE.md#size-reduction). None
of this is part of the build. It ran on Linux only, and against an earlier layout, from before
pact-ffi and the CA bundle. These files are kept as they ran, except that `trace.sh` and `unseen.sh`
now find the checkout themselves. `unseen.sh` also runs in CI after the round trip, where its 11 `curl` checks
can't yet reach the broker and don't fail the job (`docs/PLAN-outstanding.md`); the rest haven't run again.

| File | Purpose |
|---|---|
| `Dockerfile` | Ruby image with fat LTO objects (`LTO=1`) and a minimal OpenSSL 3.5.9 (`OSSL=1`) |
| `ossl-flags` | The `Configure` options for that OpenSSL |
| `trace.sh` | Runs the round trip's workload, and lists the packed files the broker and client used |
| `unseen.sh` | 24 broker and client features that workload never touches, which shaking could break (Linux/Docker, includes FROM scratch) |
| `unseen-native.sh` | Same 24 checks against native macOS/Windows binaries (no Docker image, no FROM scratch verification) |

`unseen.sh` takes a directory of Linux binaries and uses Docker. `unseen-native.sh` runs the same 24
broker/client checks against native macOS or Windows binaries. What a smaller OpenSSL
could break is covered by the `tls` app in [`../test/apps`](../test/apps), so run that against any change here.

## LTO

Build the image from `Dockerfile`, then link with `-flto` by adding this to the `gcc -static` line in
`platform/linux/build.sh`, as `$KOH_LDFLAGS`:

```sh
KOH_LDFLAGS="-flto=auto -Wl,--gc-sections"
```

## Tree shaking

`trace.sh` needs each file that's looked up as well as each one opened, so add this to the path lookup
in `runtime/vfs.c`:

```c
static int tr = -1; if (tr < 0) tr = !!getenv("KOH_TRACE"); if (tr && e->k == 1) dprintf(2, "VFSSEEN %s\n", key);
```

Then make `lib/kohakutou/packer.rb` drop what the trace didn't see, before it writes the database:

```ruby
# KOH_KEEP_MODE=lib only drops a whole gem or stdlib library when the trace touched none of it.
# KOH_KEEP_MODE=all drops other files as well as Ruby files. No mode drops only unseen Ruby files.
if (keep = ENV['KOH_KEEP'])
  seen = File.readlines(keep, chomp: true).to_h { |l| [l, true] }
  group = ->(k) { k.split('/')[0, 2].join('/').sub(/\.[a-z]+\z/, '') }
  seen_groups = seen.keys.to_h { |k| [group[k], true] }
  files.reject! do |k, _|
    next false if k.start_with?('__') || seen[k] || File.basename(k) =~ LICENCE || k.start_with?('specifications/')
    next !seen_groups[group[k]] && (k.start_with?('gems/') || k.start_with?('stdlib/')) if ENV['KOH_KEEP_MODE'] == 'lib'
    ENV['KOH_KEEP_MODE'] == 'all' || k.end_with?('.rb')
  end
end
```

Point `KOH_KEEP` at the `.list` file for the app being packed. Only trust a result after `unseen.sh`
passes. The round trip alone passed with 14 of those 24 checks failing.
