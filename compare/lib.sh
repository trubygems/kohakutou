# Sourced by tools/*.sh. Each tool writes $OUT/broker and $OUT/client, then calls measure and bare_image.
K=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd); CMP=$K/compare; TOOL=${TOOL:?}
OUT=$CMP/out/$TOOL; RESULTS=${RESULTS:-$CMP/results}; export RESULTS; mkdir -p "$OUT" "$RESULTS"
PLATFORM=${PLATFORM:-linux/arm64}
BASE=${BASE:-debian:bookworm-slim}
now() { perl -MTime::HiRes=time -e 'printf "%.1f", time()'; }
# timed <file> <command...> records how long the build took, and passes its status back.
timed() { local f=$1 s e r; shift; s=$(now); "$@"; r=$?; e=$(now); awk -v a="$s" -v b="$e" 'BEGIN{printf "%.0f\n", b-a}' > "$OUT/$f"; return $r; }
# Size on disk, file count and what a download would be, for each app's output.
measure() {
  local a kb n gz; for a in broker client; do
    kb=$(du -sk "$OUT/$a" | cut -f1); n=$(find "$OUT/$a" -type f | wc -l | tr -d ' ')
    gz=$(tar -C "$OUT" -cf - "$a" | gzip -9 | wc -c | tr -d ' ')
    printf '%s %s %s %s\n' "$a" "$kb" "$n" "$gz"
  done > "$OUT/sizes"
  cat "$OUT/sizes"
}
# A bare image, so the output can't lean on the build machine: no compiler, ssl, ruby, curl or ps.
# TARGET_LIBS lists what a tool turned out to need there, as a user would have to install it.
bare_image() {
  { [ -n "${TARGET_LIBS:-}" ] && printf 'FROM %s\nRUN apt-get update -qq >/dev/null && apt-get install -y -qq %s >/dev/null\n' "$BASE" "$TARGET_LIBS" || printf 'FROM %s\n' "$BASE"; printf 'COPY broker /opt/broker\nCOPY client /opt/client\nCOPY pacts /pacts\n'; } > "$OUT/Dockerfile"
  mkdir -p "$OUT/pacts"; cp "$K"/examples/pact_broker/*.json "$OUT/pacts/"
  docker build --platform "$PLATFORM" -q -t "koh-cmp-$TOOL" -f "$OUT/Dockerfile" "$OUT" >/dev/null
}
