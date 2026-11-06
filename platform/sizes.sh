#!/bin/sh
# Prints each binary's size and gzipped size, to the log and to the job summary where there is one.
# The gzipped size is roughly what a user downloads.
# usage: sizes.sh <platform> <dir holding the binaries>
PLATFORM=${1:?usage: sizes.sh <platform> <dir>}; DIR=${2:?usage: sizes.sh <platform> <dir>}
mb() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1048576 }'; }
T='| Platform | Binary | Bytes | MB | Gzipped MB |
|---|---|---|---|---|'
n=0
for f in "$DIR"/*; do
  [ -f "$f" ] || continue
  size=$(wc -c < "$f" | tr -d ' '); gz=$(gzip -c "$f" | wc -c | tr -d ' ')
  T="$T
| $PLATFORM | $(basename "$f") | $size | $(mb "$size") | $(mb "$gz") |"
  n=$((n+1))
done
[ "$n" -gt 0 ] || { echo "no binaries in $DIR"; exit 1; }
echo "$T"
[ -z "$GITHUB_STEP_SUMMARY" ] || echo "$T" >> "$GITHUB_STEP_SUMMARY"
